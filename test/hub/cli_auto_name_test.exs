defmodule Hub.CliAutoNameTest do
  # The client's name when none is given (HubName in priv/hub/client/names.exs), run as a harness runs
  # it. The agents are perl under a harness's name (a symlink `claude` or `amp` to perl: macOS
  # and Linux take the command name from the link), so the ancestry the client reads is real.
  # HOME is a throwaway directory holding a fake rex-agents names file when a test wants one.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers,
    only: [
      stop_connections: 0,
      await_child: 1,
      await_attach: 1,
      attach: 1,
      detached_port: 2,
      detached_status: 2
    ]

  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @compile {:no_warn_undefined, HubCli}
  @block "block:01aa0000-0000-7000-8000-0000000auto"
  @start_ms Hub.Test.Helpers.child_wait_ms()
  @moduletag :tmp_dir
  # a test may wait for a child more than once (HubHelpers.child_wait_ms/0)
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  setup %{tmp_dir: dir} do
    on_exit(&stop_connections/0)
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for name <- ~w(claude amp node),
        do: File.ln_s!(System.find_executable("perl"), Path.join(bin, name))

    File.mkdir_p!(Path.join(dir, ".local/state/rex-agents"))
    work = Path.join(dir, "my proj")
    File.mkdir_p!(work)

    # Amp's plugin runtime as ps shows it: `amp run …/amp-plugin-runtime-*/plugin-runtime.ts
    # PLUGIN`; here perl by that name runs the script `run` (cwd) and drops the path
    File.write!(Path.join(work, "run"), "shift; exit(system(@ARGV) >> 8);\n")

    # Claude Code respawning itself: the child has the very same arguments
    respawn = Path.join(dir, "respawn.pl")

    File.write!(respawn, """
    if (!$ENV{HUB_TEST_RESPAWNED}) { $ENV{HUB_TEST_RESPAWNED} = 1; exit(system("#{bin}/claude", $0, @ARGV) >> 8) }
    delete $ENV{HUB_TEST_RESPAWNED};
    exit(system(@ARGV) >> 8);
    """)

    # an npm install: node running the package's script; and a person's own node script
    for {path, _} <- [
          {"lib/node_modules/@anthropic-ai/claude-code/cli.js", 0},
          {"own/tool.js", 0}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), "exit(system(@ARGV) >> 8);\n")
    end

    first = Path.join(dir, "first.pl")

    File.write!(
      first,
      "my $n = shift; my @first = splice(@ARGV, 0, $n); system(@first); exit(system(@ARGV) >> 8);\n"
    )

    %{bin: bin, work: work, respawn: respawn, first: first}
  end

  # The client under `chain`, outermost first: "claude"/"amp" (perl by that name), :sh (a
  # shell that stays), or "perl" (a program of its own). Returns {pid of the outermost, port}.
  defp start(ctx, chain, args, env \\ []) do
    socket = ctx[:socket] || Hub.Socket.socket_path()
    hub = [System.find_executable("elixir"), @client, "--socket", socket | args]

    argv =
      chain
      |> Enum.reverse()
      |> Enum.reduce(hub, fn
        :sh, inner ->
          ["/bin/sh", "-c", ~s("$0" "$@"; exit $?) | inner]

        :amp_plugin, inner ->
          [
            Path.join(ctx.bin, "amp"),
            "run",
            "/tmp/amp-plugin-runtime-Ab12/plugin-runtime.ts" | inner
          ]

        {:node, script}, inner ->
          [Path.join(ctx.bin, "node"), Path.join(ctx.tmp_dir, script) | inner]

        {:sh, script}, inner ->
          ["/bin/sh", "-c", script | inner]

        # claude that runs `first` (a command of its own) and then `inner` directly under it
        {:first, first}, inner ->
          [Path.join(ctx.bin, "claude"), ctx.first, "#{length(first)}" | first ++ inner]

        :claude_respawn, inner ->
          [Path.join(ctx.bin, "claude"), ctx.respawn | inner]

        "perl", inner ->
          [System.find_executable("perl"), "-e", "exit(system(@ARGV) >> 8)" | inner]

        name, inner ->
          [Path.join(ctx.bin, name), "-e", "exit(system(@ARGV) >> 8)" | inner]
      end)

    env =
      [
        {"HOME", ctx.tmp_dir},
        {"USER", "tester"},
        {"HUB_HEADLESS_TURN", nil},
        {"HUB_NAME", nil},
        {"REX_BLOCK", nil},
        {"REX_AGENTS_STATE", nil},
        {"XDG_STATE_HOME", nil},
        # not a pane under a multiplexer, if the tests run in one
        {"TMUX", nil},
        {"STY", nil},
        {"ZELLIJ", nil},
        {"AMP_CURRENT_THREAD_ID", nil},
        {"AGENT_THREAD_ID", nil},
        {"AMP_RUNNER_SUPERVISOR_PID", nil},
        {"HUB_AMP_THREAD", nil},
        {"CLAUDECODE", nil},
        {"CLAUDE_CODE_SESSION_ID", nil}
      ]
      # the test's own value of a variable wins
      |> then(&Enum.uniq_by(env ++ &1, fn {k, _} -> k end))

    # apart from whatever runs the tests: an agent above would make these agents nested ones
    detached_port(argv, cd: ctx.work, env: env)
  end

  defp collect({_pid, port}, acc \\ "") do
    receive do
      {^port, {:data, data}} -> collect({nil, port}, acc <> data)
      {^port, {:exit_status, status}} -> {acc, detached_status(port, status)}
    after
      @start_ms -> flunk("the client did not finish: #{acc}")
    end
  end

  defp run(ctx, chain, args, env \\ []), do: start(ctx, chain, args, env) |> collect()

  test "Slack dry-run previews invented data without a hub or home writes", ctx do
    ctx = Map.put(ctx, :socket, Path.join(ctx.tmp_dir, "missing.sock"))
    before = Path.wildcard(ctx.tmp_dir <> "/**/*", match_dot: true)
    assert {preview, 0} = run(ctx, [], ~w(person slack setup --dry-run))
    assert preview =~ "Slack beta preview"
    assert preview =~ "Confirmation off"
    assert {^preview, 0} = run(ctx, ["amp"], ~w(person slack setup --dry-run))
    assert before == Path.wildcard(ctx.tmp_dir <> "/**/*", match_dot: true)
  end

  test "Slack reach offers off, all or a list of local Hub names", ctx do
    ctx = Map.put(ctx, :socket, Path.join(ctx.tmp_dir, "missing.sock"))
    assert {help, 0} = run(ctx, [], ~w(person slack reach --help))
    assert help =~ "person slack reach"
    assert help =~ "off, all or comma-separated local Hub names"

    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    assert HubCli.slack_reach_targets("off") == "off"
    assert HubCli.slack_reach_targets("all") == "all"
    assert HubCli.slack_reach_targets("alice") == ["alice"]
    assert HubCli.slack_reach_targets("alice, build-2") == ["alice", "build-2"]

    for bad <- ["", "alice,", "alice,,bob", "alice,bob@remote", "xap" <> "p-invented"] do
      assert HubCli.slack_reach_targets(bad) == :error
    end
  end

  test "Slack rejects extra options and arguments without quoting them or attaching", ctx do
    ctx = Map.put(ctx, :socket, Path.join(ctx.tmp_dir, "missing.sock"))

    for args <- [
          ~w(person slack setup --no-dry-run),
          ~w(person slack setup --dry-run --version),
          ~w(--version person slack setup),
          ~w(person slack setup --harness cli),
          ~w(person slack setup --bot-token=invented),
          ~w(person slack setup --socket) ++ ["xap" <> "p-invented"],
          ~w(person slack setup invented),
          ~w(person slack reach invented),
          ~w(person slack reach --dry-run),
          ~w(person slack reach --version),
          ~w(person slack check invented),
          ~w(person slack check 0),
          ~w(person slack check 23 24),
          ~w(person slack off --dry-run),
          ~w(person slack test)
        ] do
      assert {out, 2} = run(ctx, [], args)
      assert out =~ "person slack"
      refute out =~ "invented"
      refute out =~ "missing.sock"
    end
  end

  test "live Slack commands require a plain terminal before any prompt or socket check", ctx do
    ctx = Map.put(ctx, :socket, Path.join(ctx.tmp_dir, "missing.sock"))

    env = [
      {"ANTIGRAVITY_CONVERSATION_ID", nil},
      {"AMP_RUNNER_SUPERVISOR_PID", nil},
      {"OPENCODE", nil},
      {"CODEX_THREAD_ID", nil},
      {"HUB_TAIL_COLUMNS", "80"}
    ]

    before = Path.wildcard(ctx.tmp_dir <> "/**/*", match_dot: true)
    pipe = {:sh, ~S(printf 'invented\nyes\n' | "$0" "$@")}

    for args <- [~w(setup), ~w(reach), ~w(check), ~w(check 23), ~w(off)] do
      assert {out, 1} = run(ctx, [pipe], ~w(person slack) ++ args, env)
      assert out =~ "no pipes"
      refute out =~ "invented"
      refute out =~ "Local person name"
      refute out =~ "Reach ("
      refute out =~ "missing.sock"
    end

    for op <- ~w(setup reach) do
      assert {out, 1} = run(ctx, ["claude"], ["person", "slack", op], env)
      assert out =~ "outside an agent session"
      refute out =~ "Local person name"
      refute out =~ "Reach ("
    end

    assert before == Path.wildcard(ctx.tmp_dir <> "/**/*", match_dot: true)
  end

  test "Slack diagnostics retain false flags and zero counts but never dump a reply" do
    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))

    text =
      HubCli.slack_status_text(%{
        "status" => "offline",
        "connected" => false,
        "reach" => false,
        "reactions" => false,
        "last_event" => 123,
        "private" => true,
        "unshared" => false,
        "membership" => false,
        "call_id" => 42,
        "root" => false,
        "current" => false,
        "replies" => 0,
        "seen" => 1,
        "state" => "waiting",
        "reason" => "invented message body",
        "binding" => "invented",
        "bot_token" => "invented"
      })

    for key <- ~w(connected reach unshared membership root current),
        do: assert(text =~ "#{key}: false")

    assert HubCli.slack_status_text(%{"reach" => true}) =~ "reach: true"
    assert HubCli.slack_status_text(%{"reach" => "invented"}) == ""
    assert text =~ "reactions: false (text fallback)"

    assert HubCli.slack_status_text(%{"reactions" => true}) ==
             "reactions: true (eyes acknowledgments enabled)"

    assert HubCli.slack_status_text(%{"reactions" => "invented"}) == ""
    assert HubCli.slack_status_text(%{"formatting" => "enabled"}) == "formatting: enabled"

    assert HubCli.slack_status_text(%{"formatting" => "refused"}) ==
             "formatting: refused by Slack (plain text until reconnect)"

    assert HubCli.slack_status_text(%{"formatting" => "invented"}) == ""
    assert text =~ "last_event: 123 (Unix seconds)"
    assert text =~ "replies: 0"
    assert text =~ "call_id: 42"
    assert text =~ "state: waiting"
    refute text =~ "invented"
    assert HubCli.slack_status_text(%{"last_event" => "none"}) == "last_event: none"
  end

  test "person add checks without claiming, then only a plain terminal can use that name", ctx do
    name = "person-shell"
    path = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "names", name])
    add = ["person", "add", name]
    as = ["--as", name]
    env = [{"ANTIGRAVITY_CONVERSATION_ID", nil}]
    assert {_, 2} = run(ctx, [], add ++ ["--takeover"], env)
    assert {_, 1} = run(ctx, [], ["person", "add", "../bad", "--dry-run"], env)
    assert {_, 1} = run(ctx, ["claude"], add, env)
    assert {preview, 0} = run(ctx, [], add ++ ["--dry-run"], env)
    assert preview =~ path
    refute File.exists?(path)
    assert {:error, _} = Hub.resolve(name)

    assert {result, 0} = run(ctx, [], add, env)
    assert result =~ "hub --as #{name} asked"
    refute Hub.Presence.online?(name)
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    secret = File.read!(path)
    assert byte_size(secret) == 43
    refute result =~ secret
    assert {_, 1} = run(ctx, [], add, env)
    assert {_, 1} = run(ctx, [], as ++ ["inbox", "--takeover"], env)
    assert {reason, 1} = run(ctx, ["claude"], as ++ ["asked"], env)
    assert reason =~ "outside an agent session"
    assert File.read!(path) == secret

    caller = attach("questioner")

    {sent, false} =
      Hub.Test.Helpers.call_tool(caller, "ask", %{"to" => name, "request" => "Which day?"})

    [_, id] = Regex.run(~r/call (\d+)/, sent)
    assert {list, 0} = run(ctx, [], as ++ ["asked", "--json"], env)
    assert list =~ "Which day?"
    assert {status, 0} = run(ctx, [], as ++ ["status", id], env)
    assert JSON.decode!(status)["status"] == "pending"
    assert {mail, 0} = run(ctx, [], as ++ ["inbox"], env)
    assert mail =~ "Which day?"
    assert {_, 0} = run(ctx, [], as ++ ["answer", id, "Tuesday"], env)
    assert {reply, false} = Hub.Test.Helpers.call_tool(caller, "status", %{"call_id" => id})
    assert JSON.decode!(reply)["answer"] == "Tuesday"
  end

  test "person pages show whole relisted mail; status takes nothing and pipes keep JSON", ctx do
    name = "reader-page"
    as = ["--as", name]
    env = [{"ANTIGRAVITY_CONVERSATION_ID", nil}]
    tty = [{"HUB_TAIL_COLUMNS", "80"} | env]
    assert {registered, 0} = run(ctx, [], ["person", "add", name], tty)
    assert registered =~ "Next: "
    assert registered =~ "--socket #{Hub.Socket.socket_path()} --as #{name} asked"
    caller = attach("page-asker")
    question = "Which day?\n" <> String.duplicate("choice ", 320) <> "\nLast option"

    {sent, false} =
      Hub.Test.Helpers.call_tool(caller, "ask", %{"to" => name, "request" => question})

    [_, id] = Regex.run(~r/call (\d+)/, sent)
    args = %{"call_id" => id}
    {_, false} = Hub.Test.Helpers.call_tool(caller, "note", Map.put(args, "text", "Before lunch"))
    assert {page, 0} = run(ctx, [], as ++ ["status", id], tty)
    assert page =~ "Call #{id}  from page-asker"
    assert page =~ "Asked  "
    assert page =~ "Deadline  "
    assert page =~ "Last option"
    assert page =~ "Before lunch"
    assert page =~ "--socket #{Hub.Socket.socket_path()} --as #{name} answer #{id} -"
    assert {raw, 0} = run(ctx, [], as ++ ["status", id, "--json"], tty)
    assert %{"status" => "pending", "notes" => [%{"shown" => false}]} = JSON.decode!(raw)
    refute Map.has_key?(JSON.decode!(raw), "asked_at")
    assert {box, 0} = run(ctx, [], as ++ ["inbox"], tty)
    assert box =~ "Inbox for #{name}"
    assert box =~ "New note"
    assert box =~ "Before lunch"
    {raw, false} = Hub.Test.Helpers.call_tool(caller, "status", args)
    assert %{"status" => "delivered", "notes" => [%{"shown" => true}]} = JSON.decode!(raw)

    call = Hub.repo().get!(Hub.Call, String.to_integer(id))

    Hub.repo().update!(
      Ecto.Changeset.change(call, delivered_at: DateTime.add(call.delivered_at, -601))
    )

    update = String.duplicate("Checking ", 15) <> "the last option"
    assert {_, 0} = run(ctx, [], as ++ ["progress", id, update], env)
    assert {pipe, 0} = run(ctx, [], as ++ ["inbox"], env)
    assert {^pipe, 0} = run(ctx, [], as ++ ["inbox", "--json"], tty)
    assert [%{"request_cut" => true, "answer_with" => _} = item] = JSON.decode!(pipe)["requests"]
    refute Map.has_key?(item, "progress")
    assert {again, 0} = run(ctx, [], as ++ ["inbox"], tty)
    assert again =~ "Last option"
    assert again =~ "the last option"
    assert again =~ "--as #{name} answer #{id} -"
    assert {receipt, 0} = run(ctx, [], as ++ ["answer", id, "Tuesday"], tty)
    assert receipt =~ "recorded"
    assert receipt =~ "--as #{name} asked"
    assert {closed, 0} = run(ctx, [], as ++ ["status", id, "--wait", "1"], tty)
    assert closed =~ "Asked  "
    assert closed =~ "Tuesday"
    refute closed =~ "answer #{id} -"
    assert {ordinary, 0} = run(ctx, [], ["--as", "other-reader", "inbox"], tty)
    assert JSON.decode!(ordinary)["requests"] == []
  end

  test "ordinary names that differ only in case keep the last welcome usable", ctx do
    dir = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "names"])
    first = ["--as", "Atlas-case"]
    second = ["--as", "atlas-case"]
    assert {_, 0} = run(ctx, [], first ++ ["inbox"])
    assert File.exists?(Path.join(dir, "Atlas-case"))
    shared_path? = File.exists?(Path.join(dir, "atlas-case"))

    assert {_, 0} = run(ctx, [], second ++ ["inbox"])
    assert {_, 0} = run(ctx, [], second ++ ["asked"])
    assert {_, 0} = run(ctx, [], second ++ ["inbox", "--takeover"])
    assert {_, 0} = run(ctx, [], second ++ ["inbox"])

    unless shared_path? do
      assert {_, 0} = run(ctx, [], first ++ ["asked"])
    end
  end

  describe "person commands with the hub's replies under test control" do
    setup do
      socket = Hub.Test.Helpers.stand_in_path()
      opts = [:binary, packet: :line, ifaddr: {:local, socket}, active: false]
      {:ok, listen} = :gen_tcp.listen(0, opts)
      %{socket: socket, listen: listen}
    end

    test "a welcome without person keeps the terminal inbox as JSON without a directory lookup",
         ctx do
      env = [{"HUB_TAIL_COLUMNS", "80"}, {"ANTIGRAVITY_CONVERSATION_ID", nil}]
      client = start(ctx, [], ["--as", "reader", "inbox"], env)
      {:ok, sock} = :gen_tcp.accept(ctx.listen, @start_ms)
      assert %{"type" => "attach", "terminal" => true} = Hub.Test.Helpers.recv(sock)
      :ok = Hub.Test.Helpers.send_line(sock, %{type: "welcome", name: "reader"})
      assert %{"name" => "inbox", "args" => args, "ref" => ref} = Hub.Test.Helpers.recv(sock)
      refute Map.has_key?(args, "mailbox")
      text = JSON.encode!(%{requests: [], answers: []})
      :ok = Hub.Test.Helpers.send_line(sock, %{type: "tool_result", ref: ref, text: text})
      assert {:error, :closed} = Hub.Test.Helpers.recv(sock, @start_ms)
      assert {out, 0} = collect(client)
      assert String.trim(out) == text
    end

    defp start_add(ctx, name) do
      client = start(ctx, [], ["person", "add", name], [{"ANTIGRAVITY_CONVERSATION_ID", nil}])
      {:ok, check} = :gen_tcp.accept(ctx.listen, @start_ms)
      msg = Hub.Test.Helpers.recv(check, @start_ms)
      assert %{"type" => "person_add", "dry_run" => true, "name" => ^name} = msg
      refute Map.has_key?(msg, "secret")
      {client, check}
    end

    defp reply(sock, msg) do
      :ok = Hub.Test.Helpers.send_line(sock, msg)
      :gen_tcp.close(sock)
    end

    @running "agent-hub 0.1.25 (commit 390b3c4)"
    @installed "agent-hub 0.1.26 (commit b6ec266)"

    defp slack_refusal(ctx, op, reason, welcome) do
      Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))

      client =
        Task.async(fn ->
          Process.put({HubCli, :client_build}, @installed)
          HubCli.slack_refusal(ctx.socket, op, reason)
        end)

      {:ok, sock} = :gen_tcp.accept(ctx.listen, @start_ms)

      assert Hub.Test.Helpers.recv(sock) == %{
               "type" => "attach",
               "register" => false,
               "harness" => "cli",
               "name" => "cli-version"
             }

      reply(sock, Map.merge(%{type: "welcome", build: @running, secret: "invented"}, welcome))
      Task.await(client)
    end

    test "Slack reach reports both builds even before the hub's first upgrade poll", ctx do
      for installed <- [@running, @installed] do
        up = %{installed: installed, restarts: "itself"}
        text = slack_refusal(ctx, "reach", "unavailable", %{upgrade: up})
        assert text =~ "Hub refused Slack reach: unavailable"
        assert text =~ "the running hub is #{@running}, this client is #{@installed}"
        assert text =~ "automatic handover usually happens within about 2 minutes"
        assert text =~ "Try again then"
        refute text =~ "invented"
      end
    end

    test "Slack refusals keep the real failure and respect manual and blocked restarts", ctx do
      manual = %{installed: @installed, restarts: "by_hand"}

      for op <- ~w(verify setup test check off) do
        text = slack_refusal(ctx, op, "hello or attach first", %{upgrade: manual})
        assert text =~ "does not support the Slack beta"
        assert text =~ @running
        assert text =~ "does not restart by itself"
        refute text =~ "2 minutes"
      end

      waiting = %{installed: @installed, restarts: "itself", waiting_for: 2}
      text = slack_refusal(ctx, "off", "files", %{upgrade: waiting})
      assert text =~ "Hub refused Slack off: files"
      assert text =~ "once the 2 turn(s) it started have ended"
      refute text =~ "Try again"
      refute text =~ "2 minutes"
    end

    test "a newer installed hub does not promise to hand over to an old client", ctx do
      newer = "agent-hub 0.1.27 (commit abc1234)"
      welcome = %{build: newer, upgrade: %{installed: newer, restarts: "itself"}}
      text = slack_refusal(ctx, "check", "unavailable", welcome)
      assert text =~ newer
      refute text =~ "automatic handover"
      refute text =~ "Try again"
    end

    test "same build, missing or unsafe build reports leave only the safe refusal", ctx do
      unsafe = "agent-hub 0.1.25-xap" <> "p-invented (commit abc1234)"

      for build <- [@installed, nil, unsafe, "invented\nmessage", %{"text" => "invented"}] do
        assert slack_refusal(ctx, "reach", "unavailable", %{build: build}) ==
                 "Hub refused Slack reach: unavailable"
      end

      assert slack_refusal(ctx, "verify", "invented body", %{type: "rejected"}) ==
               "Hub refused Slack verify"
    end

    defp registration(ctx, name, checks) do
      for check <- checks, do: reply(check, %{type: "person_ok"})
      {:ok, sock} = :gen_tcp.accept(ctx.listen, @start_ms)
      msg = Hub.Test.Helpers.recv(sock, @start_ms)
      assert %{"type" => "person_add", "dry_run" => false, "name" => ^name} = msg
      secret = Map.fetch!(msg, "secret")
      path = Path.join([Path.dirname(ctx.socket), "hub", "names", name])
      assert File.read!(path) == secret
      assert File.stat!(path).links == 1
      {sock, path, secret}
    end

    test "a refusal after saving removes just the rejected secret", ctx do
      name = "person-refused"
      {client, check} = start_add(ctx, name)
      {sock, path, secret} = registration(ctx, name, [check])
      reply(sock, %{type: "rejected", reason: "registration refused: #{secret}"})
      assert {out, 1} = collect(client)
      assert out =~ "registration refused"
      refute out =~ secret
      refute File.exists?(path)
      assert Path.wildcard(path <> "~*") == []
    end

    test "a refusal leaves a changed secret or a replacement file alone", ctx do
      for change <- [:edit, :replace] do
        name = "person-#{change}"
        {client, check} = start_add(ctx, name)
        {sock, path, secret} = registration(ctx, name, [check])

        if change == :edit do
          File.write!(path, "changed")
        else
          File.write!(path <> "~next", secret)
          File.rename!(path <> "~next", path)
        end

        reply(sock, %{type: "rejected", reason: "already registered"})
        assert {out, 1} = collect(client)
        refute out =~ secret
        assert File.read!(path) == if(change == :edit, do: "changed", else: secret)
      end
    end

    test "a lost reply leaves the secret and names its path", ctx do
      name = "person-lost"
      {client, check} = start_add(ctx, name)
      {sock, path, secret} = registration(ctx, name, [check])
      :gen_tcp.close(sock)
      assert {out, 1} = collect(client)
      assert out =~ "kept the secret in #{path}"
      assert out =~ "hub agents --all"
      refute out =~ secret
      assert File.read!(path) == secret
    end

    test "two simultaneous adds pass the check but only one claims the name", ctx do
      name = "person-race"
      {first, check1} = start_add(ctx, name)
      {second, check2} = start_add(ctx, name)
      {sock, path, secret} = registration(ctx, name, [check1, check2])
      :gen_tcp.close(ctx.listen)
      reply(sock, %{type: "person_ok"})

      assert [{won, 0}, {lost, 1}] = Enum.sort_by([collect(first), collect(second)], &elem(&1, 1))
      assert won =~ "Registered #{name}"
      assert lost =~ "cannot claim #{path}"
      assert lost =~ "hub agents --all"
      refute won =~ secret
      refute lost =~ secret
      assert File.read!(path) == secret
      assert Path.wildcard(path <> "~*") == []
    end

    test "an older hub refuses before the client saves a secret", ctx do
      name = "person-older"
      {client, check} = start_add(ctx, name)
      reply(check, %{type: "rejected", reason: "hello or attach first"})
      assert {out, 1} = collect(client)
      assert out =~ "this hub does not know person add"
      refute File.exists?(Path.join([Path.dirname(ctx.socket), "hub", "names", name]))
    end
  end

  # `start/4`, returning once the client has read the names file without its agent and asked
  # the hub, which holds no name for it (`Hub.Tools.unbound/0`): it polls the file from then
  # on, so whatever a test writes next is late for it, however long its start took
  defp start_pending(ctx, chain, args, env) do
    Code.ensure_loaded!(Hub.Tools)
    1 = :erlang.trace_pattern({Hub.Tools, :unbound, 0}, true, [:local])
    :erlang.trace(:new_processes, true, [:call])

    try do
      started = start(ctx, chain, args, env)
      assert_receive {:trace, _, :call, {Hub.Tools, :unbound, []}}, @start_ms
      started
    after
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({Hub.Tools, :unbound, 0}, false, [:local])
    end
  end

  defp whoami(out),
    do: out |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "{")) |> JSON.decode!()

  defp names!(ctx, pids, fields \\ %{}) do
    doc = %{
      "version" => 1,
      "server" => "test",
      "saved_at" => System.os_time(:second) - 5,
      "blocks" =>
        if(pids == :none,
          do: %{},
          else: %{@block => %{"hub_name" => "pane-name", "kind" => "claude", "pids" => pids}}
        )
    }

    path = Path.join(ctx.tmp_dir, ".local/state/rex-agents/names.json")
    tmp = path <> ".tmp"
    File.write!(tmp, JSON.encode!(Map.merge(doc, fields)))
    File.chmod!(tmp, 0o600)
    File.rename!(tmp, path)
  end

  test "in an agent with no name given: <folder>-<harness>, made valid, said in one line", ctx do
    {pid, _} = started = start(ctx, ["claude"], ["whoami"])
    {out, 0} = collect(started)

    assert out =~
             "hub: name my-proj-claude from the folder my-proj (claude, pid #{pid}); the hub keeps it for this agent\n"

    assert %{"name" => "my-proj-claude", "source" => "folder"} = whoami(out)
  end

  # the home directory's name is the user's: it never becomes a hub name
  test "in an agent whose folder is the home directory: home-<harness>", ctx do
    {pid, _} = started = start(ctx, ["amp"], ["whoami"], [{"HOME", ctx.work}])
    {out, 0} = collect(started)

    assert out =~
             "hub: name home-amp from the folder home (amp, pid #{pid}); the hub keeps it for this agent\n"

    assert %{"name" => "home-amp", "source" => "folder"} = whoami(out)
    refute out =~ "my-proj"
  end

  test "the answer-with line's --as NAME works for a folder name, from any shell", ctx do
    {out, 0} = run(ctx, ["claude"], ["whoami"])
    assert %{"name" => "my-proj-claude"} = whoami(out)
    # a plain program, not the agent: the name and its secret file, as a copied command has
    {out, 0} = run(ctx, ["perl"], ["--as", "my-proj-claude", "whoami"])
    assert %{"name" => "my-proj-claude", "source" => "as"} = whoami(out)
  end

  test "every command from the agent's shell gets the agent's name", ctx do
    twice = ~s("$0" "$@" && "$0" "$@")

    hub = [
      System.find_executable("elixir"),
      @client,
      "--socket",
      Hub.Socket.socket_path(),
      "whoami"
    ]

    {out, 0} =
      port_run(ctx, [
        Path.join(ctx.bin, "claude"),
        "-e",
        "exit(system(@ARGV) >> 8)",
        "/bin/sh",
        "-c",
        twice | hub
      ])

    names =
      for line <- String.split(out, "\n"),
          String.starts_with?(line, "{"),
          do: JSON.decode!(line)["name"]

    assert names == ["my-proj-claude", "my-proj-claude"]
  end

  test "a second live agent in the folder gets -2", ctx do
    # the first agent stays alive (perl sleeps after its command) while the second asks
    first = ~s[system(@ARGV); sleep 20; exit 0]

    hub = [
      System.find_executable("elixir"),
      @client,
      "--socket",
      Hub.Socket.socket_path(),
      "whoami"
    ]

    holder = port_start(ctx, [Path.join(ctx.bin, "claude"), "-e", first | hub])

    await_child(fn -> Hub.repo().get_by(Hub.Endpoint, name: "my-proj-claude") end)

    {out, 0} = run(ctx, ["claude"], ["whoami"])
    assert whoami(out)["name"] == "my-proj-claude-2"
    Port.close(holder)
  end

  test "--as and HUB_NAME still win; a plain program or a hub-run turn stays cli-$USER", ctx do
    {out, 0} = run(ctx, ["claude"], ["--as", "typed", "whoami"])
    assert %{"name" => "typed", "source" => "as"} = whoami(out)

    {out, 0} = run(ctx, ["claude"], ["whoami"], [{"HUB_NAME", "from-env"}])
    assert %{"name" => "from-env", "source" => "env"} = whoami(out)

    # perl under its own name is no harness: a person's tool, not an agent
    {out, 0} = run(ctx, ["perl"], ["whoami"])
    assert whoami(out)["name"] == "cli-tester"
    refute out =~ "from the folder"

    {out, 0} = run(ctx, ["claude"], ["whoami"], [{"HUB_HEADLESS_TURN", "1"}])
    assert whoami(out)["name"] == "cli-tester"
  end

  test "a pane's agent not listed yet: waited for, then the pane's name (pid late)", ctx do
    names!(ctx, [1])

    {pid, _} =
      started =
      start_pending(ctx, ["claude"], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [pid])
    {out, 0} = collect({pid, elem(started, 1)})
    assert out =~ "hub: name pane-name from rex-agents (pane #{@block})"
    assert %{"name" => "pane-name", "source" => "pane"} = whoami(out)
  end

  test "a pane with no entry yet: waited for, then the pane's name (entry late)", ctx do
    names!(ctx, :none)

    {pid, port} =
      start_pending(ctx, ["claude"], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [pid])
    {out, 0} = collect({pid, port})
    assert %{"name" => "pane-name", "source" => "pane"} = whoami(out)
  end

  test "a pane that never lists the agent: the folder name after the wait, naming both", ctx do
    names!(ctx, [1])
    t0 = System.monotonic_time(:millisecond)

    {out, 0} =
      run(ctx, ["claude"], ["whoami"], [{"REX_BLOCK", @block}, {"HUB_PANE_WAIT_MS", "1500"}])

    assert System.monotonic_time(:millisecond) - t0 >= 1_500

    assert out =~
             ~r/hub: rex-agents gave this pane no name within 1 s \(the agent of #{@block} that runs this client is not listed yet \(pids 1\)\); the hub chooses one from the folder \(my-proj-claude\)\n/

    assert whoami(out)["name"] == "my-proj-claude"
  end

  test "a stale names file is refused at once, without waiting", ctx do
    names!(ctx, [1], %{"saved_at" => System.os_time(:second) - 700})
    t0 = System.monotonic_time(:millisecond)

    {out, 0} =
      run(ctx, ["claude"], ["whoami"], [{"REX_BLOCK", @block}, {"HUB_PANE_WAIT_MS", "20000"}])

    assert System.monotonic_time(:millisecond) - t0 < 15_000

    assert out =~
             "hub: no name from rex-agents: ~/.local/state/rex-agents/names.json was saved 11 min ago"

    assert whoami(out)["name"] == "my-proj-claude"
  end

  # rex-agents saves every 2 min by writing a new file and renaming it over the old one; a
  # client that reads while that rename lands reads again, it does not refuse the file (and
  # with it the pane's name for its agent's whole life)
  test "a names file replaced while the client reads it is read again, not refused", ctx do
    names!(ctx, :none)
    # the hub tells the client no name is bound to its agent yet: the client polls the names
    # file from then on, so the renames start there, whatever the client's start took
    Code.ensure_loaded!(Hub.Tools)
    1 = :erlang.trace_pattern({Hub.Tools, :unbound, 0}, true, [:local])
    :erlang.trace(:new_processes, true, [:call])

    try do
      {pid, port} =
        start(ctx, ["claude"], ["whoami"], [{"REX_BLOCK", @block}, {"HUB_PANE_WAIT_MS", "15000"}])

      assert_receive {:trace, _, :call, {Hub.Tools, :unbound, []}}, @start_ms
      # about ten of the client's polls (one each 500 ms), each while the file is renamed over
      # as fast as this process can (paced even by 1 ms, the old client was rarely caught)
      until = System.monotonic_time(:millisecond) + 5_000

      Stream.repeatedly(fn -> names!(ctx, :none) end)
      |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < until end)
      |> Stream.run()

      names!(ctx, [pid])
      {out, 0} = collect({pid, port})
      assert %{"name" => "pane-name", "source" => "pane"} = whoami(out), out
    after
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({Hub.Tools, :unbound, 0}, false, [:local])
    end
  end

  # replaced on every read of one poll (here by a writer far faster than rex-agents) is still
  # being written, not wrong: the next poll reads it again, the agent gets the pane's name.
  # The file lists no pids, so a poll that does not run out of reads waits too: the test
  # needs one poll in about twelve to read a replaced file five times running.
  test "a names file replaced on every read leaves the client waiting, not refused", ctx do
    names!(ctx, :none)
    path = Path.join(ctx.tmp_dir, ".local/state/rex-agents/names.json")
    doc = File.read!(path)
    Code.ensure_loaded!(Hub.Tools)
    1 = :erlang.trace_pattern({Hub.Tools, :unbound, 0}, true, [:local])
    :erlang.trace(:new_processes, true, [:call])

    try do
      {pid, port} =
        start(ctx, ["claude"], ["whoami"], [{"REX_BLOCK", @block}, {"HUB_PANE_WAIT_MS", "30000"}])

      assert_receive {:trace, _, :call, {Hub.Tools, :unbound, []}}, @start_ms

      # renames for 6 s (about twelve polls), as fast as perl can
      {_, 0} =
        System.cmd(System.find_executable("perl"), [
          "-MTime::HiRes=time",
          "-e",
          ~S"""
          my ($p, $doc) = @ARGV; my $end = time + 6; my $i = 0;
          while (time < $end) {
            my $t = "$p.tmp" . $i++; open(my $f, '>', $t) or die;
            print $f $doc; close $f; chmod 0600, $t; rename $t, $p or die
          }
          """,
          path,
          doc
        ])

      names!(ctx, [pid])
      {out, 0} = collect({pid, port})
      assert %{"name" => "pane-name", "source" => "pane"} = whoami(out), out
    after
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({Hub.Tools, :unbound, 0}, false, [:local])
    end
  end

  test "Amp: its plugin runtime (amp run …/plugin-runtime.ts) takes the pane's name", ctx do
    names!(ctx, :none)

    {pid, port} =
      start_pending(ctx, ["amp", :amp_plugin], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [pid])
    {out, 0} = collect({pid, port})
    assert %{"name" => "pane-name", "source" => "pane"} = whoami(out)
  end

  test "Amp: an amp started through a shell inside the listed amp is a nested agent", ctx do
    names!(ctx, :none)

    {pid, port} =
      start_pending(ctx, ["amp", :sh, "amp"], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [pid])
    {out, 0} = collect({pid, port})

    assert out =~
             ~r/hub: no name from rex-agents: amp \(pid \d+\) runs between this client and the agent of #{@block}/

    # the nested amp is an agent of its own: it gets a folder name
    assert whoami(out)["name"] == "my-proj-amp"
  end

  test "Amp: the folder name belongs to the main amp, not its plugin runtime", ctx do
    {pid, _} = started = start(ctx, ["amp", :amp_plugin], ["whoami"])
    {out, 0} = collect(started)
    assert out =~ "hub: name my-proj-amp from the folder my-proj (amp, pid #{pid});"
  end

  test "Claude Code respawned (the same arguments) is the agent itself: its name, its pane",
       ctx do
    {pid, _} = started = start(ctx, [:claude_respawn], ["whoami"])
    {out, 0} = collect(started)
    assert out =~ "hub: name my-proj-claude from the folder my-proj (claude, pid #{pid});"

    names!(ctx, :none)

    {pid, port} =
      start_pending(ctx, [:claude_respawn], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [pid])
    {out, 0} = collect({pid, port})
    assert %{"name" => "pane-name", "source" => "pane"} = whoami(out)
  end

  test "an agent exec'd directly under one of the same name is its own: no outer name", ctx do
    # `sh -c 'claude -p …'` that exec'd: nothing between the two, other arguments
    {outer, _} = started = start(ctx, ["claude", "claude"], ["whoami"])
    {out, 0} = collect(started)
    [_, pid] = Regex.run(~r/from the folder my-proj \(claude, pid (\d+)\)/, out)
    refute String.to_integer(pid) == outer

    # the outer agent holds its name while the nested one asks: the nested one gets -2
    hub = [
      System.find_executable("elixir"),
      @client,
      "--socket",
      Hub.Socket.socket_path(),
      "whoami"
    ]

    {out, 0} =
      run(ctx, [{:first, hub}, "claude"], ["whoami"])

    assert [%{"name" => "my-proj-claude"}, %{"name" => "my-proj-claude-2", "source" => "folder"}] =
             for(
               line <- String.split(out, "\n"),
               String.starts_with?(line, "{"),
               do: JSON.decode!(line)
             )

    # Amp alike: an amp that is not its plugin runtime is an agent of its own
    {outer, _} = started = start(ctx, ["amp", "amp"], ["whoami"])
    {out, 0} = collect(started)
    [_, pid] = Regex.run(~r/from the folder my-proj \(amp, pid (\d+)\)/, out)
    refute String.to_integer(pid) == outer

    names!(ctx, :none)

    {outer, port} =
      start_pending(ctx, ["claude", "claude"], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "15000"}
      ])

    names!(ctx, [outer])
    {out, 0} = collect({outer, port})

    assert out =~
             ~r/no name from rex-agents: claude \(pid \d+\) runs between this client and the agent/

    assert %{"name" => "my-proj-claude", "source" => "folder"} = whoami(out)
  end

  test "mcp under an agent starts with no name, and keeps the hub's name across reconnects",
       ctx do
    {pid, port} =
      port_apart(
        ctx,
        [
          Path.join(ctx.bin, "claude"),
          "-e",
          "exit(system(@ARGV) >> 8)",
          System.find_executable("elixir"),
          @client,
          "--socket",
          Hub.Socket.socket_path(),
          "mcp",
          "--push"
        ]
      )

    whoami = fn id ->
      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => id,
          "method" => "tools/call",
          "params" => %{"name" => "whoami", "arguments" => %{}}
        }) <> "\n"
      )

      %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} = rpc_reply(port, id)
      JSON.decode!(text)
    end

    Port.command(
      port,
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-06-18"}
      }) <> "\n"
    )

    assert %{"result" => %{"instructions" => _}} = rpc_reply(port, 1, @start_ms)
    await_attach(fn -> Hub.Presence.online?("my-proj-claude") end)
    assert %{"name" => "my-proj-claude", "source" => "folder"} = whoami.(2)

    holders = Hub.Presence.holders("my-proj-claude")
    stop_connections()
    # a new connection, not the old one still on its way out (it attaches again 2 s after the
    # close)
    await_attach(fn ->
      now = Hub.Presence.holders("my-proj-claude")
      now != [] and Enum.all?(now, &(&1 not in holders))
    end)

    assert %{"name" => "my-proj-claude"} = whoami.(3)
    refute Hub.repo().get_by(Hub.Endpoint, name: "my-proj-claude-2")

    lines = Process.get(:lines, [])

    assert Enum.count(
             lines,
             &(&1 =~ "hub: name my-proj-claude from the folder my-proj (claude, pid #{pid})")
           ) == 1

    Port.close(port)
    System.cmd("/bin/kill", ["-TERM", "#{pid}"], stderr_to_stdout: true)
  end

  # The name was the hub's choice (no --as), bound to the agent by an earlier command: the ask
  # holds no secret for it. Losing the hub, it attaches again as it first did, by the agent.
  test "ask --wait as the hub's name for the agent waits again under that name", ctx do
    attach("an-callee")

    both =
      ~s(E="$0"; S="$1"; K="$2"; "$E" "$S" --socket "$K" whoami && ) <>
        ~s(HUB_REWAIT_MS=20000 "$E" "$S" --socket "$K" ask an-callee "q?" --wait 60)

    port =
      port_start(ctx, [
        Path.join(ctx.bin, "claude"),
        "-e",
        "exit(system(@ARGV) >> 8)",
        "/bin/sh",
        "-c",
        both,
        System.find_executable("elixir"),
        @client,
        Hub.Socket.socket_path()
      ])

    first = waiting("my-proj-claude", nil)
    call = Hub.repo().get_by!(Hub.Call, from_name: "my-proj-claude")
    GenServer.stop(first, :normal, 5_000)

    # back under the same name, on its own connection, waiting on the same call
    waiting("my-proj-claude", first)
    {:ok, _} = Hub.answer(call.id, "an-callee", "pong")

    {out, 0} = collect({nil, port})

    assert out =~
             "hub: the hub went away (:closed); reconnected, still waiting for call #{call.id}\n"

    assert out =~ "pong"
    refute out =~ "stays open"
    assert Hub.repo().aggregate(Hub.Call, :count) == 1
    # said by the commands as before; the reconnect says no name
    assert length(Regex.scan(~r/hub: name my-proj-claude/, out)) == 2
  end

  # The binding gone while the ask is away (someone took the name with --takeover): the ask
  # claims no other name for the agent (`bound_only`), and ends as before at its bound.
  test "ask --wait whose name is no longer the agent's claims no new name", ctx do
    attach("an-callee2")

    both =
      ~s(E="$0"; S="$1"; K="$2"; "$E" "$S" --socket "$K" whoami && ) <>
        ~s(HUB_REWAIT_MS=3000 "$E" "$S" --socket "$K" ask an-callee2 "q?" --wait 60)

    port =
      port_start(ctx, [
        Path.join(ctx.bin, "claude"),
        "-e",
        "exit(system(@ARGV) >> 8)",
        "/bin/sh",
        "-c",
        both,
        System.find_executable("elixir"),
        @client,
        Hub.Socket.socket_path()
      ])

    first = waiting("my-proj-claude", nil)
    call = Hub.repo().get_by!(Hub.Call, from_name: "my-proj-claude")

    # unbound before the ask can come back (its connection is not started until then)
    on_exit(fn -> :sys.resume(Hub.ConnSup) end)
    :sys.suspend(Hub.ConnSup)

    try do
      GenServer.stop(first, :normal, 5_000)
      ep = Hub.repo().get_by!(Hub.Endpoint, name: "my-proj-claude")
      Hub.repo().update!(Ecto.Changeset.change(ep, agent_key: nil))
    after
      :sys.resume(Hub.ConnSup)
    end

    {out, 1} = collect({nil, port})
    assert out =~ "call #{call.id} was sent and stays open"
    refute out =~ "reconnected"

    assert ["an-callee2", "my-proj-claude"] ==
             Enum.sort(Enum.map(Hub.repo().all(Hub.Endpoint), & &1.name))
  end

  # NAME's connection, other than `not`, whose `ask` (or `await`) waits
  defp waiting(name, other) do
    await_child(fn ->
      Registry.lookup(Hub.Presence, name)
      |> Enum.find_value(fn {pid, _} ->
        pid != other and map_size(:sys.get_state(pid).waits) == 1 and pid
      end)
    end)
  end

  # The Amp plugin's client (`mcp --harness amp --push`) says no chosen name: the plugin says
  # it itself, and one of an earlier release shows a line it does not know as a diagnostic.
  # Amp's own MCP server (no --push) keeps the line, as `whoami` does (tests above).
  for {label, flags, said} <- [
        {"the plugin's push client", ["--push"], 0},
        {"Amp's MCP server", [], 1}
      ] do
    test "mcp --harness amp under amp: #{label} says the chosen name #{said} time(s)", ctx do
      {pid, port} =
        port_apart(
          ctx,
          [
            Path.join(ctx.bin, "amp"),
            "-e",
            "exit(system(@ARGV) >> 8)",
            System.find_executable("elixir"),
            @client,
            "--socket",
            Hub.Socket.socket_path(),
            "mcp",
            "--harness",
            "amp" | unquote(flags)
          ]
        )

      Process.put(:lines, [])

      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-06-18"}
        }) <> "\n"
      )

      assert %{"result" => _} = rpc_reply(port, 1, @start_ms)
      await_attach(fn -> Hub.Presence.online?("my-proj-amp") end)

      Port.command(
        port,
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "tools/call",
          "params" => %{"name" => "whoami", "arguments" => %{}}
        }) <> "\n"
      )

      %{"result" => %{"content" => [%{"text" => text}]}} = rpc_reply(port, 2)
      assert %{"name" => "my-proj-amp", "source" => "folder"} = JSON.decode!(text)

      lines = Process.get(:lines)
      # any wording of a chosen name, not only today's
      assert Enum.count(lines, &String.starts_with?(&1, "hub: name ")) == unquote(said)

      assert Enum.count(
               lines,
               &(&1 =~ "hub: name my-proj-amp from the folder my-proj (amp, pid #{pid});")
             ) == unquote(said)

      Port.close(port)
      System.cmd("/bin/kill", ["-TERM", "#{pid}"], stderr_to_stdout: true)
    end
  end

  # The JSON-RPC reply with `id`; other lines (stderr) are kept in :lines.
  defp rpc_reply(port, id, timeout \\ @start_ms) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        Process.put(:lines, [line | Process.get(:lines, [])])

        case JSON.decode(line) do
          {:ok, %{"id" => ^id} = reply} -> reply
          _ -> rpc_reply(port, id, timeout)
        end
    after
      timeout -> flunk("no reply #{id}: #{inspect(Process.get(:lines))}")
    end
  end

  defp port_start(ctx, [exe | args], opts \\ []) do
    env =
      [
        {"HOME", ctx.tmp_dir},
        {"USER", "tester"},
        {"HUB_HEADLESS_TURN", nil},
        {"HUB_NAME", nil},
        {"REX_BLOCK", nil},
        {"REX_AGENTS_STATE", nil},
        {"XDG_STATE_HOME", nil},
        # not a pane under a multiplexer, if the tests run in one
        {"TMUX", nil},
        {"STY", nil},
        {"ZELLIJ", nil},
        {"CLAUDECODE", nil},
        {"CLAUDE_CODE_SESSION_ID", nil}
      ]

    Port.open(
      {:spawn_executable, exe},
      [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
        cd: ctx.work,
        env: Enum.map(env, fn {k, v} -> {~c"#{k}", if(v, do: ~c"#{v}", else: false)} end)
      ] ++ opts
    )
  end

  defp port_run(ctx, argv), do: collect({nil, port_start(ctx, argv)})

  # `argv` (an agent first) apart from whatever runs the tests, as `start/4` does, in lines:
  # `{the agent's pid, port}`. An agent above (a Claude Code session running `mix test`) would
  # make it a nested one, whose MCP server has no push.
  defp port_apart(ctx, argv) do
    env = [
      {"HOME", ctx.tmp_dir},
      {"USER", "tester"},
      {"HUB_HEADLESS_TURN", nil},
      {"HUB_NAME", nil},
      {"REX_BLOCK", nil},
      {"REX_AGENTS_STATE", nil},
      {"XDG_STATE_HOME", nil},
      {"TMUX", nil},
      {"STY", nil},
      {"ZELLIJ", nil},
      {"CLAUDECODE", nil},
      {"CLAUDE_CODE_SESSION_ID", nil}
    ]

    detached_port(argv, cd: ctx.work, env: env, line: 1_000_000)
  end

  test "Claude Code installed with npm (node running its package) is claude; a node script is not",
       ctx do
    {out, 0} =
      run(ctx, [{:node, "lib/node_modules/@anthropic-ai/claude-code/cli.js"}], ["whoami"])

    assert %{"name" => "my-proj-claude", "source" => "folder"} = whoami(out)

    {out, 0} = run(ctx, [{:node, "own/tool.js"}], ["whoami"])
    assert %{"name" => "cli-tester"} = whoami(out)

    assert out =~
             ~r/hub: node \(pid \d+\) runs this, but not as an installed Claude Code, Amp or Codex package; using cli-tester \(set HUB_NAME/
  end

  test "the agent key is the same in any time zone: the hub sees the agent alive", ctx do
    go = Path.join(ctx.tmp_dir, "go")
    script = ~s("$0" "$@"; while [ ! -f '#{go}' ]; do sleep 0.1; done)

    {pid, port} =
      start(ctx, ["claude", {:sh, script}], ["whoami"], [{"TZ", "Pacific/Kiritimati"}])

    ep = await_child(fn -> Hub.repo().get_by(Hub.Endpoint, name: "my-proj-claude") end)
    assert ep.agent_key =~ ~r/\A#{pid}@/
    # the hub's own ps (its time zone) reads the same start: alive, so the name is not reclaimed
    assert Hub.AgentProc.alive?(ep.agent_key)
    File.write!(go, "")
    {_out, 0} = collect({pid, port})
  end

  test "a pane's name showing up after the agent was named: the agent keeps its first name",
       ctx do
    names!(ctx, :none)
    go = Path.join(ctx.tmp_dir, "go")
    script = ~s("$0" "$@"; while [ ! -f '#{go}' ]; do sleep 0.1; done; "$0" "$@")

    {pid, port} =
      start(ctx, ["claude", {:sh, script}], ["whoami"], [
        {"REX_BLOCK", @block},
        {"HUB_PANE_WAIT_MS", "0"}
      ])

    await_child(fn -> Hub.repo().get_by(Hub.Endpoint, name: "my-proj-claude") end)
    names!(ctx, [pid])
    File.write!(go, "")
    {out, 0} = collect({pid, port})

    names =
      for line <- String.split(out, "\n"),
          String.starts_with?(line, "{"),
          do: JSON.decode!(line)["name"]

    assert names == ["my-proj-claude", "my-proj-claude"]

    assert out =~
             "hub: this agent is my-proj-claude already; the pane's name pane-name is not taken while it runs"

    refute Hub.repo().get_by(Hub.Endpoint, name: "pane-name")
  end

  describe "the session number (HubNumber in client/names.exs)" do
    test "a command under Claude Code sends its session's number, under --as too", ctx do
      env = [{"CLAUDE_CODE_SESSION_ID", "s-1"}]
      {out, 0} = run(ctx, ["claude"], ["whoami"], env)
      assert %{"session" => "claude:s-1", "session_from" => "env"} = whoami(out)

      {out, 0} = run(ctx, ["claude"], ["--as", "named", "whoami"], env)
      assert %{"name" => "named", "source" => "as", "session" => "claude:s-1"} = whoami(out)
    end

    test "a command under Codex: the start-up thread alone counts for nothing", ctx do
      # CODEX_THREAD_ID is the thread the process started with (`start`): the hub takes it
      # as provisional, so the connection has no number
      File.ln_s!(System.find_executable("perl"), Path.join(ctx.bin, "codex"))
      {out, 0} = run(ctx, ["codex"], ["--as", "cx", "whoami"], [{"CODEX_THREAD_ID", "t-9"}])
      refute Map.has_key?(whoami(out), "session")
    end

    test "a command under Codex sends the thread of the latest prompt its hook wrote", ctx do
      File.ln_s!(System.find_executable("perl"), Path.join(ctx.bin, "codex"))
      go = Path.join(ctx.tmp_dir, "go")

      # the client starts only once the hook's file for the codex process above is written
      wait = ~s(while [ ! -e "#{go}" ]; do sleep 0.05; done; exec "$0" "$@")

      {pid, _} =
        started =
        start(ctx, ["codex", {:sh, wait}], ["--as", "cx", "whoami"], [{"CODEX_THREAD_ID", "t-9"}])

      dir = Path.join([Path.dirname(Hub.Socket.socket_path()), "hub", "codex"])
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      path = Path.join(dir, to_string(pid))
      on_exit(fn -> File.rm(path) end)
      {:ok, lstart} = Hub.AgentProc.started_at(pid)

      doc = %{
        "version" => 1,
        "pid" => pid,
        "started" => lstart,
        # a sub-agent's thread named last for push; the number is the prompt's
        "thread" => "01a1f000-0000-7000-8000-00000000c0d1",
        "prompt_thread" => "01a1f000-0000-7000-8000-00000000c0d0",
        "at" => System.os_time(:millisecond)
      }

      File.write!(path, "")
      File.chmod!(path, 0o600)
      File.write!(path, JSON.encode!(doc))
      File.write!(go, "")

      {out, 0} = collect(started)

      assert %{
               "session" => "codex:01a1f000-0000-7000-8000-00000000c0d0",
               "session_from" => "hook"
             } =
               whoami(out)
    end

    # A process that lives on holds the id it started with, which /clear leaves behind: only
    # its first attach sends it as fresh. Later ones (after a hub restart) send it as `start`.
    test "a client that lives on does not move its process back to the id it started with", ctx do
      started = start(ctx, ["claude"], ["next"], [{"CLAUDE_CODE_SESSION_ID", "s-old"}])
      first = waiting("my-proj-claude", nil)

      [{key, "claude:s-old", "env", _}] =
        :ets.match_object(Hub.Numbers, {:_, "claude:s-old", :_, :_})

      # the session goes on after /clear: a shell command of it reports its new number
      Hub.Numbers.report(%{key: key, number: "claude:s-new", from: "env"})

      # the hub drops the connection, as a restart does: `next` attaches again
      GenServer.stop(first, :normal, 5_000)
      _again = waiting("my-proj-claude", first)

      assert Hub.Numbers.current(key) == "claude:s-new"
      refute Hub.Numbers.ended?("claude:s-new")
      refute Hub.Presence.serving?("claude:s-old")
      require Ecto.Query
      refute Hub.repo().exists?(Ecto.Query.where(Hub.Event, kind: "not_running"))

      {pid, port} = started
      Port.close(port)
      System.cmd("/bin/kill", ["-TERM", "#{pid}"], stderr_to_stdout: true)
    end

    test "none from a program of its own, under Amp, or for an id that is not one", ctx do
      env = [{"CLAUDE_CODE_SESSION_ID", "s-1"}]
      {out, 0} = run(ctx, ["perl"], ["--as", "plain", "whoami"], env)
      refute Map.has_key?(whoami(out), "session")

      {out, 0} = run(ctx, ["amp"], ["--as", "a", "whoami"], env)
      refute Map.has_key?(whoami(out), "session")

      {out, 0} = run(ctx, ["claude"], ["whoami"], [{"CLAUDE_CODE_SESSION_ID", "no/such id"}])
      refute Map.has_key?(whoami(out), "session")
    end
  end
end
