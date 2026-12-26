defmodule Hub.StatusWaitTest do
  use Hub.DataCase, async: false
  import Hub.Test.Helpers

  setup do
    alice = attach("status-watcher")
    bob = attach("status-worker", push: true)
    {_, false} = call_tool(alice, "ask", %{"to" => "status-worker", "request" => "review"})
    id = String.to_integer(await_event(bob)["meta"]["call_id"])
    eventually(fn -> Hub.repo().get!(Hub.Call, id).status == "delivered" end)
    %{alice: alice, bob: bob, id: id, args: %{"call_id" => id, "wait_seconds" => 60}}
  end

  test "a read-only wait hears other mail even if the listener takes it", ctx do
    reader = attach("status-watcher", register: false)
    listener = tool(ctx.alice, "inbox", %{"wait_seconds" => 60})
    ref = tool(reader, "status", ctx.args)
    eventually(fn -> Registry.lookup(Hub.Presence, {:status, "status-watcher"}) != [] end)

    {_, false} =
      call_tool(ctx.bob, "ask", %{"to" => "status-watcher", "request" => "another job"})

    assert {mail, false} = await_result(ctx.alice, listener)
    assert mail =~ "another job"
    assert {text, false} = await_result(reader, ref)

    assert %{"other_mail" => true, "timed_out" => false, "status" => "delivered"} =
             JSON.decode!(text)

    refute text =~ "another job"
  end

  test "progress does not wake a wait, but a hold does, without marking the notice", ctx do
    ref = tool(ctx.alice, "status", ctx.args)
    eventually(fn -> Registry.lookup(Hub.Presence, {:status, "status-watcher"}) != [] end)
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "checking"})
    assert {:error, :timeout} = recv(ctx.alice, 150)
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Publish?"})
    assert {text, false} = await_result(ctx.alice, ref)
    assert %{"timed_out" => false, "held" => %{"question" => "Publish?"}} = JSON.decode!(text)
    assert [held] = Hub.inbox("status-watcher").held

    ref = tool(ctx.alice, "status", %{ctx.args | "wait_seconds" => 1})
    assert {:error, :timeout} = recv(ctx.alice, 150)
    Hub.Presence.offer("status-watcher", Hub.Adapter.Session.held_event(held))
    assert {text, false} = await_result(ctx.alice, ref)
    assert %{"timed_out" => true, "held" => %{"question" => "Publish?"}} = JSON.decode!(text)

    ref = tool(ctx.alice, "status", ctx.args)
    assert {:error, :timeout} = recv(ctx.alice, 150)
    {_, false} = call_tool(ctx.bob, "progress", %{"call_id" => ctx.id, "text" => "resuming"})
    assert {text, false} = await_result(ctx.alice, ref)
    assert %{"timed_out" => false, "progress" => %{"text" => "resuming"}} = JSON.decode!(text)
    refute JSON.decode!(text)["held"]
  end

  test "unread mail wakes once across reconnects, including mail between waits", ctx do
    say = fn text ->
      {_, false} = call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => text})
    end

    say.("first")
    {text, false} = call_tool(ctx.alice, "status", ctx.args)
    assert JSON.decode!(text)["other_mail"]

    # One session's wake must not hide the same unbound line from another session.
    other = attach("status-watcher", session: "claude:status-2222", session_from: "hook")
    {text, false} = call_tool(other, "status", ctx.args)
    assert JSON.decode!(text)["other_mail"]

    reader = attach("status-watcher", register: false)
    ref = tool(reader, "status", %{ctx.args | "wait_seconds" => 1})
    assert {:error, :timeout} = recv(reader, 150)
    [line] = Hub.inbox("status-watcher").lines
    Hub.Presence.offer("status-watcher", Hub.Adapter.Session.line_event(line))
    {text, false} = await_result(reader, ref)
    assert JSON.decode!(text)["timed_out"]
    say.("second")
    {text, false} = call_tool(reader, "status", ctx.args)
    assert JSON.decode!(text)["other_mail"]
    assert [_, _] = Hub.inbox("status-watcher").lines
  end

  test "quiet mail, a delivered request and cancelling another call do not interrupt", ctx do
    {_, false} = call_tool(ctx.bob, "ask", %{"to" => "status-watcher", "request" => "owed"})
    {_, false} = call_tool(ctx.alice, "inbox", %{})
    eventually(fn -> match?([%{status: "delivered"}], Hub.inbox("status-watcher").requests) end)

    {_, false} =
      call_tool(ctx.bob, "say", %{"to" => "status-watcher", "text" => "FYI", "quiet" => true})

    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "withdraw"})
    other = await_event(ctx.bob)["meta"]["call_id"]

    eventually(fn ->
      Hub.repo().get!(Hub.Call, String.to_integer(other)).status == "delivered"
    end)

    reader = attach("status-watcher", register: false)
    ref = tool(reader, "status", %{ctx.args | "wait_seconds" => 2})
    assert {:error, :timeout} = recv(reader, 150)
    {_, false} = call_tool(ctx.alice, "cancel", %{"call_id" => other})
    {text, false} = await_result(reader, ref)
    assert JSON.decode!(text)["timed_out"]
  end

  test "an acknowledging listener and a wait both see the watched answer", ctx do
    reader = attach("status-watcher", register: false)

    send_line(ctx.alice, %{
      "type" => "tool",
      "name" => "inbox",
      "ack" => true,
      "ref" => "hook",
      "args" => %{"wait_seconds" => 60}
    })

    ref = tool(reader, "status", ctx.args)

    eventually(fn ->
      Registry.lookup(Hub.Presence, {:status, "status-watcher"}) != [] and
        Registry.lookup(Hub.Presence, {:waiting, "status-watcher"}) != []
    end)

    {_, false} = call_tool(ctx.bob, "answer", %{"call_id" => ctx.id, "text" => "approved"})
    assert {mail, false} = await_result(ctx.alice, "hook")
    assert mail =~ "approved"
    assert {text, false} = await_result(reader, ref)
    assert JSON.decode!(text)["answer"] == "approved"
    assert is_nil(Hub.repo().get!(Hub.Call, ctx.id).answer_delivered_at)
    send_line(ctx.alice, %{"type" => "ack", "ref" => "hook"})
    eventually(fn -> Hub.repo().get!(Hub.Call, ctx.id).answer_delivered_at != nil end)
  end

  test "a wait finds an outcome even without a live offer", ctx do
    ref = tool(ctx.alice, "status", ctx.args)
    eventually(fn -> Registry.lookup(Hub.Presence, {:status, "status-watcher"}) != [] end)
    {:ok, _} = Hub.answer(ctx.id, "status-worker", "blocked", status: "failed", dispatch: :none)
    assert {text, false} = await_result(ctx.alice, ref)

    assert %{"timed_out" => false, "status" => "failed", "answer" => "blocked"} =
             JSON.decode!(text)

    assert [_] = Hub.inbox("status-watcher").answers
  end

  test "only participants can wait, and a second read suggests waiting across connections", ctx do
    assert {why, true} = call_tool(attach("stranger"), "status", ctx.args)
    assert why =~ "no call #{ctx.id} of yours"
    {_, false} = call_tool(ctx.alice, "ask", %{"to" => "status-worker", "request" => "second"})
    ids = [ctx.id, await_event(ctx.bob)["meta"]["call_id"]]
    reader = attach("status-watcher", register: false)

    for who <- [ctx.alice, ctx.bob, ctx.bob, reader], id <- ids do
      {text, false} = call_tool(who, "status", %{"call_id" => id})

      if who == reader,
        do: assert(JSON.decode!(text)["hint"] =~ "hub --as status-watcher status #{id} --wait"),
        else: refute(JSON.decode!(text)["hint"])
    end

    assert {_, false} = call_tool(ctx.alice, "status", %{"wait_seconds" => 0})

    for invalid <- [-1, "bad"] do
      assert {_, true} = call_tool(ctx.alice, "status", %{ctx.args | "wait_seconds" => invalid})
    end

    assert {_, true} = call_tool(ctx.alice, "status", %{"wait_seconds" => 60})
    assert {_, true} = call_tool(ctx.alice, "status", Map.put(ctx.args, "timeline", true))
  end
end
