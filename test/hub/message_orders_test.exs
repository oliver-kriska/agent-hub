defmodule Hub.MessageOrdersTest do
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @old "claude:before"
  @new "claude:after"
  @request %{from: %{name: "sender", kind: "session"}, to: "worker", body: "work"}

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    {:ok, _} = Hub.register(@request.from)
    :ok
  end

  test "an outer transaction keeps the request off the wire until commit" do
    {:ok, _} = Hub.register(%{name: "worker", kind: "session"})
    parent = self()

    listener =
      Task.async(fn ->
        Hub.Presence.register("worker", true, ["request"])
        send(parent, :listening)

        receive do
          {:"$gen_call", from, {:offer, event, _, _}} ->
            send(parent, {:offered, event["meta"]["call_id"]})
            GenServer.reply(from, %{"how" => "push"})
        end
      end)

    assert_receive :listening

    {:ok, id} =
      Repo.transaction(fn ->
        {:ok, call} = Hub.call(@request)
        refute_received {:offered, _}
        call.id
      end)

    assert [{^id, :delivered}] = Hub.sweep()
    Task.await(listener)
    assert_received {:offered, offered}
    assert offered == to_string(id)
  end

  defp worker(ack \\ false) do
    sock =
      attach("worker",
        push: true,
        push_kinds: ~w(request line),
        ack: ack,
        session: @old,
        session_from: "hook",
        session_agent: %{"pid" => 12345, "started" => "Mon Jan  1 00:00:00 2001"}
      )

    [{conn, %{number_key: key}}] = Registry.lookup(Hub.Presence, "worker")
    move = fn -> Hub.Numbers.report(%{key: key, number: @new, from: "hook"}) end
    {sock, conn, move}
  end

  for order <- [:move_first, :offer_first] do
    test "a numbered request stays with its session: #{order}" do
      {sock, conn, move} = worker()
      {:ok, %{id: id}} = Hub.call(Map.put(@request, :session, @old), dispatch: :none)

      # Stop after Presence picked the connection, before it can write the request.
      :sys.suspend(conn)
      parent = self()

      dispatch =
        try do
          task =
            Task.async(fn ->
              :erlang.trace(self(), true, [:send, {:tracer, parent}])
              Hub.dispatch(id)
            end)

          assert_receive {:trace, _, :send, {:"$gen_call", _, {:offer, _, _, _}}, ^conn}
          if unquote(order) == :move_first, do: assert({:moved, @old} = move.())
          task
        after
          :sys.resume(conn)
        end

      if unquote(order) == :offer_first do
        assert :delivered = Task.await(dispatch)
        assert %{"meta" => %{"kind" => "request"}} = recv(sock)
        assert {:moved, @old} = move.()
      else
        assert :retry = Task.await(dispatch)
      end

      assert 1 = Hub.Presence.offer("worker", %{"type" => "event", "meta" => %{"kind" => "line"}})
      assert %{"meta" => %{"kind" => "line"}} = recv(sock)
      assert [%{id: ^id}] = Hub.inbox("worker", @old).requests
      assert [] = Hub.inbox("worker", @new).requests
    end
  end

  for order <- [:move_first, :refuse_first] do
    test "a refused push returns the wake to the original session: #{order}" do
      config = Hub.config()
      on_exit(fn -> Application.put_env(:hub, :hub, config) end)
      Application.put_env(:hub, :hub, Keyword.put(config, :max_wakes_per_hour, 1))
      {sock, conn, move} = worker(true)
      {:ok, %{id: id}} = Hub.call(Map.put(@request, :session, @old), dispatch: :none)
      dispatch = Task.async(fn -> Hub.dispatch(id) end)
      assert %{"ref" => ref} = recv(sock)
      key = {:session, @old}
      assert %{^key => _} = Hub.WakeCap.full([key])

      if unquote(order) == :move_first, do: assert({:moved, @old} = move.())
      send_line(sock, %{"type" => "ack", "ref" => ref, "taken" => false})
      assert :retry = Task.await(dispatch)
      # The connection replies to the dispatcher before it sends the refund.
      :sys.get_state(conn)
      if unquote(order) == :refuse_first, do: assert({:moved, @old} = move.())
      assert Hub.WakeCap.full([key]) == %{}
    end
  end

  for order <- [:cancel_first, :ack_first] do
    test "a withdrawal goes only to the session that took the request: #{order}" do
      {:ok, _} = Hub.register(%{name: "worker", kind: "session"})
      {:ok, %{id: id}} = Hub.call(@request, dispatch: :none)
      batch = Hub.inbox("worker", @old)
      assert [%{id: ^id}] = batch.requests

      # The connection has the batch but hasn't acknowledged showing it yet.
      ack =
        Task.async(fn ->
          receive do
            :shown -> Hub.taken(batch, %{"how" => "inbox", "session" => @old})
          end
        end)

      if unquote(order) == :cancel_first, do: assert({:ok, _} = Hub.cancel(id, "sender"))
      send(ack.pid, :shown)
      assert :ok = Task.await(ack)
      if unquote(order) == :ack_first, do: assert({:ok, _} = Hub.cancel(id, "sender"))

      assert [%{id: ^id}] = Hub.inbox("worker", @old).cancelled
      assert [] = Hub.inbox("worker", @new).cancelled
    end
  end
end
