defmodule Hub.NamesTest do
  # Name ownership on the hub socket: claim, prove, take over, and read-only looks.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import ExUnit.CaptureLog
  alias Hub.Endpoint

  setup do
    on_exit(fn -> Hub.Test.Helpers.stop_connections() end)
    :ok
  end

  # Run the writes on the real sandbox connection, then roll back instead of committing.
  defmodule RollbackRepo do
    use Ecto.Repo,
      otp_app: :hub,
      adapter: Ecto.Adapters.SQLite3,
      default_dynamic_repo: Hub.Repo

    @impl true
    def prepare_transaction(fun, opts) do
      {fn ->
         fun.()
         rollback(:rollback)
       end, opts}
    end
  end

  defp put_hub_env(extra) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp endpoint(name), do: Hub.repo().get_by!(Endpoint, name: name)
  defp sha256(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower)

  defp refute_in_ledger(secret) do
    for e <- Hub.repo().all(Hub.Event) do
      refute inspect({e.body, e.meta}) =~ secret
    end
  end

  test "the first attach owns the name; the hub keeps only the secret's hash" do
    {_sock, welcome} = attach_welcome("alice")
    secret = welcome["secret"]
    assert is_binary(secret) and byte_size(secret) >= 43
    assert endpoint("alice").secret_hash == sha256(secret)

    # proving it: no new secret is handed out
    {_sock, again} = attach_welcome("alice")
    assert again["type"] == "welcome"
    refute Map.has_key?(again, "secret")
    refute_in_ledger(secret)
  end

  test "an attach without the secret, or with a wrong one, is refused and changes nothing" do
    _ = attach("alice", harness: "claude")
    hash = endpoint("alice").secret_hash

    assert {:rejected, %{"reason" => reason}} = attach("alice", secret: nil, harness: "codex")
    assert reason =~ "alice is owned by another session"
    assert reason =~ "hub/names/alice next to the hub socket"
    assert reason =~ "--takeover"

    assert {:rejected, %{"reason" => wrong} = reply} =
             attach("alice", secret: "not-it-s3cr3t", harness: "codex")

    refute Map.has_key?(reply, "retry")
    refute wrong =~ "s3cr3t"
    assert %{secret_hash: ^hash, harness: "claude"} = endpoint("alice")
  end

  test "a rolled-back named attach tells the client to retry and leaves the owner in place" do
    {owner, %{"secret" => secret}} = attach_welcome("alice")
    put_hub_env(repo: RollbackRepo)

    {reply, log} =
      with_log(fn -> attach("alice", takeover: true, description: "private-attach-text") end)

    assert {:rejected, %{"type" => "rejected", "retry" => true, "reason" => reason}} = reply
    assert reason == "the hub could not finish attaching this session; retry in a minute"
    assert log =~ ":rollback"
    refute log =~ secret
    refute log =~ "private-attach-text"
    assert endpoint("alice").secret_hash == sha256(secret)
    assert {_, false} = call_tool(owner, "whoami", %{})
  end

  test "an endpoint registered before ownership is claimed by its next attach" do
    {:ok, _} = Hub.register(%{name: "old-timer", kind: "session"})
    assert endpoint("old-timer").secret_hash == nil

    {_sock, welcome} = attach_welcome("old-timer", secret: nil)
    assert endpoint("old-timer").secret_hash == sha256(welcome["secret"])
  end

  # The shared sandbox runs these one after another, so this checks the outcome only; the
  # stale-read tests below drive the compare-and-set and the losing insert directly.
  test "of racing first attaches exactly one owns the name" do
    replies =
      1..6
      |> Task.async_stream(fn _ -> elem(attach_welcome("racer"), 1) end, max_concurrency: 6)
      |> Enum.map(fn {:ok, reply} -> reply end)

    {welcomes, others} = Enum.split_with(replies, &(&1["type"] == "welcome"))
    assert [%{"secret" => secret}] = welcomes
    assert length(others) == 5
    assert Enum.all?(others, &(&1["reason"] =~ "racer is owned by another session"))
    assert endpoint("racer").secret_hash == sha256(secret)
  end

  test "a claim or takeover decided on a stale read loses to the one that committed" do
    _ = attach("alice")
    fresh = endpoint("alice")

    # read while alice was still unowned: the compare-and-set fails, and the retry against
    # the committed row refuses (no secret)
    assert {:error, reason} = Hub.Tools.own(%{fresh | secret_hash: nil}, %{}, 1)
    assert reason =~ "alice is owned by another session"

    # a takeover decided on an older hash: the retry takes over from the current one
    stale = %{fresh | secret_hash: String.duplicate("0", 64)}
    assert {:ok, %{secret: s, took_over: true}} = Hub.Tools.own(stale, %{"takeover" => true}, 1)
    assert endpoint("alice").secret_hash == sha256(s)
    assert endpoint("alice").secret_hash != fresh.secret_hash
  end

  test "a first attach whose insert loses uses the existing row as it is" do
    _ = attach("alice", harness: "claude")
    before = endpoint("alice")

    assert {:ok, ep} = Hub.Tools.insert("alice", %{"harness" => "codex"})
    assert ep.id == before.id
    assert endpoint("alice") == before
  end

  test "a cli attach (a hub command, a session's wait hook) keeps the harness the session set" do
    session = attach("alice", harness: "claude", push: true)
    # the session's wait hook and a `hub` command in its shell, while the session is attached
    _hook = attach("alice", harness: "cli")
    assert endpoint("alice").harness == "claude"

    {text, false} = call_tool(session, "agents", %{})

    assert %{"harness" => "claude"} =
             Enum.find(JSON.decode!(text)["endpoints"], &(&1["name"] == "alice"))

    # what it sends is from the session's harness too
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})
    cli = attach("alice", harness: "cli")
    {_, false} = call_tool(cli, "ask", %{"to" => "bob", "request" => "x", "wait_seconds" => 0})
    assert [%{from_via: "claude"}] = Hub.repo().all(Hub.Call)

    # another agent's harness does replace it, and a cli attach fills an empty one
    _ = attach("alice", harness: "codex")
    assert endpoint("alice").harness == "codex"
    {:ok, _} = Hub.register(%{name: "carol", kind: "session"})
    assert endpoint("carol").harness in [nil, ""]
    _ = attach("carol", harness: "cli")
    assert endpoint("carol").harness == "cli"
  end

  test "--takeover issues a new secret and the old holder's next call says why it lost the name" do
    old = attach("alice", push: true)
    old_secret = secret("alice")
    [old_conn] = Hub.Presence.holders("alice")
    waiting = tool(old, "inbox", %{"wait_seconds" => 30})
    eventually(fn -> :sys.get_state(old_conn).waits != %{} end)

    {new, welcome} = attach_welcome("alice", secret: nil, takeover: true)
    assert welcome["took_over"] == %{"connected_holders" => 1}
    assert new_secret = welcome["secret"]
    refute new_secret == old_secret
    assert endpoint("alice").secret_hash == sha256(new_secret)

    # the waiting call ends with the reason, the next one too, then the connection closes
    assert {reason, true} = await_result(old, waiting)
    assert reason =~ "alice was taken over by another session (--takeover)"
    assert {^reason, true} = call_tool(old, "whoami", %{})
    assert {:error, :closed} = recv(old, 1_000)

    # only the new connection is present; the old secret no longer works
    eventually(fn -> Hub.Presence.holders("alice") |> length() == 1 end)
    assert {:rejected, _} = attach("alice", secret: old_secret)
    assert {_, false} = call_tool(new, "whoami", %{})

    [event] = Hub.repo().all(from e in Hub.Event, where: e.kind == "endpoint_taken_over")
    assert event.meta == %{"name" => "alice", "connected_holders" => 1}
    refute_in_ledger(new_secret)
  end

  # A client that stopped waiting (or died) before the welcome came: the hub commits the new
  # secret's hash, then cannot hand the secret over. It must not leave the name locked.
  describe "a welcome the client never got" do
    # Attaches NAME on a connection the client closes before the hub has read the line.
    defp lost_welcome(name, attach_fields) do
      before = for {_, pid, _, _} <- DynamicSupervisor.which_children(Hub.ConnSup), do: pid

      {:ok, sock} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      conn =
        eventually(fn ->
          Enum.find(
            for({_, pid, _, _} <- DynamicSupervisor.which_children(Hub.ConnSup), do: pid),
            &(&1 not in before)
          )
        end)

      ref = Process.monitor(conn)
      :sys.suspend(conn)

      send_line(
        sock,
        Map.merge(%{"type" => "attach", "name" => name, "harness" => "test"}, attach_fields)
      )

      :gen_tcp.close(sock)
      :sys.resume(conn)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end

    test "a short run that took a folder name nobody held: said, no warning; the next run " <>
           "takes the name" do
      Logger.put_module_level(Hub.Conn, :info)
      on_exit(fn -> Logger.delete_module_level(Hub.Conn) end)
      :ets.delete_all_objects(Hub.Stats.Reclaims)

      # a process of our own as the run's agent, and a run before it that has ended
      run = fn ->
        port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["60"]])
        {:os_pid, pid} = Port.info(port, :os_pid)
        on_exit(fn -> System.cmd("kill", ["#{pid}"], stderr_to_stdout: true) end)
        {:ok, started} = Hub.AgentProc.started_at(pid)
        %{"pid" => pid, "started" => started, "base" => "run-antigravity"}
      end

      ended = fn agent ->
        System.cmd("kill", ["#{agent["pid"]}"], stderr_to_stdout: true)
        eventually(fn -> not Hub.AgentProc.alive?(Hub.AgentProc.key(agent)) end, 300)
      end

      first = run.()
      attach = %{"type" => "attach", "harness" => "antigravity", "agent" => first}
      {:ok, %{name: "run-antigravity"}, info} = Hub.Tools.attach(attach)
      refute info[:reclaimed]
      hash = endpoint("run-antigravity").secret_hash
      ended.(first)

      second = run.()

      log =
        capture_log(fn ->
          lost_welcome(nil, %{"agent" => second, "harness" => "antigravity"})
        end)

      assert log =~
               "[info] hub: the session that took run-antigravity closed its connection before " <>
                 "the hub's answer reached it; its new secret was withdrawn, and no running " <>
                 "session held the name"

      refute log =~ "[warning]"
      # the claim was made, and its secret is withdrawn
      assert %{agent_key: key, secret_hash: ^hash} = endpoint("run-antigravity")
      assert key == Hub.AgentProc.key(second)
      ended.(second)

      {:ok, %{name: "run-antigravity"}, info} = Hub.Tools.attach(%{attach | "agent" => run.()})
      assert info.reclaimed
      assert endpoint("run-antigravity").secret_hash == sha256(info.secret)
    end

    test "a first claim is undone, so the next attach claims the name" do
      {:ok, _} = Hub.register_session("alice", nil)
      log = capture_log(fn -> lost_welcome("alice", %{}) end)
      assert endpoint("alice").secret_hash == nil
      assert log =~ "the welcome for alice did not reach the client"

      {_sock, welcome} = attach_welcome("alice", secret: nil)
      assert welcome["type"] == "welcome"
      assert endpoint("alice").secret_hash == sha256(welcome["secret"])
    end

    test "a welcome the hub could only send after its deadline is not sent; the claim is undone" do
      put_hub_env(attach_deadline_ms: 100)
      test = self()

      # the attach waits on the (shared, sandboxed) database connection, held elsewhere
      holder =
        Task.async(fn ->
          Hub.repo().transaction(fn ->
            send(test, :holding)
            Process.sleep(400)
          end)
        end)

      assert_receive :holding, 2_000

      {reply, log} =
        with_log(fn -> attach("slow", secret: nil) end)

      Task.await(holder)
      # marked as the hub being busy, so `next` keeps going
      assert {:rejected, %{"reason" => reason, "retry" => true}} = reply
      assert reason == "the hub took too long to attach slow (database busy); retry in a minute"
      assert log =~ "the welcome for slow did not reach the client (the hub took too long)"
      assert endpoint("slow").secret_hash == nil

      put_hub_env(attach_deadline_ms: 45_000)
      {_sock, welcome} = attach_welcome("slow", secret: nil)
      assert endpoint("slow").secret_hash == sha256(welcome["secret"])
    end

    test "a claim is undone when a database step after it fails" do
      {:ok, _} = Hub.register_session("alice", nil)
      {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

      {:ok, call} =
        Hub.call(%{from: %{name: "bob", kind: "session"}, to: "alice", body: "q"},
          dispatch: :none
        )

      later = DateTime.add(DateTime.utc_now(), 600, :second)

      Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^call.id),
        set: [next_attempt_at: later]
      )

      # `wake` re-arms the waiting call; the update fails as a busy database would make it
      Hub.repo().query!("""
      CREATE TRIGGER fail_wake BEFORE UPDATE ON hub_calls
      BEGIN SELECT RAISE(ABORT, 'database busy (test)'); END
      """)

      {reply, log} = with_log(fn -> attach("alice", secret: nil) end)

      assert {:rejected, %{"reason" => "hub error attaching; retry in a minute", "retry" => true}} =
               reply

      assert log =~
               "the welcome for alice did not reach the client (the attach failed after the claim)"

      assert endpoint("alice").secret_hash == nil
      assert Registry.lookup(Hub.Presence, "alice") == []

      Hub.repo().query!("DROP TRIGGER fail_wake")
      {_sock, welcome} = attach_welcome("alice", secret: nil)
      assert endpoint("alice").secret_hash == sha256(welcome["secret"])
    end

    test "a takeover is undone, so the old secret still works" do
      _ = attach("alice")
      old_secret = secret("alice")
      hash = endpoint("alice").secret_hash
      stop_connections()

      log = capture_log(fn -> lost_welcome("alice", %{"takeover" => true}) end)
      assert log =~ "the welcome for alice did not reach the client"
      assert log =~ "its new secret was withdrawn"
      assert endpoint("alice").secret_hash == hash

      {_sock, welcome} = attach_welcome("alice", secret: old_secret)
      assert welcome["type"] == "welcome"
      refute Map.has_key?(welcome, "secret")
    end
  end

  test "an undo does not touch a name another session took over since" do
    {:ok, _} = Hub.register_session("carol", nil)
    attach = %{"type" => "attach", "name" => "carol", "harness" => "test"}
    {:ok, _, lost} = Hub.Tools.attach(attach)
    {:ok, _, taker} = Hub.Tools.attach(Map.put(attach, "takeover", true))
    assert endpoint("carol").secret_hash == taker.hash

    refute Hub.Tools.undo_rotation("carol", lost)
    assert endpoint("carol").secret_hash == taker.hash
  end

  test "--takeover with the name's current secret still takes it over" do
    old = attach("alice")
    old_secret = secret("alice")

    # the same names file: the taker sends the secret the old holder has
    {new, welcome} = attach_welcome("alice", secret: old_secret, takeover: true)
    assert welcome["took_over"] == %{"connected_holders" => 1}
    assert new_secret = welcome["secret"]
    refute new_secret == old_secret

    assert {reason, true} = call_tool(old, "whoami", %{})
    assert reason =~ "alice was taken over by another session (--takeover)"
    assert {_, false} = call_tool(new, "whoami", %{})

    [event] = Hub.repo().all(from e in Hub.Event, where: e.kind == "endpoint_taken_over")
    assert event.meta == %{"name" => "alice", "connected_holders" => 1}
    refute_in_ledger(new_secret)
  end

  test "a takeover of a name nobody is connected as says so" do
    sock = attach("alice")
    :gen_tcp.close(sock)
    eventually(fn -> not Hub.Presence.online?("alice") end)

    {_sock, welcome} = attach_welcome("alice", secret: nil, takeover: true)
    assert welcome["took_over"] == %{"connected_holders" => 0}
  end

  test "a refused takeover does not rotate the secret" do
    _ = attach("alice")
    hash = endpoint("alice").secret_hash

    {_sock, reply} =
      attach_welcome("alice", secret: nil, takeover: true, harness: String.duplicate("x", 41))

    assert %{"type" => "rejected", "reason" => "attach refused: harness" <> _} = reply
    assert endpoint("alice").secret_hash == hash
    assert {_, false} = attach("alice") |> call_tool("whoami", %{})
  end

  test "an attach that fails inside the hub is refused without logging its line" do
    # a repo that is not there: the attach's first read raises inside the hub
    put_hub_env(repo: Hub.NamesTest.NoRepo)

    log =
      capture_log(fn ->
        # not a busy database: retrying would fail the same way, so no retry mark
        assert {:rejected, %{"reason" => "hub error attaching"} = reply} =
                 attach("alice", secret: "s3cr3t-presented")

        refute Map.has_key?(reply, "retry")
      end)

    assert log =~ ~s(hub attach of "alice" failed: function Hub.NamesTest.NoRepo.)
    refute log =~ "s3cr3t-presented"
  end

  test "a crash report shows no attach line" do
    status = %{message: {:tcp, :sock, ~s({"type":"attach","secret":"s3cr3t"}\n)}, state: %{}}
    refute inspect(Hub.Conn.format_status(status)) =~ "s3cr3t"
    assert Hub.Conn.format_status(%{message: :other}) == %{message: :other}
  end

  test "read-only: agents needs no secret, whoami and status on an owned name do" do
    _ = attach("alice")
    stranger = attach("alice", register: false, secret: nil)
    assert {agents, false} = call_tool(stranger, "agents", %{})
    assert agents =~ "alice"
    assert {refused, true} = call_tool(stranger, "whoami", %{})
    assert refused =~ "alice is owned by another session; whoami needs its secret"
    {:ok, _} = Hub.register(%{name: "bob", kind: "session"})

    {:ok, call} =
      Hub.call(%{from: %{name: "alice", kind: "session"}, to: "bob", body: "x"}, dispatch: :none)

    assert {refused, true} = call_tool(stranger, "status", %{"call_id" => call.id})
    assert refused =~ "status needs its secret"

    owner = attach("alice", register: false)
    assert {whoami, false} = call_tool(owner, "whoami", %{})
    assert Jason.decode!(whoami)["name"] == "alice"
    assert {status, false} = call_tool(owner, "status", %{"call_id" => call.id})
    assert Jason.decode!(status)["to"] == "bob"

    _ = attach("alice", takeover: true)

    for {name, args} <- [{"status", %{"call_id" => call.id}}, {"status", %{}}, {"whoami", %{}}] do
      assert {why, true} = call_tool(owner, name, args)
      assert why =~ "taken over"
    end

    assert {_, false} = call_tool(owner, "agents", %{})
    assert {_, false} = call_tool(owner, "channel", %{"channel" => "#ro"})

    # read-only never claims or takes over
    {reader, look} = attach_welcome("nobody-yet", register: false, takeover: true)
    refute Map.has_key?(look, "secret")
    refute Hub.repo().get_by(Endpoint, name: "nobody-yet")
    assert {_, false} = call_tool(reader, "whoami", %{})
    _ = attach("nobody-yet")
    assert {why, true} = call_tool(reader, "whoami", %{})
    assert why =~ "claimed"
    refute why =~ "--takeover"
  end

  test "registration counts a letter and its combining accent as one character" do
    description = String.duplicate("e\u0301", 500)
    harness = String.duplicate("e\u0301", 40)
    attrs = %{name: "alice", kind: "session", description: description, harness: harness}

    assert {:ok, _} = Hub.register(attrs)

    assert {:error, "description " <> _} =
             Hub.register(%{attrs | description: description <> "x"})

    assert {:error, "harness " <> _} = Hub.register(%{attrs | harness: harness <> "x"})
  end

  describe "a session name registered ahead (mix hub.register_session)" do
    test "keeps requests until the first attach, which claims the name as usual" do
      assert {:ok, %{kind: "session"}} = Hub.register_session("later", "second worker")

      assert {:error, "later is already registered; nothing changed"} =
               Hub.register_session("later")

      entry = Enum.find(Hub.directory(local_only: true), &(&1.name == "later"))
      assert %{never_attached: true, online: false, description: "second worker"} = entry
      assert Enum.at(Mix.Tasks.Hub.Endpoints.row(entry), 5) == "never"

      assert Jason.decode!(Hub.directory_json(local_only: true))["endpoints"]
             |> Enum.find(&(&1["name"] == "later"))
             |> Map.fetch!("never_attached")

      a = attach("alice")
      {sent, false} = call_tool(a, "ask", %{"to" => "later", "request" => "start on this"})
      assert sent =~ "sent to later"
      assert endpoint("later").secret_hash == nil

      {sock, welcome} = attach_welcome("later")
      assert %{"type" => "welcome", "secret" => secret} = welcome
      assert endpoint("later").secret_hash == sha256(secret)
      {inbox, false} = call_tool(sock, "inbox", %{})
      assert [%{"request" => "start on this"}] = Jason.decode!(inbox)["requests"]

      entry = Enum.find(Hub.directory(local_only: true), &(&1.name == "later"))
      refute Map.has_key?(entry, :never_attached)
      assert %DateTime{} = Enum.at(Mix.Tasks.Hub.Endpoints.row(entry), 5)
    end

    test "is refused for a name a session already attached as, which keeps its secret" do
      {_sock, %{"secret" => secret}} = attach_welcome("taken")

      assert {:error, "taken is already registered; nothing changed"} =
               Hub.register_session("taken", "other")

      assert endpoint("taken").secret_hash == sha256(secret)
      assert endpoint("taken").description == nil
    end

    test "is refused for a bad name" do
      assert {:error, _} = Hub.register_session("no spaces")
    end
  end
end
