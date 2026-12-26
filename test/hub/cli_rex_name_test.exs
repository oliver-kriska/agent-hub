defmodule Hub.CliRexNameTest do
  # The client's fallback to the name rex-agents published for its Rex pane (HubRexName in
  # priv/hub/hub.exs), run as a harness would run it. The ancestry is real: the client is a
  # child of this test's BEAM, so a names file listing this BEAM's pid makes it "the pane's
  # agent"; perl in between stands for a nested agent. HOME points at a throwaway directory
  # holding the fake names file.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @block "block:01aa0000-0000-7000-8000-00000000test"
  @moduletag :tmp_dir
  @compile {:no_warn_undefined, HubCli}

  setup_all do
    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    :ok
  end

  setup %{tmp_dir: dir} do
    on_exit(&stop_connections/0)
    File.mkdir_p!(Path.join(dir, ".local/state/rex-agents"))
    :ok
  end

  defp names!(dir, fields \\ %{}, entry \\ %{}) do
    doc =
      Map.merge(
        %{
          "version" => 1,
          "server" => "test",
          "saved_at" => System.os_time(:second) - 30,
          "blocks" => %{
            @block =>
              Map.merge(
                %{
                  "hub_name" => "pane-agent",
                  "kind" => "claude",
                  "session" => "S",
                  "session_id" => "session:x",
                  "pids" => [String.to_integer(System.pid())]
                },
                entry
              )
          }
        },
        fields
      )

    path = path(dir)
    File.write!(path, JSON.encode!(doc))
    File.chmod!(path, 0o600)
    path
  end

  defp path(dir), do: Path.join(dir, ".local/state/rex-agents/names.json")

  defp env(dir, extra) do
    [{"HOME", dir}, {"REX_BLOCK", @block}, {"HUB_NAME", nil}, {"USER", "tester"}] ++
      [{"REX_AGENTS_STATE", nil}, {"XDG_STATE_HOME", nil}] ++
      [{"TMUX", nil}, {"STY", nil}, {"ZELLIJ", nil}] ++ extra
  end

  defp hub(dir, args, opts \\ []) do
    cmd = ["elixir", @client, "--socket", Hub.Socket.socket_path() | args]

    # `set`: given to the client as written, empty values too (the port's `env` drops a
    # variable set to "": it unsets it); /usr/bin/env execs the client, so no process between
    cmd =
      if set = opts[:set],
        do: ["/usr/bin/env" | Enum.map(set, fn {k, v} -> "#{k}=#{v}" end)] ++ cmd,
        else: cmd

    [bin | rest] =
      if opts[:nested], do: ["perl", "-e", "exit(system(@ARGV) >> 8)" | cmd], else: cmd

    System.cmd(System.find_executable(bin), rest,
      env: env(dir, opts[:env] || []),
      stderr_to_stdout: true
    )
  end

  defp hub_lines(out),
    do: out |> String.split("\n", trim: true) |> Enum.filter(&String.starts_with?(&1, "hub: "))

  defp whoami(out),
    do: out |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "{")) |> JSON.decode!()

  test "neither --as nor HUB_NAME: the pane's name is taken and said", %{tmp_dir: dir} do
    names!(dir)
    {out, 0} = hub(dir, ["whoami"])
    assert out =~ "hub: name pane-agent from rex-agents (pane #{@block})\n"
    assert whoami(out)["name"] == "pane-agent"
  end

  test "ps is /bin/ps, not the first one on PATH", %{tmp_dir: dir} do
    names!(dir)
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "ps"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(bin, "ps"), 0o755)

    {out, 0} = hub(dir, ["whoami"], env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}])
    refute out =~ "could not be listed"
    assert whoami(out)["name"] == "pane-agent"
  end

  test "--as and HUB_NAME win, and the file is not read", %{tmp_dir: dir} do
    names!(dir)
    {out, 0} = hub(dir, ["--as", "given-a", "whoami"])
    assert whoami(out)["name"] == "given-a"
    refute out =~ "rex-agents"

    {out, 0} = hub(dir, ["whoami"], env: [{"HUB_NAME", "given-b"}])
    assert whoami(out)["name"] == "given-b"
    refute out =~ "rex-agents"
  end

  test "mcp: HUB_NAME wins over the pane's name; without it the pane's name is said", %{
    tmp_dir: dir
  } do
    names!(dir)
    # stdin at its end: the MCP server stops once it has started
    mcp = fn extra ->
      System.cmd(
        "/bin/sh",
        [
          "-c",
          ~s(exec elixir "$0" --socket "$1" mcp </dev/null),
          @client,
          Hub.Socket.socket_path()
        ],
        env: env(dir, extra),
        stderr_to_stdout: true
      )
    end

    {out, 0} = mcp.([{"HUB_NAME", "given-c"}])
    refute out =~ "rex-agents"
    refute out =~ "needs --as"

    {out, 0} = mcp.([])
    assert out =~ "hub: name pane-agent from rex-agents (pane #{@block})\n"
  end

  test "a program started inside the agent (nested) does not take the name", %{tmp_dir: dir} do
    names!(dir)
    {out, 1} = hub(dir, ["mcp"], nested: true)

    assert Enum.join(hub_lines(out), "\n") <> "\n" =~
             ~r/\Ahub: mcp needs --as NAME \(or HUB_NAME\)\nhub: no name from rex-agents: perl \(pid \d+\) runs between this client and the agent of #{@block}: a program started inside an agent does not take the pane's name; nor a folder name: .*\n\z/

    # the CLI goes on as cli-$USER, saying why
    {out, 0} = hub(dir, ["whoami"], nested: true)

    assert out =~
             "a program started inside an agent does not take the pane's name; using cli-tester"

    assert whoami(out)["name"] == "cli-tester"
  end

  describe "where the names file is: as rex-agents finds its state directory" do
    # up to three clients per test, each up to ~10 s to start under load
    @describetag timeout: 120_000

    # REX_AGENTS_STATE (the directory), else XDG_STATE_HOME/rex-agents, else
    # ~/.local/state/rex-agents; each holds a names file naming the pane differently here.
    # names!/3 writes the default path and returns it: the default one goes last.
    setup %{tmp_dir: dir} do
      for {sub, name} <- [
            {"xdg/rex-agents", "xdg-agent"},
            {"state", "state-agent"},
            {".local/state/rex-agents", "home-agent"}
          ] do
        File.mkdir_p!(Path.join(dir, sub))
        source = names!(dir, %{}, %{"hub_name" => name})
        target = Path.join([dir, sub, "names.json"])
        if source != target, do: File.cp!(source, target)
      end

      :ok
    end

    defp named(dir, vars, opts \\ []) do
      {out, 0} = hub(dir, ["whoami"], [env: vars] ++ opts)
      {whoami(out)["name"], out}
    end

    test "REX_AGENTS_STATE first, then XDG_STATE_HOME, then the default", %{tmp_dir: dir} do
      xdg = {"XDG_STATE_HOME", Path.join(dir, "xdg")}
      state = {"REX_AGENTS_STATE", Path.join(dir, "state")}

      assert {"state-agent", out} = named(dir, [state, xdg])
      assert out =~ "hub: name state-agent from rex-agents (pane #{@block})\n"
      assert {"xdg-agent", _} = named(dir, [xdg])
      assert {"home-agent", _} = named(dir, [])
    end

    test "an empty value counts as unset", %{tmp_dir: dir} do
      assert {"xdg-agent", _} =
               named(dir, [],
                 set: [{"REX_AGENTS_STATE", ""}, {"XDG_STATE_HOME", Path.join(dir, "xdg")}]
               )

      assert {"home-agent", out} =
               named(dir, [], set: [{"REX_AGENTS_STATE", ""}, {"XDG_STATE_HOME", ""}])

      refute out =~ "relative"
    end

    test "a relative value that decides: no pane name, one line why, no next source",
         %{tmp_dir: dir} do
      for {vars, var, value} <- [
            {[{"REX_AGENTS_STATE", "state"}, {"XDG_STATE_HOME", Path.join(dir, "xdg")}],
             "REX_AGENTS_STATE", "state"},
            {[{"XDG_STATE_HOME", "xdg"}], "XDG_STATE_HOME", "xdg"},
            # rex-agents' shell does not expand ~ inside ${VAR:-…}: relative there too
            {[{"REX_AGENTS_STATE", "~/state"}], "REX_AGENTS_STATE", "~/state"}
          ] do
        assert {"cli-tester", out} = named(dir, vars)

        assert out =~
                 "hub: no name from rex-agents: #{var} is a relative path (\"#{value}\"): " <>
                   "rex-agents and this client would look for names.json in different folders; " <>
                   "not used; using cli-tester\n"
      end

      # a relative XDG_STATE_HOME does not matter while REX_AGENTS_STATE decides
      assert {"state-agent", _} =
               named(dir, [
                 {"REX_AGENTS_STATE", Path.join(dir, "state")},
                 {"XDG_STATE_HOME", "xdg"}
               ])
    end

    test "the lines name the file actually used", %{tmp_dir: dir} do
      state = {"REX_AGENTS_STATE", Path.join(dir, "state")}
      file = Path.join(dir, "state/names.json")
      File.chmod!(file, 0o644)
      {out, 0} = hub(dir, ["whoami"], env: [state])

      assert out =~
               "hub: no name from rex-agents: ~/state/names.json is readable or writable by group or others"

      File.rm!(file)
      {out, 1} = hub(dir, ["mcp"], env: [state])
      assert out =~ "rex-agents has published no names (no ~/state/names.json)"
    end
  end

  # {setup, the added line after "hub: mcp needs --as NAME (or HUB_NAME)"}
  @refusals [
    {:no_file, "rex-agents has published no names (no ~/.local/state/rex-agents/names.json)"},
    {:no_block, "not in a Rex pane (REX_BLOCK is not set)"},
    {:other_pane,
     "~/.local/state/rex-agents/names.json lists no agent for this pane (block:01aa0000-0000-7000-8000-0000000other) yet"},
    {:not_ancestor, "the agent of #{@block} that runs this client is not listed yet (pids "},
    {:mode_group,
     "~/.local/state/rex-agents/names.json is readable or writable by group or others; not used"},
    {:future, "~/.local/state/rex-agents/names.json says it was saved 10 min from now; not used"},
    {:not_json,
     "~/.local/state/rex-agents/names.json is not a names file rex-agents wrote; not used"},
    {:no_pids, "~/.local/state/rex-agents/names.json has no pids for this pane"},
    {:stale,
     "~/.local/state/rex-agents/names.json was saved 11 min ago (rex-agents saves every 2 min: is it running?); not used"},
    {:mode,
     "~/.local/state/rex-agents/names.json is readable or writable by group or others; not used"},
    {:symlink, "~/.local/state/rex-agents/names.json is not a plain file; not used"},
    {:version, "~/.local/state/rex-agents/names.json is version 2; this client reads version 1"},
    {:bad_name,
     ~S(~/.local/state/rex-agents/names.json names this pane "no good", not a valid hub name)}
  ]

  for {case_, line} <- @refusals do
    test "mcp refuses as before, with one line on why: #{case_}", %{tmp_dir: dir} do
      extra = arrange(unquote(case_), dir)
      {out, 1} = hub(dir, ["mcp"], env: extra)
      [first, second] = hub_lines(out)
      assert first == "hub: mcp needs --as NAME (or HUB_NAME)"
      assert second =~ "hub: no name from rex-agents: " <> unquote(line)
    end
  end

  test "the CLI keeps cli-$USER: silent when nothing was published, saying why when refused",
       %{tmp_dir: dir} do
    {out, 0} = hub(dir, ["whoami"])
    refute out =~ "rex-agents"
    assert whoami(out)["name"] == "cli-tester"

    names!(dir, %{"saved_at" => System.os_time(:second) - 700})
    {out, 0} = hub(dir, ["whoami"])

    assert out =~
             "hub: no name from rex-agents: ~/.local/state/rex-agents/names.json was saved 11 min ago"

    assert out =~ "; using cli-tester\n"
    assert whoami(out)["name"] == "cli-tester"
  end

  test "a name the hub chooses: the attach says which names other panes' live agents have", %{
    tmp_dir: dir
  } do
    old = System.get_env("REX_AGENTS_STATE")
    System.put_env("REX_AGENTS_STATE", Path.dirname(path(dir)))

    on_exit(fn ->
      if old,
        do: System.put_env("REX_AGENTS_STATE", old),
        else: System.delete_env("REX_AGENTS_STATE")
    end)

    # each time another process of session claude:pub: the first, and each resume of it
    attach = fn plan ->
      agent = %{
        pid: 4_000_000 + System.unique_integer([:positive]),
        started: "Thu Jan  1 00:00:00 1970",
        base: "pub-claude",
        session: "claude:pub",
        dir: dir
      }

      socket = Hub.Socket.socket_path()
      {:ok, sock} = :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false])
      a = %{harness: "claude", number: %{}, quiet: true}

      {:ok, name, _} =
        HubCli.attach_plan(sock, socket, Map.put(plan, :agent, agent), a, nil)

      :gen_tcp.close(sock)
      eventually(fn -> not Hub.Presence.online?(name) end)
      name
    end

    folder = %{name: nil, source: "folder"}
    assert attach.(%{name: "pane-agent", source: "pane"}) == "pane-agent"

    # listed for this BEAM, another live agent's: not taken from it
    names!(dir)
    assert attach.(folder) == "pub-claude"

    # an old file says nothing of now, as after a restart of the machine
    names!(dir, %{"saved_at" => System.os_time(:second) - 700})
    Hub.repo().delete_all(Ecto.Query.where(Hub.Endpoint, name: "pub-claude"))
    assert attach.(folder) == "pane-agent"
  end

  defp arrange(:no_file, _dir), do: []

  defp arrange(:no_block, dir) do
    names!(dir)
    [{"REX_BLOCK", nil}]
  end

  defp arrange(:other_pane, dir) do
    names!(dir)
    [{"REX_BLOCK", "block:01aa0000-0000-7000-8000-0000000other"}]
  end

  # a live process that is not this client's ancestor (a sibling)
  defp arrange(:not_ancestor, dir) do
    port = Port.open({:spawn_executable, System.find_executable("sleep")}, args: ["30"])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [to_string(pid)]) end)
    names!(dir, %{}, %{"pids" => [pid]})
    []
  end

  defp arrange(:mode_group, dir) do
    File.chmod!(names!(dir), 0o640)
    []
  end

  defp arrange(:future, dir) do
    names!(dir, %{"saved_at" => System.os_time(:second) + 630})
    []
  end

  defp arrange(:not_json, dir) do
    File.write!(path(dir), "not json")
    File.chmod!(path(dir), 0o600)
    []
  end

  defp arrange(:no_pids, dir) do
    names!(dir, %{}, %{"pids" => nil})
    []
  end

  defp arrange(:stale, dir) do
    names!(dir, %{"saved_at" => System.os_time(:second) - 700})
    []
  end

  defp arrange(:mode, dir) do
    File.chmod!(names!(dir), 0o644)
    []
  end

  defp arrange(:symlink, dir) do
    real = names!(dir)
    File.rename!(real, real <> ".real")
    File.ln_s!(real <> ".real", real)
    []
  end

  defp arrange(:version, dir) do
    names!(dir, %{"version" => 2})
    []
  end

  defp arrange(:bad_name, dir) do
    names!(dir, %{}, %{"hub_name" => "no good"})
    []
  end
end
