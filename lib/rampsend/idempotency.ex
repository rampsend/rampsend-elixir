defmodule Rampsend.Idempotency do
  @moduledoc """
  Idempotency keys. Operations that accept one get a fresh UUID v4 key per call
  when you give none, and the same key is reused on every retry of that call, so
  a retried send is never delivered or charged twice.

  Pass your own with `idempotency_key: "order-1234"` to make a call safe to repeat
  across processes or restarts (the API keeps keys for 24 hours). A key is 1–255
  printable ASCII characters, without leading or trailing spaces, and can't
  start with `flow:`.
  """

  @doc "Generates a random UUID v4."
  @spec generate() :: String.t()
  def generate do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  @doc "Checks a caller-supplied key. Returns `:ok` or `{:error, reason}`."
  @spec validate(term()) :: :ok | {:error, String.t()}
  def validate(key) when is_binary(key) do
    cond do
      byte_size(key) < 1 or byte_size(key) > 255 ->
        {:error, "must be 1-255 characters"}

      not printable?(key) ->
        {:error, "must be printable ASCII"}

      String.starts_with?(key, " ") or String.ends_with?(key, " ") ->
        {:error, "can't start or end with a space"}

      String.starts_with?(key, "flow:") ->
        {:error, "can't start with flow:"}

      true ->
        :ok
    end
  end

  def validate(_), do: {:error, "must be a string"}

  @doc false
  def validate!(key) do
    case validate(key) do
      :ok -> :ok
      {:error, why} -> raise ArgumentError, "invalid idempotency key: #{why}"
    end
  end

  defp printable?(<<>>), do: true
  defp printable?(<<c, rest::binary>>) when c >= 0x20 and c <= 0x7E, do: printable?(rest)
  defp printable?(_), do: false
end
