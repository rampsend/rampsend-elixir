defmodule Rampsend.Client do
  @moduledoc """
  Holds the configuration every API call uses. Build one with `new/1` and pass it
  as the first argument to any API function. A client is plain immutable data,
  safe to share between processes.

      client = Rampsend.Client.new()                      # key from RAMPSEND_API_KEY
      client = Rampsend.Client.new(api_key: "rs_live_…") # or explicitly

  Keep the key on your servers: never ship it in browser, mobile or desktop apps.

  ## Options

    * `:api_key` - your API key (`rs_live_…`). Defaults to the `RAMPSEND_API_KEY`
      environment variable. Required.
    * `:base_url` - defaults to the `RAMPSEND_BASE_URL` environment variable, else
      `"https://app.rampsend.com/api/v1"`. Must be `https://`; plain `http://` is
      accepted only for `localhost`, `127.0.0.1` and `[::1]` (local testing).
    * `:timeout` - the most one attempt may take, in milliseconds, from connecting
      to the last byte of the answer (default `30_000`).
    * `:connect_timeout` - connect timeout in milliseconds (default `10_000`;
      connecting also counts against `:timeout`).
    * `:max_retries` - how many times a retryable failure is tried again
      (default `2`, at most `5`; `0` turns retries off).
    * `:headers` - extra headers sent with every call (a map or list of
      `{name, value}`). They can't replace `Authorization`, `Content-Type`,
      `User-Agent`, `Host`, the idempotency key or other transport headers.
    * `:max_response_bytes` - responses larger than this are refused
      (default 32 MB).
    * `:http` - the HTTP adapter, a module implementing `Rampsend.HTTP` or a
      `{module, options}` tuple. Defaults to `Rampsend.HTTP.Httpc`.

  The API key is never shown by `inspect/2`. It is kept sealed (AES-256-GCM
  under a random key that lives only in this node's memory), so neither
  `inspect(client, structs: false)` nor `:erlang.term_to_binary(client)` (caches,
  ETS dumps, crash dumps, messages to other nodes) reveals it. A client therefore
  only works on the node that built it: build one per node.
  """

  @default_base_url "https://app.rampsend.com/api/v1"
  @default_timeout 30_000
  @default_connect_timeout 10_000
  @default_max_retries 2
  @default_max_response_bytes 32 * 1024 * 1024
  @seal_aad "rampsend-api-key"
  @seal_term {__MODULE__, :seal_key}

  @enforce_keys [:api_key, :base_url]
  defstruct api_key: nil,
            key_hint: nil,
            base_url: @default_base_url,
            timeout: @default_timeout,
            connect_timeout: @default_connect_timeout,
            max_retries: @default_max_retries,
            max_response_bytes: @default_max_response_bytes,
            http: {Rampsend.HTTP.Httpc, []},
            headers: [],
            sleep: nil

  @type t :: %__MODULE__{
          api_key: {:sealed, binary(), binary(), binary()},
          key_hint: String.t(),
          base_url: String.t(),
          timeout: pos_integer(),
          connect_timeout: pos_integer(),
          max_retries: non_neg_integer(),
          max_response_bytes: pos_integer(),
          http: {module(), keyword()},
          headers: [{String.t(), String.t()}],
          sleep: (non_neg_integer() -> any()) | nil
        }

  @known_opts [
    :api_key,
    :base_url,
    :timeout,
    :connect_timeout,
    :max_retries,
    :max_response_bytes,
    :http,
    :headers,
    :sleep
  ]

  @doc """
  Builds a client. Raises `ArgumentError` when an option is invalid (a missing or
  malformed API key, a non-https base URL, …).
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts) do
    case Keyword.keys(opts) -- @known_opts do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown Rampsend client options: #{inspect(unknown)}"
    end

    key = opts[:api_key] || System.get_env("RAMPSEND_API_KEY")
    validate_api_key!(key)

    base_url =
      validate_base_url!(
        Keyword.get_lazy(opts, :base_url, fn ->
          case System.get_env("RAMPSEND_BASE_URL") do
            url when is_binary(url) and url != "" -> url
            _ -> @default_base_url
          end
        end)
      )

    %__MODULE__{
      api_key: hide(key),
      key_hint: redact(key),
      base_url: base_url,
      timeout: pos_int!(opts, :timeout, @default_timeout),
      connect_timeout: pos_int!(opts, :connect_timeout, @default_connect_timeout),
      max_retries: non_neg_int!(opts, :max_retries, @default_max_retries),
      max_response_bytes: pos_int!(opts, :max_response_bytes, @default_max_response_bytes),
      http: adapter!(Keyword.get(opts, :http, Rampsend.HTTP.Httpc)),
      headers: Rampsend.Request.extra_headers(Keyword.get(opts, :headers, [])),
      sleep: sleep!(opts[:sleep])
    }
  end

  @doc false
  # Returns the key for the Authorization header. Internal.
  def __api_key__(%__MODULE__{api_key: {:sealed, iv, ct, tag}}) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, seal_key(), iv, ct, @seal_aad, tag, false) do
      key when is_binary(key) ->
        key

      :error ->
        raise ArgumentError,
              "this Rampsend client was built on another node or before a restart; " <>
                "build a new one with Rampsend.Client.new/1"
    end
  end

  def __api_key__(%__MODULE__{}),
    do: raise(ArgumentError, "invalid Rampsend client: build one with Rampsend.Client.new/1")

  @doc """
  The key in a form that is safe to show (`rs_live_…abcd`).
  """
  @spec redact(String.t() | nil) :: String.t()
  def redact(key) when is_binary(key) do
    # Only a known prefix is shown, never more of the key.
    prefix =
      cond do
        String.starts_with?(key, "rs_live_") -> "rs_live_"
        String.starts_with?(key, "rs_test_") -> "rs_test_"
        true -> "rs_"
      end

    if byte_size(key) >= 20 do
      prefix <> "…" <> binary_part(key, byte_size(key) - 4, 4)
    else
      prefix <> "…"
    end
  end

  def redact(_), do: "…"

  # Sealed with a node-local random key: inspecting the struct (even with
  # `structs: false`) or serialising it (`:erlang.term_to_binary/1`, which would
  # copy a closure's captured variables) shows only ciphertext.
  defp hide(key) do
    iv = :crypto.strong_rand_bytes(12)
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, seal_key(), iv, key, @seal_aad, true)
    {:sealed, iv, ct, tag}
  end

  @doc false
  def seal_key do
    case :persistent_term.get(@seal_term, nil) do
      nil ->
        # Created once per node; the lock keeps two first callers from each
        # storing a different key (which would orphan clients sealed with the other).
        :global.trans(
          {@seal_term, self()},
          fn ->
            case :persistent_term.get(@seal_term, nil) do
              nil ->
                key = :crypto.strong_rand_bytes(32)
                :persistent_term.put(@seal_term, key)
                key

              key ->
                key
            end
          end,
          [node()]
        )

      key ->
        key
    end
  end

  defp validate_api_key!(key) when is_binary(key) and key != "" do
    cond do
      byte_size(key) > 512 ->
        raise ArgumentError, "the Rampsend API key is too long"

      not printable_no_space?(key) ->
        raise ArgumentError,
              "the Rampsend API key contains whitespace or control characters; check how it is loaded"

      true ->
        :ok
    end
  end

  defp validate_api_key!(_) do
    raise ArgumentError,
          "missing Rampsend API key: pass :api_key or set the RAMPSEND_API_KEY environment variable"
  end

  defp printable_no_space?(<<>>), do: true

  defp printable_no_space?(<<c, rest::binary>>) when c > 0x20 and c < 0x7F,
    do: printable_no_space?(rest)

  defp printable_no_space?(_), do: false

  @doc false
  # The URL is checked with the same parser the HTTP layer uses (:uri_string)
  # AND Elixir's URI, and both must agree, so a URL can't pass the checks as one
  # host and be sent to another. Only printable ASCII without spaces or
  # backslashes is accepted (no CR / LF, no IDN, no tabs), and the result is
  # rebuilt from its parts: lowercase scheme and host, explicit valid port only.
  def validate_base_url!(url) when is_binary(url) do
    unless byte_size(url) <= 2048 and url_chars?(url) do
      raise ArgumentError,
            "invalid :base_url (only printable ASCII without spaces or backslashes; " <>
              "write international host names in their xn-- form)"
    end

    parsed =
      case :uri_string.parse(url) do
        %{} = map -> map
        _ -> raise ArgumentError, "invalid :base_url (not a valid URL)"
      end

    uri = URI.parse(url)
    scheme = parsed |> Map.get(:scheme, "") |> to_string() |> String.downcase()
    host = parsed |> Map.get(:host, "") |> to_string() |> String.downcase()
    path = parsed |> Map.get(:path, "") |> to_string()
    port = Map.get(parsed, :port)

    cond do
      host == "" ->
        raise ArgumentError, "invalid :base_url (no host)"

      Map.has_key?(parsed, :userinfo) or uri.userinfo != nil ->
        raise ArgumentError, "invalid :base_url (credentials in the URL are not allowed)"

      Map.has_key?(parsed, :query) or Map.has_key?(parsed, :fragment) or uri.query != nil or
          uri.fragment != nil ->
        raise ArgumentError, "invalid :base_url (no query or fragment allowed)"

      String.downcase(uri.host || "") != host or scheme != String.downcase(uri.scheme || "") ->
        raise ArgumentError, "invalid :base_url (ambiguous URL)"

      not valid_host?(host) ->
        raise ArgumentError, "invalid :base_url (bad host name)"

      port != nil and not (is_integer(port) and port >= 1 and port <= 65_535) ->
        raise ArgumentError, "invalid :base_url (bad port)"

      path != "" and not String.starts_with?(path, "/") ->
        raise ArgumentError, "invalid :base_url (bad path)"

      Enum.any?(
        String.split(path, "/"),
        &(String.downcase(&1) in [".", "..", "%2e", "%2e%2e", ".%2e", "%2e."])
      ) ->
        raise ArgumentError, "invalid :base_url (no . or .. path segments)"

      scheme == "https" ->
        rebuild(scheme, host, port, path)

      scheme == "http" and loopback?(host) ->
        rebuild(scheme, host, port, path)

      scheme == "http" ->
        raise ArgumentError,
              "insecure :base_url: plain http is only allowed for localhost, 127.0.0.1 and [::1]"

      true ->
        raise ArgumentError, "invalid :base_url scheme (use https)"
    end
  end

  def validate_base_url!(_), do: raise(ArgumentError, ":base_url must be a string")

  defp loopback?(host), do: host in ["localhost", "127.0.0.1", "::1"]

  defp url_chars?(<<>>), do: true
  defp url_chars?(<<?\\, _::binary>>), do: false
  defp url_chars?(<<c, rest::binary>>) when c > 0x20 and c < 0x7F, do: url_chars?(rest)
  defp url_chars?(_), do: false

  # A DNS name (letters, digits, hyphens, dots; no trailing dot or empty label)
  # or an IP literal that :inet can parse.
  defp valid_host?(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, _} ->
        true

      _ ->
        byte_size(host) <= 253 and
          host
          |> String.split(".")
          |> Enum.all?(&Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/, &1))
    end
  end

  defp rebuild(scheme, host, port, path) do
    authority = if String.contains?(host, ":"), do: "[" <> host <> "]", else: host
    authority = if port, do: authority <> ":" <> Integer.to_string(port), else: authority
    String.trim_trailing(scheme <> "://" <> authority <> path, "/")
  end

  defp pos_int!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v > 0 -> v
      v -> raise ArgumentError, "#{inspect(key)} must be a positive integer, got: #{inspect(v)}"
    end
  end

  defp non_neg_int!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v >= 0 and v <= 5 ->
        v

      v ->
        raise ArgumentError, "#{inspect(key)} must be an integer from 0 to 5, got: #{inspect(v)}"
    end
  end

  defp adapter!({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
  defp adapter!(mod) when is_atom(mod), do: {mod, []}
  defp adapter!(other), do: raise(ArgumentError, "invalid :http adapter: #{inspect(other)}")

  defp sleep!(nil), do: nil
  defp sleep!(fun) when is_function(fun, 1), do: fun
  defp sleep!(_), do: raise(ArgumentError, ":sleep must be a 1-arity function")

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(client, opts) do
      fields = [
        api_key: client.key_hint,
        base_url: client.base_url,
        timeout: client.timeout,
        max_retries: client.max_retries
      ]

      concat(["#Rampsend.Client<", to_doc(fields, opts), ">"])
    end
  end
end
