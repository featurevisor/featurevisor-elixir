defmodule FeaturevisorSchemas.MixProject do
  use Mix.Project

  @version "2.1.0"
  @source_url "https://github.com/featurevisor/featurevisor-elixir"

  def project do
    [
      app: :featurevisor_schemas,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Validate data against the schemas a Featurevisor datafile carries",
      package: package(),
      docs: docs(),
      # The featurevisor CLI with schema specs, which validate their values with this package.
      escript: [main_module: Featurevisor.CLI, name: "featurevisor"],
      test_coverage: [tool: ExCoveralls]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      featurevisor_dependency(),
      {:jason, "~> 1.4"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false},
      {:excoveralls, "~> 0.18", only: :test}
    ]
  end

  defp featurevisor_dependency do
    case System.get_env("FEATUREVISOR_SCHEMAS_PATH") do
      nil -> {:featurevisor, "== #{@version}"}
      path -> {:featurevisor, "== #{@version}", path: path}
    end
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Featurevisor" => "https://featurevisor.com"},
      files: ["lib", "mix.exs", "README.md", "LICENSE"]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: ["README.md", "LICENSE"]
    ]
  end
end
