defmodule Hub.IdleReminderTest do
  # The hub's one reminder per request to a Claude Code session that sits idle with it
  # (`Hub.still_open/3`): when it comes, when it does not, what it costs, who sees it.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.{Call, Event}

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubIdle, HubListen, ListenOff, WaitHook]}

  @client Hub.Test.Helpers.client()
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @clean [{"HUB_NAME", nil}, {"REX_BLOCK", nil}, {"REX_SESSION", nil}, {"REX_SERVER", nil}]
  @text "SECRET-BODY-TEXT"
  # the session number w's requests are bound to
  @w "claude:w"

  setup_all do
    compile_client!(@script)
    :ok
  end

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    for name <- ~w(boss w), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})
    :ok
  end

  defp config(values) do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.merge(old, values))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

  # a request of boss's that w's session took `minutes` ago and left open
  defp taken(minutes, attrs \\ []) do
    Hub.repo().insert!(
      struct(
        %Call{
          from_name: "boss",
          from_kind: "session",
          to_name: "w",
          to_kind: "session",
          to_session: @w,
          body: @text,
          status: "delivered",
          deadline_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
          inserted_at: ago(minutes),
          delivered_at: ago(minutes)
        },
        attrs
      )
    )
  end

  defp event(call, kind, minutes),
    do: Hub.repo().insert!(%Event{call_id: call.id, kind: kind, inserted_at: ago(minutes)})

  defp due(number \\ @w), do: Enum.map(Hub.still_open("w", number, 600), & &1.id)
  defp kinds(call), do: Enum.map(Hub.events(call.id), & &1.kind)

  # the hook listener's wait, of a session idle for `idle_s` seconds
  defp args(idle_s, wait_s \\ 1),
    do:
      %{
        "wait_seconds" => wait_s,
        "new_only" => true,
        "since" => DateTime.to_iso8601(DateTime.utc_now()),
        "idle_s" => idle_s
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

  # w's connection, as its hook listener makes it: with its session's number
  defp w, do: attach("w", session: @w, session_from: "hook")

  defp idle(sock, idle_s) do
    {text, false} = call_tool(sock, "inbox", args(idle_s))
    if text == "nothing new", do: nil, else: JSON.decode!(text)
  end

  defp hub(args),
    do:
      System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path() | args],
        env: @clean,
        stderr_to_stdout: true
      )

  describe "what is due" do
    test "a request taken ten minutes ago or more and still open; the longest taken first" do
      b = taken(12)
      a = taken(20)
      _new = taken(5)
      assert due() == [a.id, b.id]
    end

    test "at most five at once" do
      ids = for m <- 27..21//-1, do: taken(m).id
      assert due() == Enum.take(ids, 5)
    end

    test "not one held for its user, a line, one closed, nor one that needs no answer" do
      taken(20, held_at: ago(20), held_reason: "may I?")
      taken(20, status: "said")
      taken(20, status: "answered", answered_at: ago(1))
      taken(20, body: "The build is green. No answer needed.")
      assert due() == []
    end

    test "not after a progress line or a hold in the last half hour; after an older one, yes" do
      for kind <- ~w(progress held resumed), do: 60 |> taken() |> event(kind, 10)
      assert due() == []
      old = taken(60)
      event(old, "progress", 40)
      assert due() == [old.id]
    end

    test "never twice" do
      call = taken(60)
      event(call, "reminded", 45)
      assert due() == []
    end

    test "none while the session waits for a call of its own; one that wants no answer does not count" do
      call = taken(20)
      me = %{name: "w", kind: "session"}
      fyi = %{from: me, to: "boss", body: "All done, no answer needed."}
      {:ok, _} = Hub.call(fyi, dispatch: :none)
      assert due() == [call.id]
      {:ok, own} = Hub.call(%{from: me, to: "boss", body: "which branch?"}, dispatch: :none)
      assert due() == []
      {:ok, _} = Hub.cancel(own.id, "w")
      assert due() == [call.id]
    end

    test "only what is bound to this session: not another's of the name, nor one bound to none" do
      taken(20, to_session: "claude:other")
      # taken by a reader without a number (a shell's `inbox --as`, an older client)
      taken(20, to_session: nil)
      mine = taken(20, to_session: "claude:me")
      assert due("claude:me") == [mine.id]
      # a listener without a number took nothing it can be told of
      assert due(nil) == []
      assert due(:none) == []
    end
  end

  describe "the reminder" do
    # off as built
    setup do
      config(idle_reminders: true)
      :ok
    end

    test "none where reminders are off, whatever a listener sends, and no wake spent; the user's choice goes before the default" do
      file = ListenOff.reminders_file(Hub.Socket.socket_path())
      on_exit(fn -> File.rm(file) end)
      :sys.replace_state(Hub.WakeCap, fn _ -> %{} end)
      config(max_wakes_per_hour: 5, wake_cap_timeout_ms: 60_000)
      call = taken(20)
      w = w()

      unspent = fn ->
        refute "reminded" in kinds(call)
        woken = :sys.get_state(Hub.WakeCap)[{:session, @w}]
        assert woken == nil or woken.wakes == []
      end

      config(idle_reminders: false)
      assert idle(w, 900) == nil
      unspent.()

      config(idle_reminders: true)
      assert {_, 0} = hub(["listen", "reminders", "off"])
      assert idle(w, 900) == nil
      unspent.()

      config(idle_reminders: false)
      assert {_, 0} = hub(["listen", "reminders", "on"])
      # not one that others may have written
      File.chmod!(file, 0o666)
      assert idle(w, 900) == nil
      unspent.()

      File.chmod!(file, 0o600)
      assert idle(w, 900)["reminder"]
    end

    test "comes with the idle session's next wait, once, marked for what it is; both sides see it" do
      call = taken(20)
      w = w()
      {raw, false} = call_tool(w, "inbox", args(900))
      box = JSON.decode!(raw)
      id = call.id

      # which, from whom and since when; not what it says
      assert box["reminder"] == %{
               "idle_min" => 15,
               "calls" => [%{"call_id" => id, "from" => "boss", "taken_min" => 20}]
             }

      refute raw =~ @text
      assert Map.get(box, "requests", []) == []

      eventually(fn -> "reminded" in kinds(call) end)
      assert idle(w, 1_500) == nil

      # still the same open request, for its asker too
      assert %{status: "delivered", held_at: nil} = Hub.repo().get!(Call, id)
      boss = attach("boss")

      for sock <- [w, boss] do
        {text, false} = call_tool(sock, "status", %{"call_id" => id})
        assert JSON.decode!(text)["reminded"] =~ "the hub reminded w of this request once"
      end

      {text, false} = call_tool(boss, "status", %{"call_id" => id, "timeline" => true})
      assert "reminded" in Enum.map(JSON.decode!(text)["timeline"], & &1["kind"])
    end

    test "not before the session is idle long enough, not from a client that does not say, not when off" do
      call = taken(20)
      w = w()
      assert idle(w, 599) == nil
      assert idle(w, nil) == nil
      config(idle_reminder_after_s: 0)
      assert idle(w, 90_000) == nil
      refute "reminded" in kinds(call)
    end

    test "real mail goes first, without it" do
      call = taken(20)

      {:ok, new} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "w", body: "new"}, dispatch: :none)

      w = w()
      box = idle(w, 900)
      assert new.id in Enum.map(box["requests"], & &1["call_id"])
      refute box["reminder"]
      refute "reminded" in kinds(call)
    end

    test "counts against the wake cap, and over it does not come" do
      :sys.replace_state(Hub.WakeCap, fn _ -> %{} end)
      config(max_wakes_per_hour: 1, wake_cap_timeout_ms: 60_000)
      call = taken(20)
      w = w()
      {:ok, token, nil} = Hub.WakeCap.take({:session, @w}, "w")
      assert idle(w, 900) == nil
      refute "reminded" in kinds(call)

      Hub.WakeCap.give_back({:session, @w}, token)
      assert idle(w, 900)["reminder"]
      assert {:capped, _} = Hub.WakeCap.take({:session, @w}, "w")
    end

    test "one in ten seconds, all sessions together: the next waits, and spends no wake" do
      :sys.replace_state(Hub.WakeCap, fn _ ->
        Process.delete(:last_reminder)
        %{}
      end)

      config(max_wakes_per_hour: 5, wake_cap_timeout_ms: 60_000, idle_reminder_gap_ms: 60_000)
      first = taken(20)
      {:ok, _} = Hub.register(%{name: "w2", kind: "session"})
      second = taken(20, to_name: "w2", to_session: "claude:w2")
      assert idle(w(), 900)["reminder"]
      other = attach("w2", session: "claude:w2", session_from: "hook")
      assert idle(other, 900) == nil
      eventually(fn -> "reminded" in kinds(first) end)
      refute "reminded" in kinds(second)
      # given back: the other session's five are all there
      woken = :sys.get_state(Hub.WakeCap)[{:session, "claude:w2"}]
      assert woken == nil or woken.wakes == []

      config(idle_reminder_gap_ms: 0)
      assert idle(other, 900)["reminder"]
    end

    test "a listener that cannot tell is counted until it can, or is gone" do
      taken(20)
      w = w()
      unknown = fn -> call_tool(w, "inbox", Map.put(args(nil), "idle", "unknown")) end
      assert {"nothing new", false} = unknown.()
      assert {"nothing new", false} = unknown.()
      assert Hub.Presence.idle_unknown() == 1
      assert idle(w, 5) == nil
      assert Hub.Presence.idle_unknown() == 0
      unknown.()
      :gen_tcp.close(w)
      eventually(fn -> Hub.Presence.idle_unknown() == 0 end)
    end

    test "one the listener did not confirm comes again; a confirmed one does not" do
      call = taken(20)

      ask = fn sock, ref ->
        send_line(sock, %{
          "type" => "tool",
          "ref" => ref,
          "name" => "inbox",
          "args" => args(900),
          "ack" => true
        })

        {text, false} = await_result(sock, ref)
        text
      end

      w = w()
      assert ask.(w, "a") =~ ~s("reminder")
      :gen_tcp.close(w)
      eventually(fn -> Registry.lookup(Hub.Presence, "w") == [] end)
      refute "reminded" in kinds(call)

      # confirmed with less shown than came (quiet lines left over): the reminder was printed
      w = w()
      assert ask.(w, "b") =~ ~s("reminder")
      send_line(w, %{"type" => "ack", "ref" => "b", "shown" => []})
      eventually(fn -> "reminded" in kinds(call) end)
      assert ask.(w, "c") == "nothing new"
    end
  end

  test "off as built, by one line of the config; never, whatever was chosen, with 0 minutes" do
    built = Config.Reader.read!("config/config.exs", env: :prod)
    assert built[:hub][:hub][:idle_reminders] == false

    assert Hub.idle_reminders() == false
    config(idle_reminders: true)
    assert Hub.idle_reminders() == true
    config(idle_reminder_after_s: 0)
    assert Hub.idle_reminders() == nil
  end

  test "HUB_IDLE_REMINDER_MINUTES sets it for the hub; a bad or negative value keeps the default" do
    read = fn value ->
      System.put_env("HUB_IDLE_REMINDER_MINUTES", value)

      try do
        Config.Reader.read!("config/runtime.exs", env: :dev)[:hub][:hub][:idle_reminder_after_s]
      after
        System.delete_env("HUB_IDLE_REMINDER_MINUTES")
      end
    end

    assert read.("20") == 1_200
    assert read.("0") == 0

    for bad <- ["often", "-1"] do
      assert ExUnit.CaptureIO.capture_io(:stderr, fn -> assert read.(bad) == nil end) =~
               "must be a whole number"
    end
  end

  describe "hub stats" do
    test "how many were reminded of, by what came after" do
      reminded = fn attrs -> 90 |> taken(attrs) |> tap(&event(&1, "reminded", 60)) end
      reminded.(status: "answered", answered_at: ago(50))
      reminded.([]) |> event("progress", 55)
      # a sign from before the reminder is none after it
      open = taken(90)
      event(open, "held", 80)
      event(open, "reminded", 60)
      reminded.(status: "cancelled", answered_at: ago(50))
      # before the window
      2_000 |> taken() |> event("reminded", 1_900)

      assert Hub.Stats.reminders(ago(1_440)) ==
               %{sent: 4, answered: 1, sign: 1, open: 1, closed: 1}

      {out, 0} = hub(["stats", "--full"])

      assert out |> String.split() |> Enum.join(" ") =~
               "Reminded: idle sessions of 4 requests they left open: 1 answered after, " <>
                 "1 got a progress line or a hold, 1 open without, 1 closed without"

      refute out =~ @text
    end
  end

  describe "the client" do
    @tag :tmp_dir
    test "how long a session is idle, from Claude Code's own file; what does not say so is unknown",
         ctx do
      old = System.get_env("CLAUDE_CONFIG_DIR")
      System.put_env("CLAUDE_CONFIG_DIR", ctx.tmp_dir)

      on_exit(fn ->
        if old,
          do: System.put_env("CLAUDE_CONFIG_DIR", old),
          else: System.delete_env("CLAUDE_CONFIG_DIR")
      end)

      dir = Path.join(ctx.tmp_dir, "sessions")
      File.mkdir_p!(dir)
      put = fn text -> File.write!(Path.join(dir, "42.json"), text) end
      # the session's process, as `ps -o lstart` gives its start, and 700 s idle
      session = %{pid: 42, started: "Sat Dec 26 20:00:00 2026"}
      start = DateTime.to_unix(~U[2026-12-26 20:00:00Z], :millisecond)
      at = start + 3_600_000
      now = at + 700_000
      idle = %{"sessionId" => "s-1", "status" => "idle", "statusUpdatedAt" => at}
      look = fn -> HubIdle.look(session, "s-1", now) end

      put.(JSON.encode!(idle))
      assert look.() == {:idle, 700}
      # another session (after `/clear`), another process, a start that does not read as one
      assert HubIdle.look(session, "s-2", now) == :unknown
      assert HubIdle.look(%{session | pid: 43}, "s-1", now) == :unknown
      assert HubIdle.look(nil, "s-1", now) == :unknown
      assert HubIdle.look(session, nil, now) == :unknown

      for started <- [nil, :unknown, "", "yesterday", "Sat Foo 26 20:00:00 2026"],
          do: assert(HubIdle.look(%{session | started: started}, "s-1", now) == :unknown)

      # known not to be idle
      for other <- [
            %{idle | "status" => "busy"},
            %{idle | "status" => "shell"},
            Map.put(idle, "waitingFor", "permission prompt")
          ] do
        put.(JSON.encode!(other))
        assert look.() == :busy
      end

      # no time in ms: none, text, 0, in seconds; in the future; before the process started
      for bad <- ["yesterday", nil, 0, div(at, 1000), 1.5, now + 1_000, start - 60_000] do
        put.(JSON.encode!(%{idle | "statusUpdatedAt" => bad}))
        assert {bad, look.()} == {bad, :unknown}
      end

      # longer than Claude Code keeps the hook that asks: 24.8 days
      put.(JSON.encode!(idle))
      day = 86_400_000
      assert HubIdle.look(session, "s-1", at + 24 * day) == {:idle, 24 * 86_400}
      assert HubIdle.look(session, "s-1", at + 25 * day) == :unknown

      for text <- ["not json", "[]", "{}", JSON.encode!(Map.delete(idle, "status"))] do
        put.(text)
        assert look.() == :unknown
      end

      put.(JSON.encode!(%{idle | "status" => "sleeping"}))
      assert look.() == :unknown
    end

    @tag :tmp_dir
    test "a client the suite starts never looks into the real home for a session's file", ctx do
      # the client the tests run, its last line (the run) asking what a hook would open
      lines = @client |> File.read!() |> String.trim_trailing() |> String.split("\n")
      look = Path.join(ctx.tmp_dir, "look.exs")
      File.write!(look, Enum.join(Enum.drop(lines, -1) ++ ["IO.write(HubIdle.file(1))"], "\n"))
      root = Application.fetch_env!(:hub, :test_root)

      # with the environment a test hands on, and with none
      for env <- [[], [{"CLAUDE_CONFIG_DIR", nil}], [{"CLAUDE_CONFIG_DIR", ""}]] do
        assert {file, 0} = System.cmd("elixir", [look], env: env)
        assert file == Path.join([root, "client", "claude-config", "sessions", "1.json"])
      end

      # nor is the folder of whoever runs the suite handed on
      assert System.get_env("CLAUDE_CONFIG_DIR") == nil
    end

    test "a step after the takeover is tried again when it fails or raises, not when it is held" do
      count = :counters.new(1, [])

      step = fn results ->
        :counters.put(count, 1, 0)

        fn ->
          :counters.add(count, 1, 1)

          case Enum.at(results, :counters.get(count, 1) - 1) do
            :raise -> raise "no ps"
            result -> result
          end
        end
      end

      error = {:error, "the lock kept changing"}
      assert WaitHook.again(step.([error, :raise, {:ok, 1}]), [0, 0, 0]) == {:ok, 1}
      assert :counters.get(count, 1) == 3
      assert WaitHook.again(step.([{:held, %{}}, {:ok, 1}]), [0]) == {:held, %{}}
      assert :counters.get(count, 1) == 1
      assert WaitHook.again(step.([error, error, {:ok, 1}]), [0]) == error
      assert {:error, "it failed (RuntimeError)"} = WaitHook.again(step.([:raise]), [])
    end

    test "whether a hook can take a name is seen before any lock changes" do
      root = Application.fetch_env!(:hub, :test_root)
      dir = Path.join(root, "locks-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([dir, "hub", "listen"]))

      for d <- [dir, Path.join(dir, "hub"), Path.join([dir, "hub", "listen"])],
          do: File.chmod!(d, 0o700)

      on_exit(fn -> File.rm_rf!(dir) end)
      socket = Path.join(dir, "hub.sock")

      pid = String.to_integer(System.pid())
      started = HubListen.started(pid)
      # two live sessions (this process and the first one), and a live holder of the locks
      own = %{"pid" => pid, "started" => started}
      other = %{"pid" => 1, "started" => HubListen.started(1)}
      holder = %{"pid" => pid, "started" => started, "kind" => "hook", "session" => own}
      at = "work@" <> HubListen.key(own)

      put = fn name, info ->
        File.write!(Path.join([dir, "hub", "listen", name]), JSON.encode!(info))
      end

      stop = Map.put(own, "withheld", true)
      assert HubListen.busy(socket, "work", own, stop) == nil
      # another session's hook has the name lock: each session has its own
      put.("work", %{holder | "session" => other})
      assert HubListen.busy(socket, "work", own, stop) == nil
      # this session's own, whose text is shown: it stays
      put.(at, holder)

      assert HubListen.busy(socket, "work", own, stop) =~
               "held by hook pid #{pid} (this session's)"

      # one whose text may be withheld is replaced; at a SessionStart any is
      put.(at, Map.put(holder, "withheld", true))
      assert HubListen.busy(socket, "work", own, stop) == nil
      put.(at, holder)
      assert HubListen.busy(socket, "work", own, own) == nil
      # a `next` from outside any session keeps the name
      put.("work", %{holder | "kind" => "next", "session" => nil})
      assert HubListen.busy(socket, "work", own, own) == "work is held by next pid #{pid}"

      assert HubListen.unnamed(socket, own) == nil
      put.("~session@" <> HubListen.key(own), holder)
      assert %{"pid" => ^pid} = HubListen.unnamed(socket, own)
      assert HubListen.unnamed(socket, other) == nil
    end

    test "`listen reminders off|on`: a file beside the list, listening untouched" do
      socket = Hub.Socket.socket_path()
      file = ListenOff.reminders_file(socket)
      on_exit(fn -> File.rm(file) end)
      assert ListenOff.reminders(socket) == nil
      assert {"not chosen here: " <> out, 0} = hub(["listen", "reminders"])
      assert out =~ "off, unless the hub is set otherwise"

      assert {"on: " <> _, 0} = hub(["listen", "reminders", "on"])
      assert ListenOff.reminders(socket) == true
      assert {"on: " <> _, 0} = hub(["listen", "reminders"])
      assert {"on already: " <> _, 0} = hub(["listen", "reminders", "on"])

      assert {"off: " <> out, 0} = hub(["listen", "reminders", "off"])
      assert out =~ "listening goes on"
      assert ListenOff.reminders(socket) == false
      assert {:ok, []} = ListenOff.read(socket)
      assert {"off: " <> _, 0} = hub(["listen", "reminders"])
      assert {"off already: " <> _, 0} = hub(["listen", "reminders", "off"])
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

      # only an "on" of this user's own, that nobody else can write, turns anything on
      for text <- ["", "maybe\n"] do
        File.write!(file, text)
        assert ListenOff.reminders(socket) == false
      end

      File.write!(file, "on\n")
      assert ListenOff.reminders(socket) == true
      File.chmod!(file, 0o666)
      assert ListenOff.reminders(socket) == false
      File.rm!(file)
      File.ln_s!("/dev/null", file)
      assert ListenOff.reminders(socket) == false
      File.rm!(file)
      assert {out, 2} = hub(["listen", "reminders", "maybe"])
      assert out =~ "or `reminders` and then off or on"
    end
  end
end
