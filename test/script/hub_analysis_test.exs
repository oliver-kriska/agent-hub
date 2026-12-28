defmodule Script.HubAnalysisTest do
  # script/hub-analysis.exs on made-up data: a ledger file with the hub's own tables, Claude Code
  # transcripts with the records it reads, and a log. What a wake showed or withheld, when a
  # withheld call id came up again, polls, errors, limits, names; and that no message's text
  # gets out.
  use Hub.DataCase, async: false

  alias Exqlite.Sqlite3
  import ExUnit.CaptureIO

  @moduletag :tmp_dir
  @script Path.expand("../../script/hub-analysis.exs", __DIR__)
  @main "HubAnalysis.main(System.argv())\n"
  @text "SECRET-BODY-TEXT"
  @one "11111111-aaaa-4aaa-8aaa-000000000001"
  @two "22222222-bbbb-4bbb-8bbb-000000000002"
  # the clock's zero: every time below is in seconds from here
  @start ~U[2026-12-10 08:00:00.000Z]

  setup_all do
    source = File.read!(@script)
    # the last line runs it; without it the file only defines the modules
    assert String.ends_with?(source, "\n" <> @main)
    modules = source |> String.replace_suffix(@main, "") |> Code.compile_string(@script)

    on_exit(fn ->
      for {module, _} <- modules, do: :code.purge(module) && :code.delete(module)
    end)
  end

  defp at(s), do: @start |> DateTime.add(s, :second) |> DateTime.to_iso8601()

  # -- the ledger --------------------------------------------------------------------------------

  defp ledger(tmp, calls, events) do
    path = Path.join(tmp, "hub.db")
    {:ok, db} = Sqlite3.open(path)

    %{rows: tables} =
      Hub.repo().query!(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name IN ('hub_calls', 'hub_events')"
      )

    for [sql] <- tables, do: :ok = Sqlite3.execute(db, sql)

    for call <- calls do
      row =
        Map.merge(
          %{
            from_name: "boss",
            from_kind: "session",
            from_session: "claude:" <> @one,
            to_name: "w",
            to_kind: "session",
            to_session: "claude:" <> @two,
            body: @text,
            status: "answered",
            deadline_at: at(90_000),
            updated_at: at(0)
          },
          call
        )

      insert(db, "hub_calls", row)
    end

    for {kind, id, session, s} <- events do
      meta =
        JSON.encode!(%{hook: true, harness: "claude", session: session && "claude:" <> session})

      insert(db, "hub_events", %{kind: kind, call_id: id, meta: meta, inserted_at: at(s)})
    end

    Sqlite3.close(db)
    path
  end

  defp insert(db, table, row) do
    {keys, values} = Enum.unzip(row)
    marks = Enum.map_join(values, ", ", fn _ -> "?" end)
    sql = "INSERT INTO #{table} (#{Enum.join(keys, ", ")}) VALUES (#{marks})"
    {:ok, statement} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(statement, values)
    :done = Sqlite3.step(db, statement)
    Sqlite3.release(db, statement)
  end

  # -- a transcript ------------------------------------------------------------------------------

  defp transcript(tmp, session, records) do
    dir = Path.join([tmp, "projects", "-made-up"])
    File.mkdir_p!(dir)
    lines = for r <- records, do: [if(is_binary(r), do: r, else: JSON.encode!(r)), "\n"]
    path = Path.join(dir, session <> ".jsonl")
    File.write!(path, lines)
    path
  end

  @shown "[a delivery from the agent hub] #{@text} call 1"
  @withheld "(output withheld: this hook ran for an account memory tool, whose text stays out of the conversation)"

  defp wake(s, event, text) do
    said = ~s(Stop hook blocking error from command "#{event}": #{text})
    %{type: "queue-operation", operation: "enqueue", timestamp: at(s), content: said}
  end

  defp use_(s, id, name, input) do
    item = %{type: "tool_use", id: id, name: name, input: input}
    %{type: "assistant", timestamp: at(s), message: %{role: "assistant", content: [item]}}
  end

  defp result(s, id, text, error? \\ false) do
    item = %{type: "tool_result", tool_use_id: id, content: text, is_error: error?}
    %{type: "user", timestamp: at(s), message: %{role: "user", content: [item]}}
  end

  defp report(tmp, args \\ []) do
    projects = Path.join(tmp, "projects")
    File.mkdir_p!(projects)
    base = ["--db", Path.join(tmp, "hub.db"), "--projects", projects]
    range = ["--since", at(0), "--until", at(36_000)]
    assert {:ok, opts} = apply(HubAnalysis, :options, [base ++ range ++ args])
    {report, _} = with_io(:stderr, fn -> apply(HubAnalysis, :report, [opts]) end)
    report
  end

  defp text(report), do: apply(HubAnalysis.Text, :render, [report, "projects"])

  # ------------------------------------------------------------------------------------------------

  test "only --projects opts into transcripts, from one folder or the whole root", %{tmp_dir: tmp} do
    zone_db = Calendar.get_time_zone_database()
    on_exit(fn -> Calendar.put_time_zone_database(zone_db) end)
    db = ledger(tmp, [%{id: 1, inserted_at: at(1)}], [{"delivered", 1, @one, 100}])
    args = ["--db", db, "--since", at(0), "--until", at(300), "--json"]
    assert {:ok, %{projects: nil}} = apply(HubAnalysis, :options, [args])

    run = fn extra ->
      {out, notice} =
        with_io(:stderr, fn ->
          capture_io(fn -> apply(HubAnalysis, :main, [args ++ extra]) end)
        end)

      refute out <> notice =~ @text
      {JSON.decode!(out), notice}
    end

    {report, notice} = run.(["--session", @one])
    assert notice =~ "ledger and log only"
    assert notice =~ "--projects DIR"
    assert report["no_transcript"] == []
    assert report["polling"] == []

    {out, _} =
      with_io(:stderr, fn ->
        capture_io(fn -> apply(HubAnalysis, :main, [List.delete(args, "--json")]) end)
      end)

    assert out =~ "Limits met in the ledger"
    refute out =~ "Polling:"

    one = transcript(tmp, @one, [use_(10, "a", "mcp__hub__inbox", %{})])
    two = transcript(tmp, @two, [use_(20, "b", "mcp__hub__ask", %{text: @text})])
    project = Path.dirname(one)
    root = Path.dirname(project)
    second = Path.join(root, "-other")
    File.mkdir!(second)
    moved = Path.join(second, Path.basename(two))
    File.rename!(two, moved)
    File.ln_s!(moved, two)
    File.ln_s!(second, Path.join(root, "-link"))

    {report, notice} = run.(["--projects", project])
    assert notice =~ "transcript files: 1, project folders: 1"
    assert notice =~ "tool names"
    assert [%{"session" => @one}] = report["polling"]

    {report, notice} = run.(["--projects", root])
    assert notice =~ "transcript files: 2, project folders: 2"
    assert Enum.sort(Enum.map(report["polling"], & &1["session"])) == [@one, @two]

    {report, notice} = run.(["--projects", root, "--session", @two])
    assert notice =~ "transcript files: 1, project folders: 1"
    assert [%{"session" => @two}] = report["polling"]
  end

  test "a delivery is shown or withheld, by session and event; a withheld id is looked for",
       %{tmp_dir: tmp} do
    ledger(
      tmp,
      for(id <- 1..5, do: %{id: id, inserted_at: at(id)}),
      [
        {"delivered", 1, @one, 100},
        {"delivered", 2, @one, 200},
        {"answer_delivered", 3, @one, 200},
        {"delivered", 4, @one, 300},
        # no wake in the transcript
        {"delivered", 5, @one, 5000}
      ]
    )

    transcript(tmp, @one, [
      wake(101, "PostToolUse:Bash", @shown),
      # the copies of a wake are no second one
      %{type: "attachment", timestamp: at(101), attachment: %{prompt: @shown}},
      wake(201, "PostToolUse:Poll", @withheld),
      # the model's own word, a number alone and a longer number do not count
      use_(210, "t1", "Read", %{note: "call 2"}),
      result(220, "t1", "2: x\ncall 21"),
      result(260, "t1", ~s({"call_id":2,"status":"answered"})),
      wake(301, "PostToolUse:Poll", @withheld),
      # another program's hook
      wake(400, "Stop", "lint failed " <> @text),
      "not json",
      # after the window
      wake(40_000, "Stop", @shown)
    ])

    r = report(tmp)
    assert [d] = r.deliveries
    assert %{session: @one, names: ["boss"], total: 3, shown: 1, withheld: 2, no_wake: 1} = d

    assert d.by_event == %{
             "PostToolUse:Bash" => %{shown: 1, withheld: 0},
             "PostToolUse:Poll" => %{shown: 0, withheld: 2}
           }

    # 2 came up again 59 s later; 3 and 4 never did
    assert %{withheld_calls: 3, never_seen: [3, 4], seen_after_s: %{median: 59.0, worst: 59.0}} =
             d

    out = text(r)
    assert out =~ ~r/11111111\s+boss\s+3\s+1\s+2\s+3\s+59 s\s+59 s\s+2\s+1\n/
    assert out =~ "never seen by 11111111: calls 3, 4"
    assert out =~ ~r/PostToolUse:Poll\s+0\s+2\n/
    refute out =~ @text
    refute JSON.encode!(r) =~ @text
  end

  test "polls: MCP tools and shell commands, their share, the longest run", %{tmp_dir: tmp} do
    ledger(tmp, [], [])

    transcript(tmp, @one, [
      use_(10, "a", "mcp__hub__status", %{call_id: 1}),
      # a copy of the same call
      use_(11, "a", "mcp__hub__status", %{call_id: 1}),
      # what only waits does not end a run
      use_(20, "b", "Poll", %{}),
      use_(130, "c", "mcp__hub__inbox", %{wait_seconds: 60}),
      use_(190, "d", "Bash", %{command: "cd /x && ~/bin/hub --as w status 4"}),
      use_(200, "e", "Bash", %{command: "git status; echo github inbox"}),
      use_(210, "f", "mcp__hub__ask", %{to: "w", body: @text}),
      use_(220, "g", "Bash", %{command: "hub inbox --wait 30"})
    ])

    r = report(tmp)
    assert [p] = r.polling
    assert %{all: 6, hub: 5, status: 2, inbox: 2, waits: 2, share: 66.7} = p
    assert %{calls: 3, minutes: 3} = p.longest_run
    assert text(r) =~ "66.7 %"
    refute text(r) =~ @text
  end

  test "errors are grouped with numbers as N, limits counted, other texts left out",
       %{tmp_dir: tmp} do
    ledger(tmp, [], [])
    ask = &use_(&1, &2, "mcp__hub__ask", %{})

    transcript(tmp, @one, [
      ask.(10, "a"),
      result(11, "a", "too many open calls from boss (20); wait for answers first", true),
      ask.(20, "b"),
      result(
        21,
        "b",
        [%{type: "text", text: "too many open calls from boss (21); wait for answers first"}],
        true
      ),
      ask.(30, "c"),
      result(31, "c", "request chain limit reached (3 hops); finish with what you have", true),
      ask.(40, "d"),
      result(41, "d", @text, true),
      use_(50, "e", "Bash", %{command: "hub status 9; cat x"}),
      result(51, "e", "Exit code 1\n#{@text}\nhub: no call 9 of yours", true),
      # another program's failure in the same command
      use_(60, "f", "Bash", %{command: "hub inbox; make"}),
      result(61, "f", "Exit code 2\n" <> @text, true),
      # not the hub's tool
      use_(70, "g", "Read", %{}),
      result(71, "g", "no call 7 of yours", true),
      # a message on one line with the hub's words, its quotes escaped
      use_(80, "h", "Bash", %{command: "hub status 5; false"}),
      result(
        81,
        "h",
        ~s({"answer":"he said \\"#{@text}\\" and call 4 is already answered, #{@text}"}),
        true
      )
    ])

    r = report(tmp)

    assert [
             %{tool: "ask", count: 2, text: "too many open calls from boss (N)"} = first,
             %{tool: "ask", count: 1, text: "(not one of the hub's known texts)"},
             %{tool: "ask", count: 1, text: "request chain limit reached (N hops)"},
             %{tool: "status", count: 1, text: "call N is already answered"},
             %{tool: "status", count: 1, text: "no call N of yours"}
           ] = r.errors

    assert first.first == at(11) and first.last == at(21)
    assert %{open_calls: 2, hops: 1, a_minute: 0} = r.limits
    refute text(r) =~ @text
    refute JSON.encode!(r) =~ @text
  end

  test "names of another harness, and a rename with what it stranded", %{tmp_dir: tmp} do
    call = fn id, s, attrs -> Map.merge(%{id: id, inserted_at: at(s)}, attrs) end
    done = %{answered_at: at(60), answer_delivered_at: at(61)}

    ledger(
      tmp,
      [
        call.(1, 10, Map.merge(done, %{to_name: "old", delivered_at: at(11)})),
        # asked to the old name, closed unanswered long after the rename
        call.(2, 20, %{to_name: "old", to_session: nil, status: "expired", answered_at: at(9000)}),
        # open still
        call.(3, 30, %{to_name: "old", to_session: nil, status: "pending"}),
        # the old name's own: an answer it never took, and one it cancelled itself
        call.(4, 40, %{
          from_name: "old",
          from_session: "claude:" <> @two,
          to_name: "x",
          to_session: nil,
          answered_at: at(50)
        }),
        call.(5, 41, %{
          from_name: "old",
          from_session: "claude:" <> @two,
          to_name: "x",
          to_session: nil,
          status: "cancelled",
          answered_at: at(50)
        }),
        call.(6, 2000, %{
          to_name: "new",
          delivered_at: at(2000),
          answered_at: at(2100),
          answer_delivered_at: at(2100)
        }),
        call.(7, 2500, %{
          to_name: "p-amp-1",
          delivered_at: at(2500),
          answered_at: at(2600),
          answer_delivered_at: at(2600)
        }),
        call.(8, 2500, %{to_name: "p-amp-2", to_session: "amp:T-1", delivered_at: at(2500)})
      ],
      []
    )

    # the log's times are local
    started =
      @start
      |> DateTime.add(1000, :second)
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()
      |> NaiveDateTime.from_erl!()

    File.mkdir_p!(Path.join(tmp, "logs"))

    File.write!(
      Hub.LogFile.path(Path.join(tmp, "logs")),
      "#{started}.000 [notice] hubd: the hub is up on x\n"
    )

    r = report(tmp)

    assert [%{name: "p-amp-1", says: "amp", is: "claude", session: "claude:" <> @two}] =
             r.names.other_harness

    assert [%{names: [%{name: "old"}, %{name: "new"}, %{name: "p-amp-1"}]}] =
             r.names.several_names

    assert [
             %{
               from: "old",
               to: "new",
               both: false,
               hub_started_between: true,
               requests_open: 2,
               requests_still_open: [3],
               requests_closed_unanswered: [2],
               own_not_taken: 1,
               own_never_taken: [4]
             },
             %{from: "new", to: "p-amp-1", hub_started_between: false, requests_open: 0}
           ] = r.names.renamed

    out = text(r)
    assert out =~ "old -> new at 2026-12-10 08:33, the hub started in between: 2 requests"
    assert out =~ "p-amp-1 is claude, not amp"

    assert out =~
             "The hub's log: 1 starts (0 after an upgrade, 0 after a hub that ended without a word)"

    # one session, by a name it had or the start of its id
    assert %{other_harness: [], renamed: []} = report(tmp, ["--session", "boss"]).names
    assert %{renamed: [_, _]} = report(tmp, ["--session", "22222222"]).names
  end

  test "reads a ledger it could not write, and skips transcripts older than the window",
       %{tmp_dir: tmp} do
    db = ledger(tmp, [%{id: 1, inserted_at: at(1)}], [{"delivered", 1, @one, 100}])
    old = transcript(tmp, @one, [wake(101, "Stop", @shown)])
    File.touch!(old, DateTime.to_unix(@start) - 60)
    File.chmod!(db, 0o400)
    before = File.read!(db)

    r = report(tmp)
    assert r.deliveries == []
    assert r.no_transcript == [%{session: @one, names: ["boss"], calls: 1}]
    assert text(r) =~ "no transcript of 11111111 (boss): 1 calls and answers delivered"
    assert r.log == %{known: false}
    assert text(r) =~ "The hub's log: none to read"
    assert File.read!(db) == before
  end

  test "options: the window, and what is wrong is named", %{tmp_dir: tmp} do
    db = ledger(tmp, [], [])
    options = &apply(HubAnalysis, :options, [&1, ~U[2026-12-10 12:00:00Z]])

    assert {:ok, %{since: ~U[2026-12-09 12:00:00Z], until: ~U[2026-12-10 12:00:00Z], json: false}} =
             options.(["--db", db])

    assert {:ok, %{since: ~U[2026-12-01 00:00:00Z], until: ~U[2026-12-03 00:00:00Z]}} =
             options.(["--db", db, "--since", "2026-12-01", "--until", "2026-12-02"])

    assert {:error, "yesterday is neither" <> _} = options.(["--db", db, "--since", "yesterday"])
    assert {:error, "unknown or malformed option: --nope" <> _} = options.(["--nope"])
    assert {:error, "no ledger at " <> _} = options.(["--db", Path.join(tmp, "none.db")])
    assert {:help, "How the hub's deliveries fared" <> _} = options.(["--help"])
  end
end
