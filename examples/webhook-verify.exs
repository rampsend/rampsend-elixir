# Verifies a webhook request. Runs offline: it signs a sample event with a
# made-up secret, then checks it the way your endpoint would.
#
#   mix run examples/webhook-verify.exs
#
# In your app, pass the RAW request body (bytes exactly as received, before any
# JSON parsing), the request headers and your endpoint's `whsec_…` secret, read
# from the environment (for example RAMPSEND_WEBHOOK_SECRET).

secret =
  System.get_env("RAMPSEND_WEBHOOK_SECRET") ||
    "whsec_" <> Base.encode64("example-secret-0123456789abcdef")

raw_body =
  ~s({"type":"email.delivered","created_at":"2026-12-18T10:00:00Z","data":{"email_id":"em_1"}})

id = "msg_example_1"
timestamp = Integer.to_string(System.system_time(:second))

key = secret |> String.replace_prefix("whsec_", "") |> Base.decode64!()

signature =
  :crypto.mac(:hmac, :sha256, key, [id, ".", timestamp, ".", raw_body]) |> Base.encode64()

headers = [
  {"webhook-id", id},
  {"webhook-timestamp", timestamp},
  {"webhook-signature", "v1," <> signature}
]

case Rampsend.Webhooks.verify(raw_body, headers, secret) do
  {:ok, %{"type" => type}} -> IO.puts("Verified #{type} (#{id}); use the id to drop duplicates")
  {:error, %Rampsend.WebhookVerificationError{reason: reason}} -> IO.puts("Refused: #{reason}")
end

# A parsed body is refused: re-encoding JSON changes the bytes.
{:error, %Rampsend.WebhookVerificationError{reason: :invalid_payload}} =
  Rampsend.Webhooks.verify(%{"type" => "email.delivered"}, headers, secret)
