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
    {_, false} = call_tool(ctx.bob, "hold", %{"call_id" => ctx.id, "text" => "Publish?"})
    assert {text, false} = await_result(ctx.alice, ref)
    assert %{"timed_out" => false, "held" => %{"question" => "Publish?"}} = JSON.decode!(text)
    assert [_] = Hub.inbox("status-watcher").held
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
    args = %{"call_id" => ctx.id}
    {_, false} = call_tool(ctx.alice, "status", args)
    {again, false} = call_tool(attach("status-watcher", register: false), "status", args)
    assert JSON.decode!(again)["hint"] =~ "status #{ctx.id} --wait"
    assert {_, true} = call_tool(ctx.alice, "status", %{"wait_seconds" => 60})
    assert {_, true} = call_tool(ctx.alice, "status", Map.put(ctx.args, "timeline", true))
  end
end
