defmodule Rampsend.Request do
  @moduledoc false
  # The transport core every generated function goes through: builds the URL
  # and headers, sends with retries, and maps answers to results and errors.

  alias Rampsend.{Client, Error, Idempotency, Page, Path, Schema}

  @request_opts [:idempotency_key, :headers, :timeout, :max_retries, :query]

  @reserved_headers ~w(authorization proxy-authorization host content-length transfer-encoding
                       connection te upgrade keep-alive content-type user-agent idempotency-key cookie)

  # Codes retried whatever the call (CONVENTIONS §6.6), when Retry-After is absent
  # or at most 60 s. A 503 WITHOUT a code is a plain 5xx: retried only when the
  # call is retry-safe.
  @retry_codes ~w(rate_limited recipient_rate_limited service_unavailable idempotency_conflict)
  @max_retry_after 60
  @max_retries_cap 5
  # The API refuses JSON bodies over 4,000,000 bytes; refuse them before sending.
  @max_body_bytes 4_000_000
  @backoff_base_ms 500
  @backoff_cap_ms 8_000

  @doc false
  def call(%Client{} = client, op, path_values, body, opts) when is_list(opts) do
    validate_opts!(op, opts)

    body =
      case op.body do
        :optional -> Keyword.get(opts, :body)
        :none -> nil
        :required -> body
      end

    url = build_url(client, op, path_values, opts)
    {idem_key, idem_headers} = idempotency(op, opts)
    encoded_body = encode_body(body, op)

    headers =
      merge_headers(
        base_headers(client, encoded_body, Map.get(op, :format, :json)) ++
          idem_headers ++ op_headers(op, opts),
        client.headers ++ extra_headers(Keyword.get(opts, :headers, []))
      )

    max_retries =
      case Keyword.get(opts, :max_retries, client.max_retries) do
        n when is_integer(n) and n >= 0 and n <= @max_retries_cap ->
          n

        other ->
          raise ArgumentError,
                ":max_retries must be 0..#{@max_retries_cap}, got: #{inspect(other)}"
      end

    if is_binary(encoded_body) and byte_size(encoded_body) > @max_body_bytes do
      {:error,
       %Error{
         kind: :validation,
         code: "payload_too_large",
         message:
           "The request body is #{byte_size(encoded_body)} bytes; the API accepts at most #{@max_body_bytes}. Nothing was sent"
       }}
    else
      send_request(client, op, url, headers, encoded_body, opts, idem_key, max_retries)
    end
  end

  defp send_request(client, op, url, headers, encoded_body, opts, idem_key, max_retries) do
    req = %{
      method: op.method,
      url: url,
      headers: headers,
      body: encoded_body,
      timeout: timeout(op, opts, client),
      connect_timeout: client.connect_timeout,
      max_response_bytes: client.max_response_bytes
    }

    retry_safe = op.retry_safe or op.method in [:get, :put, :delete] or idem_key != nil

    run(client, req, op, retry_safe, max_retries, 0)
  end

  # ---- retries ---------------------------------------------------------------

  defp run(client, req, op, retry_safe, max_retries, attempt) do
    result = client |> perform(req) |> interpret(op)

    with {:error, %Error{} = err} <- result,
         true <- attempt < max_retries,
         {:retry, delay_ms} <- retry_decision(err, retry_safe, attempt) do
      sleep(client, delay_ms)
      run(client, req, op, retry_safe, max_retries, attempt + 1)
    else
      _ -> result
    end
  end

  @doc false
  def retry_decision(%Error{} = err, retry_safe, attempt) do
    code = err.code

    retryable =
      cond do
        # A redirect is never followed or repeated, whatever its body says.
        err.kind == :redirect -> false
        is_integer(err.status) and err.status >= 300 and err.status <= 399 -> false
        # Quota and policy answers are final, whatever the status.
        code in Error.quota_codes() -> false
        # An oversized answer would only be downloaded again.
        err.kind == :response_too_large -> false
        # A Retry-After the SDK can't read (an HTTP date, garbage, a negative or
        # huge number) means: don't retry.
        err.retry_after_invalid == true -> false
        code in @retry_codes and is_integer(err.status) and err.status >= 400 -> true
        err.kind in [:timeout, :connection] -> retry_safe
        is_integer(err.status) and err.status >= 500 and err.status <= 599 -> retry_safe
        true -> false
      end

    cond do
      not retryable -> :no_retry
      is_integer(err.retry_after) and err.retry_after > @max_retry_after -> :no_retry
      is_integer(err.retry_after) -> {:retry, err.retry_after * 1000}
      true -> {:retry, backoff(attempt)}
    end
  end

  @doc false
  # Exponential backoff with full jitter: random 0..min(cap, base * 2^attempt).
  def backoff(attempt) do
    ceiling = min(@backoff_cap_ms, @backoff_base_ms * Integer.pow(2, attempt))
    :rand.uniform(ceiling + 1) - 1
  end

  defp sleep(%Client{sleep: fun}, ms) when is_function(fun, 1), do: fun.(ms)
  defp sleep(_client, ms), do: Process.sleep(ms)

  # ---- sending ---------------------------------------------------------------

  defp perform(%Client{http: {mod, adapter_opts}} = client, req) do
    case mod.request(req, adapter_opts) do
      {:ok, %{status: status, headers: headers, body: body}} when is_integer(status) ->
        body = if is_binary(body), do: body, else: IO.iodata_to_binary(body || "")
        headers = for {k, v} <- headers, do: {String.downcase(to_string(k)), to_string(v)}

        if byte_size(body) > client.max_response_bytes do
          {:error, %Error{kind: :response_too_large, code: "invalid_response", status: status}}
        else
          {:ok, status, headers, body}
        end

      {:error, :timeout} ->
        {:error, %Error{kind: :timeout, code: "timeout", reason: :timeout}}

      {:error, :response_too_large} ->
        {:error, %Error{kind: :response_too_large, code: "invalid_response"}}

      {:error, reason} ->
        {:error, %Error{kind: :connection, code: "network_error", reason: reason}}
    end
  end

  # ---- answers ---------------------------------------------------------------

  defp interpret({:error, _} = err, _op), do: err

  # CSV downloads: the body is returned as it came, never parsed or logged.
  defp interpret({:ok, status, _headers, body}, %{format: :text})
       when status >= 200 and status <= 299 do
    {:ok, body}
  end

  defp interpret({:ok, status, headers, body}, op) when status >= 200 and status <= 299 do
    case decode_json(body) do
      {:ok, decoded} ->
        request_id = header(headers, "x-request-id")

        cond do
          not awaits_confirmation?(decoded) ->
            {:ok, shape(decoded, op)}

          Map.get(op, :confirm_status) == 202 ->
            # Two-step change (CONVENTIONS 6.8): a success that changed nothing
            # yet (a confirm_token for a second call, or held for approval).
            {:ok, Rampsend.ConfirmationPending.from_body(status, decoded, request_id)}

          true ->
            # Any other operation: an answer that waits for a person is never
            # decoded as done. It is the confirm_required conflict.
            {:error, unconfirmed_error(status, decoded, request_id)}
        end

      :error ->
        {:error,
         %Error{
           kind: :api,
           status: status,
           code: "invalid_response",
           message: "The API answered with a body that is not valid JSON",
           request_id: header(headers, "x-request-id")
         }}
    end
  end

  defp interpret({:ok, status, headers, _body}, _op) when status >= 300 and status <= 399 do
    {:error,
     %Error{
       kind: :redirect,
       status: status,
       code: "unexpected_redirect",
       request_id: header(headers, "x-request-id"),
       message: "The API answered with a redirect, which is never followed"
     }}
  end

  defp interpret({:ok, status, headers, body}, _op) do
    parsed =
      case decode_json(body) do
        {:ok, map} when is_map(map) -> map
        _ -> nil
      end

    {:error, problem_error(status, headers, parsed)}
  end

  # A 2xx answer that changed nothing yet: it carries a confirm_token (and is
  # not marked `confirmed: true`), or it is held for a person's approval.
  defp awaits_confirmation?(%{"held" => true}), do: true

  defp awaits_confirmation?(%{"confirm_token" => token} = map) when is_binary(token),
    do: map["confirmed"] != true

  defp awaits_confirmation?(_decoded), do: false

  defp unconfirmed_error(status, body, request_id) do
    %Error{
      kind: :conflict,
      status: status,
      code: "confirm_required",
      message:
        if(body["held"] == true,
          do: "The change is held for a person's approval; nothing has happened yet",
          else: "The change needs a person's confirmation; nothing has happened yet"
        ),
      request_id: request_id,
      body: body,
      confirmation: Rampsend.ConfirmationRequired.from_body(status, body)
    }
  end

  defp problem_error(status, headers, body) do
    body_map = if is_map(body), do: body, else: %{}
    code = str(body_map["code"])
    kind = Error.kind_for(status, code)
    ra = retry_after(header(headers, "retry-after"))

    %Error{
      kind: kind,
      status: status,
      code: code,
      message: str(body_map["detail"]) || str(body_map["error"]) || str(body_map["title"]),
      title: str(body_map["title"]),
      type: str(body_map["type"]),
      request_id: header(headers, "x-request-id") || str(body_map["instance"]),
      retry_after: if(is_integer(ra), do: ra),
      retry_after_invalid: ra == :invalid,
      errors: if(is_list(body_map["errors"]), do: body_map["errors"], else: []),
      body: body,
      confirmation:
        if(code == "confirm_required",
          do: Rampsend.ConfirmationRequired.from_body(status, body_map)
        )
    }
  end

  defp shape(decoded, %{pagination: %{style: :cursor} = pag} = op) when is_map(decoded) do
    data = Schema.decode(Map.get(decoded, pag.items) || [], {:list, op.item})
    next = str(decoded[pag.next])
    %Page{data: data || [], next_cursor: next, has_more: next != nil, raw: decoded}
  end

  defp shape(decoded, %{pagination: %{style: :page} = pag} = op) when is_map(decoded) do
    data = Schema.decode(Map.get(decoded, pag.items) || [], {:list, op.item})
    page = if is_integer(decoded["page"]), do: decoded["page"]
    %Page{data: data || [], page: page, has_more: decoded[pag.has_more] == true, raw: decoded}
  end

  defp shape(decoded, op), do: Schema.decode(decoded, op.response)

  defp decode_json(""), do: {:ok, nil}

  defp decode_json(body) do
    case Rampsend.JSON.decode(body) do
      {:ok, v} -> {:ok, v}
      _ -> :error
    end
  end

  @doc false
  # Retry-After in whole seconds: `nil` when absent, `:invalid` when present but
  # unreadable (an HTTP date, garbage, a negative number, more than 9 digits).
  # An unreadable value means no retry at all.
  def retry_after(nil), do: nil

  def retry_after(value) when is_binary(value) do
    value = String.trim(value, " ")

    if Regex.match?(~r/\A[0-9]{1,9}\z/, value),
      do: String.to_integer(value),
      else: :invalid
  end

  def retry_after(_), do: :invalid

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} when v != "" -> v
      _ -> nil
    end
  end

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil

  # ---- building --------------------------------------------------------------

  defp validate_opts!(op, opts) do
    allowed =
      @request_opts ++
        Keyword.keys(op.query) ++
        Keyword.keys(op.headers) ++ if(op.body == :optional, do: [:body], else: [])

    case Keyword.keys(opts) -- allowed do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown options for #{op.name}: #{inspect(Enum.uniq(unknown))}; allowed: #{inspect(allowed)}"
    end
  end

  defp build_url(client, op, path_values, opts) do
    path = Path.build(op.path, path_values, op.path_params)
    query = query_pairs(op, opts)

    url =
      case query do
        [] -> client.base_url <> path
        pairs -> client.base_url <> path <> "?" <> encode_query(pairs)
      end

    check_url!(client.base_url, path, url)
    url
  end

  @doc false
  # The built URL must have the base URL's origin and exactly the base path +
  # the encoded path: nothing may change the host or walk up the path.
  def check_url!(base_url, path, url) do
    base = URI.parse(base_url)
    built = URI.parse(url)

    same_origin =
      built.scheme == base.scheme and built.host == base.host and built.port == base.port and
        built.userinfo == nil and built.fragment == nil

    expected_path = (base.path || "") <> path

    # Literal dot segments only: an all-dots id is sent as %2E%2E, one opaque segment.
    dot_segment = path |> String.split("/") |> Enum.any?(&(&1 in [".", ".."]))

    # Checked with Elixir's parser and with :uri_string, the one the default
    # HTTP adapter uses.
    httpc_path =
      case :uri_string.parse(escape_query_brackets(url)) do
        %{path: p} -> to_string(p)
        _ -> nil
      end

    unless same_origin and built.path == expected_path and httpc_path == expected_path and
             not dot_segment do
      raise ArgumentError, "the request URL does not stay under the base URL; nothing was sent"
    end

    :ok
  end

  @doc false
  # deepObject names keep their brackets literal on the wire (`tag[plan]=pro`),
  # but RFC 3986 parsers such as :uri_string (and so :httpc) refuse them; this
  # percent-encodes brackets after the `?` only (servers read both the same).
  def escape_query_brackets(url) do
    case String.split(url, "?", parts: 2) do
      [base, query] ->
        base <> "?" <> (query |> String.replace("[", "%5B") |> String.replace("]", "%5D"))

      [base] ->
        base
    end
  end

  # Names are lists of segments: ["tag", "plan"] becomes `tag[plan]` (deepObject,
  # brackets kept literal); every segment and value is percent-encoded (RFC 3986).
  @doc false
  def encode_query(pairs) do
    Enum.map_join(pairs, "&", fn {[base | subs], value} ->
      name = Enum.reduce(subs, pct(base), fn sub, acc -> acc <> "[" <> pct(sub) <> "]" end)
      name <> "=" <> pct(value)
    end)
  end

  defp pct(s), do: URI.encode(s, &URI.char_unreserved?/1)

  # form + explode: arrays repeat the name; deepObject: maps become name[key]=v.
  defp encode_query_param(name, style, value) when is_map(value) and not is_struct(value) do
    if style == :form do
      raise ArgumentError, "the #{name} query parameter takes a single value or a list, not a map"
    end

    for {k, v} <- value, v != nil do
      if is_map(v) or is_list(v) do
        raise ArgumentError, "the #{name} query parameter takes a flat map of scalar values"
      end

      key = deep_key!(name, k)
      {[name, key], scalar(v)}
    end
  end

  defp encode_query_param(name, _style, values) when is_list(values) do
    for v <- values, v != nil do
      if is_map(v) or is_list(v) do
        raise ArgumentError, "the #{name} query parameter takes a list of scalar values"
      end

      {[name], scalar(v)}
    end
  end

  defp encode_query_param(name, _style, value), do: [{[name], scalar(value)}]

  # deepObject keys become `name[key]`: an empty key or one with brackets would
  # change which parameter the server reads.
  defp deep_key!(name, k) when is_binary(k) or is_atom(k) or is_integer(k) do
    key = to_string(k)

    cond do
      key == "" ->
        raise ArgumentError, "the #{name} query parameter can't have an empty key"

      String.contains?(key, ["[", "]"]) ->
        raise ArgumentError, "keys of the #{name} query parameter can't contain [ or ]"

      not String.valid?(key) ->
        raise ArgumentError, "keys of the #{name} query parameter must be valid UTF-8"

      true ->
        key
    end
  end

  defp deep_key!(name, _k),
    do: raise(ArgumentError, "keys of the #{name} query parameter must be strings or atoms")

  defp query_pairs(op, opts) do
    known =
      for {key, {json, style}} <- op.query,
          Keyword.has_key?(opts, key),
          value <- [Keyword.get(opts, key)],
          value != nil,
          pair <- encode_query_param(json, style, value),
          do: pair

    extra =
      case Keyword.get(opts, :query) do
        nil ->
          []

        map when is_map(map) or is_list(map) ->
          for {k, v} <- map,
              v != nil,
              pair <- encode_query_param(extra_query_name!(k), :any, v),
              do: pair

        other ->
          raise ArgumentError, ":query must be a map or keyword list, got: #{inspect(other)}"
      end

    known ++ extra
  end

  defp extra_query_name!(k) when is_binary(k) or is_atom(k) do
    name = to_string(k)

    if name == "" or String.contains?(name, ["[", "]"]) or not String.valid?(name) do
      raise ArgumentError, "invalid :query parameter name (empty, brackets or not UTF-8)"
    end

    name
  end

  defp extra_query_name!(_),
    do: raise(ArgumentError, ":query parameter names must be strings or atoms")

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_integer(v) or is_float(v), do: to_string(v)
  defp scalar(v) when is_boolean(v), do: to_string(v)
  defp scalar(v) when is_atom(v), do: Atom.to_string(v)
  defp scalar(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp scalar(%Date{} = v), do: Date.to_iso8601(v)
  defp scalar(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)
  defp scalar(v), do: raise(ArgumentError, "unsupported query value: #{inspect(v)}")

  defp encode_body(nil, _op), do: nil

  defp encode_body(body, op) do
    case Rampsend.JSON.encode(Schema.to_json(body)) do
      {:ok, json} ->
        json

      {:error, reason} ->
        raise ArgumentError,
              "the body for #{op.name} can't be encoded as JSON: #{inspect(reason)}"
    end
  end

  # Text operations (CSV downloads) ask for CSV; their errors still come back as
  # JSON problems, which the accept list allows.
  defp base_headers(client, body, format) do
    accept = if format == :text, do: "text/csv, application/json;q=0.5", else: "application/json"

    [
      {"authorization", "Bearer " <> Client.__api_key__(client)},
      {"user-agent", "rampsend-elixir/" <> Rampsend.version()},
      {"accept", accept}
    ] ++ if(body, do: [{"content-type", "application/json"}], else: [])
  end

  defp idempotency(op, opts) do
    case Keyword.get(opts, :idempotency_key) do
      nil ->
        if op.idempotent do
          key = Idempotency.generate()
          {key, [{"idempotency-key", key}]}
        else
          {nil, []}
        end

      key ->
        # Only operations the API de-duplicates take a key. Sending one anywhere
        # else would make the call count as retry-safe, and a non-idempotent
        # change (a campaign send, a delete-many…) could then run twice.
        unless op.idempotent do
          raise ArgumentError,
                "#{op.name} does not take an idempotency key (the API does not de-duplicate it)"
        end

        Idempotency.validate!(key)
        {key, [{"idempotency-key", key}]}
    end
  end

  defp op_headers(op, opts) do
    for {key, name} <- op.headers,
        value <- [Keyword.get(opts, key)],
        value != nil do
      value = scalar(value)

      if String.downcase(name) in @reserved_headers do
        raise ArgumentError, "the #{name} header is reserved for the SDK"
      end

      check_header_value!(name, value)
      {String.downcase(name), value}
    end
  end

  # Client-wide and per-call extra headers come after the SDK's own; a later one
  # with the same name replaces an earlier extra one, never a reserved header
  # (those are refused in extra_headers/1).
  defp merge_headers(own, extra) do
    extra =
      extra
      |> Enum.reverse()
      |> Enum.uniq_by(fn {k, _} -> k end)
      |> Enum.reverse()

    own_names = MapSet.new(own, fn {k, _} -> k end)
    own ++ Enum.reject(extra, fn {k, _} -> MapSet.member?(own_names, k) end)
  end

  @doc false
  def extra_headers(headers) when is_map(headers) or is_list(headers) do
    for {k, v} <- headers do
      name = to_string(k)
      value = if is_binary(v), do: v, else: scalar(v)

      unless Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, name) do
        raise ArgumentError, "invalid header name: #{inspect(name)}"
      end

      if String.downcase(name) in @reserved_headers do
        raise ArgumentError,
              "the #{name} header can't be set through :headers" <>
                if(String.downcase(name) == "idempotency-key",
                  do: " (use :idempotency_key)",
                  else: ""
                )
      end

      check_header_value!(name, value)
      {String.downcase(name), value}
    end
  end

  def extra_headers(other),
    do: raise(ArgumentError, ":headers must be a map or list, got: #{inspect(other)}")

  defp parse_wait(s, default) do
    case Integer.parse(String.trim(s)) do
      {n, ""} -> n
      _ -> default
    end
  end

  # Header values: printable ASCII, spaces and tabs only. Line breaks / NUL
  # could inject headers; other bytes (UTF-8, Latin-1, controls) are refused
  # too: some HTTP clients crash on them (OTP's :httpc does, in its own process).
  defp check_header_value!(name, value) do
    cond do
      String.contains?(value, ["\r", "\n", <<0>>]) ->
        raise ArgumentError, "the value of header #{name} contains a line break or NUL"

      byte_size(value) > 8192 or not header_chars?(value) ->
        raise ArgumentError,
              "the value of header #{name} must be printable ASCII (at most 8192 bytes)"

      true ->
        :ok
    end
  end

  defp header_chars?(<<>>), do: true

  defp header_chars?(<<c, rest::binary>>) when c == 0x09 or (c >= 0x20 and c <= 0x7E),
    do: header_chars?(rest)

  defp header_chars?(_), do: false

  # Long-poll operations (CONVENTIONS 6.9): unless the call sets :timeout, each
  # attempt waits for the asked wait (else the default), clamped to the maximum,
  # plus 15 s.
  @long_poll_margin_ms 15_000

  defp timeout(%{long_poll: %{param: param, default: default, max: max}}, opts, client) do
    if Keyword.has_key?(opts, :timeout) do
      timeout(nil, opts, client)
    else
      wait =
        case Keyword.get(opts, param) do
          n when is_integer(n) -> n
          n when is_float(n) -> ceil(n)
          s when is_binary(s) -> parse_wait(s, default)
          _ -> default
        end

      (wait |> max(0) |> min(max)) * 1000 + @long_poll_margin_ms
    end
  end

  defp timeout(_op, opts, client) do
    case Keyword.get(opts, :timeout, client.timeout) do
      t when is_integer(t) and t > 0 ->
        t

      other ->
        raise ArgumentError, ":timeout must be a positive integer (ms), got: #{inspect(other)}"
    end
  end
end
