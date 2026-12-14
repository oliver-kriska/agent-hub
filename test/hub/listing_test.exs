defmodule Hub.ListingTest do
  # `agents` as an agent reads it: offline names nobody waits on are counted, not listed.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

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
    {text, false} = call_tool(me, "agents", %{})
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

    {text, false} = call_tool(me, "agents", %{})
    assert %{"left_out" => %{"count" => 0} = left} = Jason.decode!(text)
    refute Map.has_key?(left, "how")

    {all, false} = call_tool(me, "agents", %{"all" => true})
    refute Map.has_key?(Jason.decode!(all), "left_out")
  end
end
