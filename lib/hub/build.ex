defmodule Hub.Build do
  @moduledoc """
  Which build of the hub is running, for clients to compare with their own (`welcome`
  carries it as `"build"`; priv/hub/hub.exs warns once when the two differ).

  A release reports its `BUILD` file (rel/package.sh writes the version and the commit), or
  its version with "commit unknown" without one, as `bin/hub --version` does. A checkout
  reports the commit it has checked out: `agent-hub checkout (commit SHA)`. priv/hub/hub.exs
  computes its own build the same way.

  It is read once, when the hub starts (`remember/0`): after `brew upgrade` or a `git pull`
  the files on disk are new while the running code is not, and that difference is the point.
  """

  @key {__MODULE__, :build}

  @doc "Read this VM's build once; later calls (a restarted hub supervisor) keep the first."
  def remember do
    if :persistent_term.get(@key, nil) == nil, do: :persistent_term.put(@key, read())
    :ok
  end

  @doc "The build this hub started with (`:hub, build:` in config overrides it, for tests)."
  def current, do: Hub.config()[:build] || :persistent_term.get(@key, nil) || read()

  @doc false
  def read do
    case Hub.Endpoint.release_root() do
      nil -> checkout(Application.app_dir(:hub))
      root -> release(root)
    end
  end

  @doc false
  def release(root) do
    case File.read(Path.join(root, "BUILD")) do
      {:ok, build} ->
        String.trim(build)

      {:error, _} ->
        vsn =
          case File.read(Path.join([root, "releases", "start_erl.data"])) do
            {:ok, data} -> data |> String.split() |> Enum.at(1)
            {:error, _} -> nil
          end

        "agent-hub #{vsn || "?"} (commit unknown: not built by rel/package.sh)"
    end
  end

  @doc false
  def checkout(dir) do
    with git when is_binary(git) <- git(),
         {out, 0} <- System.cmd(git, ["-C", dir, "rev-parse", "HEAD"], stderr_to_stdout: true),
         # only a commit id: a git warning mixed into the output must not make two builds differ
         [_, sha] <- Regex.run(~r/^([0-9a-f]{40,64})$/m, out) do
      "agent-hub checkout (commit #{sha})"
    else
      _ -> "agent-hub checkout (commit unknown)"
    end
  rescue
    _ in [ErlangError, File.Error] -> "agent-hub checkout (commit unknown)"
  end

  # git from PATH's absolute entries only, a regular executable file: a relative entry ("." or
  # "node_modules/.bin") would run a git placed in the folder the hub was started from
  defp git do
    (System.get_env("PATH") || "")
    |> String.split(":")
    |> Enum.filter(&(Path.type(&1) == :absolute))
    |> Enum.map(&Path.join(&1, "git"))
    |> Enum.find(fn bin ->
      match?(
        {:ok, %File.Stat{type: :regular, mode: m}} when Bitwise.band(m, 0o111) != 0,
        File.stat(bin)
      )
    end)
  end
end
