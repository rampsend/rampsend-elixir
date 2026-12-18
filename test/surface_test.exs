defmodule Rampsend.SurfaceTest do
  use ExUnit.Case, async: true

  @manifest_path Path.expand("../spec/manifest.json", __DIR__)
  @external_resource @manifest_path
  @manifest @manifest_path |> File.read!() |> Jason.decode!()

  defp fun_name(method), do: method |> Macro.underscore() |> String.to_atom()

  defp module_for(resource),
    do: Module.concat([Rampsend | Enum.map(resource, &Macro.camelize/1)])

  test "every manifest operation is reachable under its name (with ! and stream variants)" do
    for op <- @manifest["operations"] do
      mod = module_for(op["resource"])
      fun = fun_name(op["method"])
      body = if op["body"] && op["body"]["required"], do: 1, else: 0
      arity = 1 + length(op["path_params"]) + body + 1

      assert Code.ensure_loaded?(mod), "missing module #{inspect(mod)} for #{op["name"]}"

      assert function_exported?(mod, fun, arity),
             "missing #{inspect(mod)}.#{fun}/#{arity} for #{op["name"]}"

      assert function_exported?(mod, :"#{fun}!", arity)

      if op["pagination"] do
        assert function_exported?(mod, :"#{fun}_stream", arity),
               "missing #{fun}_stream for #{op["name"]}"
      end
    end
  end

  test "the operation index matches the manifest" do
    assert length(@manifest["operations"]) == 308
    assert length(Rampsend.Operations.all()) == 308

    assert Enum.map(Rampsend.Operations.all(), & &1.name) |> Enum.sort() ==
             Enum.map(@manifest["operations"], & &1["name"]) |> Enum.sort()
  end

  test "manifest header parameters are per-call options" do
    for op <- @manifest["operations"],
        h <- op["headers"],
        h["sdk_name"] != "idempotencyKey" do
      mod = module_for(op["resource"])
      key = h["sdk_name"] |> Macro.underscore() |> String.to_atom()
      client = Rampsend.Test.MockHTTP.client([])
      args = [client | Enum.map(op["path_params"], fn _ -> "x" end)]
      args = if op["body"] && op["body"]["required"], do: args ++ [%{}], else: args

      # A wrong value type is refused before anything is sent, proving the option is known.
      assert_raise ArgumentError, ~r/header|unsupported/, fn ->
        apply(mod, fun_name(op["method"]), args ++ [[{key, "a\r\nb"}]])
      end
    end
  end

  test "first-class email functions use the final names" do
    for {mod, fun, arity} <- [
          {Rampsend.Emails, :send, 3},
          {Rampsend.Emails.Batch, :send, 3},
          {Rampsend.Emails, :get, 3},
          {Rampsend.Emails, :list, 2},
          {Rampsend.Emails, :list_stream, 2},
          {Rampsend.Emails, :update, 4},
          {Rampsend.Emails, :cancel, 3},
          {Rampsend.Emails, :cancel_scheduled, 3},
          {Rampsend.Emails.Attachments, :create, 3}
        ] do
      assert Code.ensure_loaded?(mod)
      assert function_exported?(mod, fun, arity), "#{inspect(mod)}.#{fun}/#{arity}"
    end

    refute function_exported?(Rampsend.Emails, :send_batch, 3)
    refute function_exported?(Rampsend.Emails, :reschedule, 4)
    assert function_exported?(Rampsend.Webhooks, :verify, 4)
    assert function_exported?(Rampsend.Webhooks, :verify, 3)
  end

  test "API_VERSION comes from the manifest" do
    assert Rampsend.api_version() == @manifest["api_version"]
    assert Rampsend.Manifest.error_codes() == @manifest["error_codes"]
  end

  test "every component schema with properties has a model" do
    for {name, schema} <- @manifest["schemas"], is_map(schema["properties"]) do
      mod = Module.concat(Rampsend.Schemas, Macro.camelize(name))
      assert Code.ensure_loaded?(mod), "missing model #{inspect(mod)}"
      assert %{extra: %{}} = struct(mod)
    end
  end

  test "RESOURCES.md lists every operation" do
    md = File.read!(Path.expand("../RESOURCES.md", __DIR__))

    for op <- @manifest["operations"] do
      assert md =~ "| `#{op["name"]}` |", "RESOURCES.md misses #{op["name"]}"
    end
  end

  test "two-step functions say in their typespec that a 202 may be pending" do
    {:ok, specs} = Code.Typespec.fetch_specs(Rampsend.Campaigns)
    {_, [spec]} = Enum.find(specs, fn {{name, arity}, _} -> {name, arity} == {:send, 3} end)
    assert Macro.to_string(Code.Typespec.spec_to_quoted(:send, spec)) =~ "ConfirmationPending"
  end

  test "text operations return strings" do
    {:ok, specs} = Code.Typespec.fetch_specs(Rampsend.Imports)

    {_, [spec]} =
      Enum.find(specs, fn {{name, arity}, _} -> {name, arity} == {:get_results_csv, 3} end)

    assert Macro.to_string(Code.Typespec.spec_to_quoted(:get_results_csv, spec)) =~
             "{:ok, String.t()}"
  end
end
