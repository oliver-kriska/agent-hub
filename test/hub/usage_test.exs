defmodule Hub.UsageTest do
  # What `hub stats` says of how the hub is used (`Hub.Usage`): how often, what got no reaction,
  # what failed. Made-up calls at fixed times; the summary is asked with `now`.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.{Call, Event}

  @client Hub.Test.Helpers.client()
  @clean [{"HUB_NAME", nil}, {"REX_BLOCK", nil}, {"REX_SESSION", nil}, {"REX_SERVER", nil}]
  @now ~U[2026-12-10 12:00:00.000000Z]
  @text "SECRET-BODY-TEXT"

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp before(minutes), do: DateTime.add(@now, -minutes * 60, :second)

  # `asked`, `taken`, `answered` and `back` in minutes before now
  defp call(attrs) do
    at = fn key -> attrs[key] && before(attrs[key]) end

    status =
      cond do
        attrs[:answered] -> "answered"
        attrs[:taken] -> "delivered"
        true -> "pending"
      end

    Hub.repo().insert!(
      struct(
        %Call{
          from_name: "boss",
          from_kind: "session",
          to_name: "w",
          to_kind: "session",
          body: @text,
          status: status,
          deadline_at: DateTime.add(@now, 86_400, :second),
          inserted_at: at.(:asked) || before(200),
          delivered_at: at.(:taken),
          answered_at: at.(:answered),
          answer_delivered_at: at.(:back)
        },
        Keyword.drop(attrs, [:asked, :taken, :answered, :back])
      )
    )
  end

  defp event(kind, call, minutes, attrs \\ []) do
    Hub.repo().insert!(
      struct(
        %Event{
          call_id: call && call.id,
          kind: kind,
          sender_kind: "session",
          sender_principal: "w",
          body: @text,
          inserted_at: before(minutes)
        },
        attrs
      )
    )
  end

  defp summary(opts \\ %{}), do: Hub.Stats.summary(Map.merge(%{now: @now, log_dir: nil}, opts))

  defp local(at) do
    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end

  defp day(at), do: at |> local() |> NaiveDateTime.to_date() |> Date.to_string()

  defp hub(args, socket \\ Hub.Socket.socket_path()),
    do:
      System.cmd("elixir", [@client, "--socket", socket | args],
        env: @clean,
        stderr_to_stdout: true
      )

  describe "how often used" do
    setup do
      {today, yesterday} = {60, 60 + 24 * 60}
      s = [from_session: "claude:s1", to_session: "amp:t1"]
      a = call([asked: today, taken: today, answered: today - 2, back: today - 2] ++ s)
      event("answered", a, today - 2)
      b = call([asked: today, taken: today, answered: today - 10, back: today - 10] ++ s)
      event("answered", b, today - 10)
      call([asked: yesterday, taken: yesterday] ++ s)
      call(asked: today, from_name: "w", to_name: "boss", from_session: "amp:t1")
      call(asked: today, status: "said", from_session: "claude:s2")
      event("note", a, today - 1, sender_principal: "boss")
      event("posted", nil, today, sender_principal: "poster", channel: "ops")
      # older than the window: in none of the counts
      call(asked: 5 * 24 * 60, from_name: "old", from_session: "claude:s9")
      event("posted", nil, 5 * 24 * 60, sender_principal: "old", channel: "ops")
      %{today: day(before(today)), yesterday: day(before(yesterday))}
    end

    test "the window's counts, and the same per local day", %{today: today, yesterday: yesterday} do
      used = summary(%{days: 2}).used

      assert %{requests: 4, lines: 1, notes: 1, posts: 1, answers: 2, names: 3, sessions: 3} =
               used

      assert used.days == [
               %{
                 day: yesterday,
                 requests: 1,
                 lines: 0,
                 notes: 0,
                 posts: 0,
                 answers: 0,
                 names: 1,
                 sessions: 2
               },
               %{
                 day: today,
                 requests: 3,
                 lines: 1,
                 notes: 1,
                 posts: 1,
                 answers: 2,
                 names: 3,
                 sessions: 3
               }
             ]
    end

    test "per name, the busiest first" do
      {:ok, _} = Hub.register(%{name: "boss", kind: "session", harness: "claude"})
      list = summary(%{days: 2}).used.by_name
      assert list.more == 0
      assert Enum.map(list.names, & &1.name) == ["boss", "w", "poster"]

      assert [boss, w, poster] = list.names

      assert %{sent: 3, received: 1, answered: 0, lines: 1, notes: 1, harness: "claude"} = boss
      # s1 and s2; w asked it something, and no session of its took that yet
      assert boss.sessions == 2 and boss.median_answer_s == nil

      assert %{sent: 1, received: 3, answered: 2, silent: 1, lines: 0, sessions: 1} = w
      # 2 and 10 minutes: the nearest rank
      assert w.median_answer_s == 120.0
      assert w.harness == nil
      assert %{sent: 0, received: 0, posts: 1, sessions: 0} = poster
    end

    test "names are cut at 50, with how many more" do
      for i <- 1..60, do: call(asked: 10, from_name: "n#{i}", to_name: "n#{i}")
      list = summary(%{days: 2}).used.by_name
      assert length(list.names) == 50 and list.more == 13
    end
  end

  describe "ignored" do
    test "a taken request with no sign for half an hour, by how it stands now" do
      still = call(asked: 90, taken: 90)
      call(asked: 90, taken: 90, answered: 50, back: 50)
      closed = call(asked: 300, taken: 290, answered: 100, status: "expired")
      # a sign in time: an answer, progress, a hold, a request of its own made for it
      call(asked: 90, taken: 90, answered: 65, back: 65)
      event("progress", call(asked: 90, taken: 90), 70)
      event("held", call(asked: 90, taken: 90), 70)
      parent = call(asked: 90, taken: 90)
      call(asked: 70, from_name: "w", to_name: "x", parent_call_id: parent.id)
      # taken a moment ago, and never taken
      call(asked: 90, taken: 10)
      call(asked: 90)

      s = summary().ignored.silent
      assert %{total: 3, still: 1, later: 1, closed: 1, more: 0} = s

      assert s.calls == [
               %{
                 kind: :still,
                 call_id: still.id,
                 from: "boss",
                 to: "w",
                 silent_s: 5400,
                 open_old: true
               },
               %{
                 kind: :closed,
                 call_id: closed.id,
                 from: "boss",
                 to: "w",
                 silent_s: 11_400,
                 open_old: false
               }
             ]

      # the threshold is the question's: with 5 minutes the ones that got a sign later count too
      assert %{total: 8, still: 2, later: 5, closed: 1} =
               summary(%{overdue_minutes: 5}).ignored.silent

      assert summary(%{overdue_minutes: 200}).ignored.silent.total == 0
    end

    test "the ones also open for long are counted before the lists are cut" do
      for _ <- 1..52, do: call(asked: 90, taken: 90)
      for _ <- 1..3, do: call(asked: 50, taken: 50)
      s = summary()

      assert %{calls: old, more: 2} = s.open_old
      assert %{still: 55, still_not_old: 3, calls: silent, more: 5} = s.ignored.silent
      assert length(old) == 50 and length(silent) == 50
      # the longest silent first: none of the three is in the list
      assert Enum.all?(silent, & &1.open_old)
      assert summary(%{older_minutes: 100}).ignored.silent.still_not_old == 55
      assert summary(%{older_minutes: 40}).ignored.silent.still_not_old == 0
    end

    test "a note is no sign: only the caller writes one" do
      event("note", call(asked: 90, taken: 90), 80, sender_principal: "boss")
      assert summary().ignored.silent.still == 1
    end

    test "a request handed over again keeps the time it was first taken" do
      c = call(asked: 90, taken: 5)
      event("delivered", c, 90, meta: %{"how" => "push"})
      assert [%{silent_s: 5400}] = summary().ignored.silent.calls
    end

    test "closed without an answer, answers given up or late, lines not shown" do
      call(asked: 300, status: "expired", answered: 100)
      call(asked: 300, taken: 299, answered: 280, status: "cancelled")
      late = call(asked: 300, taken: 300, answered: 290, back: 200)
      gone = call(asked: 300, taken: 300, answered: 290)
      # tried and given up again and again: one answer
      for m <- [280, 270, 260], do: event("answer_undeliverable", gone, m)
      event("answer_undeliverable", late, 280)
      call(asked: 60, status: "said")
      call(asked: 5, status: "said")

      i = summary().ignored
      assert i.after_minutes == 30
      assert i.expired == %{total: 1, never_taken: 1}
      assert i.cancelled == %{total: 1, never_taken: 0}
      assert i.answers == %{given_up: 2, given_up_not_taken: 1, late: 1, late_after_s: 300}
      assert i.lines_not_shown == 1
    end

    test "requests that say no answer is needed" do
      for text <- [
            "No answer needed.",
            "The build is green. No answer needed",
            "FYI, no reply needed: the lock is free again.",
            "From the lead, for your records, no reply is required. Three things changed.",
            "(no response expected) the page moved",
            "Done.\nNo answer needed to this message.\nThanks"
          ],
          do: assert(Hub.Usage.no_answer_needed?(text), text)

      for text <- [
            "No answer needed unless the test fails.",
            "No answer needed, but tell me when you start.",
            "No answer needed. If it fails, say so.",
            "no answer needed beyond 'ok'",
            "Print a hint when no answer is needed.",
            "There is no answer yet.",
            "Did you get no reply? An answer is needed.",
            "Which port does it use?"
          ],
          do: refute(Hub.Usage.no_answer_needed?(text), text)

      call(body: "The page moved. No answer needed.")
      call(body: "The page moved. No answer needed.", status: "said")
      call(body: "No answer needed unless it fails.")
      assert summary().ignored.no_answer_needed == 1
    end
  end

  describe "trouble" do
    test "failed requests by reason, delivery problems by the hub's own wording" do
      call(status: "failed", answer_from: "hub", answered: 100, back: 100)
      call(status: "failed", answer_from: "w", answered: 100, back: 100)
      call(last_error: "w is not connected or did not take it in time")
      call(last_error: "boss is not connected", answered: 100, back: 90, taken: 120)
      call(last_error: "boss is not connected", answered: 100, taken: 120)
      call(last_error: "held by its caller's waiting ask until its result is shown")
      call(last_error: "amp exited 1: #{@text}", to_kind: "amp_thread")
      call(last_error: "#{@text} w is not connected", answered: 100, back: 100)

      t = summary().trouble
      assert t.failed == %{total: 2, by_reason: %{"not_delivered" => 1, "callee_failed" => 1}}

      assert t.delivery_problems == [
               %{reason: "the asker was not there for its answer", calls: 2, not_over: 1},
               %{reason: "a turn's program ended with an error", calls: 1, not_over: 1},
               %{reason: "another reason", calls: 1, not_over: 0},
               %{reason: "the callee was not there", calls: 1, not_over: 1}
             ]

      assert t.refused == %{total: 0, by_reason: %{}}
      event("call_refused", nil, 10, meta: %{"reason" => "rate_limited"})
      event("call_refused", nil, 9, meta: %{"reason" => "hop_limit"})
      event("call_refused", nil, 8, meta: %{"reason" => "hop_limit"})

      assert summary().trouble.refused == %{
               total: 3,
               by_reason: %{"rate_limited" => 1, "hop_limit" => 2}
             }

      refute inspect(summary(), limit: :infinity, printable_limit: :infinity) =~ @text
    end

    test "no log kept: the counts are not known" do
      assert summary().trouble.log == %{known: false}
      assert summary(%{log_dir: "/nowhere/logs"}).trouble.log == %{known: false}
    end

    @tag :tmp_dir
    test "starts, crashes, errors and warnings from the log and its moved-aside files", %{
      tmp_dir: dir
    } do
      line = fn minutes, level, text ->
        "#{before(minutes) |> local() |> NaiveDateTime.truncate(:second)}.123 [#{level}] #{text}\n"
      end

      up = "hubd: the hub is up on /tmp/x/hub.sock (agent-hub 1.0.0); stop it with `hubd stop`"
      stop = "hubd: the hub was asked to stop, after 1 h 2 min up"
      write = fn name, lines -> File.write!(Path.join(dir, name), lines) end

      # the oldest file has the highest number
      write.("hub.log.1", [
        line.(5000, "info", up),
        line.(210, "info", up),
        line.(200, "warning", "hub: offer 12 waited")
      ])

      write.("hub.log.0", [
        line.(150, "error", "in Hub.Socket.x/1 line 7; see the hub's terminal or service log"),
        line.(
          145,
          "error",
          "cannot read /Volumes/ann/Library/Application Support/a/b.json: enoent"
        ),
        line.(140, "error", "a process crashed (MatchError) in Hub.Socket.x/1"),
        "a line that is not one of the log's\n",
        line.(
          130,
          "info",
          "hub: nothing is running; stopping so that agent-hub 1.0.1 starts (exit 75)"
        ),
        # a hub that stops for an upgrade says both
        line.(130, "info", stop)
      ])

      write.("hub.log", [
        line.(129, "info", up),
        line.(100, "info", "hub: the last day: 3 requests"),
        line.(90, "warning", "hub: offer 45 waited"),
        line.(80, "info", up),
        line.(75, "info", stop),
        line.(70, "info", up)
      ])

      log = summary(%{log_dir: dir}).trouble.log

      assert %{known: true, starts: 4, upgrades: 1, sudden: 1, crashes: 1, errors: 2} = log
      assert %{warnings: 2, more: 0} = log

      assert log.from ==
               before(5000) |> local() |> NaiveDateTime.to_string() |> String.slice(0, 19)

      at = &(before(&1) |> local() |> NaiveDateTime.to_string() |> String.slice(0, 19))

      assert log.started == [
               # no hub before this one has logged why it stopped
               %{at: at.(210), after: "unknown"},
               %{at: at.(129), after: "upgrade"},
               %{at: at.(80), after: "nothing"},
               %{at: at.(70), after: "stop"}
             ]

      assert log.days |> Enum.map(& &1.warnings) |> Enum.sum() == 2
      assert Enum.map(log.days, & &1.day) == Enum.uniq([day(before(210)), day(before(70))])

      assert [%{kind: :warnings, text: "hub: offer N waited", count: 2, last_at: last} | rest] =
               log.lines

      assert last == before(90) |> local() |> NaiveDateTime.to_string() |> String.slice(0, 19)
      assert Enum.map(rest, & &1.kind) |> Enum.sort() == [:crashes, :errors, :errors]
      # no path: it can name a person and their projects
      assert "cannot read PATH: enoent" in Enum.map(rest, & &1.text)
      refute inspect(log) =~ "Library"
    end
  end

  test "the counts read the calls by time and the events by kind and time" do
    call(asked: 90, taken: 90)
    {_, queries} = Hub.Test.QueryPlans.capture(fn -> summary(%{days: 7}) end)
    [events] = Enum.filter(queries, &(&1.sql =~ ~s("sender_principal", h0."inserted_at")))

    [texts] =
      Enum.filter(queries, &(&1.sql =~ ~r/^SELECT \S+\."id", \S+\."body" FROM "hub_calls"/))

    assert Hub.Test.QueryPlans.full_scans([events, texts]) == []

    assert Enum.join(Hub.Test.QueryPlans.plan(events), "\n") =~
             "hub_events_kind_inserted_at_index"

    assert Enum.join(Hub.Test.QueryPlans.plan(texts), "\n") =~ "hub_calls_inserted_at_index"
  end

  describe "the client" do
    # the hub answers with its own clock, so these calls are asked a little before now
    setup do
      ago = fn minutes -> DateTime.add(DateTime.utc_now(), -minutes * 60, :second) end

      call(inserted_at: ago.(90), delivered_at: ago.(90), status: "delivered")
      call(inserted_at: ago.(50), last_error: "w is not connected")
      :ok
    end

    test "stats: use, silence and trouble, in short and with every number" do
      flat = fn out -> out |> String.split() |> Enum.join(" ") end
      {out, 0} = hub(["stats"])
      assert out =~ ~r/\nActive: +1 name, 0 sessions\n/
      # the one open for long is listed as that, not once more as silent
      assert out =~
               ~r/\n!     1  request open for more than 60 min, no progress in that time:\n         \d+  boss -> w  taken, not answered, asked 1 h 30 min ago\n/

      refute out =~ "no recorded progress"

      assert out =~
               "\n      1  request still undelivered, there or back: the callee was not there (1)\n"

      refute out =~ @text

      # not old enough for the first list: silent
      {out, 0} = hub(["stats", "--older", "120"])

      assert out =~
               ~r/\n!     1  request taken, no recorded progress for 30 min or more:\n         \d+  boss -> w  silent for 1 h 30 min\n/

      {out, 0} = hub(["stats", "--full"])

      assert flat.(out) =~
               "Silent: 1 request taken, then no answer, progress, hold or child request for 30 min or more: " <>
                 "0 got one later, 0 closed without, 1 open without. Lines and notes do not count."

      assert flat.(out) =~
               "On the way: 1 request met a delivery problem, there or back: " <>
                 "0 taken or closed since, 1 still undelivered; most often the callee was not there (1)"

      assert out =~ ~r/\nHub's log: +none to read\n/

      {out, 0} = hub(["stats", "--full", "--overdue", "100"])

      assert flat.(out) =~
               "Silent: 0 requests taken, then no answer, progress, hold or child request for 100 min"
    end

    test "a request withdrawn before anyone took it is over, and no page says that it arrived" do
      asked = DateTime.add(DateTime.utc_now(), -600, :second)
      call = call(inserted_at: asked, last_error: "w is not connected")
      assert {:ok, _} = Hub.cancel(call.id, "boss")
      {out, 0} = hub(["stats", "--full"])
      out = out |> String.split() |> Enum.join(" ")
      # the other one is the setup's, which still waits
      assert out =~
               "On the way: 2 requests met a delivery problem, there or back: 1 taken or closed since, 1 still undelivered;"

      refute out =~ "arrived"
      {out, 0} = hub(["stats", "--by", "problem"])
      assert out =~ ~r/\nWhat +Requests +Undelivered\n\S+\nthe callee was not there +2 +1\n/
      refute out =~ "arrived"
    end

    test "--by day, name, harness and problem: one table each" do
      {out, 0} = hub(["stats", "--by", "day"])
      assert [head, _, period, titles, _ | rows] = String.split(out, "\n", trim: true)
      assert head =~ ~r/^Hub Stats By Day \(.+\)$/
      assert period =~ ~r/^Period: +the last 24 h \(since /
      assert titles =~ ~r/^Day +Requests  Lines  Notes  Posts  Answers  Names  Sessions$/
      # one row, or two around midnight
      assert length(rows) in 1..2 and Enum.all?(rows, &(&1 =~ ~r/^\d{4}-\d\d-\d\d +[12] +0 /))

      {out, 0} = hub(["stats", "--by", "name"])
      assert out =~ ~r/\nName  Harness +Sent  Received  Answered  Silent  Median answer /
      assert out =~ ~r/\nboss  unknown +2 +0 +0 +0 +- /
      assert out =~ ~r/\nw     unknown +0 +2 +0 +1 +- /

      {out, 0} = hub(["stats", "--by", "harness"])
      assert out =~ ~r/^Hub Stats By Harness \(.+\)\n/
      assert out =~ ~r/\nFrom +To +Requests  Answers  Lines  Notes  Messages\n/
      assert out =~ ~r/\nAcross harnesses: 0 of \d+ messages \(0%\), harness unknown for \d+\n/
      refute out =~ @text

      {out, 0} = hub(["stats", "--by", "problem"])
      assert out =~ ~r/\nSilent: 1\n/
      assert out =~ ~r/\n\d+ +boss  w   open  1 h 30 min\n/
      assert out =~ ~r/\nthe callee was not there +1 +1\n/
      assert out =~ "\nNone: failed, refused\n"
      assert out =~ ~r/\nHub's Log\n\S+\nnone to read\n/
      refute out =~ @text
    end

    test "--by takes one of four words, and stats only" do
      {out, 2} = hub(["stats", "--by", "week"])
      assert out =~ "--by takes day, name, harness or problem"
      {out, 2} = hub(["held", "--by", "day"])
      assert out =~ "--by is an option of stats only"
    end

    test "an older hub: the lines are left out, and --by says why there is no table" do
      path =
        Path.join(
          Application.fetch_env!(:hub, :test_root),
          "older-#{System.unique_integer([:positive])}.sock"
        )

      on_exit(fn -> File.rm(path) end)

      {:ok, l} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ifaddr: {:local, path}])

      File.chmod!(path, 0o600)
      on_exit(fn -> :gen_tcp.close(l) end)
      stats = summary() |> Map.drop([:used, :ignored, :trouble, :all_time])

      spawn(fn ->
        for _ <- 1..3 do
          {:ok, s} = :gen_tcp.accept(l)
          {:ok, _line} = :gen_tcp.recv(s, 0, 20_000)
          :gen_tcp.send(s, [JSON.encode!(%{"type" => "stats", "stats" => stats}), "\n"])
          # until the client closes
          :gen_tcp.recv(s, 0, 20_000)
        end
      end)

      {out, 0} = hub(["stats"], path)
      assert out =~ "\nNames:  "
      # a window's lines, but no sum of messages without what the answers and notes are
      assert out =~ ~r/\nLines: +\d/
      refute out =~ "\nMessages:" or out =~ "\nActive:" or out =~ "\nAll Time"

      {out, 1} = hub(["stats", "--by", "day"], path)
      assert out =~ "the hub at #{path} runs a version that does not count by day"

      {out, 1} = hub(["stats", "--since", "00:00", "--json"], path)
      assert out =~ "runs a version without stats --since"
    end
  end
end
