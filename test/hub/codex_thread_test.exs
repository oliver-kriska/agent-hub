defmodule Hub.CodexThreadTest do
  # codex_thread endpoints against a fake `codex` (the `codex_bin` setting). The event shapes
  # are the ones codex-cli 0.169.0 printed in the manager's live runs (2026-11-16):
  # thread.started, turn.started, item.completed {agent_message}, turn.completed; busy is exit
  # 1 with "thread-store conflict: thread ID already has an active writer" on stderr.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  @session "01a1e000-0000-7000-8000-00000000c0de"

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    script = Path.join(tmp, "fake_codex")

    File.write!(script, """
    #!/bin/sh
    printf '%s\\n' "$@" > "$FAKE_CODEX_ARGS"
    pwd > "$FAKE_CODEX_CWD"
    cat > "$FAKE_CODEX_IN"
    case "${FAKE_CODEX_MODE:-ok}" in
      trailing_empty)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"turn.started"}'
        echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"NOGIT"}}'
        echo '{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":""}}'
        echo '{"type":"turn.completed","usage":{}}'
        exit 0 ;;
      fixture)
        cat "$FAKE_CODEX_FIXTURE"; exit "${FAKE_CODEX_EXIT:-1}" ;;
      busy)
        echo "thread-store conflict: thread ID already has an active writer" >&2; exit 1 ;;
      failed)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"turn.started"}'
        echo '{"type":"turn.failed","error":{"message":"You have hit your usage limit."}}'
        exit 1 ;;
      untrusted)
        echo "Not inside a trusted directory and --skip-git-repo-check was not specified." >&2
        exit 1 ;;
      legacy)
        echo 'Error loading config.toml: --profile `local` cannot be used while /home/someone/.codex/config.toml contains legacy `profile = "local"` or `[profiles.local]` config; move those settings into /home/someone/.codex/local.config.toml' >&2
        exit 1 ;;
      unknown)
        echo "secret path /Users/someone/project and the request text" >&2
        echo "second line" >&2
        exit 2 ;;
      silent)
        exit 3 ;;
      unfinished)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"half"}}'
        exit 0 ;;
      nomessage)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"turn.completed","usage":{}}'
        exit 0 ;;
      late_busy)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"turn.started"}'
        echo "thread-store conflict: thread ID already has an active writer" >&2
        exit 1 ;;
      noisy)
        echo '{"type":"thread.started","thread_id":"#{@session}"}'
        echo '{"type":"error","message":"stream reconnecting"}'
        echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"done anyway"}}'
        echo '{"type":"turn.completed","usage":{}}'
        exit 0 ;;
      hang)
        exec sleep 30 ;;
      quoted)
        echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"Codex said: already has an active writer"}}'
        echo "boom" >&2
        exit 1 ;;
    esac
    echo '{"type":"thread.started","thread_id":"#{@session}"}'
    echo '{"type":"turn.started"}'
    echo '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"thinking"}}'
    echo '{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"codex says walnut"}}'
    echo '{"type":"turn.completed","usage":{"input_tokens":1}}'
    """)

    File.chmod!(script, 0o755)
    old = Application.get_env(:hub, :codex_bin)
    Application.put_env(:hub, :codex_bin, script)

    files = %{
      args: Path.join(tmp, "args"),
      cwd: Path.join(tmp, "cwd"),
      input: Path.join(tmp, "in")
    }

    System.put_env("FAKE_CODEX_ARGS", files.args)
    System.put_env("FAKE_CODEX_CWD", files.cwd)
    System.put_env("FAKE_CODEX_IN", files.input)

    on_exit(fn ->
      if old,
        do: Application.put_env(:hub, :codex_bin, old),
        else: Application.delete_env(:hub, :codex_bin)

      Enum.each(
        ~w(FAKE_CODEX_ARGS FAKE_CODEX_CWD FAKE_CODEX_IN FAKE_CODEX_MODE FAKE_CODEX_FIXTURE
          FAKE_CODEX_EXIT),
        &System.delete_env/1
      )

      stop_connections()
    end)

    work = Path.join(tmp, "work")
    File.mkdir_p!(work)

    {:ok, _} =
      Hub.register(%{name: "codex-a", kind: "codex_thread", address: @session, cwd: work})

    Map.merge(files, %{work: work})
  end

  defp call!(id), do: Hub.repo().get!(Call, id)

  defp restore_codex_bin(nil), do: Application.delete_env(:hub, :codex_bin)
  defp restore_codex_bin(old), do: Application.put_env(:hub, :codex_bin, old)

  defp request(body \\ "x") do
    {:ok, _} = Hub.register(%{name: "alice", kind: "session"})

    {:ok, call} =
      Hub.call(%{from: %{name: "alice", kind: "session"}, to: "codex-a", body: body},
        dispatch: :none
      )

    assert :ok = Hub.Adapter.CodexThread.deliver_request(call)
    assert [job] = all_enqueued(worker: Hub.Workers.CodexTurn, args: %{call_id: call.id})
    {call, job}
  end

  defp mode(m), do: System.put_env("FAKE_CODEX_MODE", m)

  test "a request wakes the session with resume, read-only, from its directory; the last message answers",
       ctx do
    a = attach("alice")
    ref = tool(a, "ask", %{"to" => "codex-a", "request" => "which word?", "wait_seconds" => 5})
    id = eventually(fn -> Hub.repo().one(from c in Call, select: c.id) end)
    eventually(fn -> call!(id).status == "delivered" end)

    assert [job] = all_enqueued(worker: Hub.Workers.CodexTurn)
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)

    assert File.read!(ctx.args) |> String.split("\n", trim: true) ==
             [
               "exec",
               "resume",
               "--json",
               "--skip-git-repo-check",
               "-c",
               ~s(sandbox_mode="read-only"),
               @session,
               "-"
             ]

    # macOS's tmp dir resolves through /private, so compare the real paths
    {real, 0} = System.cmd("/bin/pwd", ["-P"], cd: ctx.work)
    assert File.read!(ctx.cwd) == real
    input = File.read!(ctx.input)
    assert input =~ "which word?"
    assert input =~ "sent back to alice as the answer"

    assert {answer, false} = await_result(a, ref)
    assert answer =~ "codex says walnut"
    refute answer =~ "thinking"
    assert %{status: "answered", answer_from: "codex-a", answer_via: "codex"} = call!(id)
  end

  test "workspace-write is passed when the endpoint was registered with it", ctx do
    {:ok, _} =
      Hub.register(%{
        name: "codex-a",
        kind: "codex_thread",
        address: @session,
        cwd: ctx.work,
        sandbox: "workspace-write"
      })

    {_call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert File.read!(ctx.args) =~ ~s(sandbox_mode="workspace-write")
  end

  test "a session running another turn is retried, then the call fails with the reason" do
    mode("busy")
    {call, job} = request()

    assert {:snooze, 60} = perform_job(Hub.Workers.CodexTurn, job.args, meta: %{"snoozed" => 9})
    assert call!(call.id).answer == nil
    assert "codex_thread_busy" in Enum.map(Hub.events(call.id), & &1.kind)

    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args, meta: %{"snoozed" => 10})
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer =~ "the Codex turn failed: Codex session #{@session} is running another turn"
  end

  test "busy is read from stderr only: the model quoting the refusal is a plain failure" do
    mode("quoted")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer =~ "codex exited 1"
  end

  test "a failed turn answers with Codex's own error event" do
    mode("failed")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer == "the Codex turn failed: codex exited 1: You have hit your usage limit."
  end

  # codex-cli 0.169.0's output with no login (an empty CODEX_HOME; ids trimmed)
  test "a turn Codex could not run for want of a login says so in plain words" do
    System.put_env(
      "FAKE_CODEX_FIXTURE",
      Path.expand("../support/fixtures/codex/not_logged_in.jsonl", __DIR__)
    )

    mode("fixture")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)

    assert answer ==
             "the Codex turn failed: codex exited 1: Codex is not logged in for the user " <>
               "running the hub; `codex login`, run as that user, fixes it"

    # Codex's own text, for the person running the hub
    [event] = Enum.filter(Hub.events(call.id), &(&1.kind == "codex_turn_failed"))

    assert event.body =~
             "unexpected status 401 Unauthorized: Missing bearer or basic authentication"

    # the same output with exit 0 (the turn's error read from a finished run)
    System.put_env("FAKE_CODEX_EXIT", "0")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)

    assert call!(call.id).answer ==
             "the Codex turn failed: Codex is not logged in for the user running the hub; " <>
               "`codex login`, run as that user, fixes it"
  end

  test "Codex's errors that already say what to do reach the caller as Codex wrote them", ctx do
    for text <- [
          "You’ve hit your usage limit. Upgrade to Pro, or try again at 3:05 PM.",
          "Your access token could not be refreshed because your refresh token has expired. " <>
            "Please log out and sign in again.",
          # another 401: a key Codex has but the server refuses is not "not logged in"
          "unexpected status 401 Unauthorized: Incorrect API key provided"
        ] do
      fixture = Path.join(ctx.tmp_dir, "turn_failed.jsonl")

      File.write!(fixture, [
        ~s({"type":"thread.started","thread_id":"#{@session}"}\n{"type":"turn.started"}\n),
        JSON.encode!(%{"type" => "turn.failed", "error" => %{"message" => text}}),
        "\n"
      ])

      System.put_env("FAKE_CODEX_FIXTURE", fixture)
      mode("fixture")
      {call, job} = request()
      assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
      assert %{status: "failed", answer: answer} = call!(call.id)
      assert answer == "the Codex turn failed: codex exited 1: " <> text, text
      assert Enum.filter(Hub.events(call.id), &(&1.kind == "codex_turn_failed")) == []
    end
  end

  test "an unknown failure says the exit and stderr's shape; the text goes only to the events" do
    mode("unknown")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)

    assert answer ==
             "the Codex turn failed: codex exited 2 (stderr: 2 line(s), 68 bytes, " <>
               "kept in the call's hub events)"

    refute answer =~ "secret path"
    [event] = Enum.filter(Hub.events(call.id), &(&1.kind == "codex_turn_failed"))
    assert event.body =~ "secret path /Users/someone/project"

    mode("silent")
    {call, job} = request("y")
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)

    assert call!(call.id).answer ==
             "the Codex turn failed: codex exited 3 and printed nothing on stderr"
  end

  test "a turn without turn.completed, or without a message, fails with that reason" do
    mode("unfinished")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert call!(call.id).answer =~ "Codex ended without finishing the turn"

    mode("nomessage")
    {call, job} = request("y")
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert call!(call.id).answer =~ "Codex turn produced no message"
  end

  test "no turn starts for a call that closed before it ran", ctx do
    {call, job} = request()
    {:ok, _} = Hub.cancel(call.id, "alice")

    assert {:cancel, "call #{call.id} is already cancelled"} ==
             perform_job(Hub.Workers.CodexTurn, job.args)

    refute File.exists?(ctx.input)
  end

  test "a Codex turn orphaned by a hub restart is never re-run; its call fails" do
    {call, job} = request()
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "executing"])

    # the Amp worker's reconcile leaves it alone
    assert Hub.Workers.AmpTurn.reconcile_orphans() == 0
    assert Hub.Workers.CodexTurn.reconcile_orphans() == 1
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer =~ "the Codex turn was interrupted by a hub restart"
    assert Repo.get!(Oban.Job, job.id).state == "discarded"
    assert "codex_turn_orphaned" in Enum.map(Hub.events(call.id), & &1.kind)
  end

  test "registration takes a session UUID, an absolute directory and no stronger sandbox" do
    base = %{name: "codex-b", kind: "codex_thread", address: @session, cwd: "/tmp"}

    assert {:error, e} = Hub.register(%{base | address: "--dangerously-bypass"})
    assert e =~ "Codex session id"
    assert {:error, e} = Hub.register(%{base | cwd: "relative/dir"})
    assert e =~ "absolute path"
    assert {:error, e} = Hub.register(Map.put(base, :sandbox, "danger-full-access"))
    assert e =~ "read-only or workspace-write"
    assert {:error, e} = Hub.register(%{base | cwd: "/no/such/dir/for-hub-test"})
    assert e =~ "must be an existing directory"
    assert {:ok, %{sandbox: nil}} = Hub.register(base)

    assert [%{kind: "codex_thread", online: true}] =
             Enum.filter(Hub.directory(), &(&1.name == "codex-b"))
  end

  test "mix hub.register_codex registers it, read-only by default", ctx do
    attrs = Mix.Tasks.Hub.RegisterCodex.attrs("codex-c", @session, cwd: ctx.work)
    assert {:ok, ep} = Hub.register(attrs)
    assert %{kind: "codex_thread", sandbox: "read-only", harness: "codex"} = ep
    assert ep.cwd == Path.expand(ctx.work)

    attrs = Mix.Tasks.Hub.RegisterCodex.attrs("codex-d", @session, sandbox: "danger-full-access")
    assert {:error, e} = Hub.register(attrs)
    assert e =~ "must be read-only or workspace-write"

    assert_raise Mix.Error, ~r/mix hub.register_codex NAME SESSION_ID --cwd DIR/, fn ->
      Mix.Tasks.Hub.RegisterCodex.run(["only-a-name"])
    end

    # --cwd is required: without it bin/hubctl stored the release's own directory
    assert_raise Mix.Error, ~r/--cwd DIR/, fn ->
      Mix.Tasks.Hub.RegisterCodex.run(["codex-e", @session])
    end
  end

  # :code.root_dir() is the release in a release (the Erlang install here), reached by a user
  # through the install's `current` link
  test "a directory inside the release that runs the hub is refused, also through a link", ctx do
    # this VM as a release: RELEASE_ROOT is its own root
    old = System.get_env("RELEASE_ROOT")
    System.put_env("RELEASE_ROOT", to_string(:code.root_dir()))

    on_exit(fn ->
      if old, do: System.put_env("RELEASE_ROOT", old), else: System.delete_env("RELEASE_ROOT")
    end)

    inside = Path.join(to_string(:code.root_dir()), "lib")
    link = Path.join(ctx.tmp_dir, "current")
    File.ln_s!(to_string(:code.root_dir()), link)

    for cwd <- [inside, Path.join(link, "lib"), link] do
      attrs = Mix.Tasks.Hub.RegisterCodex.attrs("codex-r", @session, cwd: cwd)
      assert {:error, e} = Hub.register(attrs)
      assert e =~ "must not be inside the release that runs the hub"
    end

    assert {:ok, _} =
             Hub.register(Mix.Tasks.Hub.RegisterCodex.attrs("codex-r", @session, cwd: ctx.work))
  end

  # from a checkout :code.root_dir() is the Erlang install, not a release
  test "from a checkout there is no release to refuse" do
    old = System.get_env("RELEASE_ROOT")
    System.delete_env("RELEASE_ROOT")

    on_exit(fn ->
      if old, do: System.put_env("RELEASE_ROOT", old), else: System.delete_env("RELEASE_ROOT")
    end)

    inside = Path.join(to_string(:code.root_dir()), "lib")

    assert {:ok, _} =
             Hub.register(Mix.Tasks.Hub.RegisterCodex.attrs("codex-s", @session, cwd: inside))

    # a RELEASE_ROOT inherited from another release is not this VM's
    System.put_env("RELEASE_ROOT", "/some/other/release")

    assert {:ok, _} =
             Hub.register(Mix.Tasks.Hub.RegisterCodex.attrs("codex-s", @session, cwd: inside))
  end

  test "a codex_thread whose last turn found no codex is listed as not runnable, until one runs" do
    old = Application.get_env(:hub, :codex_bin)
    Application.put_env(:hub, :codex_bin, "no-such-codex-for-hub-test")
    on_exit(fn -> restore_codex_bin(old) end)

    entry = fn -> Enum.find(Hub.directory(), &(&1.name == "codex-a")) end
    {_call, job} = request()
    assert %{online: true, woken: true} = entry.()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)

    assert %{online: false, woken: true, offline_reason: reason} = entry.()

    assert reason =~
             ~r/^Codex's CLI was not found on the hub's PATH at the last turn \(call \d+\)$/

    assert Mix.Tasks.Hub.Endpoints.row(entry.()) |> Enum.at(4) == "no: " <> reason

    restore_codex_bin(old)
    {_call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{online: true} = e = entry.()
    assert Mix.Tasks.Hub.Endpoints.row(e) |> Enum.at(4) == "on request"
  end

  test "a busy text after the turn started is a plain failure, never retried" do
    mode("late_busy")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer =~ "codex exited 1"
  end

  test "an error event in a turn that completed with a message does not fail it" do
    mode("noisy")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "answered", answer: "done anyway"} = call!(call.id)
  end

  test "a turn past its timeout is ended and the call fails with that reason" do
    mode("hang")
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.put(old, :codex_turn_timeout_ms, 300))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)

    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)
    assert answer == "the Codex turn failed: Codex turn timed out after 300 ms"
  end

  test "an answer to the session's own call wakes it with the answer when no CLI waits", ctx do
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

    {:ok, call} =
      Hub.call(%{from: %{name: "codex-a", kind: "codex_thread"}, to: "bob", body: "q"},
        dispatch: :none
      )

    {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
    assert :answer_delivered = Hub.dispatch(call.id)
    assert [job] = all_enqueued(worker: Hub.Workers.CodexTurn, args: %{mode: "answer"})
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert File.read!(ctx.input) =~ "Answer through the hub to your call #{call.id}"
    assert File.read!(ctx.input) =~ "bob's answer"
  end

  # The dispatcher read the call; meanwhile the caller's `await` (back after losing the hub)
  # handed the answer back: no turn with it as well, for Codex or Amp.
  test "an answer handed back meanwhile wakes no thread turn" do
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

    for {kind, adapter, worker} <- [
          {"codex_thread", Hub.Adapter.CodexThread, Hub.Workers.CodexTurn},
          {"amp_thread", Hub.Adapter.AmpThread, Hub.Workers.AmpTurn}
        ] do
      {:ok, call} =
        Hub.call(%{from: %{name: "t-" <> kind, kind: kind}, to: "bob", body: "q"},
          dispatch: :none
        )

      {:ok, _} = Hub.answer(call.id, "bob", "bob's answer", dispatch: :none)
      read = Hub.repo().get!(Hub.Call, call.id)
      assert adapter.deliver_answer(read) == :ok
      assert [_] = all_enqueued(worker: worker, args: %{call_id: call.id, mode: "answer"})

      {:ok, _} = Hub.answer(call2 = sent(kind), "bob", "again", dispatch: :none)
      read = Hub.repo().get!(Hub.Call, call2)

      Hub.repo().update!(
        Ecto.Changeset.change(read,
          answer_delivered_at: DateTime.utc_now()
        )
      )

      assert adapter.deliver_answer(read) == :ok
      assert [] = all_enqueued(worker: worker, args: %{call_id: call2})
    end
  end

  defp sent(kind) do
    {:ok, call} =
      Hub.call(%{from: %{name: "t-" <> kind, kind: kind}, to: "bob", body: "q2"}, dispatch: :none)

    call.id
  end

  test "a known refusal before the turn reads as its own reason; its text is in the events" do
    mode("untrusted")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)

    assert answer ==
             "the Codex turn failed: codex exited 1: Codex refused to run in a directory " <>
               "outside a git repository it trusts, although the hub passed --skip-git-repo-check"

    [event] = Enum.filter(Hub.events(call.id), &(&1.kind == "codex_turn_failed"))
    assert event.body =~ "Not inside a trusted directory"
  end

  test "a known refusal's text after a turn started is not taken for the refusal" do
    stdout = ~s({"type":"thread.started","thread_id":"#{@session}"}\n)
    stderr = "Not inside a trusted directory and --skip-git-repo-check was not specified.\n"

    assert {:error, {:stderr, "codex exited 1 (stderr: 1 line(s)" <> _, ^stderr}} =
             Hub.Adapter.CodexThread.outcome({:exit, 1, stdout}, stderr, 1_000, @session)
  end

  test "a workspace-write session may not run in a directory that holds the home or Codex's",
       ctx do
    home = System.user_home!()
    codex = System.get_env("CODEX_HOME") || Path.join(home, ".codex")

    for cwd <- ["/", home, Path.dirname(home), codex], File.dir?(cwd) do
      attrs = %{name: "cx-w", kind: "codex_thread", address: @session, cwd: cwd}
      assert {:error, reason} = Hub.register(Map.put(attrs, :sandbox, "workspace-write"))
      assert reason =~ "must not hold your home directory"
      assert {:ok, _} = Hub.register(Map.put(attrs, :sandbox, "read-only"))
    end

    assert {:ok, _} =
             Hub.register(%{
               name: "cx-w",
               kind: "codex_thread",
               address: @session,
               cwd: ctx.work,
               sandbox: "workspace-write"
             })
  end

  test "a folder that is a link to the home, or reaches it through one, holds the home", ctx do
    link = Path.join(ctx.work, "home-link")
    File.ln_s!(System.user_home!(), link)
    attrs = %{name: "cx-l", kind: "codex_thread", address: @session, sandbox: "workspace-write"}

    for cwd <- [link, Path.join(ctx.work, "home-link/")] do
      assert {:error, reason} = Hub.register(Map.put(attrs, :cwd, cwd))
      assert reason =~ "must not hold your home directory"
    end

    # a folder below the home, reached through the link, holds neither the home nor Codex's
    codex = Path.basename(System.get_env("CODEX_HOME") || ".codex")

    below =
      System.user_home!()
      |> File.ls!()
      |> Enum.reject(&(String.starts_with?(&1, ".") or &1 == codex))
      |> Enum.find(&File.dir?(Path.join(System.user_home!(), &1)))

    if below, do: assert({:ok, _} = Hub.register(Map.put(attrs, :cwd, Path.join(link, below))))
  end

  # codex-cli 0.169.0 ended a live turn with an empty agent message after the answer
  test "an empty agent message after the answer does not replace it" do
    mode("trailing_empty")
    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "answered", answer: "NOGIT"} = call!(call.id)
  end

  test "a codex the hub cannot find says how to point the hub at it" do
    old = Application.get_env(:hub, :codex_bin)
    Application.put_env(:hub, :codex_bin, "no-such-codex-for-hub-test")
    on_exit(fn -> restore_codex_bin(old) end)

    {call, job} = request()
    assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
    assert %{status: "failed", answer: answer} = call!(call.id)

    assert answer ==
             "the Codex turn failed: no-such-codex-for-hub-test was not found on the hub's " <>
               "PATH; start the hub where `no-such-codex-for-hub-test` runs, or set " <>
               "HUB_CODEX_BIN to its full path and restart the hub"
  end

  describe "a Codex profile (codex_profile)" do
    # the Codex home the hub's turns read, with a profile file `local`
    setup %{tmp_dir: tmp} do
      home = Path.join(tmp, "codexhome")
      File.mkdir_p!(home)
      File.write!(Path.join(home, "local.config.toml"), ~s(model_provider = "lmstudio"\n))
      old = System.get_env("CODEX_HOME")
      System.put_env("CODEX_HOME", home)

      on_exit(fn ->
        if old, do: System.put_env("CODEX_HOME", old), else: System.delete_env("CODEX_HOME")
      end)

      %{home: home}
    end

    defp with_profile(ctx, profile) do
      Hub.register(%{
        name: "codex-a",
        kind: "codex_thread",
        address: @session,
        cwd: ctx.work,
        codex_profile: profile
      })
    end

    test "the argument list: --profile NAME before resume, none without one", ctx do
      assert {:ok, ep} = with_profile(ctx, "local")
      assert ep.codex_profile == "local"
      {_call, job} = request()
      assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)

      assert File.read!(ctx.args) |> String.split("\n", trim: true) ==
               [
                 "exec",
                 "--profile",
                 "local",
                 "resume",
                 "--json",
                 "--skip-git-repo-check",
                 "-c",
                 ~s(sandbox_mode="read-only"),
                 @session,
                 "-"
               ]

      ep = %Hub.Endpoint{address: @session, sandbox: "read-only"}
      refute "--profile" in Hub.Adapter.CodexThread.args(ep)
      assert "--profile" in Hub.Adapter.CodexThread.args(%{ep | codex_profile: "local"})
    end

    test "a name Codex would not take, or one that could read as an option, is refused at save",
         ctx do
      for bad <- [
            "-local",
            "--remote",
            "a.b",
            "a b",
            "../local",
            "local/x",
            String.duplicate("a", 65)
          ] do
        assert {:error, e} = with_profile(ctx, bad), inspect(bad)
        assert e =~ "Codex profile name", inspect(bad)
      end
    end

    test "a profile whose file is not in the Codex home is refused at save", ctx do
      assert {:error, e} = with_profile(ctx, "cloud")
      assert e =~ "names no Codex profile: cloud.config.toml"

      # registered again unchanged after its file went: refused too
      assert {:ok, _} = with_profile(ctx, "local")
      File.rm!(Path.join(ctx.home, "local.config.toml"))
      assert {:error, e} = with_profile(ctx, "local")
      assert e =~ "names no Codex profile: local.config.toml"
    end

    test "a relative CODEX_HOME counts as no profile file (Codex would read it from DIR)", ctx do
      File.cd!(Path.dirname(ctx.home), fn ->
        System.put_env("CODEX_HOME", Path.basename(ctx.home))
        assert File.regular?(Path.join(Path.basename(ctx.home), "local.config.toml"))
        assert Hub.Adapter.CodexThread.profile_check("local") == {:error, :missing}
        assert {:error, _} = with_profile(ctx, "local")
      end)
    end

    test "a profile gone by the time of the turn fails the call; Codex is not run", ctx do
      assert {:ok, _} = with_profile(ctx, "local")
      File.rm!(Path.join(ctx.home, "local.config.toml"))
      {call, job} = request()
      assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
      refute File.exists?(ctx.args)
      assert %{status: "failed", answer: answer} = call!(call.id)

      assert answer ==
               "the Codex turn failed: the Codex profile this endpoint runs with is not in the " <>
                 "Codex home of the user running the hub; the turn did not run, rather than run " <>
                 "on the default Codex config"
    end

    test "a stored name that is no profile name is refused at launch too; Codex is not run",
         ctx do
      assert {:ok, ep} = with_profile(ctx, "local")
      # past the changeset, as a hand-edited database would be
      {1, _} =
        Hub.repo().update_all(from(e in Hub.Endpoint, where: e.id == ^ep.id),
          set: [codex_profile: "-x"]
        )

      {call, job} = request()
      assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
      refute File.exists?(ctx.args)
      assert %{status: "failed", answer: answer} = call!(call.id)
      assert answer =~ "is not a profile name; the turn did not run"

      assert_raise ArgumentError, fn ->
        Hub.Adapter.CodexThread.args(%{ep | codex_profile: "-x"})
      end
    end

    test "Codex's refusal of a profile its config.toml still holds reads as our sentence", ctx do
      assert {:ok, _} = with_profile(ctx, "local")
      mode("legacy")
      {call, job} = request()
      assert :ok = perform_job(Hub.Workers.CodexTurn, job.args)
      assert %{status: "failed", answer: answer} = call!(call.id)

      assert answer ==
               "the Codex turn failed: codex exited 1: Codex refused the endpoint's profile: " <>
                 "config.toml still holds a legacy `profile` or `[profiles.…]` entry of that " <>
                 "name, which must move into its own .config.toml"

      refute answer =~ "/home/someone"
      [event] = Enum.filter(Hub.events(call.id), &(&1.kind == "codex_turn_failed"))
      assert event.body =~ "cannot be used while"
    end

    test "an empty --profile is refused, not stored as none" do
      assert_raise Mix.Error, ~r/--profile needs a profile name/, fn ->
        Mix.Tasks.Hub.RegisterCodex.run(["codex-p", @session, "--cwd", "/tmp", "--profile", ""])
      end
    end

    test "the registration says which Codex config the turns run with", ctx do
      attrs =
        Mix.Tasks.Hub.RegisterCodex.attrs("codex-p", @session, cwd: ctx.work, profile: "local")

      assert {:ok, %{codex_profile: "local"} = ep} = Hub.register(attrs)
      assert Mix.Tasks.Hub.RegisterCodex.config_note(ep.codex_profile) == "Codex profile local"
      assert Mix.Tasks.Hub.RegisterCodex.config_note(nil) == "your default Codex config"

      attrs = Mix.Tasks.Hub.RegisterCodex.attrs("codex-q", @session, cwd: ctx.work)
      assert {:ok, %{codex_profile: nil}} = Hub.register(attrs)

      # registered again without --profile: back to the default config
      attrs = Mix.Tasks.Hub.RegisterCodex.attrs("codex-p", @session, cwd: ctx.work)
      assert {:ok, %{codex_profile: nil}} = Hub.register(attrs)
    end

    test "only a Codex thread takes a profile", _ctx do
      assert {:error, e} = Hub.register(%{name: "s-1", kind: "session", codex_profile: "local"})
      assert e =~ "for a Codex thread only"
    end
  end
end
