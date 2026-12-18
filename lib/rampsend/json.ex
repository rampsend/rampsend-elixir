defmodule Rampsend.JSON do
  @moduledoc """
  The JSON codec the SDK uses. Defaults to `Jason`; configure another module with
  `config :rampsend, json_library: MyJSON` (it must offer `encode/1` and `decode/1`
  returning `{:ok, term} | {:error, term}`).

  Decoding always produces string keys: nothing from a response ever becomes an atom.
  """

  @doc false
  def library, do: Application.get_env(:rampsend, :json_library, Jason)

  @doc "Encodes a term to a JSON binary."
  @spec encode(term()) :: {:ok, binary()} | {:error, term()}
  def encode(term) do
    case library().encode(term) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      other -> other
    end
  end

  @doc "Decodes a JSON binary (string keys)."
  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(binary) when is_binary(binary), do: library().decode(binary)
end
