defmodule Rampsend.Path do
  @moduledoc false
  # Builds request paths. Every caller value becomes exactly one percent-encoded
  # path segment: "/", "?", "#", "%" and the like are encoded, "." / ".." can't
  # walk up the path, and empty values are refused.

  @doc false
  def build(template, values, names) do
    if length(values) != length(names) do
      raise ArgumentError, "expected #{length(names)} path parameters"
    end

    lookup = Enum.zip(names, values) |> Map.new()

    template
    |> Enum.map(fn
      {:param, name} -> "/" <> encode_segment!(name, Map.fetch!(lookup, name))
      literal when is_binary(literal) -> "/" <> literal
    end)
    |> Enum.join()
  end

  @doc false
  def encode_segment!(name, value) do
    value =
      cond do
        is_binary(value) ->
          value

        is_integer(value) ->
          Integer.to_string(value)

        true ->
          raise ArgumentError, "path parameter #{name} must be a string, got: #{inspect(value)}"
      end

    if value == "" do
      raise ArgumentError, "path parameter #{name} can't be empty"
    end

    unless String.valid?(value) do
      raise ArgumentError, "path parameter #{name} must be valid UTF-8"
    end

    encoded = URI.encode(value, &URI.char_unreserved?/1)

    if String.match?(encoded, ~r/\A\.+\z/) do
      String.replace(encoded, ".", "%2E")
    else
      encoded
    end
  end
end
