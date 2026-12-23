defmodule Deniro.MixProject do
  use Mix.Project

  @version "0.5.2"
  @source_url "https://github.com/nofeed/deniro"

  def project do
    [
      app: :deniro,
      version: @version,
      elixir: "~> 1.20",
      description: "TAXII 2.1 (Trusted Automated Exchange of Intelligence Information) client",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      package: package(),
      source_url: @source_url,
      docs: [
        main: "readme",
        source_ref: "v#{@version}",
        extras: ["README.md", "CHANGELOG.md", "LICENSE"],
        groups_for_modules: [
          Resources: [
            Deniro.ApiRoot,
            Deniro.Collection,
            Deniro.Discovery,
            Deniro.Envelope,
            Deniro.Manifest,
            Deniro.ManifestRecord,
            Deniro.Status,
            Deniro.StatusDetails,
            Deniro.Versions
          ]
        ]
      ],
      dialyzer: [plt_local_path: "priv/plts", plt_add_apps: [:stix]]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  # `files` is explicit because Hex would otherwise include the PLTs in `priv`.
  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp deps do
    [
      {:req, "~> 0.7.5"},
      {:telemetry, "~> 1.3"},
      {:stix, "~> 0.3 or ~> 1.0", optional: true},
      {:plug, "~> 1.0", only: [:dev, :test]},
      {:stream_data, "~> 1.4", only: [:dev, :test]},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:benchee, "~> 1.5", only: :dev, runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end
end
