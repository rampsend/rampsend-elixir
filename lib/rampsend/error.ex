defmodule Rampsend.Error do
  @moduledoc """
  The one error type every API call returns as `{:error, %Rampsend.Error{}}`
  (and the `!` variants raise).

  Branch on `:kind` for the broad class and on `:code` (the API's stable problem
  code, such as `"validation_error"` or `"daily_limit_reached"`) for details.

  | kind                     | when                                                         |
  |--------------------------|--------------------------------------------------------------|
  | `:authentication`        | 401                                                          |
  | `:permission`            | 403                                                          |
  | `:not_found`             | 404                                                          |
  | `:conflict`              | 409 (including `confirm_required`: see `:confirmation`)      |
  | `:validation`            | 400, 413, 415, 422                                           |
  | `:quota`                 | 402, and 429 answers for a used-up allowance or daily cap    |
  | `:rate_limit`            | 429 `rate_limited` / `recipient_rate_limited` (see `:retry_after`) |
  | `:server`                | 5xx                                                          |
  | `:redirect`              | a 3xx answer (redirects are never followed)                  |
  | `:timeout`               | no answer in time                                            |
  | `:connection`            | the request could not be sent or the answer was cut off      |
  | `:response_too_large`    | the answer was larger than `:max_response_bytes`             |
  | `:pagination`            | the API returned a cursor it had already returned            |
  | `:api`                   | any other unexpected answer                                  |

  Client-side failures carry a `:code` too: `"timeout"` (`:timeout`),
  `"network_error"` (`:connection`), `"unexpected_redirect"` (`:redirect`, never
  retried), `"invalid_response"` (`:response_too_large`, `:pagination`, or a
  body that isn't JSON) and
  `"payload_too_large"` (`:validation`, a request body over the API's
  4,000,000-byte limit, refused before sending).

  Fields: `:status` (HTTP status or `nil`), `:code`, `:message` (the problem
  `detail`, else `error`), `:title`, `:type`, `:request_id` (the `X-Request-Id`
  header, else the problem `instance`; quote it to support), `:retry_after`
  (seconds, when the API sent a readable `Retry-After`; `:retry_after_invalid` is
  `true` when it sent one the SDK can't read, and such an answer is never
  retried), `:errors` (field problems, each with
  a JSON `pointer`), `:body` (the parsed problem body), `:reason` (the
  transport reason for `:timeout` / `:connection`) and `:confirmation`.

  ## Confirmations

  A smaller destructive call made through an OAuth connection may answer
  409 `confirm_required`: a `:conflict` error whose `:confirmation` is a
  `%Rampsend.ConfirmationRequired{}` with the `confirm_token`. Nothing changed.
  `confirmation_required?/1` tells it apart from other conflicts. (Big two-step
  changes answer 202 instead, a success: see `Rampsend.ConfirmationPending`.)
  Any other operation whose 2xx answer carries a `confirm_token` (not marked
  `confirmed: true`) or `held: true` is returned the same way, never as done.

  `inspect/2` never shows a `confirm_token` (in `:body` or `:confirmation`), and
  messages never quote the response body.
  """

  defexception kind: :api,
               status: nil,
               code: nil,
               message: nil,
               title: nil,
               type: nil,
               request_id: nil,
               retry_after: nil,
               retry_after_invalid: false,
               errors: [],
               body: nil,
               reason: nil,
               confirmation: nil

  @type kind ::
          :authentication
          | :permission
          | :not_found
          | :conflict
          | :validation
          | :quota
          | :rate_limit
          | :server
          | :redirect
          | :timeout
          | :connection
          | :response_too_large
          | :pagination
          | :api

  @type t :: %__MODULE__{
          kind: kind(),
          status: non_neg_integer() | nil,
          code: String.t() | nil,
          message: String.t() | nil,
          title: String.t() | nil,
          type: String.t() | nil,
          request_id: String.t() | nil,
          retry_after: non_neg_integer() | nil,
          retry_after_invalid: boolean(),
          errors: [map()],
          body: term(),
          reason: term(),
          confirmation: Rampsend.ConfirmationRequired.t() | nil
        }

  # 429 / 402 codes that mean "a limit is used up": never retried.
  @quota_codes ~w(daily_limit_reached trial_limit_reached plan_limit_reached allowance_exhausted
                  insufficient_credits scheduled_limit_reached scheduled_storage_limit_reached
                  upload_limit_reached fetch_limit_reached agent_subscribe_limit agent_daily_cap
                  marketing_contact_limit)

  @doc false
  def quota_codes, do: @quota_codes

  @doc """
  `true` for a 409 `confirm_required` answer: a change that waits for a person's
  agreement (the token is in `error.confirmation.confirm_token`).
  """
  @spec confirmation_required?(t()) :: boolean()
  def confirmation_required?(%__MODULE__{
        confirmation: %{__struct__: Rampsend.ConfirmationRequired}
      }),
      do: true

  def confirmation_required?(%__MODULE__{}), do: false

  @impl true
  def message(%__MODULE__{} = e) do
    base = e.message || default_message(e)

    parts =
      [
        e.status && "status #{e.status}",
        e.code && "code #{e.code}",
        e.request_id && "request #{e.request_id}"
      ]
      |> Enum.reject(&(&1 in [nil, false]))

    case parts do
      [] -> base
      _ -> base <> " (" <> Enum.join(parts, ", ") <> ")"
    end
  end

  defp default_message(%{kind: :timeout}), do: "The request timed out"
  defp default_message(%{kind: :connection}), do: "The request could not be completed"

  defp default_message(%{kind: :redirect}),
    do: "The API answered with a redirect, which is never followed"

  defp default_message(%{kind: :response_too_large}), do: "The response was larger than allowed"
  defp default_message(%{status: s}) when is_integer(s), do: "The API answered with HTTP #{s}"
  defp default_message(_), do: "Rampsend request failed"

  @doc false
  # A copy of a parsed body with every confirm_token replaced (for inspect).
  def redact_tokens(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn
      {"confirm_token", v} when v != nil -> {"confirm_token", "[redacted]"}
      {k, v} -> {k, redact_tokens(v)}
    end)
  end

  def redact_tokens(list) when is_list(list), do: Enum.map(list, &redact_tokens/1)
  def redact_tokens(other), do: other

  @doc false
  def inspect_redacted(struct, name, opts) do
    fields =
      struct
      |> Map.from_struct()
      |> Map.drop([:__exception__])
      |> Enum.map(fn
        {:confirm_token, v} when v != nil -> {:confirm_token, "[redacted]"}
        {:body, v} -> {:body, redact_tokens(v)}
        other -> other
      end)
      |> Enum.sort()

    Inspect.Algebra.concat(["#", name, "<", Inspect.Algebra.to_doc(fields, opts), ">"])
  end

  defimpl Inspect do
    def inspect(error, opts), do: Rampsend.Error.inspect_redacted(error, "Rampsend.Error", opts)
  end

  @doc false
  # Maps an HTTP status + problem code to an error kind.
  def kind_for(status, code) do
    cond do
      status == 401 -> :authentication
      status == 402 -> :quota
      status == 403 -> :permission
      status == 404 -> :not_found
      status == 409 -> :conflict
      status in [400, 413, 415, 422] -> :validation
      status == 429 and code in @quota_codes -> :quota
      status == 429 -> :rate_limit
      status >= 500 and status <= 599 -> :server
      status >= 300 and status <= 399 -> :redirect
      true -> :api
    end
  end
end

defmodule Rampsend.ConfirmationRequired do
  @moduledoc """
  A two-step change that needs a person's agreement before it happens.

  Returned inside `%Rampsend.Error{kind: :conflict, code: "confirm_required",
  confirmation: ...}` when the API answers HTTP 409 `confirm_required` (smaller
  destructive calls, OAuth connections only). Nothing was changed or sent. Show
  `summary` and `warnings` to a person; only after they agree, repeat the same
  call with `confirm_token` (it is valid once, until `expires_at`). The SDK never
  repeats the call with the token by itself.

  Big two-step changes answer HTTP 202 instead, a success result:
  `Rampsend.ConfirmationPending`. The same struct also describes a 2xx answer
  that carried a `confirm_token` or `held: true` on an operation that isn't a
  202 two-step one (`held`, `approval_id`, `review_url` are set for held ones).
  `inspect/2` never shows the token.
  """

  defstruct code: nil,
            message: nil,
            action_required: nil,
            summary: [],
            warnings: [],
            counts: %{},
            confirm_token: nil,
            expires_at: nil,
            held: false,
            approval_id: nil,
            review_url: nil,
            status: nil,
            body: nil

  @type t :: %__MODULE__{
          code: String.t() | nil,
          message: String.t() | nil,
          action_required: String.t() | nil,
          summary: [String.t()],
          warnings: [String.t()],
          counts: map(),
          confirm_token: String.t() | nil,
          expires_at: String.t() | nil,
          held: boolean(),
          approval_id: String.t() | nil,
          review_url: String.t() | nil,
          status: non_neg_integer() | nil,
          body: map()
        }

  @doc false
  def from_body(status, body) when is_map(body) do
    %__MODULE__{
      code: str(body["code"]),
      message: str(body["error"]),
      action_required: str(body["action_required"]),
      summary: list(body["summary"]),
      warnings: list(body["warnings"]),
      counts: if(is_map(body["counts"]), do: body["counts"], else: %{}),
      confirm_token: str(body["confirm_token"]),
      expires_at: str(body["expires_at"]),
      held: body["held"] == true,
      approval_id: str(body["approval_id"]),
      review_url: str(body["review_url"]),
      status: status,
      body: body
    }
  end

  defimpl Inspect do
    def inspect(c, opts),
      do: Rampsend.Error.inspect_redacted(c, "Rampsend.ConfirmationRequired", opts)
  end

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil
  defp list(v) when is_list(v), do: Enum.filter(v, &is_binary/1)
  defp list(_), do: []
end

defmodule Rampsend.ConfirmationPending do
  @moduledoc """
  The success result of a two-step change's first call (HTTP 202): nothing was
  changed or sent yet.

  Operations marked two-step (campaign send / cancel / remove, profile and
  segment remove, automation publish, …) may return `{:ok, %Rampsend.ConfirmationPending{}}`
  on their first call (depending on the caller), else the normal result:

      case Rampsend.Campaigns.send(client, campaign_id) do
        {:ok, %Rampsend.ConfirmationPending{} = pending} ->
          # Show pending.summary / pending.warnings to a person. Only after
          # they agree, in a later step:
          Rampsend.Campaigns.send(client, campaign_id, body: %{confirm_token: pending.confirm_token})

        {:ok, result} ->
          result
      end

  The token works once, until `expires_at`. The SDK never repeats a call with
  the token by itself, and no helper chains the two calls.

  A send or change **held for a person's approval** (`held: true` in the answer)
  is returned the same way, with `held: true` and, when the API sends them,
  `approval_id` and `review_url`; its `confirm_token` may be `nil`. Nothing was
  sent or changed: a person approves it in the dashboard.

  Fields: `summary` and `warnings` (lists of strings), `counts` (a map),
  `confirm_token`, `expires_at`, `action_required`, `preview` (what goes out,
  when the API sends it), `held`, `approval_id`, `review_url`, `status` (202),
  `request_id` and `body` (the whole parsed answer, string keys).
  """

  defstruct summary: [],
            warnings: [],
            counts: %{},
            confirm_token: nil,
            expires_at: nil,
            action_required: nil,
            preview: nil,
            held: false,
            approval_id: nil,
            review_url: nil,
            status: nil,
            request_id: nil,
            body: %{}

  @type t :: %__MODULE__{
          summary: [String.t()],
          warnings: [String.t()],
          counts: map(),
          confirm_token: String.t() | nil,
          expires_at: String.t() | nil,
          action_required: String.t() | nil,
          preview: map() | nil,
          held: boolean(),
          approval_id: String.t() | nil,
          review_url: String.t() | nil,
          status: non_neg_integer(),
          request_id: String.t() | nil,
          body: map()
        }

  @doc "`true` when a result is a pending confirmation (the change hasn't happened yet)."
  @spec pending?(term()) :: boolean()
  def pending?(%__MODULE__{}), do: true
  def pending?(_), do: false

  @doc false
  def from_body(status, body, request_id) when is_map(body) do
    %__MODULE__{
      summary: list(body["summary"]),
      warnings: list(body["warnings"]),
      counts: if(is_map(body["counts"]), do: body["counts"], else: %{}),
      confirm_token: str(body["confirm_token"]),
      expires_at: str(body["expires_at"]),
      action_required: str(body["action_required"]),
      preview: if(is_map(body["preview"]), do: body["preview"]),
      held: body["held"] == true,
      approval_id: str(body["approval_id"]),
      review_url: str(body["review_url"]),
      status: status,
      request_id: request_id,
      body: body
    }
  end

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil
  defp list(v) when is_list(v), do: Enum.filter(v, &is_binary/1)
  defp list(_), do: []

  defimpl Inspect do
    def inspect(c, opts),
      do: Rampsend.Error.inspect_redacted(c, "Rampsend.ConfirmationPending", opts)
  end
end
