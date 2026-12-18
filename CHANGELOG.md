# Changelog

All notable changes to this SDK. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow SemVer.

## [Unreleased] - 0.1.0

### Added

* `Rampsend.Client.new/1`: API key from the options or `RAMPSEND_API_KEY`, base URL from the
  options or `RAMPSEND_BASE_URL` (https only), timeouts, retries (0..5), extra headers for every
  call, and a pluggable HTTP adapter (`Rampsend.HTTP`, default `:httpc`).
* Every operation of the REST API (API version 2026-12-07, `Rampsend.api_version/0`) as a
  function named after the shared manifest (`Rampsend.Emails.send/3`,
  `Rampsend.Emails.Batch.send/3`, `Rampsend.Threads.Notes.create/4`, …), returning
  `{:ok, _}` / `{:error, %Rampsend.Error{}}`, plus `!` variants; typed models for the API's
  component schemas; per-call header options (`:batch_validation`, `:if_match`).
* Lazy auto-paging `*_stream` functions for cursor lists and the page-numbered
  `Rampsend.Profiles.list/2`, stopping after 10,000 pages.
* Automatic idempotency keys reused across retries; retries only for `rate_limited`,
  `recipient_rate_limited`, `service_unavailable` and `idempotency_conflict` (Retry-After
  ≤ 60 s), and for server and network errors only when a call is safe to repeat.
* Errors carry `status`, `code` (`network_error` / `timeout` / `invalid_response` for
  client-side failures), `message`, `request_id`, `errors` and `retry_after`.
* Every one of the API's 308 operations, including templates, campaigns, forms, stores,
  migrations, imports, folders, address verifications, inbox domains, threads, inbox messages
  (raw message, attachments), suppressions (list, get, batch add), profile and segment removal,
  and account usage / stats / health.
* Two-step changes, never confirmed by the SDK: a 202 answer is the success result
  `%Rampsend.ConfirmationPending{}` (summary, warnings, counts, confirm_token, expires_at,
  action_required, preview; the typespecs of two-step functions include it); a 409
  `confirm_required` is a `:conflict` error whose `confirmation` is a
  `%Rampsend.ConfirmationRequired{}` (`Rampsend.Error.confirmation_required?/1`). The same
  function takes `confirm_token` (body or option) for the second call.
* CSV downloads (`Rampsend.Imports.get_results_csv/3`, `Rampsend.Migrations.get_issues_csv/3`)
  send `Accept: text/csv` and return the body as a string; their errors are still parsed.
* Long poll (`Rampsend.Inboxes.wait_for_messages/3`): each attempt's timeout is the asked wait
  (`wait_seconds:`, default 25, at most 50) + 15 s unless the call sets `:timeout`.
* Query parameters named like request options get their own option names: `wait_seconds:`
  (`inboxes.waitForMessages` `timeout`) and `search:` (`stores.products.list` `query`).
* Numeric enums (such as a form experiment's confidence 0.9 / 0.95 / 0.99) are typed as numbers
  and string enums as strings, so new values never break decoding.
* Request bodies over 4,000,000 bytes are refused before sending.
* Webhook verification (`Rampsend.Webhooks.verify/4`) for Standard Webhooks signatures and the
  `Rampsend-Signature` header; only raw bodies are accepted (`Rampsend.WebhookVerificationError`).
* `RESOURCES.md` (generated table of every operation) and `examples/`.
* Publishing tasks refuse to run until a release is approved.

### Security (cross-applied reviews, round 4)

* Two-step shapes come from the manifest's `confirm_status`: only `confirm_status: 202`
  operations can return `%Rampsend.ConfirmationPending{}` (and say so in their typespec);
  `confirm_status: 409` operations keep their plain type. Any 2xx answer with a `confirm_token`
  (not `confirmed: true`) or `held: true` on another operation is the `confirm_required`
  conflict error, never a decoded success. `%Rampsend.ConfirmationRequired{}` gains `held`,
  `approval_id` and `review_url`.
* An unreadable `Retry-After` (an HTTP date, garbage, negative, more than 9 digits) means no
  retry (`Rampsend.Error.retry_after_invalid`).
* A 503 without a code is retried only on retry-safe calls (`service_unavailable` keeps the
  always-retry rule). A 3xx has code `unexpected_redirect` and is never retried.
* The timeout bounds the whole attempt with the default adapter, body included (a trickled body
  is cut off at the deadline; before, the deadline also added the connect timeout + 1 s).
* deepObject query keys can't be empty or contain brackets; reserved header names are refused
  for header options at run time too; every built request URL is checked to stay on the base
  origin with exactly the base path + the encoded path.
* The default adapter percent-encodes literal brackets in the query (deepObject names), which
  `:httpc` refused as an invalid URL.
* Webhooks: `:tolerance` 1..3600 s, `:max_body_bytes` 1..64 MB, secrets of at least 16 bytes,
  at most 20 signature entries read.
* Key redaction shows only `rs_live_` / `rs_test_` (else `rs_`) + the last 4 characters;
  `inspect/2` of errors and confirmation structs never shows a `confirm_token`.
* Generator: strict patterns for every manifest string that lands in source (parameter, sdk,
  schema and property names, error codes, api_version, confirm_status, dot or trailing-slash
  paths), Unicode line separators and bidi controls escaped in literals and removed from docs,
  doctest prompts neutralised, more reserved header names; a self-test feeds it malicious
  manifests.
* `mix.lock` can't be produced without registry access; the README says to commit it before
  the first release.

### Security (independent review, 2026-12-18)

* `:idempotency_key` is refused on operations that don't take one; before, it made any call
  count as safe to retry, so a 500 or network error could repeat a non-idempotent change.
* Header values (extra headers and header options) must be printable ASCII; a non-Latin-1 value
  used to crash an `:httpc` process and leave the call waiting for its timeout.
* Stricter base URLs: no control characters, spaces, backslashes, non-ASCII, bad ports, dot
  segments or URLs that two parsers read differently; scheme and host are normalised.
* The API key is sealed (AES-256-GCM, node-local key), so a serialised client doesn't contain it.
* `Rampsend.LogRedactor` masks bearer tokens and keys in error-level log reports (crash reports
  of the HTTP client's processes included).
* `:httpc` now refuses oversized error bodies with a `Content-Length` or chunked encoding while
  reading them; oversized answers are never retried.
* A 202 answer held for approval (`held: true`) is a `%Rampsend.ConfirmationPending{}`.
* Webhook verification options (`:tolerance`, `:max_body_bytes`, `:now`) must be integers.
* The generator refuses manifest values that could inject code or headers (HTTP method,
  operation names, pagination field names, header names) and escapes every string it emits.
