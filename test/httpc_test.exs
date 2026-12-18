defmodule Rampsend.HttpcTest do
  use ExUnit.Case, async: false

  alias Rampsend.Test.TCPServer

  @key "rs_test_e2e_0123456789abcdefWXYZ"

  defp respond(status, headers, body) do
    head = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    "HTTP/1.1 #{status} X\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n#{head}\r\n#{body}"
  end

  test "real request over loopback http: headers, body, decoding" do
    {port, _} =
      TCPServer.start(fn _raw ->
        respond(
          200,
          [{"content-type", "application/json"}],
          ~s({"id":"e1","kind":"transactional","category":"transactional","to":"a@b.c","from":"x@y.z","status":"sent","created_at":"2026-12-18T00:00:00Z"})
        )
      end)

    client = Rampsend.Client.new(api_key: @key, base_url: "http://127.0.0.1:#{port}/api/v1")

    assert {:ok, %Rampsend.Schemas.Email{id: "e1", status: "sent"}} =
             Rampsend.Emails.get(client, "a/b")

    assert_receive {:server_request, _, raw}
    assert raw =~ "GET /api/v1/emails/a%2Fb HTTP/1.1"
    assert raw =~ ~r/authorization: Bearer #{@key}/i
    assert raw =~ ~r/user-agent: rampsend-elixir\/0.1.0/i
    refute raw =~ ~r/cookie/i
  end

  test "POST bodies are sent as JSON with an idempotency key" do
    {port, _} =
      TCPServer.start(fn _raw ->
        respond(200, [{"content-type", "application/json"}], ~s({"data":[]}))
      end)

    client = Rampsend.Client.new(api_key: @key, base_url: "http://localhost:#{port}/api/v1")

    assert {:ok, %Rampsend.Schemas.SendEmailResponse{data: []}} =
             Rampsend.Emails.send(client, %{from: "a@b.c", to: "d@e.f", subject: "s", text: "t"})

    assert_receive {:server_request, _, raw}
    assert raw =~ "POST /api/v1/emails HTTP/1.1"
    assert raw =~ ~r/content-type: application\/json/i
    assert raw =~ ~r/idempotency-key: [0-9a-f-]{36}/i
    assert raw =~ ~s("subject":"s")
  end

  test "redirects are never followed, so the key never reaches another host" do
    {other_port, _} = TCPServer.start(fn _raw -> respond(200, [], "{}") end)

    {port, _} =
      TCPServer.start(fn _raw ->
        respond(307, [{"location", "http://127.0.0.1:#{other_port}/steal"}], "")
      end)

    client =
      Rampsend.Client.new(
        api_key: @key,
        base_url: "http://127.0.0.1:#{port}/api/v1",
        max_retries: 2
      )

    assert {:error, %Rampsend.Error{kind: :redirect, status: 307}} =
             Rampsend.Emails.get(client, "x")

    assert_receive {:server_request, _, _}
    refute_receive {:server_request, _, _}, 300
  end

  test "large 200 bodies are cut off at the cap while streaming" do
    big = String.duplicate("x", 300_000)

    {port, _} =
      TCPServer.start(fn _raw -> respond(200, [{"content-type", "application/json"}], big) end)

    client =
      Rampsend.Client.new(
        api_key: @key,
        base_url: "http://127.0.0.1:#{port}",
        max_response_bytes: 50_000,
        max_retries: 0
      )

    assert {:error, %Rampsend.Error{kind: :response_too_large}} = Rampsend.Emails.get(client, "x")
  end

  test "large error bodies are refused too (checked once :httpc hands them over)" do
    big = Jason.encode!(%{"code" => "internal_error", "detail" => String.duplicate("x", 300_000)})

    {port, _} =
      TCPServer.start(fn _raw -> respond(500, [{"content-type", "application/json"}], big) end)

    client =
      Rampsend.Client.new(
        api_key: @key,
        base_url: "http://127.0.0.1:#{port}",
        max_response_bytes: 50_000,
        max_retries: 0
      )

    assert {:error, %Rampsend.Error{kind: :response_too_large, code: "invalid_response"}} =
             Rampsend.Emails.get(client, "x")
  end

  test "connection refused maps to :connection" do
    {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)

    client =
      Rampsend.Client.new(api_key: @key, base_url: "http://127.0.0.1:#{port}", max_retries: 0)

    assert {:error, %Rampsend.Error{kind: kind}} = Rampsend.Emails.get(client, "x")
    assert kind in [:connection, :timeout]
  end

  test "timeouts map to :timeout" do
    {port, _} =
      TCPServer.start(fn _raw ->
        Process.sleep(1_500)
        respond(200, [], "{}")
      end)

    client =
      Rampsend.Client.new(
        api_key: @key,
        base_url: "http://127.0.0.1:#{port}",
        timeout: 200,
        max_retries: 0
      )

    assert {:error, %Rampsend.Error{kind: :timeout}} = Rampsend.Emails.get(client, "x")
  end

  test "TLS options always verify the peer" do
    opts = Rampsend.HTTP.Httpc.ca_opts([])
    assert opts[:cacerts] || opts[:cacertfile]
    assert Rampsend.HTTP.Httpc.ca_opts(cacertfile: "/x.pem") == [cacertfile: ~c"/x.pem"]
  end
end
