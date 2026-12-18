defmodule Rampsend.ConventionsTest do
  # Checks for sdks/CONVENTIONS.md rules (§4-§7, §11) that the older suites don't cover.
  use ExUnit.Case, async: false

  alias Rampsend.Test.MockHTTP
  alias Rampsend.Error

  @key "rs_test_0123456789abcdefWXYZ"

  @profile %{"id" => "p1", "email" => "ada@example.com"}

  defp header(req, name) do
    case List.keyfind(req.headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  defp params,
    do: %{from: "Acme <hello@acme.com>", to: "ada@example.com", subject: "Hi", html: "<p>Hi</p>"}

  describe "query encoding (§11)" do
    test "arrays repeat the name and deepObject maps become tag[name]=v" do
      client = MockHTTP.client([{200, [], %{"data" => [], "next_cursor" => nil}}])

      {:ok, _} =
        Rampsend.Emails.list(client,
          status: ["bounced", "failed"],
          tag: %{"plan" => "pro", "a b" => "c&d"},
          query: %{"ids" => ["1", "2"]}
        )

      assert_received {:rampsend_request, req}
      query = URI.parse(req.url).query
      pairs = String.split(query, "&")

      assert "status=bounced" in pairs
      assert "status=failed" in pairs
      assert "tag[plan]=pro" in pairs
      assert "tag[a%20b]=c%26d" in pairs
      assert "ids=1" in pairs
      assert "ids=2" in pairs
    end

    test "a map for a form parameter and nested values are refused" do
      client = MockHTTP.client([])

      assert_raise ArgumentError, fn -> Rampsend.Emails.list(client, status: %{"a" => "b"}) end

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.list(client, tag: %{"a" => %{"b" => "c"}})
      end

      refute_received {:rampsend_request, _}
    end
  end

  describe "client options (§5)" do
    test "RAMPSEND_BASE_URL is the fallback base URL, still https-checked" do
      System.put_env("RAMPSEND_BASE_URL", "https://eu.example.com/api/v1/")

      try do
        assert Rampsend.Client.new(api_key: @key).base_url == "https://eu.example.com/api/v1"

        assert Rampsend.Client.new(api_key: @key, base_url: "https://x.example.com").base_url ==
                 "https://x.example.com"

        System.put_env("RAMPSEND_BASE_URL", "http://evil.example.com")
        assert_raise ArgumentError, ~r/insecure/, fn -> Rampsend.Client.new(api_key: @key) end
      after
        System.delete_env("RAMPSEND_BASE_URL")
      end
    end

    test "max_retries is capped at 5, per client and per call" do
      assert Rampsend.Client.new(api_key: @key, max_retries: 5).max_retries == 5
      assert_raise ArgumentError, fn -> Rampsend.Client.new(api_key: @key, max_retries: 6) end

      client = MockHTTP.client([])

      assert_raise ArgumentError, ~r/max_retries/, fn ->
        Rampsend.Emails.get(client, "x", max_retries: 6)
      end
    end

    test "client headers are sent and can't override Authorization, Content-Type or User-Agent" do
      client =
        MockHTTP.client([{200, [], @profile}, {200, [], @profile}],
          headers: %{"X-Team" => "growth", "X-Env" => "prod"}
        )

      {:ok, _} = Rampsend.Profiles.get(client, "p1")
      assert_received {:rampsend_request, req}
      assert header(req, "x-team") == "growth"

      {:ok, _} = Rampsend.Profiles.get(client, "p1", headers: [{"X-Team", "ops"}])
      assert_received {:rampsend_request, req}
      assert header(req, "x-team") == "ops"
      assert Enum.count(req.headers, fn {k, _} -> k == "x-team" end) == 1

      for name <- ["Authorization", "content-type", "User-Agent", "Host", "Idempotency-Key"] do
        assert_raise ArgumentError, fn ->
          Rampsend.Client.new(api_key: @key, headers: [{name, "x"}])
        end
      end

      assert_raise ArgumentError, fn ->
        Rampsend.Client.new(api_key: @key, headers: [{"X-A", "v\r\nInjected: 1"}])
      end
    end
  end

  describe "per-call header options (§4)" do
    test "if_match and batch_validation" do
      client = MockHTTP.client([{200, [], %{}}, {200, [], %{"data" => []}}])

      {:ok, _} =
        Rampsend.Automations.save_draft(client, "f1", %{definition: %{}},
          if_match: "2026-12-18T10:00:00Z"
        )

      assert_received {:rampsend_request, req}
      assert header(req, "if-match") == "2026-12-18T10:00:00Z"

      {:ok, _} = Rampsend.Emails.Batch.send(client, [params()], batch_validation: "strict")
      assert_received {:rampsend_request, req}
      assert header(req, "x-batch-validation") == "strict"
    end
  end

  describe "errors (§4)" do
    test "client-side failures carry network_error / timeout / invalid_response" do
      client =
        MockHTTP.client(
          [
            {:error, :econnrefused},
            {:error, :timeout},
            {200, [], "not json"},
            {301, [{"location", "https://elsewhere.example"}], ""},
            {:error, :response_too_large}
          ],
          max_retries: 0
        )

      assert {:error, %Error{kind: :connection, code: "network_error", status: nil}} =
               Rampsend.Emails.get(client, "x")

      assert {:error, %Error{kind: :timeout, code: "timeout"}} = Rampsend.Emails.get(client, "x")

      assert {:error, %Error{code: "invalid_response", status: 200}} =
               Rampsend.Emails.get(client, "x")

      assert {:error, %Error{kind: :redirect, code: "unexpected_redirect"}} =
               Rampsend.Emails.get(client, "x")

      assert {:error, %Error{kind: :response_too_large, code: "invalid_response"}} =
               Rampsend.Emails.get(client, "x")
    end

    test "retry_after, request_id and field errors are exposed" do
      client =
        MockHTTP.client(
          [
            {429, [{"retry-after", "7"}, {"x-request-id", "req_9"}],
             %{
               "code" => "rate_limited",
               "detail" => "Too fast",
               "errors" => [%{"pointer" => "#/to"}]
             }}
          ],
          max_retries: 0
        )

      assert {:error, %Error{} = e} = Rampsend.Emails.send(client, params())

      assert {e.status, e.code, e.message, e.request_id, e.retry_after, e.errors} ==
               {429, "rate_limited", "Too fast", "req_9", 7, [%{"pointer" => "#/to"}]}
    end
  end

  describe "retries (§6.6)" do
    test "a 503 without a code follows retry_safe; service_unavailable is always retried" do
      client = MockHTTP.client([503, {200, [], %{"note" => %{}}}])

      assert {:error, %Error{status: 503}} =
               Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})

      refute_received {:slept, _}

      client = MockHTTP.client([503, {200, [], @profile}])
      assert {:ok, _} = Rampsend.Profiles.get(client, "p1")
      assert_received {:slept, _}

      client =
        MockHTTP.client([
          {503, [], %{"code" => "service_unavailable", "error" => "x"}},
          {200, [], %{"note" => %{}}}
        ])

      assert {:ok, _} = Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})
      assert_received {:slept, _}
    end

    test "other 503 codes and internal_error follow retry_safe" do
      for answer <- [
            {503, [], %{"code" => "storage_unavailable", "error" => "x"}},
            {500, [], %{"code" => "internal_error", "error" => "x"}},
            502,
            504
          ] do
        client = MockHTTP.client([answer])
        assert {:error, %Error{}} = Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})
        assert_received {:rampsend_request, _}
        refute_received {:rampsend_request, _}
      end

      client = MockHTTP.client([{500, [], %{"code" => "internal_error"}}, {200, [], @profile}])
      assert {:ok, _} = Rampsend.Profiles.get(client, "p1")
    end

    test "Retry-After over 60 s stops retries for every retried code" do
      for code <- ["service_unavailable", "idempotency_conflict", "recipient_rate_limited"] do
        status = %{"service_unavailable" => 503, "idempotency_conflict" => 409}[code] || 429

        client =
          MockHTTP.client([{status, [{"retry-after", "61"}], %{"code" => code, "error" => "x"}}])

        assert {:error, %Error{code: ^code, retry_after: 61}} =
                 Rampsend.Emails.send(client, params())

        assert_received {:rampsend_request, _}
        refute_received {:rampsend_request, _}
      end
    end

    test "quota and policy codes are never retried, whatever the status" do
      for code <- ~w(scheduled_limit_reached agent_subscribe_limit upload_limit_reached
                     fetch_limit_reached allowance_exhausted),
          status <- [429, 503] do
        client = MockHTTP.client([{status, [], %{"code" => code, "error" => "limit"}}])
        assert {:error, %Error{code: ^code}} = Rampsend.Profiles.get(client, "p1")
        assert_received {:rampsend_request, _}
        refute_received {:rampsend_request, _}
      end
    end

    test "retries stop at max_retries (5 at most)" do
      client = MockHTTP.client(List.duplicate(503, 6), max_retries: 5)
      assert {:error, %Error{status: 503}} = Rampsend.Emails.get(client, "x")
      for _ <- 1..6, do: assert_received({:rampsend_request, _})
    end
  end

  describe "request size (§6.9)" do
    test "bodies over 4,000,000 bytes are refused before sending" do
      client = MockHTTP.client([])
      big = %{params() | html: String.duplicate("a", 4_000_001)}

      assert {:error, %Error{kind: :validation, code: "payload_too_large", status: nil}} =
               Rampsend.Emails.send(client, big)

      refute_received {:rampsend_request, _}
    end
  end

  describe "pagination (§7)" do
    test "page style: profiles.list_stream walks pages while has_more" do
      client =
        MockHTTP.client([
          {200, [], %{"data" => [@profile, @profile], "page" => 1, "has_more" => true}},
          {200, [], %{"data" => [@profile], "page" => 2, "has_more" => true}},
          {200, [], %{"data" => [@profile], "page" => 3, "has_more" => false}}
        ])

      items = client |> Rampsend.Profiles.list_stream(limit: 2) |> Enum.to_list()
      assert length(items) == 4
      assert Enum.all?(items, &match?(%Rampsend.Schemas.Profile{}, &1))

      pages =
        for _ <- 1..3 do
          assert_received {:rampsend_request, req}
          URI.decode_query(URI.parse(req.url).query)["page"]
        end

      assert pages == ["1", "2", "3"]
      refute_received {:rampsend_request, _}
    end

    test "page style returns a Page with page + has_more" do
      client =
        MockHTTP.client([{200, [], %{"data" => [@profile], "page" => 4, "has_more" => true}}])

      assert {:ok, %Rampsend.Page{page: 4, has_more: true, data: [%Rampsend.Schemas.Profile{}]}} =
               Rampsend.Profiles.list(client, page: 4)
    end

    test "cursor style with the list's own parameter (segments use `after`)" do
      client =
        MockHTTP.client([
          {200, [], %{"data" => [%{"id" => "a"}], "next_cursor" => "c2"}},
          {200, [], %{"data" => [%{"id" => "b"}], "next_cursor" => nil}}
        ])

      assert [_, _] = client |> Rampsend.Segments.Profiles.list_stream("s1") |> Enum.to_list()
      assert_received {:rampsend_request, r1}
      assert_received {:rampsend_request, r2}
      assert URI.parse(r1.url).query == nil
      assert URI.decode_query(URI.parse(r2.url).query) == %{"after" => "c2"}
    end

    test "both styles stop after 10,000 pages" do
      cursor =
        Rampsend.Pagination.stream(fn c ->
          n = if c, do: String.to_integer(c), else: 0
          {:ok, %Rampsend.Page{data: [n], next_cursor: Integer.to_string(n + 1)}}
        end)

      assert_raise Error, ~r/10000 pages/, fn -> Stream.run(cursor) end

      paged =
        Rampsend.Pagination.page_stream(fn n ->
          {:ok, %Rampsend.Page{data: [n], page: n, has_more: true}}
        end)

      assert_raise Error, ~r/10000 pages/, fn -> Stream.run(paged) end
      assert paged |> Enum.take(10_000) |> length() == 10_000
    end
  end

  describe "security" do
    test "the key never shows in errors, inspect or exception messages" do
      key = "rs_test_supersecretvalue_9876"
      client = MockHTTP.client([{401, [], %{"code" => "invalid_api_key"}}], api_key: key)
      assert {:error, e} = Rampsend.Emails.get(client, "x")
      refute inspect(e) =~ "supersecret"
      refute Exception.message(e) =~ "supersecret"
      refute inspect(client) =~ "supersecret"
      refute inspect(client, structs: false) =~ "supersecret"
    end
  end
end
