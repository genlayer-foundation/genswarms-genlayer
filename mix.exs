defmodule GenswarmsGenlayer.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :genswarms_genlayer,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      source_url: "https://github.com/genlayer-foundation/genswarms-genlayer",
      description:
        "GenLayer transactions for genswarms swarms: GenVM calldata, addTransaction " <>
          "encoding with fees, gen_call reads and consensus status polling to FINALIZED",
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => "https://github.com/genlayer-foundation/genswarms-genlayer"}
      ],
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  # genswarms is a peer dependency supplied by the host (not called here).
  defp deps do
    [
      dep(
        :genswarms_evm,
        "GENSWARMS_EVM_PATH",
        "../genswarms-evm",
        "genlayer-foundation/genswarms-evm"
      ),
      {:jason, "~> 1.4"},
      {:ex_rlp, "~> 0.6"}
    ]
  end

  # Sibling packages resolve from GitHub. For development against local checkouts, set
  # the env var to an absolute path, or keep the checkouts side by side: a sibling
  # directory that exists is used as a path dependency.
  defp dep(app, env, sibling, github, opts \\ []) do
    sibling = Path.expand(sibling, __DIR__)

    case System.get_env(env) do
      path when path not in [nil, ""] ->
        {app, [path: Path.expand(path)] ++ opts}

      _ ->
        if File.dir?(sibling),
          do: {app, [path: sibling] ++ opts},
          else: {app, [github: github] ++ opts}
    end
  end
end
