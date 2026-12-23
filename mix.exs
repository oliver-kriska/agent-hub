defmodule Hub.MixProject do
  use Mix.Project

  @version "0.1.10"

  def project do
    [
      app: :hub,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      package: [licenses: ["MIT"]],
      releases: [
        hubd: [
          # Bundled ERTS is what makes the release recognisable (RELEASE_ROOT == :code.root_dir()).
          include_erts: true,
          # rel/package.sh sets the release's version from `git describe` (a pre-release tag,
          # or the last tag plus the commit); a plain `mix release` keeps the app's version.
          version: release_version(),
          steps: [:assemble, &drop_runtime_output/1, &copy_plugins/1, &compile_hub_client/1]
        ]
      ]
    ]
  end

  defp release_version do
    case System.get_env("HUB_RELEASE_VERSION") do
      v when v in [nil, ""] -> @version
      v -> v
    end
  end

  # `assemble` copies all of priv/, so take out what a release must not carry: priv/outbox and
  # priv/seeds, runtime output and seed files from before the hub was its own program, which
  # an older checkout may still hold (git-ignored).
  defp drop_runtime_output(release) do
    vsn = release.applications[:hub][:vsn]

    for dir <- ["outbox", "seeds"],
        do: File.rm_rf!(Path.join([release.path, "lib", "hub-#{vsn}", "priv", dir]))

    release
  end

  # Copy Amp and OpenCode plugins to the release root, a path without
  # the version in it: a Homebrew install's opt/agent-hub/libexec/amp/hub-inbox.ts stays the same
  # across upgrades, so it can be symlinked once, and `hub.setup` (also its refresh at every
  # hub start) links whatever amp/*.ts holds. lib/hub-<vsn>/priv/amp/ keeps its copies.
  defp copy_plugins(release) do
    vsn = release.applications[:hub][:vsn]

    for harness <- ~w(amp opencode) do
      from = Path.join([release.path, "lib", "hub-#{vsn}", "priv", harness])
      to = Path.join(release.path, harness)
      File.mkdir_p!(to)

      for name <- File.ls!(from),
          String.ends_with?(name, ".ts") and not String.starts_with?(name, "."),
          File.regular?(Path.join(from, name)),
          do: File.cp!(Path.join(from, name), Path.join(to, name))
    end

    release
  end

  # The hub client, a script a checkout runs with `elixir` (priv/hub/hub.exs), compiled once
  # here into priv/hub/ebin, which the release's bin/hub loads: evaluating the script's 8,800
  # lines took about 2 s at every start, and Antigravity waits for its hook before every
  # model call. The script's last line runs it and is left out (bin/hub runs the same line).
  # Like every compiled module of the release, they keep the build folder's path as their
  # source (rel/package.sh builds in a clone under /tmp; rel/check-paths.sh). A warning
  # fails the build, as it does the tests' build of the same modules: nothing is compiled
  # when the client runs, so no warning can reach a hook's output.
  defp compile_hub_client(release) do
    vsn = release.applications[:hub][:vsn]
    dir = Path.join([release.path, "lib", "hub-#{vsn}", "priv", "hub"])
    ebin = Path.join(dir, "ebin")
    # nothing of an earlier build stays, whatever happens below
    File.rm_rf!(ebin)

    # hub.exs less its last line and the part files it lists, compiled together under the
    # relative "priv/hub" (rel/hub_client_compile.exs); a warning, an error, a missing part
    # or no HubCli fails the step
    Code.require_file("rel/hub_client_compile.exs", __DIR__)

    case apply(HubClientCompile, :compile, [Path.join(dir, "hub.exs"), [as: "priv/hub"]]) do
      {:ok, modules} ->
        File.mkdir_p!(ebin)
        for {module, beam} <- modules, do: File.write!(Path.join(ebin, "#{module}.beam"), beam)

      {:error, why} ->
        Mix.raise(why)
    end

    release
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Hub.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, "~> 0.27.0"},
      {:oban, "~> 2.24"},
      {:jason, "~> 1.4"},
      {:req, "~> 0.7.5"},
      {:mint_web_socket, "~> 1.0"},
      {:plug, "~> 1.18", only: :test},
      {:tzdata, "~> 1.1"},
      {:yaml_elixir, "~> 2.12"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.create", "ecto.migrate"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
