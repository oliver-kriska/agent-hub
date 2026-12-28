defmodule Hub.ListingTest do
  # `agents`: offline names nobody waits on are counted, not listed; and as an agent reads it
  # by default, each row short.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Test.QueryPlans

  @compile {:no_warn_undefined, AgentList}

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp offline(name, seen_ago_s, attrs \\ %{}) do
    {:ok, _} =
      Hub.register(
        Map.merge(
          %{
            name: name,
            kind: "session",
            harness: "claude",
            description: "worker for the export page, then the doctor checks (a past session)",
            cwd: "/p/proj/.claude/worktrees/#{name}"
          },
          attrs
        )
      )

    at = DateTime.add(DateTime.utc_now(), -seen_ago_s, :second)
    Hub.repo().update_all(Ecto.Query.where(Hub.Endpoint, name: ^name), set: [last_seen_at: at])
  end

  defp names(json), do: Enum.map(json["endpoints"], & &1["name"])

  defp person(name) do
    assert :ok =
             Hub.Tools.add_person(%{
               "type" => "person_add",
               "name" => name,
               "terminal" => true,
               "harness" => "cli",
               "secret" => String.duplicate("x", 43),
               "dry_run" => false
             })
  end

  test "a person stays listed offline, even when compact, but not for peers or unrelated filters" do
    person("mira")
    offline("past", 8 * 86_400)
    seen = DateTime.add(DateTime.utc_now(), -8, :day)
    Hub.repo().update_all(Ecto.Query.where(Hub.Endpoint, name: "mira"), set: [last_seen_at: seen])

    for opts <- [[], [full: true], [harness: "person"]] do
      assert %{"endpoints" => [row]} = Hub.directory_json(opts) |> Jason.decode!()

      assert %{
               "name" => "mira",
               "kind" => "session",
               "harness" => "person",
               "person" => true,
               "online" => false,
               "open_questions" => 0
             } = row

      refute Map.has_key?(row, "oldest_question_at")
    end

    assert {[], 0} = Hub.listing(here: true, project: "/p/proj")
    assert {[%{name: "past"}], 0} = Hub.listing(all: true, harness: "claude")
    assert {[%{name: "past"}], 0} = Hub.listing(all: true, local_only: true)
    assert {[], 1} = Hub.listing(local_only: true)
  end

  test "people's open questions include read ones, in one indexed query and without a stuck alarm" do
    compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    person("mira")
    person("teva")
    Hub.Presence.register("mira", false, [])
    now = DateTime.utc_now()
    oldest = DateTime.add(now, -1500)

    for {to, status, seconds, attrs} <- [
          {"mira", "pending", -60, []},
          {"mira", "delivered", -1500, [delivered_at: DateTime.add(now, -120)]},
          {"mira", "delivered", -1600,
           [delivered_at: DateTime.add(now, -400), held_at: DateTime.add(now, -300)]},
          {"mira", "pending", -1700, [deadline_at: DateTime.add(now, -10)]},
          {"mira", "answered", -1800,
           [delivered_at: DateTime.add(now, -500), answered_at: DateTime.add(now, -300)]},
          {"mira", "said", -1750, []},
          {"teva", "pending", -3600, []}
        ] do
      Hub.repo().insert!(
        struct!(
          %Hub.Call{
            from_name: "nix",
            from_kind: "session",
            to_name: to,
            to_kind: "session",
            body: "private question",
            status: status,
            inserted_at: DateTime.add(now, seconds),
            deadline_at: DateTime.add(now, 3600)
          },
          attrs
        )
      )
    end

    Hub.repo().insert!(%Hub.Call{
      from_name: "mira",
      from_kind: "session",
      to_name: "nix",
      to_kind: "session",
      body: "private question",
      status: "answered",
      answered_at: DateTime.add(now, -300),
      deadline_at: DateTime.add(now, 3600)
    })

    {json, queries} = QueryPlans.capture(fn -> Hub.directory_json() end)
    assert [query] = Enum.filter(queries, &(&1.sql =~ "held_at" and &1.sql =~ "deadline_at"))

    assert Enum.any?(
             QueryPlans.plan(query),
             &(&1 =~ "USING INDEX hub_calls_to_name_status_index")
           )

    refute json =~ "private question"

    assert %{"endpoints" => [mira, teva]} = Jason.decode!(json)
    assert %{"name" => "mira", "open_questions" => 2} = mira
    # One answer and one line, separate from the two questions.
    assert mira["waiting"] == 2
    refute Map.has_key?(teva, "waiting")
    assert mira["oldest_question_at"] == DateTime.to_iso8601(DateTime.truncate(oldest, :second))
    assert %{"name" => "teva", "open_questions" => 1} = teva
    assert %{oldest_question_at: ^oldest} = Enum.find(Hub.directory(), &(&1.name == "mira"))
    assert Hub.Stats.summary().unheard == %{names: [], more: 0}

    text = AgentList.text(json, now)
    assert text =~ ~r/mira +person +none +2 questions, oldest 25 min ago, 2 other unread/
    assert text =~ ~r/teva +person +none +1 question, oldest 1 h ago/
    refute text =~ "!"
  end

  test "a directory of 150 ended sessions: the listing keeps who matters, counts the rest" do
    # 150 sessions that ended a week or more ago, as the live hub had
    for i <- 1..150, do: offline("claude-#{1000 + i}", 8 * 86_400 + i)
    # offline but seen this morning; offline with an open call from the caller; offline,
    # exchanged with this week but not open and not seen for days
    offline("seen-today", 3_600)
    offline("owes-me", 9 * 86_400)
    offline("talked-to", 9 * 86_400)
    # offline, with an open call to the caller
    offline("asks-me", 9 * 86_400)

    {:ok, _} =
      Hub.register(%{
        name: "cx",
        kind: "codex_thread",
        address: Ecto.UUID.generate(),
        cwd: System.tmp_dir!()
      })

    me = attach("me", folder: "/p/proj", project: "/p/proj")
    _here = attach("here-on", folder: "/p/proj/sub", project: "/p/proj")
    _partner = attach("partner-on", folder: "/p/other", project: "/p/other")
    _other = attach("other-on", folder: "/p/other", project: "/p/other")

    assert {_, false} = call_tool(me, "ask", %{"to" => "owes-me", "request" => "still open"})
    {_, false} = call_tool(me, "ask", %{"to" => "partner-on", "request" => "one"})
    {_, false} = call_tool(me, "ask", %{"to" => "talked-to", "request" => "two"})

    {:ok, _} =
      Hub.call(
        %{from: %{name: "asks-me", kind: "session"}, to: "me", body: "for you"},
        dispatch: :none
      )

    talked = Hub.repo().get_by!(Hub.Call, to_name: "talked-to")
    Hub.repo().update!(Ecto.Changeset.change(talked, status: "answered"))

    {all_text, false} = call_tool(me, "agents", %{"all" => true})
    {text, false} = call_tool(me, "agents", %{"full" => true})
    all = Jason.decode!(all_text)
    json = Jason.decode!(text)

    # every one of them with all: true, none left out
    assert length(all["endpoints"]) == 159
    refute Map.has_key?(all, "left_out")

    listed = names(json)

    assert Enum.sort(listed) ==
             Enum.sort(~w(me here-on partner-on other-on seen-today owes-me asks-me cx))

    assert %{"count" => 151, "how" => how} = json["left_out"]
    assert how =~ "151 more, offline and not seen in the last 24 hours"
    assert how =~ "`agents` with `all: true` lists them"

    assert how =~
             "but not a folder name (`<folder>-claude`, `<folder>-codex`) whose session ended"

    # the caller's project, then whom it exchanged calls with this week, then the rest; online
    # first inside each (the caller itself is not `here`)
    assert Enum.take(listed, 1) == ["here-on"]
    assert Enum.at(listed, 1) == "partner-on"
    assert listed |> Enum.slice(2, 2) |> Enum.sort() == ~w(asks-me owes-me)
    assert Enum.drop(listed, 4) |> Enum.take(3) |> Enum.sort() == ~w(cx me other-on)
    assert List.last(listed) == "seen-today"

    # what this saves: measured here 51.7 KB with every name, 2.1 KB listed
    assert byte_size(text) * 10 < byte_size(all_text)

    # a name that is not listed is asked as before; the request waits for it
    assert {sent, false} = call_tool(me, "ask", %{"to" => "claude-1001", "request" => "hi"})
    assert sent =~ "claude-1001"
    assert %{status: "pending"} = Hub.repo().get_by!(Hub.Call, to_name: "claude-1001")

    # what a peer hub is given holds the same names
    {peer, _left} = Hub.listing(local_only: true)
    refute "claude-1002" in Enum.map(peer, & &1.name)
    assert "seen-today" in Enum.map(peer, & &1.name)
  end

  test "nothing left out: `left_out` still says so, with a count of 0; with all: true no key" do
    me = attach("me-alone")
    offline("today", 60)

    {text, false} = call_tool(me, "agents", %{"full" => true})
    assert %{"left_out" => %{"count" => 0} = left} = Jason.decode!(text)
    refute Map.has_key?(left, "how")

    {all, false} = call_tool(me, "agents", %{"all" => true})
    refute Map.has_key?(Jason.decode!(all), "left_out")
  end

  test "by default the rows are short and say what a caller picks a name by" do
    me = attach("cp-me", harness: "claude", folder: "/p/cp", project: "/p/cp")

    for i <- 1..30 do
      attach("cp-#{i}",
        harness: "claude",
        folder: "/p/cp-#{i}",
        project: "/p/cp-#{i}",
        session: "claude:#{Ecto.UUID.generate()}",
        session_from: "hook",
        session_agent: %{"pid" => 4_000_000 + i, "started" => "Mon Jan  1 00:00:00 2001"},
        block: "block:01a2b10c-0000-7000-8000-0000000b1#{100 + i}"
      )
    end

    # two sessions of one name: the caller must be able to bind an ask to either
    for n <- ["claude:two-aaaa", "claude:two-bbbb"],
        do:
          attach("cp-two",
            harness: "claude",
            folder: "/p/cp",
            project: "/p/cp",
            session: n,
            session_from: "hook"
          )

    offline("cp-today", 3_600)
    offline("cp-owes", 9 * 86_400)
    {_, false} = call_tool(me, "ask", %{"to" => "cp-owes", "request" => "q"})

    {full, false} = call_tool(me, "agents", %{"full" => true})
    {text, false} = call_tool(me, "agents", %{})
    json = Jason.decode!(text)
    row = fn name -> Enum.find(json["endpoints"], &(&1["name"] == name)) end

    # measured here: 13.5 KB with every field, 8.1 KB short; as the client hands them on, with
    # the panes' activity, 15.1 and 7.6 KB (it drops the blocks from the short one)
    assert byte_size(text) * 10 < byte_size(full) * 7
    assert json["compact"] == true
    refute Map.has_key?(Jason.decode!(full), "compact")

    assert %{"kind" => "session", "harness" => "claude", "online" => true} = row.("cp-1")
    assert %{"listening" => "none", "folder" => "/p/cp-1", "sessions" => [s]} = row.("cp-1")
    assert Enum.sort(Map.keys(s)) == ~w(block harness short started)
    refute Enum.any?(~w(host description last_seen_at here you), &is_map_key(row.("cp-1"), &1))
    assert %{"you" => true} = row.("cp-me")

    assert %{"here" => true, "sessions" => two} = row.("cp-two")
    assert Enum.sort(Enum.map(two, & &1["session"])) == ["claude:two-aaaa", "claude:two-bbbb"]
    assert Enum.all?(two, &(&1["listening"] == "none" and &1["folder"] == "/p/cp"))

    # offline: only one with an open call with the caller, with when it was seen; a count
    assert %{"online" => false, "last_seen_at" => _} = row.("cp-owes")
    refute row.("cp-today")
    assert %{"count" => 1, "how" => how} = json["left_out"]
    assert how =~ "`all: true` lists them"
  end

  test "`harness` and `here` list only those; empty or false they filter nothing" do
    me = attach("fl-me", harness: "claude", folder: "/p/fl", project: "/p/fl")
    attach("fl-amp", harness: "amp", folder: "/p/fl", project: "/p/fl")
    attach("fl-cx", harness: "codex", folder: "/p/fl", project: "/p/fl")
    attach("fl-far", harness: "amp", folder: "/p/far", project: "/p/far")

    listed = fn args ->
      {text, false} = call_tool(me, "agents", args)
      text |> Jason.decode!() |> names() |> Enum.sort()
    end

    assert listed.(%{"harness" => "amp"}) == ["fl-amp", "fl-far"]
    assert listed.(%{"harness" => "Amp", "here" => true}) == ["fl-amp"]
    assert listed.(%{"here" => true}) == ["fl-amp", "fl-cx"]
    all = ["fl-amp", "fl-cx", "fl-far", "fl-me"]
    assert listed.(%{"harness" => "", "here" => false, "full" => false}) == all
  end
end
