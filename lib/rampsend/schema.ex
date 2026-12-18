defmodule Rampsend.Schema do
  @moduledoc """
  Helpers shared by the typed models in `Rampsend.Schemas`.

  Models are forward compatible: fields the SDK doesn't know yet are kept,
  under their JSON names, in the struct's `:extra` map, and enum values are kept
  as plain strings, so a new value never breaks decoding. Response keys are never
  turned into atoms at run time.
  """

  @typedoc false
  @type spec ::
          :any
          | {:ref, module()}
          | {:list, spec()}
          | {:map, spec()}
          | {:object, [{String.t(), spec()}]}

  @doc false
  def decode(nil, _spec), do: nil
  def decode(value, :any), do: value
  def decode(list, {:list, spec}) when is_list(list), do: Enum.map(list, &decode(&1, spec))

  def decode(map, {:map, spec}) when is_map(map),
    do: Map.new(map, fn {k, v} -> {k, decode(v, spec)} end)

  def decode(map, {:ref, mod}) when is_map(map), do: from_map(mod, map)

  def decode(map, {:object, fields}) when is_map(map) do
    Enum.reduce(fields, map, fn {key, spec}, acc ->
      case acc do
        %{^key => v} -> Map.put(acc, key, decode(v, spec))
        _ -> acc
      end
    end)
  end

  # A value of an unexpected type is passed through untouched.
  def decode(other, _spec), do: other

  @doc """
  Builds the model struct `mod` from a decoded JSON map (string keys).
  """
  @spec from_map(module(), map()) :: struct()
  def from_map(mod, map) when is_map(map) do
    fields = mod.__schema__(:fields)

    {known, rest} =
      Enum.reduce(fields, {%{}, map}, fn {field, json, spec}, {acc, rest} ->
        case rest do
          %{^json => v} -> {Map.put(acc, field, decode(v, spec)), Map.delete(rest, json)}
          _ -> {acc, rest}
        end
      end)

    struct(mod, Map.put(known, :extra, rest))
  end

  @doc """
  Turns a request body (model structs, maps with atom or string keys, keyword
  lists, lists, dates) into plain JSON-ready data. `nil` fields of a model struct
  are left out; `nil` values in a map are sent as `null`.
  """
  @spec to_json(term()) :: term()
  def to_json(%DateTime{} = v), do: DateTime.to_iso8601(v)
  def to_json(%Date{} = v), do: Date.to_iso8601(v)
  def to_json(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)

  def to_json(%mod{} = struct) do
    if function_exported?(mod, :__schema__, 1) do
      extra = Map.get(struct, :extra) || %{}
      base = Map.new(extra, fn {k, v} -> {to_string(k), to_json(v)} end)

      Enum.reduce(mod.__schema__(:fields), base, fn {field, json, _spec}, acc ->
        case Map.get(struct, field) do
          nil -> acc
          v -> Map.put(acc, json, to_json(v))
        end
      end)
    else
      struct
    end
  end

  def to_json(map) when is_map(map), do: Map.new(map, fn {k, v} -> {key(k), to_json(v)} end)

  def to_json([{k, _} | _] = list) when is_atom(k) do
    if Keyword.keyword?(list),
      do: Map.new(list, fn {k, v} -> {key(k), to_json(v)} end),
      else: Enum.map(list, &to_json/1)
  end

  def to_json(list) when is_list(list), do: Enum.map(list, &to_json/1)
  def to_json(other), do: other

  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k) when is_binary(k), do: k
  defp key(k), do: to_string(k)
end
