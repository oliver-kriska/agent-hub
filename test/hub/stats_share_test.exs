defmodule Hub.StatsShareTest do
  # `hub stats --share`: the window's numbers for showing to others. Nothing in either output
  # names anything of this machine: no hub name, host, folder, call id, session or text.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Endpoint, Event}

  @compile {:no_warn_undefined, HubStats}
  @client Hub.Test.Helpers.client()
  # in everything here that names something, so one search finds any of it
  @mark "zorblat"
  # the client's user has it too: the real name could be a word the output holds, such as `amp`
  @clean [{"HUB_NAME", nil}, {"REX_BLOCK", nil}, {"REX_SESSION", nil}, {"REX_SERVER", nil}] ++
           [{"USER", "#{@mark}-user"}, {"LOGNAME", "#{@mark}-user"}]
  @first_id 770_000_001
  # all that either output may call a harness
  @known ~w(claude amp codex antigravity opencode cli person other unknown)

  # its functions are called here, not only the command run
  setup_all do
    compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    :ok
  end

  setup do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.put(old, :host, "#{@mark}-mini"))

    on_exit(fn ->
      Application.put_env(:hub, :hub, old)
      stop_connections()
    end)

    %{now: DateTime.utc_now()}
  end

  defp name(n), do: "#{@mark}-#{n}"
  defp later(at, s), do: DateTime.add(at, s, :second)

  defp endpoint(n, harness, kind \\ "session") do
    address = if kind == "amp_thread", do: "T-01a2b3c4-0000-4000-8000-000000000001"

    {:ok, _} =
      Hub.register(%{name: name(n), kind: kind, address: address, cwd: "/tmp/#{@mark}/folder"})

    Hub.repo().update_all(from(e in Endpoint, where: e.name == ^name(n)),
      set: [harness: harness, description: "#{@mark} project"]
    )
  end

  defp call(id, attrs) do
    at = attrs[:inserted_at]

    Hub.repo().insert!(
      struct(
        %Call{
          id: @first_id + id,
          from_name: name("boss"),
          from_kind: "session",
          from_via: "#{@mark}-harness",
          from_session: "claude:#{@mark}-asker",
          to_kind: "session",
          to_session: "claude:#{@mark}-taker",
          body: "#{@mark} text, no answer needed",
          answer: "#{@mark} answer",
          last_error: "#{@mark} is not connected",
          status: "answered",
          deadline_at: later(at, 3600)
        },
        attrs
      )
    )
  end

  defp event(call, kind, at, meta \\ %{}) do
    Hub.repo().insert!(%Event{
      call_id: call && call.id,
      kind: kind,
      sender_kind: "session",
      sender_principal: name("boss"),
      inserted_at: at,
      meta: meta
    })
  end

  # six requests and two lines, the oldest two days back
  defp ledger(now) do
    endpoint("claude", "claude")
    endpoint("amp", nil, "amp_thread")
    endpoint("own", "#{@mark}-harness")
    old = later(now, -2 * 86_400)
    at = later(now, -600)

    answered = fn id, to, asked, took, gave ->
      c =
        call(id,
          to_name: name(to),
          body: "#{@mark} question",
          inserted_at: asked,
          delivered_at: later(asked, took),
          answered_at: later(asked, took + gave)
        )

      event(c, "answered", c.answered_at)
    end

    answered.(1, "claude", old, 2, 30)
    answered.(2, "claude", at, 4, 90)
    answered.(3, "claude", at, 400, 10)
    answered.(4, "own", at, 1, 1)
    call(5, to_name: name("claude"), inserted_at: at, status: "pending", to_session: nil)

    call(6,
      to_name: name("amp"),
      to_kind: "amp_thread",
      body: "#{@mark} question",
      inserted_at: at,
      delivered_at: later(at, 20),
      answered_at: later(at, 30),
      status: "failed"
    )

    for {id, wait, quiet} <- [{7, 1, false}, {8, 60, true}] do
      line = call(id, to_name: name("claude"), inserted_at: at, status: "said")
      event(line, "line", at, %{"quiet" => quiet})
      event(line, "line_shown", later(at, wait))
    end

    event(nil, "posted", at, %{"channel" => "#{@mark}-channel"})
    event(nil, "call_refused", at, %{"reason" => "#{@mark}"})
  end

  defp hub(args, socket \\ Hub.Socket.socket_path()),
    do:
      System.cmd("elixir", [@client, "--socket", socket | args],
        env: @clean,
        stderr_to_stdout: true
      )

  test "the numbers are those of `hub stats`, per harness and per day", %{now: now} do
    ledger(now)
    share = Hub.Stats.share(%{days: 7, now: now})
    stats = Hub.Stats.summary(%{days: 7, now: now})

    assert share.requests == stats.requests
    assert %{total: 6, answered: 4, open: 1, failed: 1} = share.requests
    assert {share.names, share.sessions} == {stats.used.names, stats.used.sessions}

    assert %{
             "requests" => 4,
             "under_10s" => 2,
             "10s_to_5min" => 0,
             "over_5min" => 1,
             "not_taken" => 1,
             "median_s" => 4.0,
             "p90_s" => 400.0
           } = share.harnesses["claude"]

    # a thread by its kind; a harness this hub does not know by no name of its own
    assert %{"requests" => 1, "median_s" => 20.0} = share.harnesses["amp"]
    assert %{"requests" => 1} = share.harnesses["other"]
    assert map_size(share.harnesses) == 3

    assert %{"under_1min" => 3, "1_to_10min" => 1, "not_answered" => 2, "median_s" => 10.0} =
             share.answer

    # who wrote to whom: here all asked from a harness of the person's own
    assert %{messages: 12, across: 10, unknown: 0, pairs: pairs} = share.between_harnesses

    assert Enum.map(pairs, &{&1.from, &1.to, &1.requests, &1.answers, &1.lines, &1.notes}) == [
             {"other", "claude", 4, 0, 2, 0},
             {"claude", "other", 0, 3, 0, 0},
             {"other", "other", 1, 1, 0, 0},
             {"other", "amp", 1, 0, 0, 0}
           ]

    assert share.lines == %{
             total: 2,
             shown: 2,
             waking: %{shown: 1, median_s: 1.0},
             quiet: %{shown: 1, median_s: 60.0}
           }

    # every day of the window, those without a request too
    assert %{days: 7, from: from, to: to} = share.period
    assert [%{date: ^from, requests: 0, answered: 0} | _] = share.days
    assert %{date: ^to} = List.last(share.days)
    assert length(share.days) == Date.diff(Date.from_iso8601!(to), Date.from_iso8601!(from)) + 1
    assert share.days |> Enum.map(& &1.requests) |> Enum.sum() == 6
    assert share.days |> Enum.map(& &1.answered) |> Enum.sum() == 4
  end

  test "a person's requests and answers keep their harness but never their name in --share", %{
    now: now
  } do
    assert :ok =
             Hub.Tools.add_person(%{
               "type" => "person_add",
               "name" => name("sela"),
               "terminal" => true,
               "harness" => "cli",
               "secret" => String.duplicate("x", 43),
               "dry_run" => false
             })

    c =
      call(1,
        from_via: "amp",
        to_name: name("sela"),
        to_session: nil,
        body: "#{@mark} question",
        inserted_at: later(now, -120),
        delivered_at: later(now, -100),
        answered_at: later(now, -60)
      )

    event(c, "delivered", c.delivered_at, %{"how" => "inbox", "harness" => "cli"})
    event(c, "answered", c.answered_at)

    stats = Hub.Stats.summary(%{now: now})
    assert %{taken: 1, answered: 1} = stats.answers_by_harness["person"]
    assert %{taken: 1} = stats.taken.by_kind["person"]
    assert %{messages: 2, across: 2, unknown: 0, pairs: pairs} = stats.between_harnesses

    assert [%{from: "amp", to: "person", requests: 1}, %{from: "person", to: "amp", answers: 1}] =
             pairs

    share = Hub.Stats.share(%{now: now})
    assert %{"requests" => 1, "answered" => 1} = share.harnesses["person"]
    assert share.between_harnesses == stats.between_harnesses
    assert share.all_time.between_harnesses == %{messages: 2, across: 2, unknown: 0}
    json = JSON.encode!(share)
    refute json =~ @mark

    compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    out = HubStats.shared(JSON.decode!(json))
    assert out =~ "| Amp | Person | 1 | 0 |"
    assert out =~ "| Person | Amp | 0 | 1 |"
    refute out =~ @mark
  end

  test "between harnesses: two of the person's own are both other, and one not known says so", %{
    now: now
  } do
    endpoint("own", "#{@mark}-harness")
    at = [inserted_at: later(now, -100), to_name: name("own"), status: "said"]
    call(1, at)
    call(2, [from_via: "#{@mark}-second"] ++ at)
    # another machine's name stands where a harness does
    call(3, [from_kind: "peer", from_via: "rex:#{@mark}-mini"] ++ at)
    call(4, [from_via: "session"] ++ at)

    share = Hub.Stats.share(%{days: 1, now: now})
    # from one harness to another is counted before both are called other
    assert %{messages: 4, across: 1, unknown: 2, pairs: pairs} = share.between_harnesses
    assert share.all_time.between_harnesses == %{messages: 4, across: 1, unknown: 2}

    assert Enum.map(pairs, &{&1.from, &1.to, &1.lines, &1.messages}) == [
             {"other", "other", 2, 2},
             {"unknown", "other", 2, 2}
           ]

    out = share |> JSON.encode!() |> JSON.decode!() |> HubStats.shared()
    refute out =~ @mark

    assert out =~
             "Across harnesses: 1 of 4 messages (25.0%), harness unknown for 2."
  end

  test "a limit belongs to the longer part, in the labels as in the counts", %{now: now} do
    endpoint("own", "#{@mark}-harness")

    call(1,
      to_name: name("own"),
      inserted_at: later(now, -7000),
      delivered_at: later(now, -6700),
      answered_at: later(now, -3100)
    )

    share = Hub.Stats.share(%{days: 7, now: now})
    # taken after 300 s exactly, answered after 3600 s
    assert %{"over_5min" => 1, "10s_to_5min" => 0} = share.harnesses["other"]
    assert %{"over_1h" => 1, "10_to_60min" => 0} = share.answer

    out = share |> JSON.encode!() |> JSON.decode!() |> HubStats.shared()
    assert out =~ "10 to 60 min 0, 1 h or more 1, not answered 0"
    assert out =~ "| 10 s to 5 min | 5 min or more | Not taken |"
  end

  test "only taken requests asking for an answer count towards each harness's replies", %{
    now: now
  } do
    ledger(now)
    at = later(now, -100)

    for {status, id} <- [{"cancelled", 9}, {"expired", 10}, {"delivered", 11}] do
      call(id,
        to_name: name("claude"),
        body: "#{@mark} question, no reply needed unless it fails",
        inserted_at: at,
        delivered_at: later(at, 5),
        answered_at: if(status != "delivered", do: later(at, 6)),
        status: status
      )
    end

    # Neither an unanswered FYI nor an optional reply changes the counts or median.
    for {status, id} <- [{"expired", 12}, {"answered", 13}] do
      call(id,
        to_name: name("claude"),
        inserted_at: at,
        delivered_at: later(at, 5),
        answered_at: later(at, 6),
        status: status
      )
    end

    # One old answer is outside the default day. The other two took 90 and 10 seconds.
    assert {plain, 0} = hub(["stats", "--json"])
    stats = JSON.decode!(plain)
    assert stats["ignored"]["no_answer_needed"] == 3
    assert {json, 0} = hub(["stats", "--share", "--json"])
    share = JSON.decode!(json)

    for rows <- [stats["answers_by_harness"], share["harnesses"]] do
      assert %{"taken" => 5, "answered" => 2, "unanswered" => 3, "median_answer_s" => 10.0} =
               rows["claude"]
    end

    assert %{"taken" => 1, "answered" => 0, "unanswered" => 1, "median_answer_s" => nil} =
             share["harnesses"]["amp"]

    assert {text, 0} = hub(["stats", "--full"])
    assert text =~ ~r/\nClaude Code +5 +2 +3 +10 s\n/
  end

  test "neither output names anything of this machine", %{now: now} do
    ledger(now)
    # from before the window: in the line on all time alone
    call(9, to_name: name("claude"), inserted_at: later(now, -30 * 86_400), status: "expired")
    # what the marks are for: the plain summary is full of them
    assert {plain, 0} = hub(["stats", "--days", "7", "--json"])
    assert plain =~ @mark

    assert {text, 0} = hub(["stats", "--share", "--days", "7"])
    assert {json, 0} = hub(["stats", "--share", "--days", "7", "--json"])

    for out <- [text, json] do
      refute out =~ ~r/#{@mark}/i
      refute out =~ "7700000"
      refute out =~ "/"
    end

    # and by its shape: every key is one of these, every text a date
    assert json |> JSON.decode!() |> keys() |> Enum.uniq() |> Enum.sort() ==
             Enum.sort(
               ~w(period days from from_time to requests total answered open pending expired cancelled
             failed names sessions harnesses claude amp other under_10s 10s_to_5min over_5min
             taken unanswered median_answer_s
             not_taken median_s p90_s answer under_1min 1_to_10min 10_to_60min over_1h not_answered
             lines shown waking quiet date all_time since messages
             between_harnesses across unknown pairs answers notes)
             )

    # but the two harnesses of a pair, which are of the same few words
    {pairs, rest} = json |> JSON.decode!() |> pop_in(["between_harnesses", "pairs"])
    assert pairs != []
    for text <- texts(pairs), do: assert(text in @known)
    for text <- texts(rest), do: assert({:ok, _} = Date.from_iso8601(text))

    assert text =~
             ~r/^\*\*Agent hub, the last 7 days\*\*\n\nAll time, since \d{4}-\d\d-\d\d: 14 messages, 7 of them requests, 4 of those answered\. Across harnesses: 11 of 13 messages \(84\.6%\)\.\n\n- 6 requests/

    assert text =~ "- 6 requests: 4 answered, 1 open, 0 expired, 0 cancelled, 1 failed\n"
    assert text =~ "| Claude Code | 4 | 4 s | 6 min 40 s | 2 | 0 | 1 | 1 |\n"
    assert text =~ "| other | 1 | 1 s | 1 s | 1 | 0 | 0 | 0 |\n"
    assert text =~ "| Claude Code | 3 | 3 | 0 | 30 s |\n"
    assert text =~ "| Amp | 1 | 0 | 1 | - |\n"

    assert text =~
             "| From | To | Requests | Answers | Lines | Notes | Messages |\n| :-- | :-- | --: |"

    assert text =~ "| other | Claude Code | 4 | 0 | 2 | 0 | 6 |\n| Claude Code | other | 0 | 3 |"

    # the table begins on the first day with a request; the object has every day
    assert [_, table] = String.split(text, "| Day | Requests | Answered |\n| :-- | --: | --: |\n")
    assert table =~ ~r/\A\| \d{4}-\d\d-\d\d \| 1 \| 1 \|\n/
    assert %{"days" => [%{"requests" => 0} | _]} = JSON.decode!(json)

    # a hub from before that line sends nothing for it
    older =
      json |> JSON.decode!() |> Map.drop(~w(all_time between_harnesses)) |> HubStats.shared()

    assert older =~ "**Agent hub, the last 7 days**\n\n- 6 requests: "
    assert older =~ "| Day | Requests | Answered |" and not (older =~ "cross harnesses")
  end

  defp keys(%{} = map), do: Enum.flat_map(map, fn {k, v} -> [k | keys(v)] end)
  defp keys(list) when is_list(list), do: Enum.flat_map(list, &keys/1)
  defp keys(_), do: []

  defp texts(%{} = map), do: map |> Map.values() |> texts()
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(text) when is_binary(text), do: [text]
  defp texts(_), do: []

  test "an empty ledger, and a window from a time: no table without a request" do
    since = DateTime.utc_now()
    args = ["stats", "--share", "--since", DateTime.to_iso8601(since)]
    assert {text, 0} = hub(args)

    # the time too, on this machine's clock
    local =
      since
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()
      |> NaiveDateTime.from_erl!()

    [day, clock] = local |> Calendar.strftime("%Y-%m-%d %H:%M") |> String.split(" ")
    assert text =~ "**Agent hub, since #{day} #{clock}**"
    assert text =~ "- 0 requests: "
    refute text =~ "| Harness |"

    assert {json, 0} = hub(args ++ ["--json"])
    assert %{"days" => nil, "from" => ^day, "from_time" => ^clock} = JSON.decode!(json)["period"]

    assert {json, 0} = hub(["stats", "--share", "--json"])

    assert %{"period" => %{"days" => 1, "from_time" => nil}, "harnesses" => none} =
             JSON.decode!(json)

    assert none == %{}
  end

  test "it writes nothing", %{now: now} do
    ledger(now)
    count = fn -> {Hub.repo().aggregate(Event, :count), Hub.repo().aggregate(Call, :count)} end
    before = count.()
    assert {_, 0} = hub(["stats", "--share"])
    assert count.() == before
  end

  test "not with --by, and an option of stats only" do
    for by <- ~w(day name problem) do
      assert {out, 2} = hub(["stats", "--share", "--by", by])
      assert out =~ "stats takes either --share or --by"
    end

    assert {out, 2} = hub(["held", "--share"])
    assert out =~ "--share is an option of stats only"
  end

  test "a hub without it, which sends every name: none is printed" do
    # in the test root (0700): the client refuses a socket in a directory others can change
    path =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "old-#{System.unique_integer([:positive])}.sock"
      )

    on_exit(fn -> File.rm(path) end)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false])
    File.chmod!(path, 0o600)
    on_exit(fn -> :gen_tcp.close(listen) end)

    # no limit of its own: a client can take long to start on a busy machine
    spawn(fn ->
      {:ok, s} = :gen_tcp.accept(listen)
      {:ok, _} = :gen_tcp.recv(s, 0)
      stats = %{"host" => @mark, "days" => 1, "open_old" => %{"calls" => [%{"from" => @mark}]}}
      :gen_tcp.send(s, JSON.encode!(%{"type" => "stats", "stats" => stats}) <> "\n")
      :gen_tcp.close(s)
    end)

    assert {out, 1} = hub(["stats", "--share", "--json"], path)
    assert out =~ "runs a version without stats --share; restart it on this version"
    refute out =~ @mark
  end
end
