defmodule Rampsend.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/rampsend/rampsend"

  def project do
    [
      app: :rampsend,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: "Official Elixir client for the Rampsend email API.",
      package: package(),
      source_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "RESOURCES.md", "CHANGELOG.md"]]
    ]
  end

  def application do
    [
      mod: {Rampsend.Application, []},
      extra_applications: [:logger, :inets, :ssl, :public_key, :crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Jason is the only runtime dependency. For local development without
  # access to the package registry, point RAMPSEND_JASON_PATH at a checkout
  # of Jason (path dependencies need no registry).
  defp deps do
    case System.get_env("RAMPSEND_JASON_PATH") do
      nil -> [{:jason, "~> 1.4"}]
      "" -> [{:jason, "~> 1.4"}]
      path -> [{:jason, path: path}]
    end
  end

  defp package do
    [
      name: "rampsend",
      licenses: ["MIT"],
      links: %{"Website" => "https://www.rampsend.com", "Docs" => "https://www.rampsend.com/developers"},
      files: ~w(lib mix.exs README.md RESOURCES.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end
end
