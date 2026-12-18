# Sends up to 100 different emails in one request.
#
#   RAMPSEND_API_KEY=rs_test_… mix run examples/batch.exs
#
# An idempotency key makes the whole batch safe to repeat (the API keeps it 24 hours).

client = Rampsend.Client.new()

emails =
  for {name, address} <- [{"Ada", "ada@example.com"}, {"Grace", "grace@example.com"}] do
    %{
      from: "Acme <hello@acme.com>",
      to: address,
      subject: "Your weekly summary",
      text: "Hi #{name}, here is what happened this week."
    }
  end

case Rampsend.Emails.Batch.send(client, emails,
       idempotency_key: "weekly-summary-2026-51",
       # "permissive" sends the valid items and reports the others in `errors`.
       batch_validation: "strict"
     ) do
  {:ok, %{"data" => data} = result} ->
    IO.puts("Accepted #{length(data)} emails")
    for e <- Map.get(result, "errors", []), do: IO.puts(:stderr, "Refused: #{inspect(e)}")

  {:ok, other} ->
    IO.inspect(other, label: "Answer")

  {:error, error} ->
    IO.puts(:stderr, "Failed: #{Exception.message(error)}")
end
