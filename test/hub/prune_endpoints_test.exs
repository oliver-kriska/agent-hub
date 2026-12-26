defmodule Hub.PruneEndpointsTest do
  # The hub forgets the rows of folder names (names it chose, `name_source` "folder") not seen
  # for 90 days (`Hub.prune_after_days/0`) that have no open call to or from them and no answer still to hand back, and
  # nothing else: given names, registered sessions, threads and online sessions stay. The calls
  # keep the name as text; a new ask to it reads as any unknown name. The count is logged and
  # in `hub stats`.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  import ExUnit.CaptureLog

  alias Hub.{Call, Endpoint}

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp days, do: Hub.prune_after_days()

  defp ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

  defp row(name, opts) do
    Hub.repo().insert!(%Endpoint{
      name: name,
      kind: Keyword.get(opts, :kind, "session"),
      name_source: Keyword.get(opts, :source, "folder"),
      last_seen_at: Keyword.get(opts, :seen, ago(days() + 1)),
      description: "a row"
    })
  end

  defp call(from, to, status, opts \\ []) do
    Hub.repo().insert!(%Call{
      from_name: from,
      from_kind: "session",
      to_name: to,
      to_kind: "session",
      body: "a request",
      status: status,
      answered_at: if(status in Call.closed_statuses(), do: ago(days() + 1)),
      answer_delivered_at: Keyword.get(opts, :handed_back),
      from_session: Keyword.get(opts, :from_session),
      deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    })
  end

  defp there?(name), do: Hub.repo().get_by(Endpoint, name: name) != nil

  test "forgets old folder names with nothing open, and nothing else" do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    row("pe-old-claude", [])
    row("pe-new-claude", seen: ago(days() - 1))
    row("pe-given", source: "as", seen: ago(2 * days()))
    row("pe-pane", source: "pane", seen: ago(2 * days()))
    row("pe-registered", source: nil, seen: nil)
    row("pe-unknown-source", source: nil, seen: ago(2 * days()))
    row("pe-thread", kind: "amp_thread", source: nil, seen: ago(2 * days()))
    row("pe-to-claude", seen: ago(2 * days()))
    call("pe-given", "pe-to-claude", "pending")
    row("pe-from-claude", seen: ago(2 * days()))
    call("pe-from-claude", "pe-given", "delivered")
    row("pe-unhanded-claude", seen: ago(2 * days()))
    call("pe-unhanded-claude", "pe-given", "answered")
    row("pe-handed-claude", seen: ago(2 * days()))
    call("pe-handed-claude", "pe-given", "answered", handed_back: ago(30))

    log = capture_log(fn -> assert Hub.prune_endpoints() == 2 end)
    assert log =~ "hub: forgot 2 folder name(s) of sessions not seen for #{days()} days"

    refute there?("pe-old-claude")
    refute there?("pe-handed-claude")

    for name <-
          ~w(pe-new-claude pe-given pe-pane pe-registered pe-unknown-source pe-thread) ++
            ~w(pe-to-claude pe-from-claude pe-unhanded-claude),
        do: assert(there?(name), name)

    # once more: nothing left to forget, nothing logged
    assert capture_log(fn -> assert Hub.prune_endpoints() == 0 end) == ""
    assert Hub.Stats.summary(%{days: 1}).directory.pruned == 2
  end

  test "an answer nobody took, bound to the ended session that asked, does not keep the row" do
    row("pe-ended-claude", seen: ago(2 * days()))
    bound = call("pe-ended-claude", "pe-given", "answered", from_session: "claude:pe-ended")
    expired = call("pe-ended-claude", "pe-given", "expired", from_session: "claude:pe-ended")
    # unbound: any session of the name may still take it
    row("pe-unbound-claude", seen: ago(2 * days()))
    call("pe-unbound-claude", "pe-given", "answered")

    assert Hub.prune_endpoints() == 1
    refute there?("pe-ended-claude")
    assert there?("pe-unbound-claude")

    # the calls stay, read by `status N` as before
    for c <- [bound, expired],
        do: assert(%Call{answer_delivered_at: nil} = Hub.repo().get!(Call, c.id))
  end

  test "a row whose agent process still runs, or with a line not shown yet, stays" do
    pid = String.to_integer(System.pid())
    {:ok, started} = Hub.AgentProc.started_at(pid)
    live = row("pe-live-claude", seen: ago(2 * days()))
    Hub.repo().update!(Ecto.Changeset.change(live, agent_key: "#{pid}@#{started}"))

    row("pe-dead-claude", seen: ago(2 * days()))

    Hub.repo().update_all(from(e in Endpoint, where: e.name == "pe-dead-claude"),
      set: [agent_key: "1@Thu Jan  1 00:00:00 1970"]
    )

    row("pe-line-claude", seen: ago(2 * days()))

    Hub.repo().insert!(%Call{
      from_name: "pe-someone",
      from_kind: "session",
      to_name: "pe-line-claude",
      to_kind: "session",
      body: "a line",
      status: "said",
      deadline_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    })

    assert Hub.prune_endpoints() == 1
    assert there?("pe-live-claude")
    assert there?("pe-line-claude")
    refute there?("pe-dead-claude")
  end

  test "an online session is not forgotten, however old its row" do
    _sock = attach("pe-online-claude")

    Hub.repo().update_all(from(e in Endpoint, where: e.name == "pe-online-claude"),
      set: [name_source: "folder", last_seen_at: ago(2 * days())]
    )

    assert Hub.prune_endpoints() == 0
    assert there?("pe-online-claude")
  end

  test "afterwards: an old call reads as before, a new ask as an unknown name" do
    row("pe-gone-claude", seen: ago(days() + 10))
    caller = attach("pe-asker")
    old = call("pe-asker", "pe-gone-claude", "answered", handed_back: ago(days() + 5))
    assert Hub.prune_endpoints() == 1

    {json, false} = call_tool(caller, "status", %{"call_id" => old.id})
    assert json =~ "pe-gone-claude"

    {gone, _} = call_tool(caller, "ask", %{"to" => "pe-gone-claude", "request" => "x"})
    {never, _} = call_tool(caller, "ask", %{"to" => "pe-never-claude", "request" => "x"})
    assert gone =~ ~s(no endpoint named "pe-gone-claude")

    assert String.replace(gone, "pe-gone-claude", "N") ==
             String.replace(never, "pe-never-claude", "N")
  end

  test "clears the description an older hub kept for a folder name, and no other" do
    row("pe-title-claude", seen: ago(1))
    row("pe-given", source: "as", seen: ago(1))
    row("pe-pane", source: "pane", seen: ago(1))
    row("pe-registered", source: nil, seen: nil)
    row("pe-thread", kind: "amp_thread", source: nil, seen: ago(1))

    assert Hub.prune_endpoints() == 0
    description = fn name -> Hub.repo().get_by!(Endpoint, name: name).description end
    assert description.("pe-title-claude") == nil

    for name <- ~w(pe-given pe-pane pe-registered pe-thread),
        do: assert(description.(name) == "a row", name)
  end

  test "the sweeper's daily tick runs it and keeps its timer" do
    row("pe-tick-claude", seen: ago(days() + 1))
    # the same task clears the lock files of ended listeners
    {:module, _} = Code.ensure_loaded(Hub.ListenLocks)
    :erlang.trace_pattern({Hub.ListenLocks, :prune, 0}, true, [])
    :erlang.trace(:new_processes, true, [:call])
    assert {:noreply, %{}} = Hub.Sweeper.handle_info({:prune, 10}, %{})
    assert_receive {:prune, 10}, 1_000
    assert_receive {:trace, _, :call, {Hub.ListenLocks, :prune, []}}, 5_000
    :erlang.trace(:new_processes, false, [:call])
    # the prune runs in a task of Hub.TaskSup
    wait = fn wait, n ->
      if there?("pe-tick-claude") and n > 0,
        do:
          (
            Process.sleep(20)
            wait.(wait, n - 1)
          )
    end

    wait.(wait, 100)
    refute there?("pe-tick-claude")
  end

  # an agent as the client names it: its pid and start, its folder name, its harness session
  defp agent(base, session) do
    %{
      "pid" => 4_000_000 + System.unique_integer([:positive]),
      "started" => "Thu Jan  1 00:00:00 1970",
      "base" => base,
      "session" => session
    }
  end

  defp attach_agent(agent) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{"type" => "attach", "harness" => "claude", "agent" => agent})
    %{"type" => "welcome", "name" => name} = recv(sock)
    {sock, name}
  end

  defp close({sock, name}) do
    :gen_tcp.close(sock)
    eventually(fn -> not Hub.Presence.online?(name) end)
    name
  end

  defp seen(name, at),
    do:
      Hub.repo().update_all(from(e in Endpoint, where: e.name == ^name),
        set: [last_seen_at: at]
      )

  test "a resumed session gets its name back within the limit, a new one after a prune" do
    # R0 holds the first name while R1 attaches; then both end
    r0 = attach_agent(agent("pe-res-claude", "claude:R0"))
    r1 = attach_agent(agent("pe-res-claude", "claude:R1"))
    assert {close(r0), close(r1)} == {"pe-res-claude", "pe-res-claude-2"}

    # unseen for a day less than the limit: kept, and the resume of R1 is offered its name
    for name <- ~w(pe-res-claude pe-res-claude-2), do: seen(name, ago(days() - 1))
    assert Hub.prune_endpoints() == 0
    assert close(attach_agent(agent("pe-res-claude", "claude:R1"))) == "pe-res-claude-2"

    # unseen for longer than the limit: both forgotten; the resume gets the first free name
    for name <- ~w(pe-res-claude pe-res-claude-2), do: seen(name, ago(days() + 1))
    assert Hub.prune_endpoints() == 2
    assert close(attach_agent(agent("pe-res-claude", "claude:R1"))) == "pe-res-claude"
  end
end
