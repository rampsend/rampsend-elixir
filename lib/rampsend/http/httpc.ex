defmodule Rampsend.HTTP.Httpc do
  @moduledoc """
  Default adapter: OTP's `:httpc` (inets + ssl), in its own `:httpc` profile.

  * TLS: peer verification is always on, with host-name checking for https.
    CA certificates come from the OS store (`:public_key.cacerts_get/0`, OTP 25+),
    else from the system bundle `/etc/ssl/certs/ca-certificates.crt` (or the
    other usual places). Pass `http: {Rampsend.HTTP.Httpc, cacertfile: "/path/ca.pem"}`
    to use a specific bundle. There is no option to turn verification off.
  * Redirects are never followed.
  * Response size cap: 200 answers are streamed and the request is cancelled as
    soon as the body passes `max_response_bytes`. For every status, a declared
    `Content-Length` or a chunked body over the cap is refused by `:httpc` while
    reading (its `max_body_size` option, inets 8+ / OTP 25+). The one case left is
    an error answer with neither (a body that ends when the connection closes):
    `:httpc` reads it whole before handing it over, so the cap is checked once it
    has arrived, within the request timeout. For a hard cap there too, plug in an
    adapter whose client streams every status (see `Rampsend.HTTP`).
  * Cookies are off. No proxy is used: the SDK's own `:httpc` profile has none,
    and `:httpc` never reads `HTTP_PROXY` / `HTTPS_PROXY` style variables.
  * Crash reports: `:httpc` keeps each request (with its `Authorization`
    header) in its own processes. `Rampsend.LogRedactor` masks bearer tokens in
    error reports before any log handler sees them.
  """

  @behaviour Rampsend.HTTP

  @profile :rampsend

  @ca_bundles [
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/etc/ssl/cert.pem",
    "/usr/local/etc/openssl/cert.pem",
    "/opt/homebrew/etc/openssl@3/cert.pem"
  ]

  @doc false
  def profile, do: @profile

  @doc false
  def ensure_profile do
    case :inets.start(:httpc, profile: @profile) do
      {:ok, _} -> configure()
      {:error, {:already_started, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp configure do
    :httpc.set_options(
      [cookies: :disabled, max_sessions: 16, keep_alive_timeout: 30_000],
      @profile
    )
  end

  @impl true
  def request(req, opts) do
    with :ok <- ensure_started() do
      do_request(req, opts)
    end
  end

  defp ensure_started do
    with {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      ensure_profile()
    end
  end

  defp do_request(req, opts) do
    uri = URI.parse(req.url)
    # :httpc refuses literal brackets in the query (deepObject names).
    url = req.url |> Rampsend.Request.escape_query_brackets() |> String.to_charlist()

    {content_type, headers} =
      Enum.split_with(req.headers, fn {k, _} -> String.downcase(k) == "content-type" end)

    headers = for {k, v} <- headers, do: {String.to_charlist(k), String.to_charlist(v)}

    request =
      case req.body do
        nil ->
          if req.method in [:post, :put, :patch] do
            {url, headers, ~c"application/json", ""}
          else
            {url, headers}
          end

        body ->
          ct =
            case content_type do
              [{_, v} | _] -> String.to_charlist(v)
              [] -> ~c"application/json"
            end

          {url, headers, ct, body}
      end

    http_opts =
      [
        timeout: req.timeout,
        connect_timeout: req.connect_timeout,
        autoredirect: false,
        relaxed: false
      ] ++ ssl_opts(uri, opts)

    case :httpc.request(
           req.method,
           request,
           http_opts,
           [sync: false, stream: :self, body_format: :binary] ++ body_limit(req),
           @profile
         ) do
      {:ok, ref} -> await(ref, req, deadline(req))
      {:error, reason} -> {:error, normalize(reason)}
    end
  end

  # `max_body_size` is a request option of inets 8+ (OTP 25+); older versions
  # would only log that they ignore it.
  defp body_limit(req) do
    if max_body_size_supported?(), do: [max_body_size: req.max_response_bytes], else: []
  end

  @doc false
  def max_body_size_supported? do
    case :persistent_term.get({__MODULE__, :max_body_size}, nil) do
      nil ->
        vsn = Application.spec(:inets, :vsn) |> to_string()

        supported =
          case Integer.parse(vsn) do
            {major, _} -> major >= 8
            :error -> false
          end

        :persistent_term.put({__MODULE__, :max_body_size}, supported)
        supported

      supported ->
        supported
    end
  end

  # The timeout bounds the WHOLE attempt: connecting, sending and reading every
  # byte of the body (a server that sends its headers and then trickles the
  # body is cut off at the deadline). A little slack lets :httpc's own timeout
  # answer first when it can.
  defp deadline(req),
    do: System.monotonic_time(:millisecond) + req.timeout + 100

  defp await(ref, req, deadline) do
    receive do
      {:http, {^ref, {{_version, status, _reason}, headers, body}}} ->
        body = IO.iodata_to_binary(body)

        if byte_size(body) > req.max_response_bytes do
          {:error, :response_too_large}
        else
          {:ok, %{status: status, headers: to_headers(headers), body: body}}
        end

      {:http, {^ref, :stream_start, headers}} ->
        stream(ref, req, deadline, to_headers(headers), [], 0)

      {:http, {^ref, {:error, reason}}} ->
        {:error, normalize(reason)}
    after
      remaining(deadline) ->
        cancel(ref)
        {:error, :timeout}
    end
  end

  defp stream(ref, req, deadline, headers, acc, size) do
    receive do
      {:http, {^ref, :stream, part}} ->
        size = size + byte_size(part)

        if size > req.max_response_bytes do
          cancel(ref)
          {:error, :response_too_large}
        else
          stream(ref, req, deadline, headers, [acc | part], size)
        end

      {:http, {^ref, :stream_end, _trailers}} ->
        {:ok, %{status: 200, headers: headers, body: IO.iodata_to_binary(acc)}}

      {:http, {^ref, {:error, reason}}} ->
        {:error, normalize(reason)}
    after
      remaining(deadline) ->
        cancel(ref)
        {:error, :timeout}
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp cancel(ref) do
    _ = :httpc.cancel_request(ref, @profile)
    flush(ref)
  end

  defp flush(ref) do
    receive do
      {:http, {^ref, _}} -> flush(ref)
      {:http, {^ref, _, _}} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp to_headers(headers) do
    for {k, v} <- headers, do: {String.downcase(to_string(k)), to_string(v)}
  end

  defp normalize(:timeout), do: :timeout
  defp normalize(:body_too_big), do: :response_too_large
  defp normalize({:body_too_long, _}), do: :response_too_large

  defp normalize({:failed_connect, info} = reason) do
    if Enum.any?(List.wrap(info), &match?({:inet, _, :timeout}, &1)), do: :timeout, else: reason
  end

  defp normalize(reason), do: reason

  defp ssl_opts(%URI{scheme: "https", host: host}, opts) do
    host_cl = String.to_charlist(host)

    [
      ssl:
        [
          verify: :verify_peer,
          depth: 10,
          versions: [:"tlsv1.3", :"tlsv1.2"],
          server_name_indication: host_cl,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ ca_opts(opts)
    ]
  end

  defp ssl_opts(_uri, _opts), do: []

  @doc false
  def ca_opts(opts) do
    cond do
      is_binary(opts[:cacertfile]) ->
        [cacertfile: String.to_charlist(opts[:cacertfile])]

      is_list(opts[:cacerts]) ->
        [cacerts: opts[:cacerts]]

      certs = os_cacerts() ->
        [cacerts: certs]

      file = Enum.find(@ca_bundles, &File.regular?/1) ->
        [cacertfile: String.to_charlist(file)]

      true ->
        raise ArgumentError,
              "no CA certificates found for TLS verification; pass " <>
                "http: {Rampsend.HTTP.Httpc, cacertfile: \"/path/to/ca-bundle.pem\"}"
    end
  end

  defp os_cacerts do
    Code.ensure_loaded(:public_key)

    if function_exported?(:public_key, :cacerts_get, 0) do
      try do
        case apply(:public_key, :cacerts_get, []) do
          [_ | _] = certs -> certs
          _ -> nil
        end
      rescue
        _ -> nil
      catch
        _, _ -> nil
      end
    end
  end
end
