defmodule Hub.ShownBeforeMarkTest do
  # Force the interval between a socket write and the delivery mark in the ledger.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp seen(n), do: [session: n, session_from: "hook"]
  defp call(id), do: Hub.repo().get!(Call, id)
  defp ack(sock, ref), do: send_line(sock, %{"type" => "ack", "ref" => ref})

  defp wait(sock, ref, extra \\ %{}) do
    args = %{"wait_seconds" => 30}
    msg = %{"type" => "tool", "ref" => ref, "name" => "inbox", "args" => args, "ack" => true}
    send_line(sock, Map.merge(msg, extra))
  end

  defp waits(n) do
    eventually(fn -> length(Registry.lookup(Hub.Presence, {:waiting, "box"})) == n end)
  end

  defp ask!(sock) do
    {sent, false} = call_tool(sock, "ask", %{"to" => "box", "request" => "please"})
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    String.to_integer(id)
  end

  defp requests({text, false}), do: for(r <- JSON.decode!(text)["requests"], do: r["call_id"])

  test "a second inbox cannot take a confirmed offer before the dispatcher marks it" do
    asker = attach("asker")
    one = attach("box", seen("claude:pair-1"))
    wait(one, "one", %{"front" => true})
    waits(1)
    id = ask!(asker)
    assert requests(await_result(one, "one")) == [id]

    # the dispatcher holds the call's slot, and is stopped before it writes the mark
    assert [{^id, dispatcher, _, _}] = :ets.lookup(Hub.Leases, id)
    :erlang.suspend_process(dispatcher)

    try do
      ack(one, "one")
      caught_up(one)
      assert %{status: "pending", to_session: nil} = call(id)

      two = attach("box", seen("claude:pair-2"))
      assert requests(call_tool(two, "inbox", %{})) == []
      assert {false, _} = Hub.mail("claude:pair-2")
      assert %{status: "pending", to_session: nil} = call(id)
    after
      :erlang.resume_process(dispatcher)
      await_dispatches()
    end

    assert %{status: "delivered", to_session: "claude:pair-1"} = call(id)
    assert requests(call_tool(one, "inbox", %{})) == [id]
  end

  test "a reader already attached gets the request if the first listener closes without ack" do
    asker = attach("asker")
    two = attach("box", seen("claude:pair-2"))
    one = attach("box", seen("claude:pair-1"))
    wait(one, "one")
    waits(1)
    id = ask!(asker)
    assert requests(await_result(one, "one")) == [id]

    # No attach or other arrival after this point to trigger a retry.
    wait(two, "two")
    caught_up(two)
    assert %{status: "pending", to_session: nil} = call(id)
    :gen_tcp.close(one)
    assert requests(await_result(two, "two")) == [id]
    ack(two, "two")
    caught_up(two)
    await_dispatches()

    assert %{status: "delivered", to_session: "claude:pair-2"} = call(id)
  end

  test "reading beside an unconfirmed push neither takes it nor resets the retry delay" do
    asker = attach("asker")
    one = attach("box", seen("claude:pair-1") ++ [push: true, ack: true])
    two = attach("box", seen("claude:pair-2"))
    await_dispatches()
    id = ask!(asker)
    assert %{"ref" => ref, "meta" => %{"kind" => "request"}} = await_event(one)

    assert requests(call_tool(two, "inbox", %{})) == []
    assert Hub.waiting_mail("box", "claude:pair-2", 0).requests == []
    send_line(one, %{"type" => "ack", "ref" => ref, "taken" => false})
    await_dispatches()

    assert %{status: "pending", to_session: nil, attempts: 1, next_attempt_at: retry} = call(id)
    assert DateTime.after?(retry, DateTime.utc_now())
    assert requests(call_tool(two, "inbox", %{})) == [id]
    caught_up(two)
    assert call(id).to_session == "claude:pair-2"
  end

  test "a batch protects its request from a second session until confirmation" do
    asker = attach("asker")
    one = attach("box", seen("claude:pair-1"))
    two = attach("box", seen("claude:pair-2"))
    id = ask!(asker)
    await_dispatches()
    wait(one, "one")
    assert requests(await_result(one, "one")) == [id]

    assert requests(call_tool(two, "inbox", %{})) == []
    caught_up(two)
    ack(one, "one")
    caught_up(one)
    assert %{status: "delivered", to_session: "claude:pair-1"} = call(id)
  end

  test "a partial ack keeps one request and releases the other with its notes" do
    asker = attach("asker")
    one = attach("box", seen("claude:pair-1"))
    two = attach("box", seen("claude:pair-2"))
    first = ask!(asker)
    second = ask!(asker)
    {:ok, _} = Hub.note(second, %{name: "asker", kind: "session"}, "extra", dispatch: :none)
    await_dispatches()
    wait(one, "one")
    assert requests(await_result(one, "one")) == [first, second]

    third = ask!(asker)
    await_dispatches()
    assert requests(call_tool(two, "inbox", %{})) == [third]
    caught_up(two)
    send_line(one, %{"type" => "ack", "ref" => "one", "shown" => [first]})
    caught_up(one)

    {text, false} = call_tool(two, "inbox", %{})

    assert [
             %{"call_id" => ^second, "notes" => [%{"text" => "extra", "new" => true}]},
             %{"call_id" => ^third}
           ] = JSON.decode!(text)["requests"]

    caught_up(two)
    assert call(first).to_session == "claude:pair-1"
    assert call(second).to_session == "claude:pair-2"
  end

  test "a batch cannot also be claimed by a held listen, but unwait frees it" do
    asker = attach("asker")
    one = attach("box", seen("claude:pair-1"))
    number = "antigravity:0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
    attach("box", session: number, session_from: "call", harness: "antigravity")
    id = ask!(asker)
    await_dispatches()
    wait(one, "one")
    assert requests(await_result(one, "one")) == [id]
    assert %{wake: false} = Hub.agy_wake(number)
    send_line(one, %{"type" => "unwait", "ref" => "one"})
    caught_up(one)
    assert %{wake: true, claimed: [^id]} = Hub.agy_wake(number)
    assert call(id).to_session == number
  end

  test "an expired batch cannot bind the request with a late ack" do
    config = Hub.config()
    Application.put_env(:hub, :hub, Keyword.put(config, :result_ack_ms, 300))
    on_exit(fn -> Application.put_env(:hub, :hub, config) end)

    asker = attach("asker")
    one = attach("box", seen("claude:pair-1"))
    two = attach("box", seen("claude:pair-2"))
    id = ask!(asker)
    await_dispatches()
    wait(one, "one")
    assert requests(await_result(one, "one")) == [id]
    wait(two, "two")
    assert requests(await_result(two, "two")) == [id]

    ack(one, "one")
    caught_up(one)
    assert %{status: "pending", to_session: nil} = call(id)
    ack(two, "two")
    caught_up(two)
    assert call(id).to_session == "claude:pair-2"
  end
end
