defmodule Rampsend.RequestTest do
  use ExUnit.Case, async: true

  alias Rampsend.Test.MockHTTP
  alias Rampsend.Error

  @email %{
    "id" => "6f1c2a9e-4b7d-4c1e-9a53-2d8f0e7b1c44",
    "kind" => "transactional",
    "category" => "transactional",
    "to" => "ada@example.com",
    "from" => "Acme <hello@acme.com>",
    "status" => "delivered",
    "created_at" => "2026-12-18T16:00:00Z"
  }

  @send_ok %{
    "id" => "6f1c2a9e-4b7d-4c1e-9a53-2d8f0e7b1c44",
    "status" => "queued",
    "data" => [
      %{
        "id" => "6f1c2a9e-4b7d-4c1e-9a53-2d8f0e7b1c44",
        "to" => "ada@example.com",
        "status" => "queued"
      }
    ]
  }

  defp params,
    do: %{from: "Acme <hello@acme.com>", to: "ada@example.com", subject: "Hi", html: "<p>Hi</p>"}

  defp header(req, name) do
    case List.keyfind(req.headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  describe "transport" do
    test "sends auth, user agent, accept and JSON body; decodes a typed result" do
      client = MockHTTP.client([{200, [], @send_ok}])

      assert {:ok, %Rampsend.Schemas.SendEmailResponse{} = res} =
               Rampsend.Emails.send(client, params())

      assert res.status == "queued"
      assert [%Rampsend.Schemas.SendResult{to: "ada@example.com"}] = res.data

      assert_received {:rampsend_request, req}
      assert req.method == :post
      assert req.url == "https://app.rampsend.com/api/v1/emails"
      assert header(req, "authorization") == "Bearer rs_test_test_0123456789abcdWXYZ"
      assert header(req, "user-agent") == "rampsend-elixir/0.1.0"
      assert header(req, "accept") == "application/json"
      assert header(req, "content-type") == "application/json"

      assert Jason.decode!(req.body) == %{
               "from" => "Acme <hello@acme.com>",
               "to" => "ada@example.com",
               "subject" => "Hi",
               "html" => "<p>Hi</p>"
             }

      assert req.timeout == 30_000
      assert req.connect_timeout == 10_000
    end

    test "accepts a typed request struct and drops nil fields" do
      client = MockHTTP.client([{200, [], @send_ok}])

      body =
        Rampsend.Schemas.SendEmailRequest.new(
          from: "a@acme.com",
          to: ["b@example.com"],
          subject: "S",
          text: "T"
        )

      assert {:ok, _} = Rampsend.Emails.send(client, body)
      assert_received {:rampsend_request, req}

      assert Jason.decode!(req.body) == %{
               "from" => "a@acme.com",
               "to" => ["b@example.com"],
               "subject" => "S",
               "text" => "T"
             }
    end

    test "keeps unknown fields and unknown enum values (forward compatible)" do
      client =
        MockHTTP.client([
          {200, [], Map.merge(@email, %{"status" => "teleported", "brand_new" => 1})}
        ])

      assert {:ok, %Rampsend.Schemas.Email{} = email} = Rampsend.Emails.get(client, @email["id"])
      assert email.status == "teleported"
      assert email.extra == %{"brand_new" => 1}
      assert email.created_at == "2026-12-18T16:00:00Z"
    end

    test "per-request timeout and extra headers" do
      client = MockHTTP.client([{200, [], @email}])

      assert {:ok, _} =
               Rampsend.Emails.get(client, "x", timeout: 1234, headers: [{"X-Trace", "abc"}])

      assert_received {:rampsend_request, req}
      assert req.timeout == 1234
      assert header(req, "x-trace") == "abc"
    end

    test "extra headers can't carry CR/LF or override Authorization / Host" do
      client = MockHTTP.client([])

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.get(client, "x", headers: [{"X-A", "v\r\nX-B: 1"}])
      end

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.get(client, "x", headers: [{"X-A\r\n", "v"}])
      end

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.get(client, "x", headers: [{"Authorization", "Bearer other"}])
      end

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.get(client, "x", headers: %{"host" => "evil.example"})
      end

      refute_received {:rampsend_request, _}
    end

    test "unknown options are refused" do
      client = MockHTTP.client([])

      assert_raise ArgumentError, ~r/unknown options/, fn ->
        Rampsend.Emails.get(client, "x", stauts: "sent")
      end
    end

    test "query parameters, deepObject maps and the :query escape hatch" do
      client = MockHTTP.client([{200, [], %{"data" => [], "next_cursor" => nil}}])

      assert {:ok, %Rampsend.Page{data: [], has_more: false}} =
               Rampsend.Emails.list(client,
                 status: "bounced",
                 limit: 50,
                 scheduled: false,
                 tag: %{"plan" => "pro"},
                 query: %{"new_filter" => "x y"}
               )

      assert_received {:rampsend_request, req}
      uri = URI.parse(req.url)
      assert uri.path == "/api/v1/emails"

      assert URI.decode_query(uri.query) == %{
               "status" => "bounced",
               "limit" => "50",
               "scheduled" => "false",
               "tag[plan]" => "pro",
               "new_filter" => "x y"
             }
    end

    test "header parameters from the manifest" do
      client = MockHTTP.client([{200, [], %{"data" => [@send_ok]}}])

      assert {:ok, _} =
               Rampsend.Emails.Batch.send(client, [params()], batch_validation: "permissive")

      assert_received {:rampsend_request, req}
      assert header(req, "x-batch-validation") == "permissive"
      assert is_list(Jason.decode!(req.body))
    end
  end

  describe "path parameters" do
    test "each value is one encoded segment" do
      client = MockHTTP.client([{200, [], @email}, {200, [], @email}, {200, [], @email}])
      {:ok, _} = Rampsend.Emails.get(client, "a/b")
      assert_received {:rampsend_request, %{url: "https://app.rampsend.com/api/v1/emails/a%2Fb"}}
      {:ok, _} = Rampsend.Emails.get(client, "..")
      assert_received {:rampsend_request, %{url: "https://app.rampsend.com/api/v1/emails/%2E%2E"}}
      {:ok, _} = Rampsend.Emails.get(client, "x?y#z%")

      assert_received {:rampsend_request,
                       %{url: "https://app.rampsend.com/api/v1/emails/x%3Fy%23z%25"}}
    end

    test "multi-parameter paths and empty values" do
      client = MockHTTP.client([{200, [], %{}}])
      {:ok, _} = Rampsend.Automations.Emails.get_variant(client, "f 1", "n/2", "b")

      assert_received {:rampsend_request,
                       %{
                         url:
                           "https://app.rampsend.com/api/v1/flows/f%201/messages/n%2F2/variants/b"
                       }}

      assert_raise ArgumentError, fn -> Rampsend.Emails.get(client, "") end
      assert_raise ArgumentError, fn -> Rampsend.Emails.get(client, nil) end
    end
  end

  describe "errors" do
    test "problem+json 422 maps to :validation with field errors" do
      body = %{
        "type" => "https://rampsend.com/docs/errors/validation_error",
        "title" => "Unprocessable",
        "status" => 422,
        "detail" => "subject is required",
        "instance" => "req_instance_1",
        "code" => "validation_error",
        "error" => "Invalid",
        "errors" => [%{"pointer" => "#/subject", "detail" => "Required"}]
      }

      client =
        MockHTTP.client([
          {422, [{"content-type", "application/problem+json"}], Jason.encode!(body)}
        ])

      assert {:error, %Error{} = e} = Rampsend.Emails.send(client, params())
      assert e.kind == :validation
      assert e.status == 422
      assert e.code == "validation_error"
      assert e.message == "subject is required"
      assert e.title == "Unprocessable"
      assert e.type == body["type"]
      assert e.request_id == "req_instance_1"
      assert [%{"pointer" => "#/subject"}] = e.errors
      assert e.body["code"] == "validation_error"
      assert Exception.message(e) =~ "subject is required"
      refute Exception.message(e) =~ "rs_test_"
      refute inspect(e) =~ "rs_test_test"
    end

    test "status to kind mapping, error fallback and X-Request-Id" do
      cases = [
        {401, "invalid_api_key", :authentication},
        {403, "missing_scope", :permission},
        {404, "not_found", :not_found},
        {409, "email_not_cancelable", :conflict},
        {400, "invalid_body", :validation},
        {413, "payload_too_large", :validation},
        {415, "unsupported_media_type", :validation},
        {402, "allowance_exhausted", :quota},
        {429, "daily_limit_reached", :quota},
        {429, "rate_limited", :rate_limit},
        {500, "internal_error", :server},
        {418, nil, :api}
      ]

      for {status, code, kind} <- cases do
        client =
          MockHTTP.client(
            [{status, [{"x-request-id", "req_1"}], %{"code" => code, "error" => "boom"}}],
            max_retries: 0
          )

        assert {:error, %Error{} = e} = Rampsend.Emails.get(client, "x")

        assert {e.kind, e.status, e.code, e.message, e.request_id} ==
                 {kind, status, code, "boom", "req_1"}
      end
    end

    test "non-JSON error bodies still map" do
      client = MockHTTP.client([{502, [], "<html>bad gateway</html>"}], max_retries: 0)

      assert {:error, %Error{kind: :server, status: 502, body: nil}} =
               Rampsend.Emails.get(client, "x")
    end

    test "409 confirm_required is a conflict with the token readable, never re-sent" do
      body = %{
        "code" => "confirm_required",
        "error" => "Confirm first",
        "action_required" => "Show the summary, then repeat with confirm_token.",
        "summary" => ["Reply to ada@example.com"],
        "warnings" => ["New address"],
        "counts" => %{"recipients" => 1},
        "confirm_token" => "ctok_1234567890",
        "expires_at" => "2026-12-18T16:10:00Z",
        "confirmed" => false
      }

      client = MockHTTP.client([{409, [], body}])

      assert {:error,
              %Error{kind: :conflict, status: 409, code: "confirm_required", confirmation: c} =
                err} = Rampsend.Threads.reply(client, "t1", %{text: "Hi"})

      assert Error.confirmation_required?(err)

      assert %Rampsend.ConfirmationRequired{
               confirm_token: "ctok_1234567890",
               summary: ["Reply to ada@example.com"]
             } = c

      assert c.warnings == ["New address"]
      assert c.counts == %{"recipients" => 1}
      assert c.expires_at == "2026-12-18T16:10:00Z"
      assert c.action_required =~ "confirm_token"
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "a 202 with a confirm_token on a non-202 operation is a confirm_required conflict" do
      client =
        MockHTTP.client([
          {202, [],
           %{
             "code" => "confirm_required",
             "error" => "Confirm",
             "confirm_token" => "ctok_abcdefghij"
           }}
        ])

      assert {:error,
              %Rampsend.Error{
                kind: :conflict,
                code: "confirm_required",
                status: 202,
                confirmation: %Rampsend.ConfirmationRequired{confirm_token: "ctok_abcdefghij"}
              }} = Rampsend.Webhooks.create(client, %{url: "https://example.com/h"})

      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "bang variants raise Rampsend.Error" do
      client = MockHTTP.client([{404, [], %{"code" => "not_found", "error" => "No such email"}}])
      assert_raise Error, ~r/No such email/, fn -> Rampsend.Emails.get!(client, "x") end
    end

    test "3xx answers are refused and not followed" do
      client = MockHTTP.client([{302, [{"location", "https://evil.example/steal"}], ""}])
      assert {:error, %Error{kind: :redirect, status: 302}} = Rampsend.Emails.get(client, "x")
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "transport errors" do
      client =
        MockHTTP.client(
          [{:error, :timeout}, {:error, :econnrefused}, {:error, :response_too_large}],
          max_retries: 0
        )

      assert {:error, %Error{kind: :timeout}} = Rampsend.Emails.get(client, "x")

      assert {:error, %Error{kind: :connection, reason: :econnrefused}} =
               Rampsend.Emails.get(client, "x")

      assert {:error, %Error{kind: :response_too_large}} = Rampsend.Emails.get(client, "x")
    end

    test "responses over the size cap are refused" do
      client =
        MockHTTP.client([{200, [], String.duplicate("a", 2_000)}], max_response_bytes: 1_000)

      assert {:error, %Error{kind: :response_too_large}} = Rampsend.Emails.get(client, "x")
    end
  end

  describe "retries" do
    test "429 rate_limited honours Retry-After and reuses the idempotency key" do
      client =
        MockHTTP.client([
          {429, [{"retry-after", "2"}], %{"code" => "rate_limited", "error" => "slow down"}},
          {200, [], @send_ok}
        ])

      assert {:ok, _} = Rampsend.Emails.send(client, params())
      assert_received {:rampsend_request, first}
      assert_received {:slept, 2000}
      assert_received {:rampsend_request, second}
      key = header(first, "idempotency-key")
      assert key =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
      assert header(second, "idempotency-key") == key
    end

    test "each logical call gets its own idempotency key" do
      client = MockHTTP.client([{200, [], @send_ok}, {200, [], @send_ok}])
      {:ok, _} = Rampsend.Emails.send(client, params())
      {:ok, _} = Rampsend.Emails.send(client, params())
      assert_received {:rampsend_request, a}
      assert_received {:rampsend_request, b}
      refute header(a, "idempotency-key") == header(b, "idempotency-key")
    end

    test "caller idempotency keys are validated and sent" do
      client = MockHTTP.client([{200, [], @send_ok}])
      {:ok, _} = Rampsend.Emails.send(client, params(), idempotency_key: "order-1234")
      assert_received {:rampsend_request, req}
      assert header(req, "idempotency-key") == "order-1234"

      for bad <- [
            "",
            "flow:abc",
            " lead",
            "trail ",
            "line\nbreak",
            "é",
            String.duplicate("a", 256),
            123
          ] do
        assert_raise ArgumentError, fn ->
          Rampsend.Emails.send(client, params(), idempotency_key: bad)
        end
      end

      assert_raise ArgumentError, fn ->
        Rampsend.Emails.get(client, "x", headers: [{"Idempotency-Key", "abc"}])
      end
    end

    test "quota codes are never retried" do
      for code <- ["daily_limit_reached", "plan_limit_reached", "trial_limit_reached"] do
        client =
          MockHTTP.client([{429, [{"retry-after", "1"}], %{"code" => code, "error" => "limit"}}])

        assert {:error, %Error{kind: :quota, code: ^code}} =
                 Rampsend.Emails.send(client, params())

        assert_received {:rampsend_request, _}
        refute_received {:rampsend_request, _}
        refute_received {:slept, _}
      end

      client = MockHTTP.client([{402, [], %{"code" => "allowance_exhausted", "error" => "used"}}])
      assert {:error, %Error{kind: :quota}} = Rampsend.Emails.send(client, params())
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "Retry-After over 60 seconds is not waited for" do
      client =
        MockHTTP.client([
          {429, [{"retry-after", "120"}], %{"code" => "rate_limited", "error" => "x"}}
        ])

      assert {:error, %Error{kind: :rate_limit, retry_after: 120}} =
               Rampsend.Emails.send(client, params())

      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "5xx is retried for retry-safe operations, up to max_retries" do
      client = MockHTTP.client([500, 500, 500])
      assert {:error, %Error{kind: :server, status: 500}} = Rampsend.Emails.get(client, "x")
      for _ <- 1..3, do: assert_received({:rampsend_request, _})
      refute_received {:rampsend_request, _}
      assert_received {:slept, ms1}
      assert_received {:slept, ms2}
      assert ms1 in 0..500
      assert ms2 in 0..1000
    end

    test "5xx and network errors are not retried when the operation is not retry-safe" do
      client = MockHTTP.client([500, {:error, :closed}])

      assert {:error, %Error{status: 500}} =
               Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})

      assert {:error, %Error{kind: :connection}} =
               Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})
    end

    # Security review: a key on an operation the API doesn't de-duplicate used
    # to make it "retry-safe", so a 500 / network error repeated the change.
    test "a caller idempotency key is refused on operations that don't take one" do
      client = MockHTTP.client([500, {200, [], %{"note" => %{"id" => "n1"}}}])

      assert_raise ArgumentError, ~r/does not take an idempotency key/, fn ->
        Rampsend.Threads.Notes.create(client, "t1", %{body: "x"}, idempotency_key: "k-1")
      end

      assert_raise ArgumentError, ~r/does not take an idempotency key/, fn ->
        Rampsend.Campaigns.send(client, "c1", idempotency_key: "k-2")
      end

      refute_received {:rampsend_request, _}
    end

    test "a caller idempotency key is sent, and reused, on operations that take one" do
      client = MockHTTP.client([500, {200, [], %{"data" => []}}])

      assert {:ok, _} =
               Rampsend.Emails.send(
                 client,
                 %{from: "a@b.c", to: "d@e.f", subject: "s", text: "t"},
                 idempotency_key: "order-1"
               )

      assert_received {:rampsend_request, r1}
      assert_received {:rampsend_request, r2}
      assert {"idempotency-key", "order-1"} in r1.headers
      assert {"idempotency-key", "order-1"} in r2.headers
    end

    test "503 and 409 idempotency_conflict are retried" do
      client =
        MockHTTP.client([
          {503, [], %{"code" => "service_unavailable", "error" => "x"}},
          {409, [], %{"code" => "idempotency_conflict", "error" => "busy"}},
          {200, [], %{"note" => %{}}}
        ])

      assert {:ok, _} = Rampsend.Threads.Notes.create(client, "t1", %{body: "x"})
    end

    test "network errors on retry-safe operations are retried" do
      client = MockHTTP.client([{:error, :econnreset}, {200, [], @email}])
      assert {:ok, %Rampsend.Schemas.Email{}} = Rampsend.Emails.get(client, "x")
    end

    test "max_retries: 0 turns retries off, per client or per call" do
      client = MockHTTP.client([500], max_retries: 0)
      assert {:error, _} = Rampsend.Emails.get(client, "x")
      client = MockHTTP.client([500])
      assert {:error, _} = Rampsend.Emails.get(client, "x", max_retries: 0)
      assert_received {:rampsend_request, _}
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "backoff is capped at 8 seconds" do
      for attempt <- 0..12, _ <- 1..20 do
        assert Rampsend.Request.backoff(attempt) in 0..8_000
      end
    end

    test "Retry-After as an HTTP date is unreadable: no retry" do
      future =
        :calendar.universal_time()
        |> :calendar.datetime_to_gregorian_seconds()
        |> Kernel.+(30)
        |> :calendar.gregorian_seconds_to_datetime()

      date =
        :httpd_util.rfc1123_date(:calendar.universal_time_to_local_time(future)) |> to_string()

      assert Rampsend.Request.retry_after(date) == :invalid
      assert Rampsend.Request.retry_after("nonsense") == :invalid
    end
  end

  describe "pagination" do
    test "streams over 3 pages and stops at a null cursor" do
      client =
        MockHTTP.client([
          {200, [], %{"data" => [@email, @email], "next_cursor" => "c2"}},
          {200, [], %{"data" => [@email], "next_cursor" => "c3"}},
          {200, [], %{"data" => [@email], "next_cursor" => nil}}
        ])

      items = client |> Rampsend.Emails.list_stream(limit: 2) |> Enum.to_list()
      assert length(items) == 4
      assert Enum.all?(items, &match?(%Rampsend.Schemas.Email{}, &1))

      assert_received {:rampsend_request, r1}
      assert_received {:rampsend_request, r2}
      assert_received {:rampsend_request, r3}
      refute URI.decode_query(URI.parse(r1.url).query) |> Map.has_key?("cursor")
      assert URI.decode_query(URI.parse(r2.url).query)["cursor"] == "c2"
      assert URI.decode_query(URI.parse(r3.url).query)["cursor"] == "c3"
    end

    test "is lazy" do
      client = MockHTTP.client([{200, [], %{"data" => [@email, @email], "next_cursor" => "c2"}}])
      assert [_] = client |> Rampsend.Emails.list_stream() |> Enum.take(1)
    end

    test "a repeated cursor stops with an error" do
      client =
        MockHTTP.client([
          {200, [], %{"data" => [@email], "next_cursor" => "same"}},
          {200, [], %{"data" => [@email], "next_cursor" => "same"}}
        ])

      assert_raise Error, ~r/already returned/, fn ->
        client |> Rampsend.Emails.list_stream() |> Enum.to_list()
      end
    end

    test "errors raise from the stream" do
      client = MockHTTP.client([{401, [], %{"code" => "invalid_api_key", "error" => "bad key"}}])
      assert_raise Error, fn -> client |> Rampsend.Emails.list_stream() |> Enum.to_list() end
    end

    test "Rampsend.Pagination.stream/2 works with any page function" do
      pages = %{nil => {["a", "b"], "x"}, "x" => {["c"], nil}}

      stream =
        Rampsend.Pagination.stream(fn cursor ->
          {data, next} = pages[cursor]
          {:ok, %Rampsend.Page{data: data, next_cursor: next, has_more: next != nil}}
        end)

      assert Enum.to_list(stream) == ["a", "b", "c"]
    end
  end
end
