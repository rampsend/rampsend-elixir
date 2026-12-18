# Rampsend for Elixir

The official Elixir client for the [Rampsend](https://www.rampsend.com) API: transactional
and marketing email, profiles, lists, segments, automations, inboxes, webhooks, domains and
analytics.

* Every API operation as a function, with typed models for the API's main objects.
* Safe by default: https only, no redirects, retries only where they can't send twice,
  automatic idempotency keys, two-step confirmations left to a person.
* One runtime dependency (`jason`); HTTP through OTP's built-in client, or bring your own.

Requires Elixir 1.14 or later (OTP 24+). Generated from API version `2026-12-07`
(`Rampsend.api_version/0`).

## Install

Add it to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:rampsend, "~> 0.1"}
  ]
end
```

## Quick start

```elixir
client = Rampsend.Client.new()   # reads RAMPSEND_API_KEY

{:ok, result} =
  Rampsend.Emails.send(client, %{
    from: "Acme <hello@acme.com>",
    to: "ada@example.com",
    subject: "Welcome to Acme",
    html: "<p>Hi Ada, thanks for signing up.</p>"
  })

result.data
#=> [%Rampsend.Schemas.SendResult{id: "6f1c…", to: "ada@example.com", status: "queued"}]
```

## Authentication

Create an API key in Rampsend (Developers → API keys). Keys look like `rs_live_…`.
`Rampsend.Client.new/1` takes it from `:api_key`, else from the `RAMPSEND_API_KEY`
environment variable:

```elixir
client = Rampsend.Client.new(api_key: System.fetch_env!("RAMPSEND_API_KEY"))
```

Keep the key on your servers. Never ship it in browser, mobile or desktop code, and never
commit it.

All options:

```elixir
Rampsend.Client.new(
  api_key: "rs_live_…",                          # default: RAMPSEND_API_KEY
  base_url: "https://app.rampsend.com/api/v1",   # default: RAMPSEND_BASE_URL, else this; https only
  timeout: 30_000,                               # receive timeout per attempt, ms
  connect_timeout: 10_000,
  max_retries: 2,                                # 0..5
  headers: %{"X-Team" => "growth"},              # extra headers on every call
  max_response_bytes: 32 * 1024 * 1024,
  http: Rampsend.HTTP.Httpc                      # or {MyAdapter, opts}
)
```

A client is plain immutable data: build it once and share it between processes.

The default adapter uses OTP's `:httpc` in its own profile with cookies off. CA certificates come
from the operating system (OTP 25+), else from the usual system bundle paths; pass
`http: {Rampsend.HTTP.Httpc, cacertfile: "/path/to/ca.pem"}` to choose one. To use Req, Finch
or a proxy, implement the `Rampsend.HTTP` behaviour (one `request/2` callback; an example is in
its docs). The JSON library defaults to Jason; `config :rampsend, json_library: MyJSON` swaps it
for any module with `encode/1` and `decode/1`.

## Sending

Bodies can be plain maps (atom or string keys) or the typed request structs, such as
`%Rampsend.Schemas.SendEmailRequest{}`. Field names are the API's own, in snake_case
(`reply_to`, `scheduled_at`), exactly as the API reference shows them.

```elixir
{:ok, email} = Rampsend.Emails.get(client, email_id)
{:ok, page}  = Rampsend.Emails.list(client, status: "bounced", limit: 50, tag: %{"plan" => "pro"})
{:ok, _}     = Rampsend.Emails.cancel(client, email_id)
{:ok, _}     = Rampsend.Emails.cancel_scheduled(client, %{batch_id: batch_id})
```

**Batch** - up to 100 different emails in one request:

```elixir
{:ok, %{"data" => results}} =
  Rampsend.Emails.Batch.send(client, [email_1, email_2], batch_validation: "permissive")
```

With `batch_validation: "strict"` (the default) one invalid item refuses the whole batch; with
`"permissive"` the valid items go out and the others come back in `errors`.

**Attachments** - small files inline (base64, counted toward the 4,000,000-byte body), a public
https URL in `path`, or larger files (up to 25 MB) through an upload:

```elixir
{:ok, upload} =
  Rampsend.Emails.Attachments.create(client, %{
    filename: "invoice.pdf", content_type: "application/pdf", size: byte_size(pdf)
  })

# PUT the bytes to upload["upload_url"] with exactly upload["upload_headers"], then:
Rampsend.Emails.send(client, %{params | attachments: [%{attachment_id: upload["id"]}]})
```

**Scheduling** - `scheduled_at` (RFC 3339 with an offset) holds an email until then;
`Rampsend.Emails.update/4` moves it while it is still scheduled:

```elixir
Rampsend.Emails.send(client, Map.put(params, :scheduled_at, "2026-12-24T09:00:00+01:00"))
Rampsend.Emails.update(client, email_id, %{scheduled_at: "2026-12-24T10:00:00+01:00"})
```

**Idempotency** - calls that create or send (such as `Rampsend.Emails.send/3`) get a random
idempotency key when you don't pass one, reused on every retry of that call, so an email is
never sent or charged twice because of a retry. Pass your own key to make a call safe to repeat
across restarts or processes (the API keeps keys for 24 hours):

```elixir
Rampsend.Emails.send(client, params, idempotency_key: "welcome-" <> user.id)
```

Keys are 1–255 printable ASCII characters, without leading or trailing spaces, and can't start
with `flow:`; anything else raises `ArgumentError` before a request is made. Only operations
marked "idempotency key" in [RESOURCES.md](RESOURCES.md) take one: passing `idempotency_key:` to
any other raises `ArgumentError`, because the API wouldn't de-duplicate it and a retried call
could then repeat a change. Request bodies
over 4,000,000 bytes are refused before sending (`code: "payload_too_large"`).

### How the API maps to functions

Each operation is a function in a module named after its resource, for example
`Rampsend.Profiles.upsert/3`, `Rampsend.Lists.Profiles.remove/4` or
`Rampsend.Webhooks.Deliveries.replay/4`:

```elixir
Rampsend.Resource.function(client, path_param_1, ..., body, opts \\ [])
```

* Path parameters are positional strings, in path order. Each one is percent-encoded as a single
  path segment (`"a/b"` becomes `a%2Fb`); empty values are refused.
* `body` appears when the operation requires one (optional bodies go in `opts[:body]`).
* `opts` holds query parameters (`status: "sent"`, `limit: 50`; lists repeat the name,
  `tag: %{"plan" => "pro"}` becomes `tag[plan]=pro`), the operation's header options
  (`:batch_validation`, `:if_match`) and the request options `:headers`, `:timeout` (ms),
  `:max_retries` (0..5), `:query` (extra query parameters) and, where the operation takes one,
  `:idempotency_key`. Unknown options
  raise `ArgumentError`, so typos don't pass silently.

Every function returns `{:ok, result}` or `{:error, %Rampsend.Error{}}` and has a `!` variant that
returns the result directly and raises the error.

## Errors

```elixir
case Rampsend.Emails.send(client, params) do
  {:ok, result} ->
    result

  {:error, %Rampsend.Error{kind: :validation, errors: errors}} ->
    # errors: [%{"pointer" => "#/subject", "detail" => "Required"}]
    {:invalid, errors}

  {:error, %Rampsend.Error{kind: :quota, code: code}} ->
    # e.g. "daily_limit_reached": a limit is used up; tell a person, don't retry
    {:limit, code}

  {:error, %Rampsend.Error{} = error} ->
    Logger.warning("Rampsend: " <> Exception.message(error))
    :error
end
```

`Rampsend.Error` fields: `kind`, `status`, `code`, `message`, `request_id` (quote it to support),
`errors` (field problems with JSON pointers), `retry_after` (seconds), plus `title`, `type`,
`body` (the parsed problem) and `reason` (the transport reason). `code` is the API's stable code
(`Rampsend.Manifest.error_codes/0` lists them) or, for failures on your side of the wire,
`"network_error"`, `"timeout"`, `"unexpected_redirect"` (a 3xx, never followed or retried) or
`"invalid_response"`. Messages never quote the response body, and `inspect/2` never shows a
`confirm_token`.

| kind | when |
|---|---|
| `:authentication` | 401 |
| `:permission` | 403 |
| `:not_found` | 404 |
| `:conflict` | 409 (a 409 `confirm_required` carries `confirmation`, see Two-step changes) |
| `:validation` | 400, 413, 415, 422 (and bodies refused before sending) |
| `:quota` | 402, and 429 answers for a used-up limit |
| `:rate_limit` | 429 `rate_limited` / `recipient_rate_limited` |
| `:server` | 5xx |
| `:connection`, `:timeout` | no answer |
| `:redirect`, `:response_too_large`, `:pagination`, `:api` | unexpected answers |

A refusal, a used-up limit or a held send is a final answer: show it to a person rather than
working around it.

## Retries

Failed calls are retried at most twice by default (`max_retries:` 0..5, per client or per call),
with exponential backoff (0.5 s base, 8 s cap, full jitter) or the server's `Retry-After`. Only
these are retried:

* `rate_limited`, `recipient_rate_limited` (429), `service_unavailable` (503) and
  `idempotency_conflict` (409), when `Retry-After` is absent or a whole number of seconds up to
  60 (a longer wait comes back to you as the error);
* `internal_error`, other 5xx answers (a 503 without a code too), network errors and timeouts
  only when the call is safe to repeat: a GET, PUT or DELETE, or a call that carries an
  idempotency key.

A `Retry-After` the SDK can't read (an HTTP date, a negative or huge number, anything but whole
seconds) means no retry. Redirects (3xx) and answers over the size limit are never retried.

Quota and policy answers (`daily_limit_reached`, `plan_limit_reached`, `trial_limit_reached`,
`scheduled_limit_reached`, `agent_subscribe_limit`, `upload_limit_reached`,
`fetch_limit_reached`, `allowance_exhausted`, …) and every other 4xx are never retried.

## Pagination

Paginated lists return a `%Rampsend.Page{}`: `data`, `has_more`, and `next_cursor` for cursor
lists or `page` for page-numbered ones (`Rampsend.Profiles.list/2`). Each has a `*_stream`
function that walks every page lazily:

```elixir
client
|> Rampsend.Emails.list_stream(status: "bounced", limit: 100)
|> Stream.map(& &1.to)
|> Enum.take(1_000)
```

Cursor lists pass `next_cursor` back (as `cursor:`, or the list's own option such as `after:`
for segment members) until it is `nil`; page lists ask for page 1, 2, 3, … while `has_more`.
Streams fetch pages only as they are consumed, raise `Rampsend.Error` on failure, stop with an
error on a cursor the API already returned, and stop after 10,000 pages.

## Webhooks

Rampsend signs webhook requests with [Standard Webhooks](https://www.standardwebhooks.com)
headers (`webhook-id`, `webhook-timestamp`, `webhook-signature`). Verification is local: no
request is made.

```elixir
secret = System.fetch_env!("RAMPSEND_WEBHOOK_SECRET") # "whsec_…"

case Rampsend.Webhooks.verify(raw_body, conn.req_headers, secret) do
  {:ok, %{"type" => type, "data" => data}} -> handle(type, data)
  {:error, %Rampsend.WebhookVerificationError{reason: _}} -> send_resp(conn, 400, "")
end
```

Verify the **raw body exactly as received**, as a binary. Parsing the JSON and encoding it
again changes the bytes, so a parsed map is refused (`reason: :invalid_payload`). With Plug,
keep the raw body with a body reader:

```elixir
defmodule MyAppWeb.CacheBodyReader do
  def read_body(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, opts)
    {:ok, body, Plug.Conn.assign(conn, :raw_body, body)}
  end
end

plug Plug.Parsers,
  parsers: [:json],
  pass: ["application/json"],
  body_reader: {MyAppWeb.CacheBodyReader, :read_body, []},
  json_decoder: Jason
```

The check uses a constant-time comparison, accepts several signatures while a secret rotates,
refuses timestamps more than 5 minutes off in either direction (`tolerance:` 1 to 3600 seconds)
and payloads over 1 MB (`max_body_bytes:`, at most 64 MB). Secrets must decode to at least 16
bytes, and at most 20 signatures are read from one header. A redelivered event keeps its `webhook-id`: use it to
drop duplicates. `Rampsend.Webhooks.valid?/4` returns a boolean instead.

## Two-step changes

Some changes (sending a campaign, publishing, deleting, changing many records) need a person's
agreement. The API asks for it in one of two ways, and the SDK never confirms either by itself.

**Big actions** (marked "two-step (202 pending)" in [RESOURCES.md](RESOURCES.md), the manifest's
`confirm_status: 202`) may answer HTTP 202 to the
first call (whether they do depends on the caller: campaign send / cancel / remove act at once
for API keys and ask only connected apps). That is a success that changed nothing yet, so the function returns
`{:ok, %Rampsend.ConfirmationPending{}}` (its typespec says so) with `summary`, `warnings`,
`counts`, `confirm_token`, `expires_at`, `action_required` and, for sends, `preview`:

```elixir
{:ok, campaign} =
  Rampsend.Campaigns.create(client, %{
    name: "Winter sale",
    subject: "20% off this week",
    template_id: template_id,
    audience: %{lists: [list_id]}
  })

case Rampsend.Campaigns.send(client, campaign["id"]) do
  {:ok, %Rampsend.ConfirmationPending{} = pending} ->
    # Nothing was sent. Show pending.summary and pending.warnings to a person.
    ask_a_person(pending)

  {:ok, result} ->
    result
end

# Later, only after the person said yes:
Rampsend.Campaigns.send(client, campaign_id, body: %{confirm_token: pending.confirm_token})
```

Operations without a body (DELETE) take the token as an option:
`Rampsend.Campaigns.remove(client, id, confirm_token: token)`.
`Rampsend.ConfirmationPending.pending?/1` tells a pending result from a finished one.
A 202 answer **held for a person's approval** (`held: true`) is returned the same way, with
`held: true`, `approval_id` and `review_url` (and maybe no `confirm_token`): nothing was sent
yet; a person approves it in the dashboard.

**Smaller destructive calls** (marked "two-step (409 confirm_required)", `confirm_status: 409`;
their typespecs keep the plain result type) made through an OAuth connection may answer 409
`confirm_required`. That is an error of kind `:conflict` whose `confirmation` is a
`%Rampsend.ConfirmationRequired{}` with the same fields:

```elixir
{:error, %Rampsend.Error{kind: :conflict, code: "confirm_required", confirmation: c}}
Rampsend.Error.confirmation_required?(error) #=> true
```

Any other 2xx answer that carries a `confirm_token` (not marked `confirmed: true`) or
`held: true` is never taken as done: on a 202 operation it is a `ConfirmationPending`, on any
other operation the same `confirm_required` conflict error.

Either token works once and expires after 10 minutes, and is bound to the same request: repeat
the call unchanged plus `confirm_token`.

## Templates, CSV downloads and long polls

```elixir
{:ok, template} =
  Rampsend.Templates.create(client, %{
    name: "Welcome",
    subject: "Welcome, {{ first_name | default: \"there\" }}",
    html: "<p>Thanks for joining.</p>"
  })

{:ok, page} = Rampsend.Templates.list(client, limit: 50)   # cursor list: pass page.next_cursor as after:
```

`Rampsend.Imports.get_results_csv/3` and `Rampsend.Migrations.get_issues_csv/3` return the CSV
body as a string (errors are still `%Rampsend.Error{}`; the response size cap applies).

`Rampsend.Inboxes.wait_for_messages/3` waits for new mail up to `wait_seconds:` (sent to the API
as `timeout`, default 25, at most 50). Unless you pass `:timeout` on that call, each attempt's
timeout is the wait + 15 s, so the request isn't cut off while the API is still waiting.

## Every resource

[RESOURCES.md](RESOURCES.md) lists every operation, generated from the API manifest: its name,
the Elixir function and arity, the HTTP route and notes (paging, two-step, idempotency, header
options). `Rampsend.Operations.all/0` returns the same index at runtime.

Files under `lib/rampsend/generated/` and `RESOURCES.md` are generated from
`sdks/spec/manifest.json`; change `codegen/generate.py` instead of editing them:

```bash
python3 codegen/generate.py          # regenerate (runs mix format on the output)
mix test && mix format --check-formatted
```

Without access to the package registry, point `RAMPSEND_JASON_PATH` at a local Jason checkout
(a path dependency needs no registry): `RAMPSEND_JASON_PATH=/path/to/jason mix test`.

Runnable scripts are in [`examples/`](examples): `send-email.exs`, `batch.exs` and
`webhook-verify.exs` (`mix run examples/send-email.exs ada@example.com`; they read
`RAMPSEND_API_KEY` from the environment).

## Security

* Only `https://` base URLs are accepted; plain `http://` only for `localhost`, `127.0.0.1` and
  `[::1]` (local tests). URLs with credentials, a query or fragment, `.` / `..` path segments,
  spaces, control characters, backslashes, non-ASCII characters (use the `xn--` form) or an
  invalid port are refused; the URL must parse the same way for Elixir's `URI` and for the HTTP
  client's parser, and is rebuilt with a lowercase scheme and host. Every request URL is checked
  again once built: same origin as the base URL and a path of exactly the base path + the encoded
  path. TLS certificate and
  host-name checks are always on and there is no option to turn them off. The default adapter
  uses no proxy and ignores `HTTP_PROXY`-style variables.
* Redirects are never followed, so the API key is never sent to another host.
* The API key is checked for whitespace and control characters and kept sealed (AES-256-GCM
  under a random key that exists only in the node's memory), so it never appears in `inspect/2`
  output (only the known prefix and the last 4 characters: `rs_live_…abcd`, `rs_test_…abcd`,
  else `rs_…abcd`), error messages, logs or a serialised client
  (`:erlang.term_to_binary/1`). A client works only on the node that built it.
* While the application runs, a `:logger` filter (`Rampsend.LogRedactor`) masks `Bearer` tokens
  and `rs_…` keys in error-level reports, such as a crash report of an `:httpc` process that
  held a request. Turn it off with `config :rampsend, redact_logs: false`.
* Extra headers (client or call), header options and idempotency keys must be printable ASCII
  (tabs and spaces allowed, no line breaks, at most 8 KB) and can't replace (in any letter case) `Authorization`, `Content-Type`, `User-Agent`,
  `Host`, the idempotency key or other transport headers.
* Path parameters are percent-encoded as one segment each, so an id can't change the endpoint.
  deepObject query keys can't be empty or contain `[` / `]`.
* The `:timeout` bounds the whole attempt, from connecting to the last byte of the body: a
  server that sends its headers and then trickles the body is cut off.
* Request bodies over 4,000,000 bytes are refused before sending. Responses over
  `max_response_bytes` (default 32 MB) are refused and never retried: successful answers are
  cut off while they stream in, and an error answer with a `Content-Length` or chunked body over
  the cap is refused while it is read (OTP 25+). Only an error answer with neither (ending when
  the connection closes) is read whole before the check, for at most the request timeout; use an
  adapter whose client streams every status if you need a hard cap there too.
* JSON keys always stay strings: nothing in a response becomes an atom.
* Retries never get past a limit: quota and policy answers are final, and two-step changes are
  never confirmed by the SDK (a pending 202 and a 409 `confirm_required` are never retried).
* CSV downloads are returned to you as they came and are never parsed or logged.
* No telemetry: the only identifying header is `User-Agent: rampsend-elixir/<version>`. No
  background processes beyond the HTTP client's own, no logging of bodies.
* Publishing is blocked (`mix hex.publish` refuses) until a release is approved.

Dependencies:

| Dependency | Why |
|---|---|
| `jason` (~> 1.4) | JSON encoding and decoding (swappable, see Authentication). |
| OTP `inets`, `ssl`, `public_key`, `crypto` | HTTP client, TLS, certificate checks, webhook HMAC. Part of Erlang/OTP. |

**Lockfile:** `mix.lock` is not committed yet: it can only be produced with access to the package
registry, which the build environment this SDK was written in doesn't have. Before the first
release, run `mix deps.get` once and commit the resulting `mix.lock` (pinning `jason` and its
checksum).

## Differences from the conventions

* **Client**: `Rampsend.Client.new/1` (as the conventions name it); it is a struct you pass as
  the first argument (`Rampsend.Emails.send(client, params)`) rather than an object with
  resource properties, which is how Elixir libraries are shaped.
* **Method names**: snake_case of the manifest names (`emails.cancelScheduled` is
  `Rampsend.Emails.cancel_scheduled`, `inboxLabels.remove` is `Rampsend.InboxLabels.remove`).
  `send` and `exit` hide `Kernel.send/2` / `Kernel.exit/1` only inside their generated
  modules. Two query parameters are named like request options, so their options are renamed:
  `inboxes.waitForMessages` `timeout` is `:wait_seconds` (`:timeout` stays the request timeout
  in ms) and `stores.products.list` `query` is `:search` (`:query` stays extra query
  parameters). The function docs say "sent as `timeout`" / "sent as `query`".
* **Options**: snake_case keyword options (`idempotency_key:`, `max_retries:`,
  `batch_validation:`, `if_match:`). There is no cancellation signal: callers use
  `Task.async/1` + `Task.shutdown/2` and the `:timeout` option.
* **Errors**: one exception, `Rampsend.Error`, with a `:kind` atom instead of one class per
  status (`:authentication` = AuthenticationError, `:permission`, `:not_found`, `:conflict`,
  `:validation`, `:rate_limit`, `:server`, `:connection`, `:timeout`). Two extra kinds:
  `:quota` for 402 and 429 answers that mean a used-up limit (the conventions class them as
  RateLimitError; a separate kind makes "don't retry, tell a person" easy to match). A 409
  `confirm_required` is a `:conflict` with the dedicated `%Rampsend.ConfirmationRequired{}` in
  `:confirmation`; a 202 two-step answer is the success struct `%Rampsend.ConfirmationPending{}`.
  `request_id` and `retry_after` are snake_case fields.
* **Webhook errors**: `Rampsend.WebhookVerificationError` is returned as
  `{:error, error}`, not raised.
* **Auto-pagers**: `*_stream` functions returning an Elixir `Stream` (the conventions'
  `listAll`).
* **API_VERSION**: Elixir has no public constants; it is `Rampsend.api_version/0` (also
  `Rampsend.Manifest.api_version/0`).
* **Response size cap on error answers**: see Security - enforced after `:httpc` has read an
  error body, not while it streams.

## License

MIT

## About this repository

This repository is a read-only mirror. The Rampsend Elixir SDK is developed in Rampsend's main
repository and copied here automatically on every change, so the code you see is exactly what
we ship. Generated folders are written from the Rampsend API description (`spec/` when present);
please don't edit them by hand.

- **Bugs and ideas:** open an issue here. We read every one.
- **Pull requests:** welcome as a way to show a fix. We port it into the main repository and
  credit you; the pull request itself is then closed, because the next sync would overwrite it.
- **Security issues:** never open a public issue. See [SECURITY.md](SECURITY.md).
