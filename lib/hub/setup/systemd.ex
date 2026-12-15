defmodule Hub.Setup.Systemd do
  @moduledoc "The Linux archive's opt-in user service, independent of client setup."

  alias Hub.CLI

  @name "agent-hub.service"
  # hubd forwards TERM to the VM and execs the new launcher on exit 75. Let it
  # shut down its own children first; systemd cleans up any survivors afterwards.
  @unit """
  [Unit]
  Description=Agent Hub

  [Service]
  Type=exec
  ExecStart=%h/.local/agent-hub/current/bin/hubd start
  KillMode=mixed
  Restart=no

  [Install]
  WantedBy=default.target
  """

  def run(home, opts) do
    root = Hub.Release.root()
    current = Path.join(home, ".local/agent-hub/current")

    unless :os.type() == {:unix, :linux} and is_binary(root) and
             match?({:ok, _}, File.read_link(current)) and Hub.Setup.same_file?(current, root) do
      CLI.fail!("run this from a Linux release linked as ~/.local/agent-hub/current")
    end

    {id, 0} = System.cmd("/usr/bin/id", ["-u"])
    uid = String.to_integer(String.trim(id))
    if uid == 0, do: CLI.fail!("set up the user service as your own user, not root")

    unless available?(),
      do:
        CLI.fail!(
          "no systemd user manager here; run ~/.local/agent-hub/current/bin/hubd start in a terminal"
        )

    path = path(home)
    dry = opts[:dry_run] == true

    case {file(path), opts[:remove_systemd] == true} do
      {:other, _} ->
        CLI.fail!("#{path} is not the unit hub setup wrote; left alone")

      {:missing, true} ->
        CLI.info("#{path} is already absent")

      {:ours, true} ->
        CLI.info(
          "Stopping the service can interrupt hub-run turns. Wait for them before removing it."
        )

        command(~w(disable --now) ++ [@name], dry)
        CLI.info(if dry, do: "would remove #{path}", else: "removing #{path}")
        unless dry, do: File.rm!(path)
        command(["daemon-reload"], dry)

      {state, false} ->
        if why = Hub.Socket.writable_parent(Hub.Socket.socket_path(), uid), do: CLI.fail!(why)

        if state == :missing do
          if dry do
            CLI.info("would write #{path}:\n#{@unit}")
          else
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, @unit, [:exclusive])
          end
        end

        command(["daemon-reload"], dry)
        command(~w(enable --now) ++ [@name], dry)

        CLI.info(
          ~s(Without linger the hub stops after your last logout. To keep it running: loginctl enable-linger "$USER")
        )
    end
  rescue
    e in File.Error -> CLI.fail!(Exception.message(e))
  end

  def status(home) do
    case file(path(home)) do
      :missing ->
        {:skipped, "no login service configured", nil}

      :other ->
        {:warn, "custom or unreadable #{path(home)}", "check #{path(home)}"}

      :ours ->
        if available?() do
          {enabled, _} = systemctl(["is-enabled", @name])
          {active, _} = systemctl(["is-active", @name])
          state = "#{String.trim(enabled)}, #{String.trim(active)}"

          if state == "enabled, active",
            do: {:ok, state, nil},
            else: {:warn, state, "systemctl --user status #{@name}"}
        else
          {:warn, "no systemd user manager here", "run hubd start in a terminal"}
        end
    end
  end

  defp path(home) do
    config =
      case System.get_env("XDG_CONFIG_HOME") do
        "/" <> _ = dir -> dir
        _ -> Path.join(home, ".config")
      end

    Path.join([config, "systemd/user", @name])
  end

  defp file(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :missing
      {:ok, %{type: :regular}} -> if File.read(path) == {:ok, @unit}, do: :ours, else: :other
      _ -> :other
    end
  end

  defp available?, do: match?({_, 0}, systemctl(["show", "--property=Version"]))

  defp command(args, dry) do
    line = "systemctl --user " <> Enum.join(args, " ")
    CLI.info(if dry, do: "would run #{line}", else: line)

    unless dry do
      case systemctl(args) do
        {_, 0} -> :ok
        {out, _} -> CLI.fail!("#{line} failed: #{String.trim(out)}")
      end
    end
  end

  defp systemctl(args) do
    System.cmd(Hub.AgentProc.system_tool("systemctl"), ["--user" | args], stderr_to_stdout: true)
  rescue
    e in ErlangError -> {Exception.message(e), 127}
  end
end
