defmodule Rampsend.Round3Test do
  use ExUnit.Case, async: true

  alias Rampsend.Test.MockHTTP
  alias Rampsend.{ConfirmationPending, Error}

  defp header(req, name) do
    case List.keyfind(req.headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  @preview %{
    "action_required" => "Show the summary, then repeat with confirm_token.",
    "summary" => ["Send “Winter sale” to 1,204 people now"],
    "warnings" => ["32 people are suppressed"],
    "counts" => %{"recipients" => 1204},
    "confirm_token" => "ctok_send_0123456789",
    "expires_at" => "2026-12-18T16:10:00Z",
    "confirmed" => false,
    "preview" => %{"id" => "c1", "subject" => "Winter sale", "recipients" => 1204}
  }

  describe "two-step (202)" do
    test "the first call returns a pending confirmation and sends nothing more" do
      client = MockHTTP.client([{202, [{"x-request-id", "req_1"}], @preview}])

      assert {:ok, %ConfirmationPending{} = pending} = Rampsend.Campaigns.send(client, "c1")
      assert ConfirmationPending.pending?(pending)
      assert pending.confirm_token == "ctok_send_0123456789"
      assert pending.summary == ["Send “Winter sale” to 1,204 people now"]
      assert pending.warnings == ["32 people are suppressed"]
      assert pending.counts == %{"recipients" => 1204}
      assert pending.expires_at == "2026-12-18T16:10:00Z"
      assert pending.action_required =~ "confirm_token"
      assert pending.preview["recipients"] == 1204
      assert pending.status == 202
      assert pending.request_id == "req_1"

      assert_received {:rampsend_request, req}
      assert req.url == "https://app.rampsend.com/api/v1/campaigns/c1/send"
      refute_received {:rampsend_request, _}
    end

    test "the bang variant returns the pending confirmation (it is not an error)" do
      client = MockHTTP.client([{202, [], @preview}])
      assert %ConfirmationPending{} = Rampsend.Campaigns.send!(client, "c1")
    end

    test "the second call carries confirm_token in the body" do
      client = MockHTTP.client([{200, [], %{"id" => "c1", "status" => "sending"}}])

      assert {:ok, result} =
               Rampsend.Campaigns.send(client, "c1",
                 body: %{confirm_token: "ctok_send_0123456789"}
               )

      refute ConfirmationPending.pending?(result)
      assert_received {:rampsend_request, req}
      assert Jason.decode!(req.body) == %{"confirm_token" => "ctok_send_0123456789"}
    end

    test "a DELETE two-step op takes confirm_token as a query option" do
      client =
        MockHTTP.client([
          {202, [], Map.delete(@preview, "preview")},
          {200, [], %{"deleted" => true}}
        ])

      assert {:ok, %ConfirmationPending{confirm_token: token}} =
               Rampsend.Campaigns.remove(client, "c1")

      assert_received {:rampsend_request, first}
      assert first.method == :delete
      assert first.url == "https://app.rampsend.com/api/v1/campaigns/c1"

      assert {:ok, %{"deleted" => true}} =
               Rampsend.Campaigns.remove(client, "c1", confirm_token: token)

      assert_received {:rampsend_request, second}
      assert second.url == "https://app.rampsend.com/api/v1/campaigns/c1?confirm_token=" <> token
    end

    test "a 202 without a confirm_token is a plain result" do
      client = MockHTTP.client([{202, [], %{"id" => "m1", "status" => "running"}}])

      assert {:ok, result} = Rampsend.Migrations.start(client, "m1", %{})
      refute ConfirmationPending.pending?(result)
    end

    test "a 409 confirm_required is a conflict-kind error with its token" do
      body = %{
        "code" => "confirm_required",
        "error" => "Confirm first",
        "confirm_token" => "ctok_del_0123456789",
        "summary" => ["Delete template “Welcome”"]
      }

      client = MockHTTP.client([{409, [], body}])

      assert {:error, %Error{kind: :conflict, code: "confirm_required"} = err} =
               Rampsend.Templates.remove(client, "t1")

      assert Error.confirmation_required?(err)
      assert err.confirmation.confirm_token == "ctok_del_0123456789"
      assert err.confirmation.summary == ["Delete template “Welcome”"]
      assert_received {:rampsend_request, _}
      refute_received {:rampsend_request, _}
    end

    test "other conflicts are not confirmations" do
      client = MockHTTP.client([{409, [], %{"code" => "already_exists", "error" => "Taken"}}])

      assert {:error, %Error{kind: :conflict} = err} =
               Rampsend.Folders.create(client, %{name: "x", kind: "template"})

      refute Error.confirmation_required?(err)
    end
  end

  describe "text responses (CSV)" do
    test "ask for CSV and return the body as a string" do
      csv = "email,result\nada@example.com,created\n"
      client = MockHTTP.client([{200, [{"content-type", "text/csv"}], csv}])

      assert {:ok, ^csv} = Rampsend.Imports.get_results_csv(client, "i1")
      assert_received {:rampsend_request, req}
      assert header(req, "accept") =~ "text/csv"
      assert req.url == "https://app.rampsend.com/api/v1/imports/i1/results.csv"
    end

    test "errors are still parsed as JSON problems" do
      client = MockHTTP.client([{404, [], %{"code" => "not_found", "error" => "No such import"}}])

      assert {:error, %Error{kind: :not_found, code: "not_found", message: "No such import"}} =
               Rampsend.Migrations.get_issues_csv(client, "m1")
    end

    test "the response size cap applies" do
      big = String.duplicate("a,b\n", 1_000)
      client = MockHTTP.client([{200, [], big}], max_response_bytes: 1_000)

      assert {:error, %Error{kind: :response_too_large}} =
               Rampsend.Imports.get_results_csv(client, "i1")
    end

    test "the id is one encoded segment" do
      client = MockHTTP.client([{200, [], "x"}])
      assert {:ok, "x"} = Rampsend.Imports.get_results_csv(client, "../a/b?c")
      assert_received {:rampsend_request, req}

      assert req.url ==
               "https://app.rampsend.com/api/v1/imports/..%2Fa%2Fb%3Fc/results.csv"
    end
  end

  describe "long poll" do
    defp wait_timeout(opts) do
      client = MockHTTP.client([{200, [], %{"messages" => []}}], timeout: 30_000)
      assert {:ok, _} = Rampsend.Inboxes.wait_for_messages(client, "in1", opts)
      assert_received {:rampsend_request, req}
      req
    end

    test "default wait + 15 s" do
      req = wait_timeout([])
      assert req.timeout == 40_000
      refute req.url =~ "timeout="
    end

    test "the asked wait + 15 s, clamped to the maximum" do
      req = wait_timeout(wait_seconds: 45)
      assert req.timeout == 60_000
      assert req.url =~ "?timeout=45"
      assert wait_timeout(wait_seconds: 500).timeout == 65_000
    end

    test "a per-call timeout wins" do
      assert wait_timeout(wait_seconds: 45, timeout: 5_000).timeout == 5_000
    end
  end

  describe "pagination with after cursors on new lists" do
    test "templates.list_stream passes next_cursor back as after" do
      client =
        MockHTTP.client([
          {200, [], %{"data" => [%{"id" => "t1"}], "next_cursor" => "cur_2"}},
          {200, [], %{"data" => [%{"id" => "t2"}], "next_cursor" => nil}}
        ])

      ids = client |> Rampsend.Templates.list_stream(limit: 1) |> Enum.map(& &1["id"])
      assert ids == ["t1", "t2"]

      assert_received {:rampsend_request, first}
      assert first.url == "https://app.rampsend.com/api/v1/templates?limit=1"
      assert_received {:rampsend_request, second}
      assert second.url =~ "after=cur_2"
    end
  end

  describe "parameter names taken by request options" do
    test "stores.products.list query is :search; :query stays extra parameters" do
      client = MockHTTP.client([{200, [], %{"data" => []}}])

      assert {:ok, _} =
               Rampsend.Stores.Products.list(client, "s1", search: "mug", query: %{x: "1"})

      assert_received {:rampsend_request, req}
      assert req.url == "https://app.rampsend.com/api/v1/stores/s1/products?query=mug&x=1"
    end
  end

  test "no apiKeys resource" do
    refute Code.ensure_loaded?(Rampsend.ApiKeys)
    refute Enum.any?(Rampsend.Operations.all(), &String.starts_with?(&1.name, "apiKeys"))
  end
end
