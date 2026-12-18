defmodule Rampsend.WebhookVerificationError do
  @moduledoc """
  Why a webhook request failed verification. `:reason` is one of
  `:invalid_payload` (not the raw body as a binary), `:payload_too_large`, `:missing_id`, `:missing_signature`, `:missing_timestamp`,
  `:invalid_timestamp`, `:timestamp_too_old`, `:timestamp_too_new`,
  `:invalid_secret`, `:no_matching_signature` or `:invalid_json`.
  """
  defexception [:reason, :message]

  @type t :: %__MODULE__{reason: atom(), message: String.t()}
end

defmodule Rampsend.Webhooks.Signature do
  @moduledoc """
  Verifies webhook requests sent by Rampsend
  ([Standard Webhooks](https://www.standardwebhooks.com) signing).

  Each request carries `webhook-id`, `webhook-timestamp` and `webhook-signature`
  (`v1,<base64>`, several separated by spaces while a secret is being rotated).
  The signed content is `"<id>.<timestamp>.<raw body>"`, signed with HMAC-SHA256
  using the base64-decoded part of your `whsec_…` secret. When `webhook-signature`
  is missing, the `Rampsend-Signature: t=<timestamp>,v1=<signature>` header is
  accepted instead (`webhook-id` is still required).

  **Verify the raw request body**, byte for byte as it arrived, before any JSON
  parsing: re-encoding parsed JSON changes the bytes and the check fails. With
  Plug, keep the raw body with a custom `:body_reader` (see the README).

      case Rampsend.Webhooks.verify(raw_body, conn.req_headers, secret) do
        {:ok, %{"type" => "email.delivered"} = event} -> ...
        {:error, %Rampsend.WebhookVerificationError{}} -> send_resp(conn, 400, "")
      end

  Options:

    * `:tolerance` - seconds the timestamp may differ from now, either way
      (default 300; 1 to 3600).
    * `:max_body_bytes` - larger payloads are refused (default 1 MB; at most 64 MB).
    * `:now` - the current Unix time in seconds (for tests).

  Use `webhook-id` to drop duplicates: a retried delivery keeps the same id.
  """

  alias Rampsend.WebhookVerificationError, as: VerificationError

  @default_tolerance 300
  @default_max_body 1_048_576
  @max_tolerance 3600
  @max_max_body 64 * 1024 * 1024
  # Signature entries read from one header (a rotation sends two or three).
  @max_signatures 20
  # The decoded secret must be at least this long (Rampsend's are 32 bytes).
  @min_secret_bytes 16

  @type headers :: %{optional(String.t()) => String.t()} | [{String.t(), String.t()}]

  @doc """
  Verifies the request and returns the parsed event (a map with string keys).
  """
  @spec verify(binary(), headers(), String.t(), keyword()) ::
          {:ok, map()} | {:error, VerificationError.t()}
  def verify(payload, headers, secret, opts \\ []) do
    with :ok <- verify_signature(payload, headers, secret, opts) do
      # Signature checked first: nothing is parsed before the body is trusted.
      case Rampsend.JSON.decode(payload) do
        {:ok, event} when is_map(event) -> {:ok, event}
        _ -> error(:invalid_json, "the payload is not a JSON object")
      end
    end
  end

  @doc """
  Like `verify/4` but only checks the signature; returns `:ok` or an error.
  """
  @spec verify_signature(binary(), headers(), String.t(), keyword()) ::
          :ok | {:error, VerificationError.t()}
  def verify_signature(payload, headers, secret, opts \\ [])

  def verify_signature(payload, headers, secret, opts) when is_binary(payload) do
    tolerance = int_opt!(opts, :tolerance, @default_tolerance, 1, @max_tolerance)
    max_body = int_opt!(opts, :max_body_bytes, @default_max_body, 1, @max_max_body)
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
    is_integer(now) || raise ArgumentError, ":now must be an integer (Unix seconds)"
    headers = normalize_headers(headers)

    with :ok <- check_size(payload, max_body),
         {:ok, id} <- fetch_id(headers),
         {:ok, ts_string, signatures} <- signatures(headers),
         {:ok, ts} <- parse_timestamp(ts_string),
         :ok <- check_window(ts, now, tolerance),
         {:ok, key} <- decode_secret(secret) do
      expected = :crypto.mac(:hmac, :sha256, key, [id, ".", ts_string, ".", payload])

      matched =
        Enum.reduce(signatures, false, fn sig, acc ->
          case Base.decode64(sig) do
            {:ok, raw} -> secure_compare(raw, expected) or acc
            :error -> acc
          end
        end)

      if matched, do: :ok, else: error(:no_matching_signature, "no signature matches")
    end
  end

  # A parsed map, a list or a struct: re-encoding would change the bytes, so
  # anything but the raw body is refused.
  def verify_signature(_payload, _headers, _secret, _opts) do
    error(
      :invalid_payload,
      "pass the raw request body as a binary, exactly as received (not parsed JSON)"
    )
  end

  @doc "`true` when `verify/4` would succeed."
  @spec valid?(binary(), headers(), String.t(), keyword()) :: boolean()
  def valid?(payload, headers, secret, opts \\ []),
    do: verify_signature(payload, headers, secret, opts) == :ok

  # ---------------------------------------------------------------------------

  # Plain integers only: `max_body_bytes: :infinity` would have switched the
  # size check off (an atom compares greater than any number) and a nil
  # tolerance would have raised an ArithmeticError mid-check.
  defp int_opt!(opts, key, default, min, max) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v >= min and v <= max ->
        v

      _ ->
        raise ArgumentError, "#{inspect(key)} must be an integer from #{min} to #{max}"
    end
  end

  defp check_size(payload, max) when byte_size(payload) <= max, do: :ok
  defp check_size(_, _), do: error(:payload_too_large, "the payload is larger than allowed")

  defp normalize_headers(headers) when is_map(headers) or is_list(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      key = k |> to_string() |> String.downcase()
      value = if is_list(v), do: Enum.join(v, " "), else: to_string(v)
      # First occurrence wins.
      Map.put_new(acc, key, value)
    end)
  end

  defp normalize_headers(_), do: %{}

  defp fetch_id(headers) do
    case String.trim(Map.get(headers, "webhook-id", "")) do
      "" ->
        error(:missing_id, "the webhook-id header is missing")

      id ->
        if printable?(id),
          do: {:ok, id},
          else: error(:missing_id, "the webhook-id header is malformed")
    end
  end

  defp signatures(headers) do
    case String.trim(Map.get(headers, "webhook-signature", "")) do
      "" ->
        fallback_signatures(headers)

      value ->
        ts = String.trim(Map.get(headers, "webhook-timestamp", ""))

        if ts == "" do
          error(:missing_timestamp, "the webhook-timestamp header is missing")
        else
          sigs =
            for part <- value |> String.split(" ", trim: true) |> Enum.take(@max_signatures),
                [version, sig] <- [String.split(part, ",", parts: 2)],
                version == "v1",
                sig != "",
                do: sig

          {:ok, ts, sigs}
        end
    end
  end

  defp fallback_signatures(headers) do
    case String.trim(Map.get(headers, "rampsend-signature", "")) do
      "" ->
        error(:missing_signature, "no signature header")

      value ->
        pairs =
          for part <- value |> String.split(",", trim: true) |> Enum.take(@max_signatures + 1),
              [k, v] <- [String.split(String.trim(part), "=", parts: 2)],
              do: {k, v}

        ts = for({"t", v} <- pairs, do: v) |> List.first()
        sigs = for {"v1", v} <- pairs, v != "", do: v
        header_ts = String.trim(Map.get(headers, "webhook-timestamp", ""))

        cond do
          ts in [nil, ""] ->
            error(:missing_timestamp, "the signature has no timestamp")

          header_ts != "" and header_ts != ts ->
            error(:invalid_timestamp, "the timestamps don't match")

          true ->
            {:ok, ts, sigs}
        end
    end
  end

  defp parse_timestamp(ts) do
    if Regex.match?(~r/\A[0-9]{1,12}\z/, ts) do
      {:ok, String.to_integer(ts)}
    else
      error(:invalid_timestamp, "the timestamp is not a whole number of seconds")
    end
  end

  defp check_window(ts, now, tolerance) do
    cond do
      ts < now - tolerance -> error(:timestamp_too_old, "the timestamp is too old")
      ts > now + tolerance -> error(:timestamp_too_new, "the timestamp is in the future")
      true -> :ok
    end
  end

  defp decode_secret(secret) when is_binary(secret) do
    raw = String.replace_prefix(secret, "whsec_", "")

    case Base.decode64(raw, padding: false) do
      {:ok, key} when byte_size(key) >= @min_secret_bytes ->
        {:ok, key}

      _ ->
        case Base.decode64(raw) do
          {:ok, key} when byte_size(key) >= @min_secret_bytes ->
            {:ok, key}

          _ ->
            error(
              :invalid_secret,
              "the signing secret is not a valid whsec_ secret (at least #{@min_secret_bytes} bytes)"
            )
        end
    end
  end

  defp decode_secret(_), do: error(:invalid_secret, "the signing secret must be a string")

  # Constant-time comparison of two binaries.
  defp secure_compare(a, b) when byte_size(a) == byte_size(b) do
    import Bitwise

    a
    |> :binary.bin_to_list()
    |> Enum.zip(:binary.bin_to_list(b))
    |> Enum.reduce(0, fn {x, y}, acc -> acc ||| bxor(x, y) end)
    |> Kernel.==(0)
  end

  defp secure_compare(_, _), do: false

  defp printable?(s), do: s |> :binary.bin_to_list() |> Enum.all?(&(&1 >= 0x21 and &1 <= 0x7E))

  defp error(reason, message), do: {:error, %VerificationError{reason: reason, message: message}}
end
