# Sends one email.
#
#   RAMPSEND_API_KEY=rs_test_… mix run examples/send-email.exs ada@example.com
#
# The key is read from the environment; never put a real key in code.

to = List.first(System.argv()) || raise "usage: mix run examples/send-email.exs <to>"

client = Rampsend.Client.new()

case Rampsend.Emails.send(client, %{
       from: "Acme <hello@acme.com>",
       to: to,
       subject: "Welcome to Acme",
       html: "<p>Thanks for signing up.</p>",
       text: "Thanks for signing up."
     }) do
  {:ok, result} ->
    IO.puts("Queued: #{inspect(result)}")

  {:error, %Rampsend.Error{kind: kind, code: code} = error} when kind in [:quota, :permission] ->
    # A limit or a refusal is a final answer: tell a person, don't retry or reroute.
    IO.puts(:stderr, "Not sent (#{code}): #{Exception.message(error)}")

  {:error, error} ->
    IO.puts(:stderr, "Failed: #{Exception.message(error)}")
end
