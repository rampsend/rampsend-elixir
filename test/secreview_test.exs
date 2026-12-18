defmodule Rampsend.SecReviewTest do
  # Regression tests for the independent security review (2026-12-18).
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Rampsend.Test.{MockHTTP, TCPServer}

  @key "rs_test_review_0123456789abcdWXYZ"

  defp client(opts \\ []), do: Rampsend.Client.new([api_key: @key] ++ opts)

  describe "base URL" do
    test "refuses URLs that parse differently or carry control characters" do
      for bad <- [
            "https://app.rampsend.com/api/v1\r\nX-Evil: 1",
            "http://127.0.0.1/\r\nHost: evil.com",
            "https://app.rampsend.com ",
            "https://app.rampsend.com\t/api",
            "https://évil.com/api",
            "http://127.0.0.1\\@evil.com",
            "http://127.0.0.1\\evil.com",
            "http://127.0.0.1:80:80",
            "http://localhost:0",
            "http://localhost:99999",
            "http://localhost:/x",
            "https://app.rampsend.com./api",
            "https://app..rampsend.com",
            "https://-app.rampsend.com",
            "https://app.rampsend.com/api/../admin",
            "https://app.rampsend.com/api/%2e%2e/admin",
            "https://app.rampsend.com/./x",
            "https://@app.rampsend.com",
            "https://app.rampsend.com@evil.com",
            "https://evil.com#app.rampsend.com",
            "https://evil.com?app.rampsend.com",
            "http://localhost.evil.com",
            "http://127.0.0.1.nip.io",
            "http://[::ffff:127.0.0.1]",
            "https://" <> String.duplicate("a", 2100) <> ".com"
          ] do
        assert_raise ArgumentError, fn -> client(base_url: bad) end
      end
    end

    test "normalises scheme and host, keeps loopback http for tests" do
      assert client(base_url: "HTTPS://App.Rampsend.COM/api/v1/").base_url ==
               "https://app.rampsend.com/api/v1"

      assert client(base_url: "HTTP://LOCALHOST:4000").base_url == "http://localhost:4000"
      assert client(base_url: "http://[::1]:4000/x").base_url == "http://[::1]:4000/x"
      assert client(base_url: "https://203.0.113.9:8443").base_url == "https://203.0.113.9:8443"
    end
  end

  describe "API key at rest" do
    test "a serialised client does not contain the key" do
      c = client()
      bin = :erlang.term_to_binary(c)
      refute :binary.match(bin, @key) != :nomatch
      refute :binary.match(bin, "0123456789abcd") != :nomatch
      refute inspect(c, structs: false, limit: :infinity) =~ "0123456789abcd"
      assert Rampsend.Client.__api_key__(c) == @key
      # The same struct still works after a round trip on this node.
      assert Rampsend.Client.__api_key__(:erlang.binary_to_term(bin)) == @key
    end

    test "a tampered or foreign sealed key fails without revealing anything" do
      c = client()
      {:sealed, iv, ct, tag} = c.api_key
      forged = %{c | api_key: {:sealed, iv, ct, :crypto.strong_rand_bytes(byte_size(tag))}}
      error = assert_raise ArgumentError, fn -> Rampsend.Client.__api_key__(forged) end
      refute error.message =~ "rs_test"
      assert error.message =~ "another node"
    end
  end

  describe "header values" do
    test "non-ASCII and control characters are refused before anything is sent" do
      for bad <- ["€", "caf\xE9", "a\x01b", "a\x7Fb", "x\r\ny", "nul\0"] do
        assert_raise ArgumentError, fn -> client(headers: %{"x-trace" => bad}) end

        c = MockHTTP.client([200])

        assert_raise ArgumentError, fn ->
          Rampsend.Emails.get(c, "e1", headers: [{"x-trace", bad}])
        end

        assert_raise ArgumentError, fn ->
          Rampsend.Automations.save_draft(c, "f1", %{}, if_match: bad)
        end

        refute_received {:rampsend_request, _}
      end

      # Tabs and spaces are fine.
      assert client(headers: %{"x-trace" => "a b\tc"}).headers == [{"x-trace", "a b\tc"}]
    end

    test "a non-Latin-1 header no longer stalls the default adapter until the timeout" do
      {port, _} = TCPServer.start(fn _ -> "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}" end)
      c = client(base_url: "http://127.0.0.1:#{port}")

      {micros, _} =
        :timer.tc(fn ->
          assert_raise ArgumentError, fn ->
            Rampsend.Emails.get(c, "x", headers: %{"x-a" => "€"})
          end
        end)

      assert micros < 1_000_000
      refute_receive {:server_request, _, _}, 100
    end
  end

  describe "retries" do
    test "an oversized answer is never downloaded again" do
      c = MockHTTP.client([{:error, :response_too_large}, {200, [], %{}}])
      assert {:error, %Rampsend.Error{kind: :response_too_large}} = Rampsend.Emails.get(c, "x")
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}

      big = String.duplicate("x", 2_000)
      c = MockHTTP.client([{500, [], big}, {200, [], %{}}], max_response_bytes: 1_000)

      assert {:error, %Rampsend.Error{kind: :response_too_large, status: 500}} =
               Rampsend.Emails.get(c, "x")

      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end
  end

  describe "httpc body cap on error answers" do
    test "a 500 with a Content-Length over the cap is refused by :httpc itself" do
      if Rampsend.HTTP.Httpc.max_body_size_supported?() do
        body = String.duplicate("e", 50_000)

        {port, _} =
          TCPServer.start(fn _ ->
            "HTTP/1.1 500 X\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
              body
          end)

        c =
          client(base_url: "http://127.0.0.1:#{port}", max_retries: 0, max_response_bytes: 1_000)

        assert {:error, %Rampsend.Error{kind: :response_too_large}} = Rampsend.Emails.get(c, "x")
      end
    end

    test "a chunked 500 over the cap is refused" do
      chunk = String.duplicate("e", 4_000)
      hex = Integer.to_string(byte_size(chunk), 16)
      chunks = String.duplicate("#{hex}\r\n#{chunk}\r\n", 5)

      {port, _} =
        TCPServer.start(fn _ ->
          "HTTP/1.1 500 X\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n" <>
            chunks <> "0\r\n\r\n"
        end)

      c = client(base_url: "http://127.0.0.1:#{port}", max_retries: 0, max_response_bytes: 1_000)
      assert {:error, %Rampsend.Error{kind: :response_too_large}} = Rampsend.Emails.get(c, "x")
    end
  end

  describe "held answers" do
    test "a 202 held for approval is a pending result, not a done one" do
      held = %{
        "held" => true,
        "status" => "pending_approval",
        "approval_id" => "ap1",
        "review_url" => "https://app.rampsend.com/approvals/ap1"
      }

      c = MockHTTP.client([{202, [], held}])

      assert {:ok,
              %Rampsend.ConfirmationPending{
                held: true,
                approval_id: "ap1",
                confirm_token: nil,
                review_url: "https://app.rampsend.com/approvals/ap1"
              }} = Rampsend.Campaigns.send(c, "c1")

      # Only one call: nothing is confirmed or repeated by the SDK.
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "any 2xx with held: true is pending on a 202 operation, never done (round 4)" do
      c = MockHTTP.client([{200, [], %{"id" => "c1", "status" => "sending", "held" => true}}])

      assert {:ok, %Rampsend.ConfirmationPending{held: true}} = Rampsend.Campaigns.send(c, "c1")
    end
  end

  describe "crash report redaction" do
    test "the filter is installed while the application runs" do
      %{filters: filters} = :logger.get_primary_config()
      assert List.keymember?(filters, Rampsend.LogRedactor.filter_id(), 0)
    end

    test "bearer tokens and keys are masked in error reports, wherever they sit" do
      state =
        {:state,
         {:request, ~c"https://app.rampsend.com/api/v1/emails",
          [{~c"authorization", ~c"Bearer " ++ String.to_charlist(@key)}]},
         %{"headers" => [{"authorization", "Bearer " <> @key}]}, ["raw: ", @key, <<255, 0>>]}

      event = %{
        level: :error,
        msg: {:report, %{label: {:gen_server, :terminate}, state: state, last_message: @key}},
        meta: %{pid: self(), extra: "authorization: BEARER " <> @key}
      }

      filtered = Rampsend.LogRedactor.filter(event, [])
      shown = inspect(filtered, limit: :infinity, printable_limit: :infinity)
      refute shown =~ "0123456789abcd"
      assert shown =~ "[REDACTED]"

      fmt = %{level: :error, msg: {~c"~p~n", [state]}, meta: %{}}
      refute inspect(Rampsend.LogRedactor.filter(fmt, []), limit: :infinity) =~ "0123456789abcd"

      # Lower levels are not touched (and cost nothing).
      assert Rampsend.LogRedactor.filter(%{event | level: :info}, []) == :ignore
    end

    test "end to end: a crash report from another process reaches handlers redacted" do
      test_pid = self()

      :ok =
        :logger.add_handler(:rampsend_secreview, __MODULE__.Capture, %{
          config: %{pid: test_pid},
          level: :all
        })

      try do
        log =
          capture_log(fn ->
            {:ok, pid} = Agent.start(fn -> {:auth, "Bearer " <> @key} end)
            Process.monitor(pid)
            Agent.cast(pid, fn _ -> raise "boom" end)
            assert_receive {:DOWN, _, _, ^pid, _}, 1_000
            assert_receive {:captured, event}, 1_000

            refute inspect(event, limit: :infinity, printable_limit: :infinity) =~
                     "0123456789abcd"

            Process.sleep(50)
          end)

        refute log =~ "0123456789abcd"
      after
        :logger.remove_handler(:rampsend_secreview)
      end
    end
  end

  defmodule Capture do
    @moduledoc false
    def log(%{level: :error} = event, %{config: %{pid: pid}}), do: send(pid, {:captured, event})
    def log(_event, _config), do: :ok
  end

  describe "webhook options" do
    test "tolerance and size limits must be plain integers" do
      for opts <- [
            [tolerance: nil],
            [tolerance: :infinity],
            [tolerance: -1],
            [tolerance: 1.5],
            [max_body_bytes: :infinity],
            [max_body_bytes: 0],
            [now: "1700000000"]
          ] do
        assert_raise ArgumentError, fn ->
          Rampsend.Webhooks.Signature.verify("{}", %{}, "whsec_AAAA", opts)
        end
      end
    end
  end

  describe "generator" do
    @tag timeout: 120_000
    test "refuses manifest values that could inject code or headers" do
      manifest = Path.join([__DIR__, "..", "spec", "manifest.json"]) |> Path.expand()

      if File.exists?(manifest) and System.find_executable("python3") and
           File.exists?(Path.expand("../codegen/generate.py", __DIR__)) do
        base = manifest |> File.read!() |> Jason.decode!()
        [first | rest] = base["operations"]
        paged = Enum.find(base["operations"], & &1["pagination"])

        mutations = [
          {"http method",
           fn -> put_op(base, first, rest, %{"http_method" => "GET, IO.puts(:pwned)"}) end},
          {"operation name",
           fn -> put_op(base, first, rest, %{"name" => "a.b\#{IO.puts(:pwned)}"}) end},
          {"pagination next",
           fn ->
             others = Enum.reject(base["operations"], &(&1 == paged))
             pag = Map.put(paged["pagination"], "next", "next\#{IO.puts(:pwned)}")
             %{base | "operations" => [Map.put(paged, "pagination", pag) | others]}
           end},
          {"reserved header",
           fn ->
             h = %{"name" => "Authorization", "schema" => %{"type" => "string"}}
             put_op(base, first, rest, %{"headers" => [h]})
           end},
          {"header with CRLF",
           fn ->
             h = %{"name" => "X-A\r\nX-B", "schema" => %{"type" => "string"}}
             put_op(base, first, rest, %{"headers" => [h]})
           end}
        ]

        tmp = Path.join(System.tmp_dir!(), "rs-elixir-gen-#{System.unique_integer([:positive])}")
        File.mkdir_p!(tmp)

        try do
          # Control: the real manifest generates cleanly into the temp folder.
          {out, 0} = run_generator(manifest, tmp)
          assert out =~ "generated"

          for {label, build} <- mutations do
            path = Path.join(tmp, "manifest.json")
            File.write!(path, Jason.encode!(build.()))

            {out, status} = run_generator(path, tmp)

            assert status != 0, "generator accepted a malicious #{label}: #{out}"
          end
        after
          File.rm_rf!(tmp)
        end
      end
    end
  end

  defp run_generator(manifest, tmp) do
    System.cmd(
      "python3",
      [
        Path.expand("../codegen/generate.py", __DIR__),
        "--manifest",
        manifest,
        "--no-format",
        "--out",
        Path.join(tmp, "out"),
        "--resources-md",
        Path.join(tmp, "RESOURCES.md")
      ],
      stderr_to_stdout: true
    )
  end

  defp put_op(base, first, rest, changes),
    do: %{base | "operations" => [Map.merge(first, changes) | rest]}
end
