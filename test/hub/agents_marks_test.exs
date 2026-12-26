defmodule Hub.AgentsMarksTest do
  # What `agents` says of a name that misleads: another harness's word in it, one session
  # under two names, the caller's own row. And what an `ask` to an offline name adds: since
  # when, and the name to ask instead.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    stop_connections()
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp session(name, number, opts \\ []) do
    attach(
      name,
      Keyword.merge(
        [harness: "claude", folder: "/p/mk", project: "/p/mk"] ++
          if(number, do: [session: number, session_from: "hook"], else: []),
        opts
      )
    )
  end

  defp row(sock, name, args \\ %{}) do
    {text, false} = call_tool(sock, "agents", args)
    text |> Jason.decode!() |> Map.fetch!("endpoints") |> Enum.find(&(&1["name"] == name))
  end

  defp ask(sock, to) do
    ref = tool(sock, "ask", %{"to" => to, "request" => "q"})
    assert %{"type" => "tool_result", "ref" => ^ref, "is_error" => false} = r = recv(sock)
    "#{r["warning"]}"
  end

  test "a name with another harness's word than its session is marked, in every form" do
    me = session("mk-me", nil)
    session("mk-amp-7b4e", "claude:A")
    session("mk-claude-8f05", nil, harness: "amp")
    session("mk-claude", "claude:B")
    session("mk-example", "claude:C")
    session("amp-claude-relay", "claude:D")
    session("mk-codex-cli", nil, harness: "cli")

    for args <- [%{}, %{"full" => true}, %{"all" => true}] do
      assert row(me, "mk-amp-7b4e", args)["misnamed"] == "says amp, is claude"
      assert row(me, "mk-claude-8f05", args)["misnamed"] == "says claude, is amp"

      for name <- ~w(mk-claude mk-example amp-claude-relay mk-codex-cli),
          do: refute(Map.has_key?(row(me, name, args), "misnamed"))
    end

    refute Enum.any?(Hub.directory(local_only: true), &(is_map_key(&1, :misnamed) or &1[:you]))
  end

  test "one session under two names: each says so, which was active last, and it is not here" do
    one = session("tw-one", "claude:T")
    two = session("tw-two", "claude:T")
    session("tw-other", "claude:O")

    # no call yet, both attached just now: no guess which is the active one
    assert %{"same_session_as" => ["tw-two"], "you" => true} = mine = row(one, "tw-one")
    refute Map.has_key?(mine, "active_last")
    twin = row(one, "tw-two")
    assert twin["same_session_as"] == ["tw-one"]
    refute Map.has_key?(twin, "here") or Map.has_key?(twin, "you")
    # its number is shown: the one thing that tells the two are the same
    assert [%{"session" => "claude:T"}] = twin["sessions"]
    assert %{"here" => true} = other = row(one, "tw-other")
    refute Map.has_key?(other, "same_session_as")

    ask(two, "tw-other")
    assert row(one, "tw-two")["active_last"] == true
    assert row(one, "tw-one")["active_last"] == false
    ask(one, "tw-other")
    assert row(two, "tw-one")["active_last"] == true
    refute Map.has_key?(row(two, "tw-one"), "here")

    # the other one gone: one name again
    :gen_tcp.close(two)
    eventually(fn -> not Map.has_key?(row(one, "tw-one"), "same_session_as") end)
  end

  describe "an ask to a session name with no connection" do
    # `name` attached once and gone, with the session number the hub recorded for it
    defp gone(name, number, opts \\ []) do
      :gen_tcp.close(session(name, nil, opts))
      eventually(fn -> not Hub.Presence.online?(name) end)

      Hub.repo().update_all(Ecto.Query.where(Hub.Endpoint, name: ^name),
        set: [agent_session: number, last_seen_at: ~U[2026-07-01 09:12:33.000000Z]]
      )
    end

    test "says since when, and the name its session is live under" do
      me = session("of-me", nil, project: "/p/x", folder: "/p/x")
      gone("of-pane", "claude:S")
      session("of-other", "claude:X")
      session("of-claude", "claude:S")

      said = ask(me, "of-pane")
      assert said =~ "of-pane was last seen 2026-07-01 09:12 UTC."
      assert said =~ "Its session is live now as of-claude: ask that name."
      refute said =~ "of-other"
      # the ask is taken as ever
      assert %{status: "pending"} = Hub.repo().get_by!(Hub.Call, to_name: "of-pane")

      # the asker's own session under its other name
      assert ask(session("of-again", "claude:S"), "of-pane") =~
               "Its session is yours, live now as of-again."

      # in a list of names too; nothing for one that is online
      said = ask(me, ["of-pane", "of-other"])

      assert said =~ "Its session is live now as of-claude"
      refute said =~ "of-other was last seen"
    end

    test "else the only other live session of its harness and folder; none of two" do
      me = session("ob-me", nil)
      gone("ob-pane", "claude:gone")
      session("ob-amp", nil, harness: "amp")
      session("ob-far", "claude:F", folder: "/p/far")

      # the asker itself is in that folder too, and is no one to ask
      refute ask(me, "ob-pane") =~ "only other live"

      session("ob-near", "claude:N")
      assert ask(me, "ob-pane") =~ "The only other live claude session in /p/mk is ob-near."

      session("ob-near-2", "claude:N2")
      said = ask(me, "ob-pane")
      assert said =~ "ob-pane was last seen"
      refute said =~ "ob-near"
    end
  end
end
