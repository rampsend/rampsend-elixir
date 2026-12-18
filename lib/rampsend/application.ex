defmodule Rampsend.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # The default adapter uses its own :httpc profile, isolated from any other
    # :httpc user in the node (their options and cookies never mix with ours).
    _ = Rampsend.HTTP.Httpc.ensure_profile()
    # Mask bearer tokens in crash reports of the processes that carry requests.
    _ = Rampsend.LogRedactor.install()
    Supervisor.start_link([], strategy: :one_for_one, name: Rampsend.Supervisor)
  end

  @impl true
  def stop(_state) do
    _ = :inets.stop(:httpc, Rampsend.HTTP.Httpc.profile())
    Rampsend.LogRedactor.uninstall()
    :ok
  end
end
