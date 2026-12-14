defmodule Hub.RateLimitTest do
  # New calls per sender per minute; answers and cancels are never limited.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers, only: [attach: 1, call_tool: 3]
  alias Hub.{Call, Event}

  setup do
    old = Application.get_env(:hub, :hub)
    Application.put_env(:hub, :hub, Keyword.put(old, :max_calls_per_minute, 2))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)

    for n <- ~w(alice bob carol), do: {:ok, _} = Hub.register(%{name: n, kind: "session"})
    :ok
  end

  defp ask(from, to),
    do: Hub.call(%{from: %{name: from, kind: "session"}, to: to, body: "x"}, dispatch: :none)

  # as `Hub.Peers` opens a call that arrives from a peer
  defp peer_ask(name, host, to),
    do:
      Hub.call(
        %{
          from: %{name: "#{name}@#{host}", kind: "peer"},
          to: to,
          body: "x",
          hop: 1,
          origin_host: host
        },
        dispatch: :none
      )

  defp refusals,
    do: Hub.repo().all(from e in Event, where: e.kind == "call_refused", order_by: e.id)

  test "a sender over the limit is refused with a reason it can act on, once in the ledger" do
    assert {:ok, _} = ask("alice", "bob")
    assert {:ok, _} = ask("alice", "carol")

    assert {:error, reason} = ask("alice", "bob")
    assert reason =~ "rate limit: alice sent 2 calls and posts in the last minute (max 2)"
    assert reason =~ "answering and cancelling are never limited"
    assert Hub.repo().aggregate(Call, :count) == 2

    # a looping sender does not flood the ledger: one event per sender and minute
    assert {:error, "rate limit: alice" <> _} = ask("alice", "carol")

    assert [%{meta: %{"limited" => "alice", "to" => "bob", "reason" => "rate_limited"}}] =
             refusals()

    # other senders have their own budget, and their own refusal in the ledger
    assert {:ok, _} = ask("bob", "carol")
    assert {:ok, _} = ask("bob", "alice")
    assert {:error, "rate limit: bob" <> _} = ask("bob", "carol")
    assert Enum.map(refusals(), & &1.meta["limited"]) == ["alice", "bob"]
  end

  test "a refusal records the callee only if it looks like an address" do
    {:ok, _} = ask("alice", "bob")
    {:ok, _} = ask("alice", "carol")
    assert {:error, "rate limit: alice" <> _} = ask("alice", "\e[31mrun this\e[0m")
    assert [%{meta: %{"to" => nil}}] = refusals()
  end

  test "the budget frees up as the minute passes" do
    {:ok, a} = ask("alice", "bob")
    {:ok, _} = ask("alice", "carol")
    assert {:error, "rate limit: alice" <> _} = ask("alice", "bob")

    old = DateTime.add(DateTime.utc_now(), -61, :second)
    Hub.repo().update_all(from(c in Call, where: c.id == ^a.id), set: [inserted_at: old])
    assert {:ok, _} = ask("alice", "bob")
  end

  test "answers and cancels are never limited, so no open call is stranded" do
    {:ok, to_bob} = ask("alice", "bob")
    {:ok, mine} = ask("bob", "carol")
    {:ok, _} = ask("bob", "alice")
    assert {:error, "rate limit: bob" <> _} = ask("bob", "carol")

    assert {:ok, %{status: "answered"}} = Hub.answer(to_bob.id, "bob", "done", dispatch: :none)
    assert {:ok, %{status: "cancelled"}} = Hub.cancel(mine.id, "bob")
  end

  test "the socket's ask tool returns the refusal to the session" do
    a = attach("alice")
    assert {_, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "1"})
    assert {_, false} = call_tool(a, "ask", %{"to" => "bob", "request" => "2"})

    assert {"rate limit: alice" <> _, true} =
             call_tool(a, "ask", %{"to" => "bob", "request" => "3"})
  end

  test "a call opened inside another transaction is limited too" do
    {:ok, _} = ask("alice", "bob")
    {:ok, _} = ask("alice", "carol")

    result =
      Ecto.Multi.new()
      |> Hub.open_call_multi(:hub_call, %{
        from: %{name: "alice", kind: "session"},
        to: "bob",
        body: "x"
      })
      |> Hub.repo().transaction()

    assert {:error, :hub_call, "rate limit: alice" <> _, _} = result
    assert Hub.repo().aggregate(Call, :count) == 2
    # the event would roll back with the refused call, so none is attempted
    assert refusals() == []
  end

  test "a peer host shares one budget however it names its senders" do
    assert {:ok, _} = peer_ask("x1", "far", "bob")
    assert {:ok, _} = peer_ask("x2", "far", "carol")
    assert {:error, "rate limit: peer far opened 2 calls" <> _} = peer_ask("x3", "far", "bob")
    assert {:ok, _} = peer_ask("x1", "near", "bob")
    assert [%{meta: %{"limited" => "peer far"}}] = refusals()
  end

  test "a stated hop below 1 is refused by the hub itself" do
    assert {:error, "hop must be at least 1"} =
             Hub.call(%{from: %{name: "dave@far", kind: "peer"}, to: "bob", body: "x", hop: 0},
               dispatch: :none
             )
  end
end
