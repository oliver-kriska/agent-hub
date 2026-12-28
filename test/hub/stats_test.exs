defmodule Hub.StatsTest do
  # `hub stats`: a read-only summary of the ledger (`Hub.Stats`), asked of the hub as
  # `online` is (one reply, no name, the connection closes), and the client's `stats` for a
  # person. Counts, times and names only: never a message's text.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Endpoint, Event}

  @client Hub.Test.Helpers.client()
  @clean [
    {"HUB_NAME", nil},
    {"REX_BLOCK", nil},
    {"REX_SESSION", nil},
    {"REX_SERVER", nil},
    {"HUB_TAIL_COLUMNS", nil},
    {"NO_COLOR", nil}
  ]
  @body "SECRET-BODY-TEXT"

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -round(s), :second)
  defp later(at, s), do: DateTime.add(at, round(s), :second)

  defp row(attrs) do
    Hub.repo().insert!(
      struct(
        %Call{
          from_name: "boss",
          from_kind: "session",
          to_name: "w",
          to_kind: "session",
          body: @body,
          status: "pending",
          deadline_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        },
        attrs
      )
    )
  end

  defp endpoint(name, harness, seen_days_ago) do
    {:ok, _} = Hub.register(%{name: name, kind: "session"})

    Hub.repo().update_all(from(e in Endpoint, where: e.name == ^name),
      set: [harness: harness, last_seen_at: ago(seen_days_ago * 86_400)]
    )
  end

  defp shown(line, s) do
    Hub.repo().insert!(%Event{
      call_id: line.id,
      kind: "line_shown",
      sender_kind: "hub",
      sender_principal: "test",
      inserted_at: later(line.inserted_at, s)
    })
  end

  defp hub(args, socket \\ Hub.Socket.socket_path(), env \\ []),
    do:
      System.cmd("elixir", [@client, "--socket", socket | args],
        env: Enum.uniq_by(env ++ @clean, &elem(&1, 0)),
        stderr_to_stdout: true
      )

  # a page's text without its line breaks: where a long row goes on is not what is tested
  defp flat(text), do: text |> String.split() |> Enum.join(" ")

  defp connect,
    do:
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

  defp ledger do
    {Hub.repo().all(from c in Call, order_by: c.id),
     Hub.repo().all(from e in Event, order_by: e.id),
     Hub.repo().all(from e in Endpoint, order_by: e.id)}
  end

  # a day of calls: to w (Claude Code) and a (Amp), one older than the window
  defp day do
    endpoint("w", "claude", 0)
    endpoint("a", "amp", 0)
    t1 = ago(100)

    fast =
      row(
        inserted_at: t1,
        delivered_at: later(t1, 5),
        answered_at: later(t1, 35),
        answer_delivered_at: later(t1, 37),
        status: "answered",
        answer: @body
      )

    # text in every place a call or its events keep it: none of it may reach the summary
    Hub.repo().insert!(%Event{
      call_id: fast.id,
      kind: "note",
      sender_kind: "session",
      sender_principal: "test",
      body: @body,
      inserted_at: later(t1, 10)
    })

    t2 = ago(7200)
    slow = row(inserted_at: t2, delivered_at: later(t2, 400), status: "delivered")

    retried =
      row(
        to_name: "a",
        inserted_at: ago(1800),
        attempts: 12,
        last_error: @body,
        held_reason: @body
      )

    # as the hub closes them: every close stamps `answered_at`, a cancel hands back at once
    t3 = ago(5 * 3600)

    expired =
      row(
        inserted_at: t3,
        status: "expired",
        answered_at: later(t3, 3600),
        answer_delivered_at: later(t3, 3602),
        answer: "no answer before the deadline"
      )

    t4 = ago(600)

    cancelled =
      row(
        inserted_at: t4,
        status: "cancelled",
        answered_at: later(t4, 60),
        answer_delivered_at: later(t4, 60)
      )

    old = row(to_name: "a", inserted_at: ago(3 * 86_400), status: "answered")
    said = row(status: "said", inserted_at: ago(50))
    shown(said, 3)
    unshown = row(status: "said", inserted_at: ago(40))

    %{
      fast: fast,
      slow: slow,
      retried: retried,
      expired: expired,
      cancelled: cancelled,
      old: old,
      said: said,
      unshown: unshown
    }
  end

  defp delivered(call, how) do
    Hub.repo().insert!(%Event{
      call_id: call.id,
      kind: "delivered",
      sender_kind: "hub",
      sender_principal: "dispatch",
      meta: how,
      inserted_at: call.delivered_at
    })
  end

  # requests taken by each kind of session; three late, two of those with the callee active
  # on the hub meanwhile
  defp taken_ledger do
    t = ago(3 * 3600)

    take = fn attrs, s ->
      row([inserted_at: t, delivered_at: later(t, s), status: "delivered"] ++ attrs)
    end

    delivered(take.([to_name: "w"], 5), %{"how" => "push", "harness" => "claude"})
    delivered(take.([to_name: "w"], 400), %{"how" => "push", "harness" => "claude"})
    # asked later, after w's ask: nothing of w's between its ask and taking it
    t3 = later(t, 1000)

    delivered(
      row(to_name: "w", inserted_at: t3, delivered_at: later(t3, 900), status: "delivered"),
      %{
        "how" => "waiting",
        "harness" => "claude"
      }
    )

    # w asks something while the 400 s one waits (before the 900 s one is asked: not for that one)
    row(from_name: "w", to_name: "boss", inserted_at: later(t, 200))
    delivered(take.([to_name: "cx"], 2), %{"how" => "push", "harness" => "codex"})
    delivered(take.([to_name: "cp"], 1200), %{"how" => "inbox", "harness" => "codex"})
    # cp answers a call asked two days ago while its own request waits
    row(
      to_name: "cp",
      inserted_at: ago(2 * 86_400),
      delivered_at: ago(2 * 86_400),
      answered_at: later(t, 600),
      status: "answered"
    )

    take.([to_name: "th", to_kind: "codex_thread"], 30)
    # an older row: no delivered event, so the kind is not known
    take.([to_name: "old"], 10)
    t
  end

  describe "taken late" do
    test "taken, late, active in between, median and 90th percentile, by kind of session" do
      taken_ledger()
      s = Hub.Stats.summary()
      # 2, 5, 10, 30, 400, 900, 1200 s
      assert %{
               taken: 7,
               late: 3,
               late_active: 2,
               median_s: 30.0,
               p90_s: 1200.0,
               late_after_s: 300
             } =
               Map.delete(s.taken, :by_kind)

      assert s.taken.by_kind == %{
               "claude_code" => %{
                 taken: 3,
                 late: 2,
                 late_active: 1,
                 median_s: 400.0,
                 p90_s: 900.0
               },
               "codex_push" => %{taken: 1, late: 0, late_active: 0, median_s: 2.0, p90_s: 2.0},
               "codex_inbox" => %{
                 taken: 1,
                 late: 1,
                 late_active: 1,
                 median_s: 1200.0,
                 p90_s: 1200.0
               },
               "hub_run" => %{taken: 1, late: 0, late_active: 0, median_s: 30.0, p90_s: 30.0},
               "unknown" => %{taken: 1, late: 0, late_active: 0, median_s: 10.0, p90_s: 10.0}
             }
    end

    test "only activity between the ask and the taking counts; a request delivered again keeps its first" do
      t = ago(3 * 3600)
      r = row(to_name: "z", inserted_at: t, delivered_at: later(t, 600), status: "delivered")
      delivered(r, %{"how" => "push", "harness" => "claude"})
      # z asks before the ask, and asks and answers after taking it: none of it counts
      row(from_name: "z", to_name: "boss", inserted_at: later(t, -60))
      row(from_name: "z", to_name: "boss", inserted_at: later(t, 700))

      row(
        to_name: "z",
        inserted_at: later(t, 650),
        answered_at: later(t, 900),
        status: "answered"
      )

      # delivered again later (the column moves on; the first event stays first)
      Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^r.id),
        set: [delivered_at: later(t, 5000)]
      )

      delivered(%{r | delivered_at: later(t, 5000)}, %{"how" => "inbox", "harness" => "codex"})

      s = Hub.Stats.summary()
      z = Map.fetch!(s.taken.by_kind, "claude_code")
      assert %{taken: 1, late: 1, late_active: 0, median_s: 600.0} = z
      refute Map.has_key?(s.taken.by_kind, "codex_inbox")

      # the control: an ask of z's in between makes it active
      row(from_name: "z", to_name: "boss", inserted_at: later(t, 300))
      assert %{late_active: 1} = Hub.Stats.summary().taken.by_kind["claude_code"]
    end

    test "none taken: zero, and no median" do
      assert %{taken: 0, late: 0, late_active: 0, median_s: nil, p90_s: nil, by_kind: %{}} =
               Hub.Stats.summary().taken
    end

    test "the kind of session from the call and how it was taken" do
      call = %{to_kind: "session"}

      for {how, kind} <- [
            {%{"harness" => "claude", "how" => "inbox"}, "claude_code"},
            {%{"harness" => "codex", "how" => "push"}, "codex_push"},
            {%{"harness" => "codex", "how" => "waiting"}, "codex_inbox"},
            {%{"harness" => "amp", "how" => "push"}, "amp"},
            {%{"harness" => "antigravity"}, "antigravity"},
            {%{"harness" => "cli"}, "other"},
            {%{"harness" => "zed"}, "other"},
            {%{"how" => "push"}, "unknown"},
            {nil, "unknown"}
          ],
          do: assert(Hub.Stats.taken_kind(call, how) == kind)

      for k <- ~w(amp_thread codex_thread),
          do: assert(Hub.Stats.taken_kind(%{to_kind: k}, nil) == "hub_run")
    end

    test "reads its calls by time and their events by call; the late ones' callee by index" do
      taken_ledger()
      {_, queries} = Hub.Test.QueryPlans.capture(fn -> Hub.Stats.summary(%{days: 7}) end)
      # the delivered events' time and meta (another stats query reads delivered calls too)
      delivered =
        Enum.filter(
          queries,
          &(&1.sql =~ "'delivered'" and &1.sql =~ ~s(."meta" FROM "hub_calls"))
        )

      # the callee's activity: one read of each kind per callee with late requests (w and cp)
      asked = Enum.filter(queries, &(&1.sql =~ ~r/^SELECT \S+\."inserted_at" FROM "hub_calls"/))

      answered =
        Enum.filter(queries, &(&1.sql =~ ~r/^SELECT \S+\."answered_at" FROM "hub_calls"/))

      assert {length(delivered), length(asked), length(answered)} == {1, 2, 2}
      assert Hub.Test.QueryPlans.full_scans(delivered ++ asked ++ answered) == []

      for q <- asked,
          do: assert(Enum.join(Hub.Test.QueryPlans.plan(q), "\n") =~ "from_name_inserted_at")

      for q <- answered,
          do: assert(Enum.join(Hub.Test.QueryPlans.plan(q), "\n") =~ "to_name_status")

      [delivered] = delivered

      how =
        delivered
        |> Hub.Test.QueryPlans.plan()
        |> Enum.join("\n")

      assert how =~ ~r/^SEARCH h0 USING INDEX hub_calls_inserted_at_index/
      assert how =~ "SEARCH h1 USING INDEX hub_events_call_id_index"
    end
  end

  describe "the summary" do
    test "requests and lines of the window, and their times by the callee's harness" do
      day()
      s = Hub.Stats.summary()

      assert s.days == 1

      assert s.requests == %{
               total: 5,
               answered: 1,
               open: 2,
               pending: 1,
               expired: 1,
               cancelled: 1,
               failed: 0
             }

      assert s.lines == %{total: 2, shown: 1, not_shown: 1}

      assert s.delivery == %{
               "claude" => %{"under_10s" => 1, "10s_to_5min" => 0, "over_5min" => 1, "never" => 2},
               "amp" => %{"under_10s" => 0, "10s_to_5min" => 0, "over_5min" => 0, "never" => 1}
             }

      assert s.answer["under_1min"] == 1

      # the expired and the cancelled call are closed, not answered: no answer time, no answer back
      assert s.answer["never"] == 4
      assert s.older_minutes == 60 and s.attempts == 10

      assert s.answer_back == %{
               "under_10s" => 1,
               "10s_to_1min" => 0,
               "over_1min" => 0,
               "not_yet" => 0
             }

      assert s.line_shown == %{"under_10s" => 1, "later" => 0, "never" => 1}
    end

    test "line delays: quiet and waking lines apart, with the median and the worst" do
      # a quiet line is marked so on its `line` event, as Hub.say/2 logs it
      line = fn s_ago, meta ->
        said = row(status: "said", inserted_at: ago(s_ago))

        Hub.repo().insert!(%Event{
          call_id: said.id,
          kind: "line",
          sender_kind: "session",
          sender_principal: "test",
          meta: meta,
          inserted_at: said.inserted_at
        })

        said
      end

      shown(line.(3000, %{"quiet" => true}), 600)
      shown(line.(2500, %{"quiet" => true}), 60)
      shown(line.(2000, %{"quiet" => true}), 1800)
      line.(500, %{"quiet" => true})
      shown(line.(100, %{}), 2)
      shown(row(status: "said", inserted_at: ago(90)), 4)
      # one that wakes its reader only when it sits idle is a quiet line to an older client
      shown(line.(80, %{"quiet" => true, "if_idle" => true}), 7)
      line.(70, %{"quiet" => true, "if_idle" => true})

      assert Hub.Stats.summary().line_delay == %{
               "quiet" => %{shown: 3, not_shown: 1, median_s: 600.0, worst_s: 1800.0},
               "if_idle" => %{shown: 1, not_shown: 1, median_s: 7.0, worst_s: 7.0},
               "waking" => %{shown: 2, not_shown: 0, median_s: 2.0, worst_s: 4.0}
             }

      # what is shown to others knows two kinds
      assert %{waking: %{shown: 2}, quiet: %{shown: 4, median_s: 60.0}} = Hub.Stats.share().lines
    end

    # c: from the Claude Code session `w`, a: to the Amp session `a`, and so on
    defp written(call, kind, at) do
      Hub.repo().insert!(%Event{
        call_id: call.id,
        kind: kind,
        sender_kind: "session",
        sender_principal: "test",
        body: @body,
        inserted_at: at
      })
    end

    test "between harnesses: each message once, for the harness that wrote it" do
      endpoint("w", "claude", 0)
      endpoint("a", "amp", 0)
      to_amp = [from_name: "w", from_via: "claude", to_name: "a", inserted_at: ago(100)]
      to_claude = [from_name: "a", from_via: "amp", to_name: "w", inserted_at: ago(100)]

      ask = row(to_amp ++ [status: "answered"])
      written(ask, "answered", ago(50))
      written(ask, "note", ago(60))
      written(row(to_amp ++ [status: "answered"]), "answered", ago(50))
      row(to_amp ++ [status: "said"])
      row(to_claude)
      # its own harness: no message between two
      row(from_name: "w", from_via: "claude", to_name: "w", inserted_at: ago(90))
      # asked before the window, answered in it: the answer counts, the request does not
      old = row(Keyword.put(to_claude, :inserted_at, ago(3 * 86_400)))
      written(old, "answered", ago(40))
      # and what was written before the window is in neither its answers nor its notes
      written(old, "note", ago(2 * 86_400))
      older = row(Keyword.put(to_claude, :inserted_at, ago(4 * 86_400)))
      written(older, "answered", ago(3 * 86_400))
      # what the hub writes about a call is no message, a channel post goes to no one harness
      for kind <- ~w(request delivered progress answer_delivered), do: written(ask, kind, ago(30))
      Hub.repo().insert!(%Event{kind: "posted", sender_kind: "session", inserted_at: ago(20)})

      s = Hub.Stats.summary()

      assert s.between_harnesses == %{
               messages: 9,
               across: 8,
               unknown: 0,
               pairs: [
                 %{
                   from: "claude",
                   to: "amp",
                   requests: 2,
                   answers: 1,
                   lines: 1,
                   notes: 1,
                   messages: 5
                 },
                 %{
                   from: "amp",
                   to: "claude",
                   requests: 1,
                   answers: 2,
                   lines: 0,
                   notes: 0,
                   messages: 3
                 },
                 %{
                   from: "claude",
                   to: "claude",
                   requests: 1,
                   answers: 0,
                   lines: 0,
                   notes: 0,
                   messages: 1
                 }
               ]
             }

      # as many as the first block says, less the channel posts
      used = s.used
      sent = s.requests.total + s.lines.total + used.answers + used.notes
      assert {sent, used.posts} == {9, 1}

      # and of the whole ledger
      assert s.all_time.between_harnesses == %{messages: 13, across: 12, unknown: 0}
      assert s.all_time.messages == 13 + s.all_time.posts
    end

    test "between harnesses: an end whose harness is not known is in no count of two" do
      endpoint("w", "claude", 0)
      at = [inserted_at: ago(100)]
      # a name that is gone, two that named no harness, one on another machine
      row(at ++ [from_via: "claude", to_name: "gone"])
      row(at ++ [from_via: "session"])
      row(at ++ [from_via: "mcp"])
      row(at ++ [from_via: "rex:SECRET-HOST", from_kind: "peer", from_name: "x@SECRET-HOST"])
      # a thread the hub runs is of its harness, on record or not
      row(at ++ [from_via: "amp", to_name: "t", to_kind: "amp_thread"])
      row(at ++ [from_via: "claude", to_name: "c", to_kind: "codex_thread"])
      # and so it is when a `hub` command from its shell wrote
      row(at ++ [from_via: "cli", from_name: "t", from_kind: "amp_thread"])
      # that command alone is a person, a script or a session that did not say
      row(at ++ [from_via: "cli"])

      s = Hub.Stats.summary()
      assert %{messages: 8, across: 2, unknown: 5, pairs: pairs} = s.between_harnesses
      assert s.all_time.between_harnesses == %{messages: 8, across: 2, unknown: 5}

      assert Enum.map(pairs, &{&1.from, &1.to, &1.messages}) == [
               {"unknown", "claude", 3},
               {"amp", "amp", 1},
               {"amp", "claude", 1},
               {"claude", "codex", 1},
               {"claude", "unknown", 1},
               {"cli", "claude", 1}
             ]

      refute inspect(pairs) =~ "SECRET"
    end

    test "a wider window takes the older call in" do
      day()
      assert Hub.Stats.summary(%{days: 4}).requests.total == 6
    end

    test "open calls older than the threshold, and requests retried many times" do
      %{slow: slow, retried: retried} = day()
      s = Hub.Stats.summary()

      assert [%{call_id: id, from: "boss", to: "w", status: "delivered", held: false} = c] =
               s.open_old.calls

      assert id == slow.id
      assert c.age_s >= 7200
      assert s.open_old.more == 0

      assert [%{call_id: r, attempts: 12, status: "pending"}] = s.retried.calls
      assert r == retried.id
      assert Hub.Stats.summary(%{older_minutes: 30}).open_old.calls |> length() == 2
      assert Hub.Stats.summary(%{attempts: 13}).retried.calls == []
    end

    # a hub event of a call, as the hub logs it
    defp event(call, kind, s_ago, meta \\ %{}) do
      Hub.repo().insert!(%Event{
        call_id: call.id,
        kind: kind,
        sender_kind: "session",
        sender_principal: "test",
        body: @body,
        meta: meta,
        inserted_at: ago(s_ago)
      })
    end

    test "an open call's last progress: its age and never its text, and which ones are silent" do
      taken = fn attrs ->
        row([status: "delivered", inserted_at: ago(9000), delivered_at: ago(8900)] ++ attrs)
      end

      [works, stopped, mute] = for _ <- 1..3, do: taken.([])
      held = taken.(held_at: ago(8000))
      waits = row(inserted_at: ago(9000))
      event(works, "progress", 8000)
      event(works, "progress", 600)
      event(stopped, "progress", 5400)
      # a note is the caller's: no sign of work
      event(mute, "note", 60)

      s = Hub.Stats.summary()
      calls = Map.new(s.open_old.calls, &{&1.call_id, &1})

      assert %{silent: false, progress_age_s: age} = calls[works.id]
      assert age in 600..660
      assert %{silent: true, progress_age_s: age} = calls[stopped.id]
      assert age in 5400..5460
      assert %{silent: true, progress_age_s: nil} = calls[mute.id]
      assert %{silent: false, held: true, progress_age_s: nil} = calls[held.id]
      assert %{silent: true, progress_age_s: nil} = calls[waits.id]
      assert s.open_old.silent == 3
      refute inspect(s) =~ @body

      # the same time as for "open for long": the question's
      assert Hub.Stats.summary(%{older_minutes: 100}).open_old.silent == 2
    end

    test "the lines not shown: why, those that can still be shown first" do
      old = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(old, :max_wakes_per_hour, 1))
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)
      marks = %{"ls-quiet" => ["quiet"], "ls-later" => ["quiet", "if_idle"]}

      line = fn to, attrs ->
        said = row([status: "said", to_name: to, inserted_at: ago(3600)] ++ attrs)
        event(said, "line", 3600, Map.new(marks[to] || [], &{&1, true}))
        said.id
      end

      # its wakes are counted by name for an hour, and outlive this test
      capped = "ls-capped-#{System.unique_integer([:positive])}"
      expired = line.("ls-idle", deadline_at: ago(60))
      dropped = row(status: "said", to_name: "ls-idle", inserted_at: ago(3500))
      event(dropped, "line_dropped", 3000)
      gone = line.("ls-gone", [])

      for {name, opts} <- [
            {"ls-quiet", []},
            {"ls-later", []},
            {"ls-idle", []},
            {"ls-agy", [harness: "antigravity"]},
            # a client older than lines takes requests only
            {"ls-old", [push: true, push_kinds: ["request"]]},
            {"ls-takes", [push: true, push_kinds: ["request", "line"]]},
            {capped, [push: true, push_kinds: ["request", "line"]]},
            {"ls-ended", []}
          ],
          do: attach(name, opts)

      assert {:ok, _, _} = Hub.WakeCap.take({:name, capped}, capped)

      # two sessions of one name: a line for one of them, which takes it
      for {number, pid} <- [{"claude:ls-1", 4_300_501}, {"claude:ls-2", 4_300_502}] do
        attach("ls-bound",
          push: number == "claude:ls-1",
          push_kinds: ["request", "line"],
          session: number,
          session_from: "hook",
          session_agent: %{"pid" => pid, "started" => "Mon Dec 28 10:00:00 2026"}
        )
      end

      # a listener that went while it waited, as one whose turn began
      hook = attach("ls-ended")
      tool(hook, "inbox", %{"wait_seconds" => 30})
      eventually(fn -> Registry.lookup(Hub.Presence, {:waiting, "ls-ended"}) != [] end)
      :gen_tcp.close(hook)
      eventually(fn -> Hub.Presence.listened("ls-ended", nil)[:ended] == "closed" end)

      waiting =
        for {to, why} <- [
              {"ls-quiet", "quiet"},
              {"ls-later", "if_idle"},
              {"ls-idle", "not_listening"},
              {"ls-agy", "antigravity"},
              {"ls-old", "not_listening"},
              {"ls-takes", "listening"},
              {capped, "wake_cap"},
              {"ls-ended", "listener_ended"}
            ],
            do: {line.(to, []), to, why}

      bound =
        for {number, why} <- [{"claude:ls-1", "listening"}, {"claude:ls-2", "not_listening"}],
            do: {line.("ls-bound", to_session: number), "ls-bound", why}

      # shown, and said a moment ago: neither is one of them
      shown(row(status: "said", inserted_at: ago(3600)), 5)
      row(status: "said", inserted_at: ago(100))

      s = Hub.Stats.summary()
      assert s.ignored.lines_not_shown == 13
      assert %{calls: calls, more: 0} = s.ignored.unshown

      assert Enum.map(calls, &{&1.call_id, &1.to, &1.why}) ==
               [{gone, "ls-gone", "offline"}] ++
                 waiting ++
                 bound ++ [{expired, "ls-idle", "over"}, {dropped.id, "ls-idle", "over"}]

      assert Enum.all?(calls, &(&1.from == "boss" and &1.age_s in 3500..3700))
      refute inspect(s) =~ @body
      # an answer a program can read, as the client's --json prints it
      assert %{"calls" => [%{"why" => "offline"} | _]} =
               s |> JSON.encode!() |> JSON.decode!() |> get_in(["ignored", "unshown"])
    end

    test "a list is cut at 50, with how many more" do
      for _ <- 1..53, do: row(inserted_at: ago(7200), attempts: 20)
      for _ <- 1..52, do: row(status: "said", inserted_at: ago(7200))
      s = Hub.Stats.summary()
      assert length(s.open_old.calls) == 50 and s.open_old.more == 3
      # over all of them, not only the ones listed
      assert s.open_old.silent == 53
      # the ones that are silent are listed first, however old the others are
      last = Hub.repo().one(from c in Call, where: c.status == "pending", select: max(c.id))
      others = from c in Call, where: c.id != ^last and c.status == "pending"
      Hub.repo().update_all(others, set: [held_at: ago(60)])
      s = Hub.Stats.summary()
      assert %{silent: 1, more: 3} = s.open_old
      assert %{call_id: ^last, silent: true} = List.last(s.open_old.calls)
      assert length(s.ignored.unshown.calls) == 50 and s.ignored.unshown.more == 2
      assert length(s.retried.calls) == 50 and s.retried.more == 3
    end

    test "names online with nothing listening and something waiting" do
      _quiet = attach("st-quiet")
      _push = attach("st-push", push: true)
      boss = attach("st-boss")

      for to <- ["st-quiet", "st-push"],
          do: {_, false} = call_tool(boss, "ask", %{"to" => to, "request" => "x"})

      assert eventually(fn ->
               Hub.Stats.summary().unheard == %{names: [%{name: "st-quiet", waiting: 1}], more: 0}
             end)
    end

    test "the directory: known, connected now, not connected, not seen for 7 days" do
      endpoint("d-old", "claude", 10)
      endpoint("d-recent", "claude", 1)
      _on = attach("d-on")

      assert Hub.Stats.summary().directory == %{
               known: 3,
               connected: 1,
               not_connected: 2,
               unseen_7_days: 1,
               pruned: 0,
               # a pin: a change of the limit is a change of the release notes too
               pruned_after_days: 90
             }
    end

    test "options: whole numbers in their ranges, else the reason" do
      assert Hub.Stats.options(%{}) == {:ok, %{}}
      assert Hub.Stats.options(%{"days" => 7, "attempts" => 3}) == {:ok, %{days: 7, attempts: 3}}

      for {k, v} <- [{"days", 0}, {"days", 91}, {"older_minutes", "5"}, {"attempts", 1.5}] do
        assert {:error, why} = Hub.Stats.options(%{k => v})
        assert why =~ "stats: #{k} is a whole number from"
      end
    end

    test "since refuses an invalid clock, an unbounded window or a second start" do
      for value <- [
            "24:00",
            "12:60",
            42,
            DateTime.to_iso8601(ago(-3600)),
            DateTime.to_iso8601(ago(91 * 86_400))
          ] do
        assert {:error, "stats: --since" <> _} = Hub.Stats.options(%{"since" => value})
      end

      assert {:error, reason} = Hub.Stats.options(%{"days" => 1, "since" => "00:00"})
      assert reason =~ "either --since or --days"
    end

    test "since later than now says so, and how to write yesterday's" do
      # at noon UTC no zone's clock is at 23:59, so today's 23:59 is later than now everywhere
      now = ~U[2026-12-26 12:00:00Z]

      local = fn at ->
        at
        |> DateTime.to_naive()
        |> NaiveDateTime.to_erl()
        |> :calendar.universal_time_to_local_time()
      end

      assert {:error, why} = Hub.Stats.options(%{"since" => "23:59"}, now)
      assert why =~ "stats: --since 23:59 is later than now ("
      refute why =~ "90 days"

      # what it says to type is taken, and is the same minute a day earlier
      assert [_, typed] = Regex.run(~r/for yesterday give the date too: --since (\S+)\z/, why)
      assert {:ok, %{since: since}} = Hub.Stats.options(%{"since" => typed}, now)
      {today, _} = local.(now)
      yesterday = today |> Date.from_erl!() |> Date.add(-1) |> Date.to_erl()
      assert local.(since) == {yesterday, {23, 59, 0}}

      # a full time names its own day: no word about yesterday
      assert Hub.Stats.options(%{"since" => "2026-12-26T14:30:00+01:00"}, now) ==
               {:error,
                "stats: --since 2026-12-26T13:30:00Z is later than now (2026-12-26T12:00:00Z)"}

      assert Hub.Stats.options(%{"since" => "2026-09-01T00:00:00Z"}, now) ==
               {:error, "stats: --since must be within the last 90 days"}
    end
  end

  describe "since the first message" do
    defp event(kind, at) do
      Hub.repo().insert!(%Event{
        kind: kind,
        sender_kind: "session",
        sender_principal: "boss",
        body: @body,
        inserted_at: at
      })
    end

    # noon on the local day `back` days before `today`
    defp noon(today, back) do
      day = Date.add(today, -back)
      {Date.to_iso8601(day), day |> NaiveDateTime.new!(~T[12:00:00.000000]) |> utc()}
    end

    defp utc(local) do
      [at | _] = local |> NaiveDateTime.to_erl() |> :calendar.local_time_to_universal_time_dst()
      at |> NaiveDateTime.from_erl!({0, 6}) |> DateTime.from_naive!("Etc/UTC")
    end

    # noon today: the same day for the ledger's rows and for the count, whatever the clock says
    defp today do
      {day, _} = :calendar.local_time()
      day = Date.from_erl!(day)
      {day, day |> noon(0) |> elem(1)}
    end

    test "every message once, by kind and by day, however old" do
      {today, now} = today()
      {first, t} = noon(today, 200)
      row(inserted_at: t, status: "answered", answered_at: t)
      # the one that was told is a session of the ledger too, and the first
      row(inserted_at: t, status: "said", to_session: "claude:s-2")
      event("answered", t)
      {busy, t2} = noon(today, 5)
      for _ <- 1..3, do: row(inserted_at: t2, from_session: "claude:s-1")
      row(inserted_at: t2, status: "said", to_session: "claude:s-2", from_session: "claude:s-1")
      event("note", t2)
      event("posted", t2)
      # what the hub writes about them is no message
      for kind <- ~w(request delivered line line_shown note_shown), do: event(kind, t2)
      # a minute before midnight is still that day
      late = Date.add(today, -3)
      row(inserted_at: late |> NaiveDateTime.new!(~T[23:59:00.000000]) |> utc())

      all = Hub.Stats.all_time(now)

      assert %{messages: 10, requests: 5, answered: 1, answers: 1} = all
      assert %{lines: 2, notes: 1, posts: 1, active_days: 3, per_active_day: 3} = all
      assert %{since: ^first, days: 201, busiest: %{day: ^busy, messages: 6}} = all
      assert %{sessions: 2, sessions_since: ^first} = all
      assert is_integer(all.ledger_bytes) and all.ledger_bytes > 0

      assert length(all.recent) == 14
      late = Date.to_iso8601(late)

      assert [%{day: ^busy, messages: 6}, %{day: ^late, messages: 1}] =
               Enum.reject(all.recent, &(&1.messages == 0))

      assert List.last(all.recent).day == Date.to_iso8601(today)

      # the window does not matter, and what the calls say goes nowhere
      summary = Hub.Stats.summary(%{days: 1})
      assert %{all_time: %{messages: 10}, requests: %{total: 0}} = summary
      refute inspect(summary) =~ @body
    end

    test "of days with as many messages the first is the busiest" do
      {today, now} = today()
      for back <- [3, 9, 6], _ <- 1..2, do: event("note", today |> noon(back) |> elem(1))
      {first, _} = noon(today, 9)
      assert %{busiest: %{day: ^first, messages: 2}} = Hub.Stats.all_time(now)
    end

    test "the sum is that of its parts, whatever is written while they are read" do
      event("note", ago(60))
      parent = self()
      id = {__MODULE__, make_ref()}

      # after each query on the ledger, a line and a note
      write = fn _, _, meta, _ ->
        if self() == parent and meta.query =~ ~r/FROM "?hub_(calls|events)/ do
          row(status: "said")
          event("note", ago(0))
        end
      end

      :telemetry.attach(id, [:hub, :repo, :query], write, nil)
      on_exit(fn -> :telemetry.detach(id) end)
      all = Hub.Stats.all_time(DateTime.utc_now())
      share = Hub.Stats.share(%{}).all_time
      :telemetry.detach(id)

      sum = &(&1.requests + &1.answers + &1.lines + &1.notes + &1.posts)
      assert all.messages == sum.(all) and all.messages == 1
      assert %{requests: 0, answered: 0, messages: n} = share
      assert n > 1
    end

    test "an empty ledger" do
      assert %{since: nil, days: 0, messages: 0, busiest: nil, per_active_day: nil} =
               all = Hub.Stats.all_time(DateTime.utc_now())

      assert %{sessions: 0, sessions_since: nil} = all
      {out, 0} = hub(["stats"])
      assert out =~ "\nNeeds Attention\n"
      assert out =~ "\nNothing: no request is stuck, no mail waits unheard, nothing failed.\n"
    end

    test "its counts read indexes alone, never a call's row and its text" do
      {_, queries} =
        Hub.Test.QueryPlans.capture(fn -> Hub.Stats.all_time(DateTime.utc_now()) end)

      reads = Enum.filter(queries, &(&1.sql =~ ~r/hub_(calls|events)/))
      assert length(reads) == 2

      # h0, h1, …: how the statements call the two tables; one row by its id is no scan
      for q <- reads,
          line <- Hub.Test.QueryPlans.plan(q),
          line =~ ~r/^(SCAN|SEARCH) (TABLE )?h/ do
        assert line =~ ~r/USING COVERING INDEX|INTEGER PRIMARY KEY \(rowid=\?\)/,
               q.sql <> "\n" <> line
      end
    end
  end

  describe "names taken again and again" do
    # the claims counted in memory outlive a test's database
    setup do
      :ets.delete_all_objects(Hub.Stats.Reclaims)
      on_exit(fn -> :ets.delete_all_objects(Hub.Stats.Reclaims) end)
    end

    defp reclaimed(name, s_ago) do
      Hub.repo().insert!(%Event{
        kind: "endpoint_reclaimed",
        sender_kind: "hub",
        sender_principal: "test",
        meta: %{"name" => name},
        inserted_at: ago(s_ago)
      })
    end

    test "a folder name taken again more than 10 times in the last hour, with its harness" do
      endpoint("r-loop", "antigravity", 0)
      for i <- 1..11, do: reclaimed("r-loop", i * 90 + 30)
      # a name whose row is gone: no harness
      for i <- 1..12, do: reclaimed("r-gone", i * 60)
      # ten in the hour is not named; nor twelve that are older than the hour
      for i <- 1..10, do: reclaimed("r-ten", i * 60)
      for i <- 1..12, do: reclaimed("r-old", 3_700 + i * 60)

      assert Hub.Stats.reclaimed_often() == [
               # claims only the events have, from before this hub started: what they closed
               # is not known
               %{name: "r-gone", harness: nil, last_hour: 12, closed: nil},
               %{name: "r-loop", harness: "antigravity", last_hour: 11, closed: nil}
             ]

      assert %{over_per_hour: 10, names: [%{name: "r-gone"}, %{name: "r-loop"}]} =
               Hub.Stats.summary().reclaimed_often

      # asked of the hub as `hub held` and the doctor ask it: the same, with the threshold
      {:ok, sock} = connect()
      send_line(sock, %{"type" => "held"})

      assert %{
               "type" => "held_list",
               "reclaims_per_hour" => 10,
               "reclaimed_often" => [
                 %{"name" => "r-gone", "harness" => nil, "last_hour" => 12, "closed" => nil},
                 %{"name" => "r-loop", "harness" => "antigravity", "last_hour" => 11}
               ]
             } = recv(sock)

      # an hour on, the same claims are out of the window
      assert Hub.Stats.reclaimed_often(DateTime.add(DateTime.utc_now(), 3_600, :second)) == []
    end

    test "a claim a minute: one event an hour, and counted all the same" do
      now = System.system_time(:second)
      # as `Hub.Tools` asks at each claim: 0 for one that gets no event
      logged = for i <- 70..1//-1, do: Hub.Stats.reclaim_logged("r-minute", false, now - i * 60)
      assert [1 | rest] = logged
      assert Enum.reject(rest, &(&1 == 0)) == [60]
      assert %{last_hour: 59} = Enum.find(Hub.Stats.reclaimed_often(), &(&1.name == "r-minute"))

      # another session's claim always has its event, with those before it
      assert Hub.Stats.reclaim_logged("r-minute", true, now) == 10
      assert Hub.Stats.reclaim_logged("r-minute", true, now) == 1
    end

    test "how much the claims of a name closed, in the last hour only" do
      now = System.system_time(:second)
      for name <- ["r-mail", "r-quiet"], i <- 11..1//-1, do: reclaim_at(name, now - i * 60)

      closed = fn at ->
        for r <- Hub.Stats.reclaimed_often(DateTime.from_unix!(at)),
            into: %{},
            do: {r.name, r.closed}
      end

      assert closed.(now) == %{"r-mail" => 0, "r-quiet" => 0}

      # two claims that closed something, and one that closed nothing
      :ok = Hub.Stats.reclaim_closed("r-mail", 1, now - 3_000)
      :ok = Hub.Stats.reclaim_closed("r-mail", 2, now)
      :ok = Hub.Stats.reclaim_closed("r-quiet", 0, now)
      assert closed.(now) == %{"r-mail" => 3, "r-quiet" => 0}

      # the doctor is told
      {:ok, sock} = connect()
      send_line(sock, %{"type" => "held"})
      assert %{"reclaimed_often" => told} = recv(sock)
      assert Enum.map(told, &{&1["name"], &1["closed"]}) == [{"r-mail", 3}, {"r-quiet", 0}]

      # 11 min on the first of them is over an hour old, the name's claims are not
      assert closed.(now + 660) == %{"r-mail" => 2, "r-quiet" => 0}

      # what is out of the window is forgotten at the next one
      :ok = Hub.Stats.reclaim_closed("r-quiet", 1, now + 660)
      assert :ets.lookup(Hub.Stats.Reclaims, {:closed, "r-mail", now - 3_000}) == []
      assert [{_, 2}] = :ets.lookup(Hub.Stats.Reclaims, {:closed, "r-mail", now})
    end

    defp reclaim_at(name, at), do: Hub.Stats.reclaim_logged(name, false, at)

    test "reads only the last hour's claims, by the (kind, inserted_at) index" do
      for i <- 1..11, do: reclaimed("r-plan", i * 60)
      {_, queries} = Hub.Test.QueryPlans.capture(fn -> Hub.Stats.reclaimed_often() end)
      claims = Enum.filter(queries, &(&1.sql =~ "'endpoint_reclaimed'"))
      assert [q] = claims
      assert Hub.Test.QueryPlans.full_scans(queries) == []
      assert Enum.join(Hub.Test.QueryPlans.plan(q), "\n") =~ "hub_events_kind_inserted_at_index"
    end

    test "stats prints them for a person" do
      endpoint("r-print", "antigravity", 0)
      now = System.system_time(:second)
      for i <- 12..1//-1, do: reclaim_at("r-print", now - i * 60)

      # nothing waited for the name: in the table, no mark
      {out, 0} = hub(["stats"])
      refute out =~ "r-print"
      {out, 0} = hub(["stats", "--full"])
      assert out =~ "\nr-print  Antigravity     12\n"

      :ok = Hub.Stats.reclaim_closed("r-print", 1)
      {out, 0} = hub(["stats"])

      assert flat(out) =~
               "! 12 sessions took one folder name in an hour: r-print"

      {out, 0} = hub(["stats", "--full"])

      assert out =~
               "\nFolder names taken by new sessions more than 10 times in the last hour: 1\n" <>
                 "Name     Harness      Times\n"

      assert out =~ "\nr-print  Antigravity     12\n"
    end
  end

  describe "asked of the hub" do
    test "one reply with no name, then the connection closes; nothing written, no text" do
      day()
      # a session that listens and has its request, and one with a request nobody takes
      push = attach("ro-push", push: true)
      _quiet = attach("ro-quiet")
      boss = attach("ro-boss")

      for to <- ["ro-push", "ro-quiet"],
          do: {_, false} = call_tool(boss, "ask", %{"to" => to, "request" => @body})

      assert %{} = recv(push)
      assert eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

      online = Enum.sort(Hub.Presence.online_names())
      before = ledger()

      {:ok, sock} = connect()
      send_line(sock, %{"type" => "stats", "days" => 2})
      reply = recv(sock)

      assert %{"type" => "stats", "stats" => %{"days" => 2, "requests" => %{"total" => 7}}} =
               reply

      refute JSON.encode!(reply) =~ @body
      assert {:error, :closed} = :gen_tcp.recv(sock, 0, 2_000)

      assert ledger() == before
      assert Enum.sort(Hub.Presence.online_names()) == online
      # nobody woken: the listening session is told nothing
      assert {:error, :timeout} = recv(push, 300)
    end

    test "an option out of range is refused with the reason" do
      {:ok, sock} = connect()
      send_line(sock, %{"type" => "stats", "days" => 365})

      assert %{"type" => "rejected", "reason" => "stats: days is a whole number from 1 to 90"} =
               recv(sock)
    end
  end

  describe "the client" do
    test "stats prints the summary for a person, --json the hub's object" do
      day()
      {out, 0} = hub(["stats"])

      assert out =~ ~r/^Hub Stats \(.+\)\n\S+\nPeriod: +the last 24 h \(since /

      # 5 requests, 2 lines, a note, and no answer's event in this ledger
      assert out =~
               ~r/\nMessages: +8 +5 requests, 0 answers, 2 lines, 1 note,\s+0 channel posts\n/

      assert out =~
               ~r/\nRequests: +5 +1 answered, 2 open \(1 not taken yet\), 1 expired,\s+1 cancelled\n/

      assert out =~ ~r/\nAnswered: +\S+  20.0%\n/
      assert out =~ ~r/\nPickup time: +median 5 s, 90% within 6 min 40 s\n/

      assert out =~
               ~r/\nAnswer time: +1 answered: under 1 min 100%, under 10 min 100%, under 1 h 100%\n/

      assert out =~ ~r/\nAll Time \(since \d{4}-\d\d-\d\d, [45] days\)\n/
      assert out =~ ~r/\nClaude Code +4 +1 \(25%\) +1 +1 +30 s\n/
      assert out =~ ~r/\nAmp +1 +0 \(0%\) +0 +0 +-\n/

      assert out =~
               ~r/\n!     1  request open for more than 60 min, no progress in that time:\n         \d+  boss -> w  taken, not answered, asked 2 h 0 min ago\n/

      assert out =~ "\n      1  request expired without an answer (1 never taken)\n"
      refute out =~ @body
      # one screen, and nothing a file or a pipe should not get
      lines = String.split(out, "\n")
      assert length(lines) < 50
      assert Enum.all?(lines, &(String.length(&1) <= 80))
      refute out =~ "\e"

      {out, 0} = hub(["stats", "--full"])
      assert out =~ ~r/\nSaid: +2 +1 shown, 1 not shown\n/
      assert out =~ ~r/\nquiet +0 +none +none\n/
      assert out =~ ~r/\nwaking +1 +3 s +3 s\n/
      assert out =~ ~r/\nClaude Code +1 +0 +1 +2\n/
      assert out =~ "\nRequests open for more than 60 min: 1\n"
      assert out =~ "\nRequests with 10 delivery attempts or more: 1\n"
      assert out =~ ~r/\n\d+ +boss +a +pending +12 +\d.* ago\n/
      assert out =~ ~r/\nnot answered +\S+ +4 +80.0%\n/

      assert flat(out) =~
               ~r/Names: \d+ known, \d+ connected now, \d+ not connected \(\d+ not seen for 7 days\)/

      refute out =~ @body

      # the thresholds printed are the hub's, as it used them
      {out, 0} = hub(["stats", "--older", "30"])
      assert out =~ "\n!     2  requests open for more than 30 min, no progress in that time:\n"

      {json, 0} = hub(["stats", "--json", "--days", "4", "--attempts", "13"])
      s = JSON.decode!(json)
      assert %{"messages" => 9, "requests" => 6, "answered" => 2} = s["all_time"]
      assert s["requests"]["total"] == 6
      assert s["retried"]["calls"] == []
    end

    test "--since starts at the given instant, including it, or at a local minute today" do
      at = ago(3600)
      row(inserted_at: later(at, -1))
      row(inserted_at: at)
      offset = NaiveDateTime.to_iso8601(DateTime.to_naive(later(at, 3600))) <> "+01:00"

      {json, 0} = hub(["stats", "--since", offset, "--json"])

      assert %{"days" => nil, "since" => since, "requests" => %{"total" => 1}} =
               JSON.decode!(json)

      assert since == DateTime.to_iso8601(at)

      {out, 0} = hub(["stats", "--since", "00:00", "--by", "day"])
      assert out =~ ~r/^Hub Stats By Day \(.+\)\n\S+\nPeriod: +since 00:00\n/
    end

    test "stats prints the requests taken late, by kind of session" do
      taken_ledger()
      {out, 0} = hub(["stats", "--full"])

      assert out =~ ~r/\nSession +Taken +Late +Busy +Median +90% within\n/
      assert out =~ ~r/\nClaude Code +3 +2 +1 +6 min 40 s +15 min 0 s\n/
      assert out =~ ~r/\nCodex inbox +1 +1 +1 +20 min 0 s +20 min 0 s\n/
      assert out =~ ~r/\nAll +7 +3 +2 +30 s +20 min 0 s\n/
      assert flat(out) =~ "Late: taken more than 5 min after the ask."
      refute out =~ @body
      {json, 0} = hub(["stats", "--json"])

      assert %{"taken" => 7, "by_kind" => %{"codex_push" => %{"taken" => 1}}} =
               JSON.decode!(json)["taken"]
    end

    test "at a terminal: colours, not with NO_COLOR; a locale without UTF-8 gets ASCII" do
      day()
      page = fn env -> hub(["stats"], Hub.Socket.socket_path(), env) |> elem(0) end
      utf8 = [{"LC_ALL", nil}, {"LC_CTYPE", nil}, {"LANG", "sk_SK.UTF-8"}, {"NO_COLOR", nil}]

      piped = page.([{"HUB_TAIL_COLUMNS", nil} | utf8])
      assert piped =~ "═" and piped =~ "─" and piped =~ "█" and piped =~ "░"
      refute piped =~ "\e"

      tty = page.([{"HUB_TAIL_COLUMNS", "80"} | utf8])
      assert tty =~ "\e[1mHub Stats (" and tty =~ "\e[32m█"
      # the same page but for its colours, and how long ago a thing was
      plain = &String.replace(&1, ~r/\e\[\d+m|\(since \d.*|asked .* ago/, "")
      assert plain.(tty) == plain.(piped)

      # LC_CTYPE goes before LANG
      assert page.([{"LC_CTYPE", "C"} | List.delete_at(utf8, 1)]) =~ "\n====="

      refute page.([{"HUB_TAIL_COLUMNS", "80"}, {"NO_COLOR", "1"} | List.delete_at(utf8, 3)]) =~
               "\e"

      # LC_ALL goes before LANG
      ascii = page.([{"HUB_TAIL_COLUMNS", nil}, {"LC_ALL", "C"} | tl(utf8)])
      assert ascii =~ "\n=====" and ascii =~ "\n-----" and ascii =~ ~r/Answered: +#+\.+  20\.0%/
      assert String.printable?(ascii) and byte_size(ascii) == String.length(ascii)
    end

    test "--full is the page with every number: not with --by, --share or --json" do
      for args <- [["--by", "day"], ["--share"], ["--json"]] do
        assert {out, 2} = hub(["stats", "--full" | args])
        assert out =~ "stats --full is the page with every number"
      end
    end

    test "an option out of range: the hub's reason, exit 1" do
      {out, 1} = hub(["stats", "--days", "0"])
      assert out =~ "hub refused: stats: days is a whole number from 1 to 90"
    end

    test "an older hub: stats stops with the reason" do
      # in the test root (0700): the client refuses a socket in a directory others can change
      path =
        Path.join(
          Application.fetch_env!(:hub, :test_root),
          "old-#{System.unique_integer([:positive])}.sock"
        )

      on_exit(fn -> File.rm(path) end)

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

      File.chmod!(path, 0o600)
      on_exit(fn -> :gen_tcp.close(l) end)

      parent = self()

      spawn(fn ->
        {:ok, s} = :gen_tcp.accept(l)
        {:ok, _line} = :gen_tcp.recv(s, 0, 10_000)
        reply = %{"type" => "rejected", "reason" => "hello or attach first"}
        :gen_tcp.send(s, [JSON.encode!(reply), "\n"])
        send(parent, :answered)
        # until the client closes
        :gen_tcp.recv(s, 0, 10_000)
      end)

      {out, 1} = hub(["stats"], path)
      assert_receive :answered, 2_000
      assert out =~ "the hub at #{path} runs a version without stats; restart it on this version"
    end
  end
end
