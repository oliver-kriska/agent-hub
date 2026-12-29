defmodule Hub.LineOfferSweepTest do
  # A new line is offered at once (`Hub.show_lines/1`), and the sweep offers what was not
  # shown yet. A sweep that meets the first offer must not push the line a second time.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    asker = attach("asker")
    bob = attach("bob", push: true, push_kinds: ["line"], ack: true)
    {:ok, [line]} = Hub.say(%{from: %{name: "asker", kind: "session"}, body: "news"}, ["bob"])
    %{asker: asker, bob: bob, said: line, handler: handler}
  end

  test "the sweep read the line as not shown just before its first offer was confirmed",
       %{bob: bob, said: line, handler: handler} do
    sweep =
      Task.async(fn ->
        receive do
          :start -> Hub.sweep()
        end
      end)

    :ok =
      :telemetry.attach(handler, [:hub, :repo, :query], &__MODULE__.hold/4, %{
        sweep: sweep.pid,
        test: self(),
        handler: handler
      })

    send(sweep.pid, :start)
    assert_receive :sweep_has_read, 5_000

    # the first offer, from start to end, while the sweep holds what it read
    Hub.show_lines([line])
    confirm(bob, line)
    eventually(fn -> shown(line) == 1 end)

    send(sweep.pid, :go_on)
    Task.await(sweep, 30_000)
    assert pushed(bob) == []
    assert shown(line) == 1
  end

  test "a sweep while the first offer waits for the client's word", %{bob: bob, said: line} do
    Hub.show_lines([line])
    event = await_event(bob)

    # no word yet: the line is neither shown nor free to be offered again
    sweep = Task.async(fn -> Hub.sweep() end)
    Task.await(sweep, 30_000)
    assert pushed(bob) == []

    send_line(bob, %{"type" => "ack", "ref" => event["ref"]})
    eventually(fn -> shown(line) == 1 end)
  end

  test "the process of the first offer dies before the line is shown: the next sweep offers it",
       %{bob: bob, said: line} do
    Hub.show_lines([line])
    id = to_string(line.id)
    assert %{"meta" => %{"kind" => "line", "call_id" => ^id}} = await_event(bob)

    # it waits for the client's word, which never comes
    assert [offering] = Task.Supervisor.children(Hub.TaskSup)
    ref = Process.monitor(offering)
    Process.exit(offering, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}
    assert shown(line) == 0

    sweep = Task.async(fn -> Hub.sweep() end)
    confirm(bob, line)
    Task.await(sweep, 30_000)
    assert shown(line) == 1
  end

  test "the client goes away before it confirmed the line: the next sweep offers it",
       %{bob: bob, said: line} do
    Hub.show_lines([line])
    assert %{"meta" => %{"kind" => "line"}} = await_event(bob)
    :gen_tcp.close(bob)
    await_dispatches()
    assert shown(line) == 0

    bob = attach("bob", push: true, push_kinds: ["line"], ack: true)
    sweep = Task.async(fn -> Hub.sweep() end)
    confirm(bob, line)
    Task.await(sweep, 30_000)
    assert shown(line) == 1
  end

  # Runs in the process that made the query, after its result came: the sweep stops once, between
  # its read of the lines not shown and its offer of them.
  def hold(_event, _measured, %{query: sql}, %{sweep: sweep, test: test, handler: handler}) do
    if self() == sweep and sql =~ "line_shown" and sql =~ "LIMIT" do
      :telemetry.detach(handler)
      send(test, :sweep_has_read)

      receive do
        :go_on -> :ok
      after
        20_000 -> :ok
      end
    end
  end

  defp confirm(sock, line) do
    id = to_string(line.id)
    assert %{"ref" => ref, "meta" => %{"kind" => "line", "call_id" => ^id}} = await_event(sock)
    send_line(sock, %{"type" => "ack", "ref" => ref})
  end

  # what else came to the connection, as `{kind, call id}`
  defp pushed(sock) do
    case recv(sock, 0) do
      {:error, :timeout} -> []
      %{"type" => "event", "meta" => m} -> [{m["kind"], m["call_id"]} | pushed(sock)]
      _other -> pushed(sock)
    end
  end

  defp shown(line) do
    Repo.aggregate(
      from(e in Hub.Event, where: e.call_id == ^line.id and e.kind == "line_shown"),
      :count
    )
  end
end
