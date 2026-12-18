defmodule Rampsend.Round4Test do
  # Round 4: the cross-applied security review (one describe per rule).
  use ExUnit.Case, async: false

  alias Rampsend.Error
  alias Rampsend.Test.MockHTTP

  @manifest_path Path.expand("../spec/manifest.json", __DIR__)
  @external_resource @manifest_path
  @manifest @manifest_path |> File.read!() |> Jason.decode!()

  @campaign %{"id" => "c1", "status" => "sending"}

  defp spec_string(module, fun, arity) do
    {:ok, specs} = Code.Typespec.fetch_specs(module)
    {_, [spec]} = Enum.find(specs, fn {{n, a}, _} -> {n, a} == {fun, arity} end)
    Macro.to_string(Code.Typespec.spec_to_quoted(fun, spec))
  end

  describe "rule 1: confirm_status from the manifest" do
    test "only confirm_status 202 operations may return a pending confirmation" do
      ops = Map.new(Rampsend.Operations.all(), &{&1.name, &1})

      for op <- @manifest["operations"], op["two_step"] do
        %{module: mod, function: fun, arity: arity} = Map.fetch!(ops, op["name"])
        spec = spec_string(mod, fun, arity)

        case op["confirm_status"] do
          202 -> assert spec =~ "ConfirmationPending", op["name"]
          409 -> refute spec =~ "ConfirmationPending", op["name"]
        end
      end

      counts = Enum.frequencies(for op <- @manifest["operations"], do: op["confirm_status"])
      assert counts[202] == 17 and counts[409] == 30
    end

    test "a confirm_status 409 operation never returns a pending result" do
      for answer <- [
            {202, [], %{"confirm_token" => "ctok_one_1234567890", "summary" => ["x"]}},
            {200, [], %{"confirm_token" => "ctok_two_1234567890", "code" => "confirm_required"}},
            {202, [], %{"held" => true, "status" => "pending_approval", "approval_id" => "ap1"}}
          ] do
        c = MockHTTP.client([answer])

        assert {:error, %Error{kind: :conflict, code: "confirm_required", confirmation: conf}} =
                 Rampsend.Folders.remove(c, "f1")

        assert %Rampsend.ConfirmationRequired{} = conf

        assert Error.confirmation_required?(
                 elem(Rampsend.Folders.remove(MockHTTP.client([answer]), "f1"), 1)
               )

        assert_raise Error, fn -> Rampsend.Folders.remove!(MockHTTP.client([answer]), "f1") end
      end
    end

    test "a 202 operation: token = pending, confirmed: true = done" do
      c =
        MockHTTP.client([{202, [], %{"confirm_token" => "ctok_1234567890", "summary" => ["s"]}}])

      assert {:ok, %Rampsend.ConfirmationPending{confirm_token: "ctok_1234567890"}} =
               Rampsend.Campaigns.send(c, "c1")

      done = Map.merge(@campaign, %{"confirm_token" => "ctok_used", "confirmed" => true})
      c = MockHTTP.client([{200, [], done}])

      assert {:ok, %Rampsend.Schemas.CampaignSendResult{id: "c1"}} =
               Rampsend.Campaigns.send(c, "c1")
    end

    test "pagination.items names the array (submissions / data)" do
      c =
        MockHTTP.client([
          {200, [], %{"submissions" => [%{"id" => "s1"}], "next_cursor" => nil}},
          {200, [], %{"data" => [%{"id" => "d1"}], "next_cursor" => nil}}
        ])

      assert {:ok, %Rampsend.Page{data: [%{"id" => "s1"}]}} =
               Rampsend.Forms.Submissions.list(c, "f1")

      assert {:ok, %Rampsend.Page{data: [d]}} = Rampsend.Webhooks.Deliveries.list(c, "w1")
      assert (is_map(d) and Map.get(d, "id", Map.get(d, :id))) == "d1"
    end
  end

  describe "rule 2: held answers" do
    test "a 202 held answer is pending with held / approval_id / review_url" do
      body = %{
        "held" => true,
        "status" => "pending_approval",
        "approval_id" => "ap_1",
        "review_url" => "https://app.rampsend.com/approvals/ap_1"
      }

      c = MockHTTP.client([{202, [], body}])

      assert {:ok,
              %Rampsend.ConfirmationPending{
                held: true,
                approval_id: "ap_1",
                review_url: "https://app.rampsend.com/approvals/ap_1",
                confirm_token: nil
              }} = Rampsend.Campaigns.send(c, "c1")

      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "a 2xx with a token or held on a plain operation is never decoded as success" do
      for body <- [
            %{"confirm_token" => "ctok_1234567890"},
            %{"confirm_token" => "ctok_1234567890", "code" => "confirm_required"},
            %{"held" => true, "approval_id" => "ap_2"}
          ],
          status <- [200, 201, 202] do
        c = MockHTTP.client([{status, [], body}])

        assert {:error, %Error{kind: :conflict, code: "confirm_required", status: ^status} = e} =
                 Rampsend.Emails.send(c, %{from: "a@b.co", to: "c@d.co", subject: "s", text: "t"})

        assert e.confirmation.held == (body["held"] == true)
        # Never retried or confirmed by the SDK.
        refute_received {:slept, _}
      end
    end
  end

  describe "rule 3: unreadable Retry-After means no retry" do
    test "HTTP dates, garbage, negative and huge values" do
      for value <- [
            "Wed, 21 Oct 2026 07:28:00 GMT",
            "soon",
            "-5",
            "1.5",
            "99999999999",
            "4294967296000"
          ] do
        c =
          MockHTTP.client([
            {429, [{"retry-after", value}], %{"code" => "rate_limited"}},
            {200, [], %{"data" => [], "next_cursor" => nil}}
          ])

        assert {:error, %Error{code: "rate_limited"}} = Rampsend.Emails.list(c), value
        refute_received {:slept, _}
      end

      c =
        MockHTTP.client([
          {429, [{"retry-after", "3"}], %{"code" => "rate_limited"}},
          {200, [], %{"data" => [], "next_cursor" => nil}}
        ])

      assert {:ok, _} = Rampsend.Emails.list(c)
      assert_received {:slept, 3000}
    end
  end

  describe "rule 4: 503 / 3xx / oversized" do
    test "a 503 without a code is retried only on retry-safe calls" do
      c = MockHTTP.client([503, {200, [], %{"note" => %{}}}])
      assert {:error, %Error{status: 503}} = Rampsend.Threads.Notes.create(c, "t1", %{body: "x"})
      refute_received {:slept, _}

      c = MockHTTP.client([503, {200, [], %{"data" => [], "next_cursor" => nil}}])
      assert {:ok, _} = Rampsend.Emails.list(c)
      assert_received {:slept, _}
    end

    test "a 3xx is never retried, whatever its body says" do
      c =
        MockHTTP.client([
          {307, [{"location", "https://evil.example"}], %{"code" => "rate_limited"}},
          {200, [], %{"data" => [], "next_cursor" => nil}}
        ])

      assert {:error, %Error{kind: :redirect, code: "unexpected_redirect", status: 307}} =
               Rampsend.Emails.list(c)

      refute_received {:slept, _}

      assert Rampsend.Request.retry_decision(
               %Error{kind: :redirect, status: 302, code: "service_unavailable"},
               true,
               0
             ) == :no_retry
    end

    test "an oversized answer is never retried" do
      c = MockHTTP.client([{:error, :response_too_large}, {200, [], %{}}])
      assert {:error, %Error{kind: :response_too_large}} = Rampsend.Emails.list(c)
      refute_received {:slept, _}
    end
  end

  describe "rule 5: idempotency keys" do
    test "refused before sending on operations that don't take one" do
      c = MockHTTP.client([{200, [], %{"note" => %{}}}])

      assert_raise ArgumentError, ~r/does not take an idempotency key/, fn ->
        Rampsend.Threads.Notes.create(c, "t1", %{body: "x"}, idempotency_key: "k-1")
      end

      refute_received {:rampsend_request, _}
    end
  end

  describe "rule 6: the timeout bounds the whole attempt" do
    for status <- [200, 500] do
      test "a #{status} whose body trickles in is cut off at the timeout" do
        {port, pid} = trickle_server(unquote(status))

        client =
          Rampsend.Client.new(
            api_key: "rs_test_trickle_0123456789abcd",
            base_url: "http://127.0.0.1:#{port}",
            timeout: 600,
            max_retries: 0
          )

        started = System.monotonic_time(:millisecond)
        assert {:error, %Error{kind: :timeout}} = Rampsend.Emails.get(client, "x")
        assert System.monotonic_time(:millisecond) - started < 2_500
        Process.exit(pid, :kill)
      end
    end

    test "deepObject query parameters work over the default adapter" do
      {port, _} =
        Rampsend.Test.TCPServer.start(fn _raw ->
          body = ~s({"data":[],"next_cursor":null})

          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <>
            body
        end)

      client =
        Rampsend.Client.new(
          api_key: "rs_test_deep_0123456789abcdef",
          base_url: "http://127.0.0.1:#{port}/api/v1"
        )

      assert {:ok, %Rampsend.Page{}} = Rampsend.Emails.list(client, tag: %{"plan" => "pro"})
      assert_receive {:server_request, _, raw}
      assert raw =~ "GET /api/v1/emails?tag%5Bplan%5D=pro HTTP/1.1"
    end
  end

  # Sends the status line and headers at once, then one body byte every 150 ms.
  defp trickle_server(status) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen)
        {:ok, _} = :gen_tcp.recv(sock, 0, 5_000)

        :gen_tcp.send(
          sock,
          "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: 1000\r\n\r\n"
        )

        Enum.each(1..1000, fn _ ->
          Process.sleep(150)
          :gen_tcp.send(sock, " ")
        end)
      end)

    :ok = :gen_tcp.controlling_process(listen, pid)
    {port, pid}
  end

  describe "rule 7: header values" do
    test "printable ASCII only, at most 8 KB; reserved names in any case" do
      c = MockHTTP.client([{200, [], %{"data" => [], "next_cursor" => nil}}])

      for bad <- ["caf\u00e9", "a\x7fb", "a\x00b", String.duplicate("a", 8193), "a\vb"] do
        assert_raise ArgumentError, fn -> Rampsend.Emails.list(c, headers: %{"x-a" => bad}) end
        assert_raise ArgumentError, fn -> MockHTTP.client([], headers: %{"x-a" => bad}) end
      end

      for name <- ~w(AuThOrIzAtIoN HOST Idempotency-KEY user-AGENT Content-type cookie) do
        assert_raise ArgumentError, fn -> Rampsend.Emails.list(c, headers: %{name => "x"}) end
      end

      # Space and tab are fine, as is exactly 8 KB.
      assert {:ok, _} =
               Rampsend.Emails.list(c,
                 headers: %{"x-a" => "a b\tc" <> String.duplicate("d", 8187)}
               )

      refute_received {:slept, _}
    end

    test "header options and idempotency keys are checked too" do
      c = MockHTTP.client([])
      req = %{name: "x"}

      assert_raise ArgumentError, ~r/header/, fn ->
        Rampsend.Emails.Batch.send(c, [req], batch_validation: "strict\r\nX-Evil: 1")
      end

      assert_raise ArgumentError, ~r/idempotency key/, fn ->
        Rampsend.Emails.send(c, req, idempotency_key: "k\u00e9y")
      end

      refute_received {:rampsend_request, _}
    end
  end

  describe "rule 8: request URLs stay under the base URL" do
    test "check_url! refuses another origin, a different path or dot segments" do
      base = "https://app.rampsend.com/api/v1"
      assert :ok = Rampsend.Request.check_url!(base, "/emails/a%2Fb", base <> "/emails/a%2Fb")

      assert :ok = Rampsend.Request.check_url!(base, "/emails", base <> "/emails?tag[plan]=pro")

      for {path, url} <- [
            {"/emails", "https://evil.com/api/v1/emails"},
            {"/emails", "https://app.rampsend.com:444/api/v1/emails"},
            {"/emails", "http://app.rampsend.com/api/v1/emails"},
            {"/x/../admin", base <> "/x/../admin"},
            {"/./x", base <> "/./x"},
            {"/emails", base <> "/emailz"},
            {"/emails", base <> "/emails#frag"}
          ] do
        assert_raise ArgumentError, fn -> Rampsend.Request.check_url!(base, path, url) end
      end
    end

    test "every generated call's URL passes (ids can't walk the path)" do
      c = MockHTTP.client([{200, [], %{}}, {200, [], %{}}])
      {:ok, _} = Rampsend.Emails.get(c, "..")
      assert_received {:rampsend_request, %{url: "https://app.rampsend.com/api/v1/emails/%2E%2E"}}
      {:ok, _} = Rampsend.Emails.get(c, "../../admin")

      assert_received {:rampsend_request,
                       %{url: "https://app.rampsend.com/api/v1/emails/..%2F..%2Fadmin"}}
    end
  end

  describe "rule 9: deepObject keys" do
    test "empty keys and keys with brackets are refused" do
      c = MockHTTP.client([])

      for key <- ["", "a[b", "a]", "[x]"] do
        assert_raise ArgumentError, ~r/key/, fn -> Rampsend.Emails.list(c, tag: %{key => "v"}) end

        assert_raise ArgumentError, fn ->
          Rampsend.Emails.list(c, query: %{"m" => %{key => "v"}})
        end
      end

      assert_raise ArgumentError, fn -> Rampsend.Emails.list(c, query: %{"" => "v"}) end
      assert_raise ArgumentError, fn -> Rampsend.Emails.list(c, query: %{"a[b]" => "v"}) end
      refute_received {:rampsend_request, _}
    end
  end

  describe "rule 10: webhooks" do
    @secret "whsec_" <> Base.encode64(:binary.copy(<<7>>, 32))

    defp signed(body, ts, secret \\ @secret) do
      "whsec_" <> b64 = secret
      key = Base.decode64!(b64)
      sig = :crypto.mac(:hmac, :sha256, key, ["msg_1", ".", ts, ".", body]) |> Base.encode64()
      %{"webhook-id" => "msg_1", "webhook-timestamp" => ts, "webhook-signature" => "v1," <> sig}
    end

    test "tolerance and body size options are bounded" do
      h = signed("{}", "1700000000")

      for bad <- [0, -1, 3601, :infinity, nil, 1.5] do
        assert_raise ArgumentError, fn ->
          Rampsend.Webhooks.verify("{}", h, @secret, now: 1_700_000_000, tolerance: bad)
        end
      end

      for bad <- [:infinity, 0, -1, 64 * 1024 * 1024 + 1, "1000"] do
        assert_raise ArgumentError, fn ->
          Rampsend.Webhooks.verify("{}", h, @secret, now: 1_700_000_000, max_body_bytes: bad)
        end
      end

      assert {:ok, %{}} =
               Rampsend.Webhooks.verify("{}", h, @secret, now: 1_700_003_600, tolerance: 3600)
    end

    test "secrets shorter than 16 bytes are refused" do
      short = "whsec_" <> Base.encode64(:binary.copy(<<1>>, 15))
      h = signed("{}", "1700000000", short)

      assert {:error, %Rampsend.WebhookVerificationError{reason: :invalid_secret} = e} =
               Rampsend.Webhooks.verify("{}", h, short, now: 1_700_000_000)

      refute e.message =~ "AQEB"
    end

    test "at most 20 signature entries are read" do
      h = signed("{}", "1700000000")
      junk = Enum.map_join(1..20, " ", fn i -> "v1," <> Base.encode64(<<i::256>>) end)
      crowded = Map.put(h, "webhook-signature", junk <> " " <> h["webhook-signature"])

      assert {:error, %{reason: :no_matching_signature}} =
               Rampsend.Webhooks.verify("{}", crowded, @secret, now: 1_700_000_000)

      junk19 = Enum.map_join(1..19, " ", fn i -> "v1," <> Base.encode64(<<i::256>>) end)
      ok = Map.put(h, "webhook-signature", junk19 <> " " <> h["webhook-signature"])
      assert {:ok, _} = Rampsend.Webhooks.verify("{}", ok, @secret, now: 1_700_000_000)
    end

    test "extreme clock values never raise, and errors never show secrets or signatures" do
      h = signed("{}", "1700000000")

      for now <- [0, -1, 10 ** 30, -(10 ** 30), 9_999_999_999_999] do
        assert {:error, %{} = e} = Rampsend.Webhooks.verify("{}", h, @secret, now: now)
        refute e.message =~ "BwcH"
        refute e.message =~ String.slice(h["webhook-signature"], 3, 10)
        refute inspect(e) =~ "BwcH"
      end

      wrong = "whsec_" <> Base.encode64(:binary.copy(<<9>>, 32))
      assert {:error, e} = Rampsend.Webhooks.verify("{}", h, wrong, now: 1_700_000_000)
      refute inspect(e) =~ "CQkJ"
      refute inspect(e) =~ String.slice(h["webhook-signature"], 3, 10)
    end
  end

  describe "rule 11: redaction" do
    test "a key shows only its known prefix and last 4 characters" do
      assert Rampsend.Client.redact("rs_live_abcdefghijklmnopqrstuvwx") == "rs_live_…uvwx"
      assert Rampsend.Client.redact("rs_test_abcdefghijklmnopqrstuvwx") == "rs_test_…uvwx"
      assert Rampsend.Client.redact("rs_secretpartofkey_abcdefghij1234") == "rs_…1234"
      assert Rampsend.Client.redact("sk_otherkind_abcdefghijklmn5678") == "rs_…5678"
    end

    test "confirm tokens never show in inspect or error messages" do
      token = "ctok_SUPERSECRET_0123456789"

      pending =
        Rampsend.ConfirmationPending.from_body(
          202,
          %{"confirm_token" => token, "preview" => %{}},
          "req_1"
        )

      c =
        MockHTTP.client([
          {409, [],
           %{"code" => "confirm_required", "error" => "Confirm", "confirm_token" => token}}
        ])

      {:error, err} = Rampsend.Folders.remove(c, "f1")
      assert err.confirmation.confirm_token == token
      assert pending.confirm_token == token

      for shown <- [
            inspect(pending),
            inspect(err),
            inspect(err.confirmation),
            inspect({:error, err}, limit: :infinity),
            Exception.message(err)
          ] do
        refute shown =~ "SUPERSECRET", shown
      end
    end

    test "decode errors never quote the response" do
      c = MockHTTP.client([{200, [], "{\"leak\": \"SECRETCONTENT\""}])
      assert {:error, %Error{code: "invalid_response"} = e} = Rampsend.Emails.list(c)
      refute Exception.message(e) =~ "SECRETCONTENT"
      refute inspect(e) =~ "SECRETCONTENT"
    end
  end

  describe "rule 12: generator hardening" do
    @tag timeout: 180_000
    test "refuses unsafe manifest strings and neutralises descriptions" do
      # The generator lives only in the main repository (not in the public mirror).
      if System.find_executable("python3") and File.exists?(Path.expand("../codegen/generate.py", __DIR__)) do
        tmp = Path.join(System.tmp_dir!(), "rs-elixir-r4-#{System.unique_integer([:positive])}")
        File.mkdir_p!(tmp)

        try do
          base = @manifest
          [first | rest] = base["operations"]
          put_op = fn changes -> %{base | "operations" => [Map.merge(first, changes) | rest]} end
          two_step = Enum.find(rest, & &1["two_step"])
          others = Enum.reject(rest, &(&1 == two_step))

          put_two = fn changes ->
            %{base | "operations" => [first, Map.merge(two_step, changes) | others]}
          end

          schema_name = base["schemas"] |> Map.keys() |> hd()

          bad = [
            {"schema name",
             put_in(base, ["schemas", "Evil\"); IO.puts(:pwned"], %{
               "type" => "object",
               "properties" => %{"a" => %{}}
             })},
            {"property name",
             update_in(base, ["schemas", schema_name], fn s ->
               Map.update(s, "properties", %{"a\"b" => %{}}, &Map.put(&1, "a\"b\#{1}", %{}))
             end)},
            {"query name", put_op.(%{"query" => [%{"name" => "a&b=c", "schema" => %{}}]})},
            {"path param",
             put_op.(%{
               "path" => "/x/{a}",
               "path_params" => [%{"name" => "a}\"", "schema" => %{}}]
             })},
            {"sdk_name",
             put_op.(%{"query" => [%{"name" => "q", "sdk_name" => "q\" <> x", "schema" => %{}}]})},
            {"api_version", Map.put(base, "api_version", "2026\"<>IO.puts(1)<>\"")},
            {"error code", Map.put(base, "error_codes", ["ok", "bad\"code"])},
            {"dot segment", put_op.(%{"path" => "/a/../b"})},
            {"trailing slash", put_op.(%{"path" => "/a/b/"})},
            {"missing confirm_status", put_two.(%{"confirm_status" => nil})},
            {"odd confirm_status", put_two.(%{"confirm_status" => 200})},
            {"confirm_status without two_step", put_op.(%{"confirm_status" => 202})},
            {"reserved header (case)",
             put_op.(%{"headers" => [%{"name" => "ACCEPT", "schema" => %{}}]})},
            {"header name too long",
             put_op.(%{"headers" => [%{"name" => String.duplicate("x", 65), "schema" => %{}}]})}
          ]

          for {label, manifest} <- bad do
            path = Path.join(tmp, "m.json")
            File.write!(path, Jason.encode!(manifest))
            {out, status} = run_generator(path, tmp)
            assert status != 0, "generator accepted a malicious #{label}: #{out}"
          end

          # Descriptions can't break out of their doc strings, become doctests or
          # smuggle line terminators.
          evil =
            "x\n\"\"\"\nIO.puts(:pwned)\n  \"\"\"\r\niex> IO.puts(:pwned)\u2028end\u0085" <>
              "''' \#{IO.puts(:pwned)} \u202e\x01"

          manifest = put_op.(%{"description" => evil, "summary" => "S \"\"\" | <b>" <> evil})

          path = Path.join(tmp, "m.json")
          File.write!(path, Jason.encode!(manifest))
          {out, 0} = run_generator(path, tmp)
          assert out =~ "generated"

          for file <- Path.wildcard(Path.join([tmp, "out", "resources", "*.ex"])) do
            source = File.read!(file)
            ast = Code.string_to_quoted!(source)

            {_, calls} =
              Macro.prewalk(ast, [], fn
                {{:., _, [{:__aliases__, _, [:IO]}, :puts]}, _, _} = node, acc ->
                  {node, [node | acc]}

                node, acc ->
                  {node, acc}
              end)

            assert calls == [], "code injected into #{file}"
            refute source =~ ~r/^\s*iex>/m
            refute source =~ "\u2028"
            refute source =~ "\u202e"
            refute source =~ "\r"
          end

          md = File.read!(Path.join(tmp, "RESOURCES.md"))
          refute md =~ "<b>"
        after
          File.rm_rf!(tmp)
        end
      end
    end
  end

  describe "rule 13: lockfile note" do
    test "the README says why there is no mix.lock" do
      readme = File.read!(Path.expand("../README.md", __DIR__))
      assert readme =~ "mix.lock"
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
end
