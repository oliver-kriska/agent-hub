defmodule Hub.LeftoversTest do
  # Hub hook runs that never ended. The process lists are written here, and the one case with a
  # real `ps` asks it about its own stand-in only.
  use ExUnit.Case, async: true
  alias Hub.Leftovers

  @uid 501
  @root "/opt/homebrew/Cellar/agent-hub/0.1.4/libexec"

  # a client as the launcher starts it (rel/overlays/bin/hub), as macOS prints it
  defp client(words, root \\ @root, break \\ "\\012") do
    version = root |> String.split("/") |> Enum.find("9.9.9", &(&1 =~ ~r/\A\d+\.\d+/))

    "#{root}/erts-17.0.5/bin/beam.smp -Bd -S 2:2 -- -root #{root} -home /h/me -- -noshell " <>
      "-config #{root}/releases/#{version}/sys -extra --eval #{break}  Application.load(:hub)" <>
      "#{break}  HubCli.run_or_gone(fn -> HubCli.main(System.argv()) end)#{break} -- #{words}"
  end

  defp ps(pid, args, opts \\ []) do
    "#{String.pad_leading("#{pid}", 5)} #{opts[:ppid] || 1} #{opts[:uid] || @uid} " <>
      "#{opts[:age] || "10-12:46:24"} #{args}\n"
  end

  # with process 1 as on macOS, unless `one` says another
  defp pids(text, one \\ "/sbin/launchd") do
    {found, unsure} = Leftovers.find(ps(1, one, uid: 0, ppid: 0) <> text, @uid)
    assert unsure == []
    Enum.map(found, & &1.pid)
  end

  test "hooks with no parent, oldest first, and only what may be shown of them" do
    text =
      ps(1, "/sbin/launchd", uid: 0, ppid: 0) <>
        ps(10, client("antigravity-hook --listen"), age: "04-07:39:05") <>
        ps(11, client("antigravity-hook", "/h/me/.local/agent-hub/agent-hub-0.1.6-x"),
          age: "10-12:46:24"
        ) <>
        ps(12, client("codex-hook"), age: "06:07:23") <>
        ps(13, client("opencode-hook ses_1", @root, "?"), age: "01:01") <>
        ps(14, client("opencode-hook", @root, " "), age: "01:01") <>
        ps(15, client("codex-hook", "/h/a folder/agent-hub"), age: "01:01")

    assert {[
              %{pid: 11, command: "antigravity-hook", version: "9.9.9", age: 909_984},
              %{pid: 10, command: "antigravity-hook", version: "0.1.4"} = hook,
              %{pid: 12, command: "codex-hook", age: 22_043},
              %{pid: 13, command: "opencode-hook"},
              %{pid: 14, command: "opencode-hook"},
              %{pid: 15, command: "codex-hook"}
            ], []} = Leftovers.find(text, @uid)

    assert Map.keys(hook) |> Enum.sort() == [:age, :command, :pid, :version]
  end

  test "one with its parent, another user's, or a minute old at most is none" do
    hook = client("antigravity-hook --listen")
    assert pids(ps(77, "agy") <> ps(10, hook, ppid: 77)) == []
    assert pids(ps(10, hook, uid: 502)) == []
    assert pids(ps(10, hook, age: "01:00")) == []
    assert pids(ps(10, hook, age: "01:01")) == [10]
  end

  test "in a container process 1 can be the agent, and the hook its own; or an init" do
    hook = ps(10, client("opencode-hook"))

    for agent <- ["opencode", "node /usr/bin/claude", "sh -c init"],
        do: assert(pids(hook, agent) == [])

    for init <- ["/sbin/init splash", "/sbin/docker-init -- opencode", "tini -- claude"],
        do: assert(pids(hook, init) == [10], init)
  end

  test "an init that is not process 1 is another program's: a relay, or a container's shim" do
    hook = ps(10, client("antigravity-hook"), ppid: 77)

    for other <- ["/init", "/sbin/launchd", "tini -- agy", "dumb-init agy"],
        do: assert(pids(ps(77, other) <> hook) == [], other)
  end

  test "a server under an init is in use: it ends when its input closes" do
    for words <- ["mcp", "mcp --harness amp", "opencode-listen"],
        init <- ["/sbin/launchd", "/sbin/docker-init -- hub mcp", "/usr/lib/systemd/systemd"],
        do: assert(pids(ps(10, client(words)), init) == [], words)
  end

  test "one whose parent the list does not show is not known, not none" do
    hook = client("antigravity-hook")
    text = ps(10, hook, ppid: 77, age: "02:00") <> ps(11, hook, age: "03:00", ppid: 78)

    assert {[], [%{pid: 11}, %{pid: 10, command: "antigravity-hook"}]} =
             Leftovers.find(text, @uid)

    # nothing to be unsure about: too young, another user's, a server
    text =
      ps(10, hook, ppid: 77, age: "00:05") <>
        ps(11, hook, ppid: 77, uid: 502) <> ps(12, client("mcp"), ppid: 77)

    assert Leftovers.find(text, @uid) == {[], []}
  end

  test "the version is the release's, not another folder's of that name" do
    root = "/srv/releases/20240101/agent-hub/0.1.5"
    text = ps(1, "init") <> ps(10, client("codex-hook", root))
    assert {[%{version: "0.1.5"}], []} = Leftovers.find(text, @uid)
  end

  test "on Linux a user's systemd takes the orphans" do
    hook = ps(10, client("antigravity-hook"), ppid: 77)
    assert pids(ps(77, "/usr/lib/systemd/systemd --user") <> hook) == [10]
    assert pids(ps(77, "systemd --user") <> hook) == [10]
    assert pids(ps(77, "agy --prompt systemd") <> hook) == []
  end

  test "what a person may have started detached, or what cannot be told, is none" do
    for words <- [
          "tail --channel ops",
          "next",
          "ask bob wait -- antigravity-hook",
          "ask bob x -- codex-hook",
          "wait-hook --rearm",
          "--as me codex-hook",
          "codex-hook-other",
          ""
        ],
        do: assert(pids(ps(10, client(words))) == [], words)

    # the hub itself, another program's runtime, a shell or an editor that names the client
    hub = "#{@root}/erts-17.0.5/bin/beam.smp -- -setcookie X -config #{@root}/releases/0.1.4/sys"
    assert pids(ps(10, hub <> " -extra --no-halt")) == []
    assert pids(ps(10, "/x/erts-17.0.5/bin/beam.smp -extra --eval X -- codex-hook")) == []
    assert pids(ps(10, "/bin/sh -c " <> client("codex-hook"))) == []
    assert pids("not a line of ps\n\n 5 1 501 soon " <> client("codex-hook")) == []
  end

  @tag :tmp_dir
  test "read from a real ps: a stand-in started detached", %{tmp_dir: tmp} do
    root = Path.join(tmp, "Cellar/agent-hub/0.1.4/libexec")
    [beam | words] = String.split(client("antigravity-hook --listen", root, "\n"), " ")

    # perl that sleeps, under the runtime's name; the shell that starts it is gone at once
    {out, 0} =
      System.cmd("bash", [
        "-c",
        ~S|name=$1; shift; (exec -a "$name" perl -e 'sleep 600' -- "$@") </dev/null >/dev/null 2>&1 & echo $!|,
        "start",
        beam | words
      ])

    pid = out |> String.trim() |> String.to_integer()
    on_exit(fn -> System.cmd("kill", ["-9", "#{pid}"], stderr_to_stdout: true) end)
    text = listed(pid)
    uid = File.stat!(tmp).uid

    # what takes an orphan differs (a container, a CI runner): init is written in as its parent
    [_, own, ppid] = Regex.run(~r/\A\s*(#{pid})\s+(\d+)\s/, text)
    init = ps(String.to_integer(ppid), "/usr/lib/systemd/systemd", uid: 0, ppid: 0)
    assert own == "#{pid}"
    # too young yet
    assert Leftovers.find(init <> text, uid) == {[], []}
    aged = String.replace(text, ~r/\A(\s*\d+\s+\d+\s+\d+\s+)[\d:-]+/, "\\g{1}02:00")

    assert Leftovers.find(init <> aged, uid) ==
             {[%{pid: pid, command: "antigravity-hook", version: "0.1.4", age: 120}], []}
  end

  # the stand-in's own line, once it runs under its name
  defp listed(pid, until \\ System.monotonic_time(:millisecond) + 40_000) do
    with {:ok, text} <- Hub.AgentProc.list(Leftovers.columns(), ["-p", "#{pid}"], 10_000),
         true <- text =~ "beam.smp" do
      text
    else
      _ ->
        if System.monotonic_time(:millisecond) > until,
          do: flunk("`ps` did not show the stand-in, PID #{pid}, within 40 s")

        Process.sleep(50)
        listed(pid, until)
    end
  end
end
