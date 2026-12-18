defmodule Rampsend do
  @moduledoc """
  Official Elixir client for the Rampsend API.

      client = Rampsend.Client.new()   # reads RAMPSEND_API_KEY

      {:ok, sent} =
        Rampsend.Emails.send(client, %{
          from: "Acme <hello@acme.com>",
          to: "ada@example.com",
          subject: "Welcome",
          html: "<p>Thanks for signing up.</p>"
        })

  Every API call returns `{:ok, result}` or `{:error, %Rampsend.Error{}}`;
  each function also has a `!` variant that raises the error instead.

  See `Rampsend.Client` for configuration, `Rampsend.Error` for error handling,
  `Rampsend.Pagination` for paging and `Rampsend.Webhooks.verify/4` for
  verifying webhook requests.
  """

  @version Mix.Project.config()[:version]

  @doc "The SDK version."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  The API version this SDK was generated from (`API_VERSION` in the other SDKs),
  such as `"2026-12-07"`.
  """
  @spec api_version() :: String.t()
  def api_version, do: Rampsend.Manifest.api_version()
end
