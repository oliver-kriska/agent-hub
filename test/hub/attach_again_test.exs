defmodule Hub.AttachAgainTest do
  # A client's attach that the hub closed before its welcome (the client was held up on a loaded
  # machine) is made again after a short pause: the question for the name the hub holds is asked again, and
  # the process lists are not read again.
  use Hub.DataCase, async: false

  import ExUnit.CaptureIO
  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubName, HubNumber, HubProcs]}

  setup_all do
    compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    :ok
  end

  test "the name the hub holds is asked for again: the agent does not go on under its pane's" do
    path = Path.join(Path.dirname(Hub.Socket.socket_path()), "held-again.sock")
    welcome = ~s({"type":"welcome","name":"first-name"}\n)
    plan = %{name: "pane-name", source: "pane", agent: agent(), kept?: true}

    replies(path, [nil, welcome])

    said =
      capture_io(:stderr, fn ->
        assert %{name: nil, source: "folder"} = HubName.settle(plan, path)
      end)

    assert said =~ "this agent is first-name already; the pane's name pane-name is not taken"

    # Two closes still leave time for another attempt, with a pause after each close.
    replies(path, [nil, nil, welcome])
    start = System.monotonic_time(:millisecond)

    capture_io(:stderr, fn ->
      assert %{name: nil, source: "folder"} = HubName.settle(plan, path)
    end)

    assert System.monotonic_time(:millisecond) - start >= 450
  end

  test "in an `agy` terminal with no agent above it, ps is read once for all attaches" do
    old = System.get_env("ANTIGRAVITY_CONVERSATION_ID")
    terms = [{HubNumber, :agent, :cli}, {HubNumber, :agentless}]
    kept = for key <- terms, do: {key, :persistent_term.get(key, :unread)}

    on_exit(fn ->
      if old,
        do: System.put_env("ANTIGRAVITY_CONVERSATION_ID", old),
        else: System.delete_env("ANTIGRAVITY_CONVERSATION_ID")

      for {key, value} <- kept do
        if value == :unread,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, value)
      end
    end)

    System.put_env("ANTIGRAVITY_CONVERSATION_ID", "3f0c1b52-9a4e-4a57-8a65-0d6a5f0f7c11")
    # no agent found above this client, whatever runs these tests
    :persistent_term.put({HubNumber, :agent, :cli}, nil)
    :persistent_term.erase({HubNumber, :agentless})

    # in a process of its own: none can trace itself
    finds = fn -> for _ <- 1..2, do: HubNumber.find(:cli, "/unused") end
    client = Task.async(fn -> receive(do: (:go -> finds.())) end)
    :erlang.trace_pattern({HubProcs, :chain, 0}, true, [:global])
    :erlang.trace(client.pid, true, [:call])
    send(client.pid, :go)
    assert [same, same] = Task.await(client, child_wait_ms())
    delivered = :erlang.trace_delivered(client.pid)
    assert_receive {:trace_delivered, _, ^delivered}
    :erlang.trace_pattern({HubProcs, :chain, 0}, false, [:global])

    assert_received {:trace, _, :call, {HubProcs, :chain, []}}
    refute_received {:trace, _, :call, {HubProcs, :chain, []}}
  end

  # this test's own process stands for the agent
  defp agent do
    {:ok, [{pid, _, started, _} | _]} = HubProcs.chain()
    dir = File.cwd!()

    %{
      pid: pid,
      started: started,
      base: "again-claude",
      session: nil,
      harness: "claude",
      folder: dir,
      dir: dir
    }
  end

  # A hub at PATH: each connection's attach line is read, then answered with the next reply, or
  # closed (nil).
  defp replies(path, replies) do
    File.rm(path)
    opts = [:binary, packet: :line, ifaddr: {:local, path}, active: false]
    {:ok, listen} = :gen_tcp.listen(0, opts)

    on_exit(fn ->
      :gen_tcp.close(listen)
      File.rm(path)
    end)

    spawn_link(fn ->
      for reply <- replies, {:ok, sock} <- [:gen_tcp.accept(listen)] do
        {:ok, line} = :gen_tcp.recv(sock, 0, child_wait_ms())
        %{"type" => "attach", "bound_only" => true} = JSON.decode!(line)
        if reply, do: :gen_tcp.send(sock, reply)
        :gen_tcp.close(sock)
      end
    end)
  end
end
