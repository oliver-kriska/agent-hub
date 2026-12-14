defmodule Hub.AskWaitingTest do
  # A caller inside a waiting `ask` (call 196, 2026-11-23: its user said the target was wrong,
  # and the session could not withdraw the call because the number comes with the result).
  # `status` without an id lists its open calls, and a cancel ends the waiting ask at once, also
  # when it comes over the same connection, as an MCP server sends both.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query

  alias Hub.Call

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp result_for(sock, ref) do
    case recv(sock, 10_000) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      {:error, reason} -> flunk("no tool result for #{ref}: #{inspect(reason)}")
      _ -> result_for(sock, ref)
    end
  end

  test "one connection: the waiting ask's call is in status, and its cancel ends the ask" do
    attach("aw-bob", push: true)
    me = attach("aw-me")

    ask = tool(me, "ask", %{"to" => "aw-bob", "request" => "wrong target", "wait_seconds" => 120})
    assert %{"type" => "accepted", "call_id" => id} = recv(me, 10_000)

    {text, false} = call_tool(me, "status", %{})

    assert %{"open_calls" => [%{"call_id" => ^id, "to" => "aw-bob", "status" => _}]} =
             JSON.decode!(text)

    # an empty id is no id; a number of someone else's is refused as before
    {text, false} = call_tool(me, "status", %{"call_id" => ""})
    assert %{"open_calls" => [_]} = JSON.decode!(text)

    {:ok, other} =
      Hub.call(%{from: %{name: "aw-x", kind: "session"}, to: "aw-bob", body: "x"},
        dispatch: :none
      )

    assert {"no call #{other.id} of yours", true} ==
             call_tool(me, "status", %{"call_id" => other.id})

    {_, false} = call_tool(me, "cancel", %{"call_id" => id})
    r = result_for(me, ask)
    assert r["status"] == "cancelled"
    refute r["is_error"]

    {text, false} = call_tool(me, "status", %{})
    assert JSON.decode!(text)["open_calls"] == []
  end

  # `Hub.cancel/2` stands for any other process of the caller's name (its shell's `hub cancel`)
  test "a cancel from elsewhere under the same name ends that ask; others stay" do
    attach("aw-bob2", push: true)
    me = attach("aw-me2")
    ask = tool(me, "ask", %{"to" => "aw-bob2", "request" => "one", "wait_seconds" => 120})
    assert %{"type" => "accepted", "call_id" => id} = recv(me, 10_000)
    keep = tool(me, "ask", %{"to" => "aw-bob2", "request" => "two", "wait_seconds" => 120})
    assert %{"type" => "accepted", "call_id" => kept} = recv(me, 10_000)

    # the shell beside the session
    {:ok, _} = Hub.cancel(id, "aw-me2")
    assert result_for(me, ask)["status"] == "cancelled"

    # the other ask still waits: answered, it ends with its answer
    {:ok, _} = Hub.answer(kept, "aw-bob2", "here")
    assert %{"status" => "answered", "text" => text} = result_for(me, keep)
    assert text =~ "here"
  end

  defp delivered_events(id) do
    Hub.repo().all(
      from e in Hub.Event,
        where: e.call_id == ^id and e.kind == "answer_delivered",
        select: e.meta
    )
  end

  defp sent(from, to) do
    {:ok, call} =
      Hub.call(%{from: %{name: from, kind: "session"}, to: to, body: "q"}, dispatch: :none)

    call
  end

  describe "await: a client back after losing the hub waits on the same call" do
    test "an open call: the same wait an ask holds, ended by the answer, marked as waiting" do
      bob = attach("aw-b4", push: true)
      me = attach("aw-me4", harness: "cli")
      call = sent("aw-me4", "aw-b4")
      before = Hub.repo().get!(Call, call.id)

      ref = tool(me, "await", %{"call_id" => call.id, "wait_seconds" => 60})
      assert %{"type" => "accepted", "ref" => ^ref, "call_id" => id} = recv(me, 10_000)
      assert id == call.id
      # an open call nobody reached: its delivery and retries are as they were (nothing pushed
      # to its callee, though it listens)
      assert {:error, :timeout} = recv(bob, 1_000)
      assert Hub.repo().get!(Call, call.id) == before
      assert Hub.repo().aggregate(from(c in Call, where: c.from_name == "aw-me4"), :count) == 1

      {:ok, _} = Hub.answer(call.id, "aw-b4", "the answer")
      assert %{"status" => "answered", "text" => text} = result_for(me, ref)
      refute text =~ "no answer"
      assert text =~ "the answer"
      eventually(fn -> delivered_events(call.id) != [] end)
      assert [%{"how" => "waiting", "harness" => "cli"}] = delivered_events(call.id)
      assert Hub.repo().get!(Call, call.id).answer_delivered_at
    end

    test "a call closed meanwhile is handed back now, once; then said again, not marked" do
      attach("aw-b5")
      me = attach("aw-me5", harness: "cli")
      call = sent("aw-me5", "aw-b5")

      {:ok, _} =
        Hub.close_call(Hub.repo(), call.id, %{text: "too late", from: "hub", status: "expired"})

      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)

      ref = tool(me, "await", %{"call_id" => "#{call.id}", "wait_seconds" => 60})

      assert %{"type" => "tool_result", "status" => "expired", "text" => text} =
               r = recv(me, 10_000)

      assert r["ref"] == ref
      refute r["is_error"]
      assert text =~ "too late"
      # marked once the reply is written, just after it
      eventually(fn -> delivered_events(call.id) != [] end)
      assert Hub.repo().get!(Call, call.id).answer_delivered_at
      assert [%{"how" => "waiting", "harness" => "cli"}] = delivered_events(call.id)

      # handed back already (here, or through `inbox`): the outcome again, nothing marked
      ref = tool(me, "await", %{"call_id" => call.id, "wait_seconds" => 60})

      assert %{"type" => "tool_result", "ref" => ^ref, "status" => "expired", "text" => ^text} =
               recv(me, 10_000)

      # a wrong second mark would follow that write: the connection's next reply comes after it
      {_, false} = call_tool(me, "whoami", %{})
      assert length(delivered_events(call.id)) == 1
    end

    # A dispatcher that read the call before `await` handed it back (`Hub.wake` at the
    # reattach): its first round finds no wait, and its second pushes nothing.
    test "an outcome handed back already is pushed to none of the caller's connections" do
      attach("aw-b9")
      pushed = attach("aw-me9", push: true)
      me = attach("aw-me9", harness: "cli")
      [call, other] = for _ <- 1..2, do: sent("aw-me9", "aw-b9")

      for c <- [call, other] do
        {:ok, _} =
          Hub.close_call(Hub.repo(), c.id, %{text: "done", from: "hub", status: "expired"})
      end

      [call, other] = for c <- [call, other], do: Hub.repo().get!(Call, c.id)

      ref = tool(me, "await", %{"call_id" => call.id, "wait_seconds" => 5})
      assert %{"type" => "tool_result", "ref" => ^ref, "status" => "expired"} = recv(me, 10_000)
      eventually(fn -> delivered_events(call.id) != [] end)

      assert {:ok, %{}} == Hub.Adapter.Session.deliver_answer(call)
      assert {:error, :timeout} = recv(pushed, 1_000)

      # the same, not handed back: pushed
      assert {:ok, %{"how" => "push"}} = Hub.Adapter.Session.deliver_answer(other)
      other_id = "#{other.id}"
      assert %{"meta" => %{"kind" => "answer", "call_id" => ^other_id}} = recv(pushed, 5_000)
    end

    test "an outcome whose write fails is not marked: it stays for `inbox` or the next attach" do
      attach("aw-b10")
      me = attach("aw-me10", harness: "cli")
      call = sent("aw-me10", "aw-b10")

      {:ok, _} =
        Hub.close_call(Hub.repo(), call.id, %{text: "too late", from: "hub", status: "expired"})

      # gone before the hub writes the outcome: its connection reads `await` only after the close
      [{conn, _}] = Registry.lookup(Hub.Presence, "aw-me10")
      :sys.suspend(conn)
      tool(me, "await", %{"call_id" => call.id, "wait_seconds" => 5})
      :gen_tcp.close(me)
      :sys.resume(conn)
      eventually(fn -> Registry.lookup(Hub.Presence, "aw-me10") == [] end, 500)

      assert is_nil(Hub.repo().get!(Call, call.id).answer_delivered_at)
      assert delivered_events(call.id) == []
    end

    test "someone else's call, or none, is refused; a line has no answer to wait for" do
      me = attach("aw-me6")
      theirs = sent("aw-x6", "aw-me6")
      attach("aw-l6")
      {:ok, [line]} = Hub.say(%{from: %{name: "aw-me6", kind: "session"}, body: "fyi"}, ["aw-l6"])

      assert {"call #{line.id} is a line, not an ask: it has no answer", true} ==
               call_tool(me, "await", %{"call_id" => line.id, "wait_seconds" => 5})

      for id <- [theirs.id, 0, "x"] do
        assert {"no call #{id} of yours", true} ==
                 call_tool(me, "await", %{"call_id" => id, "wait_seconds" => 5})
      end
    end
  end

  # A cancel inside someone's transaction offers nothing from there: the offer's taker writes
  # (the mark) and would wait on that transaction. The ask then waits out its time, as before:
  # ended here as its timer would (set long), so the cancel is in before the wait ends.
  test "a caller's cancel inside a transaction does not end its waiting ask" do
    attach("aw-bob11", push: true)
    me = attach("aw-me11")
    ask = tool(me, "ask", %{"to" => "aw-bob11", "request" => "q", "wait_seconds" => 120})
    assert %{"type" => "accepted", "call_id" => id} = recv(me, 10_000)

    # The ask's own dispatch is done (delivered, its slot let go): a cancel that commits
    # between that dispatch's lease and its read would have it hand the withdrawn outcome to
    # this wait (`Hub.lease_and_run/2`), which is not the cancel offering it.
    eventually(fn ->
      match?(%Call{status: "delivered"}, Hub.repo().get(Call, id)) and
        :ets.lookup(Hub.Leases, id) == []
    end)

    {:ok, {:ok, _}} = Hub.repo().transaction(fn -> Hub.cancel(id, "aw-me11") end)
    assert {:error, :timeout} = recv(me, 1_500)
    # its own time over: the timeout's text says the call's status now, as `status` does
    [{conn, _}] = Registry.lookup(Hub.Presence, "aw-me11")
    assert [{ref, %{type: :answer, call_id: ^id}}] = Map.to_list(:sys.get_state(conn).waits)
    send(conn, {:wait_expired, ref})
    result = result_for(me, ask)

    assert result["text"] ==
             "call #{id} is no longer open (status cancelled): its outcome did not reach this " <>
               "wait. `status #{id}` shows it."

    assert result["status"] == "cancelled"
  end

  test "with no ask waiting, a caller's own cancel is pushed to none of its connections" do
    attach("aw-bob3", push: true)
    pushed = attach("aw-me3", push: true)

    {:ok, call} =
      Hub.call(%{from: %{name: "aw-me3", kind: "session"}, to: "aw-bob3", body: "q"},
        dispatch: :none
      )

    {:ok, _} = Hub.cancel(call.id, "aw-me3")
    assert {:error, :timeout} = recv(pushed, 1_000)
  end
end
