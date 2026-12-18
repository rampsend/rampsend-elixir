defmodule Rampsend.Result do
  @moduledoc false

  @doc false
  def unwrap!({:ok, value}), do: value
  def unwrap!({:error, %Rampsend.Error{} = error}), do: raise(error)
end
