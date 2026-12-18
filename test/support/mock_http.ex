defmodule Rampsend.Test.MockHTTP do
  @moduledoc false
  # In-test adapter: answers from a scripted list and reports every request to
  # the test process as {:rampsend_request, req}.
  @behaviour Rampsend.HTTP

  def client(responses, opts \\ []) do
    {:ok, agent} = Agent.start_link(fn -> responses end)
    test_pid = self()

    Rampsend.Client.new(
      Keyword.merge(
        [
          api_key: "rs_test_test_0123456789abcdWXYZ",
          http: {__MODULE__, agent: agent, pid: test_pid},
          sleep: fn ms -> send(test_pid, {:slept, ms}) end
        ],
        opts
      )
    )
  end

  @impl true
  def request(req, opts) do
    send(opts[:pid], {:rampsend_request, req})

    next =
      Agent.get_and_update(opts[:agent], fn
        [] -> {:exhausted, []}
        [h | t] -> {h, t}
      end)

    case next do
      :exhausted ->
        raise "mock: no more scripted responses"

      {:error, reason} ->
        {:error, reason}

      fun when is_function(fun, 1) ->
        fun.(req)

      {status, headers, body} when is_map(body) or is_list(body) ->
        {:ok,
         %{
           status: status,
           headers: [{"content-type", "application/json"} | headers],
           body: Jason.encode!(body)
         }}

      {status, headers, body} ->
        {:ok, %{status: status, headers: headers, body: body}}

      status when is_integer(status) ->
        {:ok, %{status: status, headers: [], body: ""}}
    end
  end
end

defmodule Rampsend.Test.TCPServer do
  @moduledoc false
  # A tiny HTTP/1.1 server on 127.0.0.1 for end-to-end tests of the default
  # adapter. Each connection gets `responder.(raw_request)` back.

  def start(responder) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    test_pid = self()
    pid = spawn_link(fn -> accept_loop(listen, responder, test_pid) end)
    :ok = :gen_tcp.controlling_process(listen, pid)
    {port, pid}
  end

  defp accept_loop(listen, responder, test_pid) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        raw = read_request(sock, "")
        send(test_pid, {:server_request, self(), raw})
        response = responder.(raw)
        _ = :gen_tcp.send(sock, response)
        :gen_tcp.close(sock)
        accept_loop(listen, responder, test_pid)

      {:error, _} ->
        :ok
    end
  end

  defp read_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        head = binary_part(acc, 0, pos)
        body_so_far = byte_size(acc) - pos - 4

        len =
          case Regex.run(~r/content-length:\s*(\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        if body_so_far >= len, do: acc, else: read_more(sock, acc)

      :nomatch ->
        read_more(sock, acc)
    end
  end

  defp read_more(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> read_request(sock, acc <> data)
      {:error, _} -> acc
    end
  end
end
