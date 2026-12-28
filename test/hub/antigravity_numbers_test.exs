defmodule Hub.AntigravityNumbersTest do
  # Antigravity's session numbers on the hub's side (`Hub.Numbers`, `Hub.AgentProc`): a number
  # is the conversation (`antigravity:<id>`), keyed by the `agy` process and the conversation
  # (`PID@START#<id>`) as a terminal Amp thread is, stated fresh from a tool call's `_meta`
  # (`call`). A child conversation (a subagent: its root is another) takes only what is bound
  # to it. The hook's question (`mail`): one bit and an opaque mark, nothing taken. Plain
  # connections stand in for the clients.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.Call

  @kinds ~w(request answer cancelled note undelivered line held not_running)
  @a "0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
  @b "1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d"
  @child "9e8d7c6b-5a4f-4e3d-8c2b-1a0f9e8d7c6b"
  @process %{"pid" => 4_000_500, "started" => "Mon Jan  1 00:00:00 2001"}

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp n(id), do: "antigravity:" <> id
  defp thread(id), do: Map.put(@process, "thread", id)

  # a conversation's connection under `name`, as the client attaches it: its number from the
  # call, keyed by the process and the conversation; `root` for a child
  defp conversation(name, id, opts \\ []) do
    attach(name,
      harness: "antigravity",
      push: Keyword.get(opts, :push, false),
      push_kinds: @kinds,
      session: n(id),
      session_from: "call",
      session_agent: thread(id),
      session_root: opts[:root] && n(opts[:root])
    )
  end

  defp ask!(sock, to, args \\ %{}) do
    {reply, false} = call_tool(sock, "ask", Map.merge(%{"to" => to, "request" => "ping"}, args))
    [_, id] = Regex.run(~r/call (\d+)/, reply)
    {String.to_integer(id), reply}
  end

  defp call(id), do: Hub.repo().get!(Call, id)

  defp inbox_ids(sock) do
    {text, false} = call_tool(sock, "inbox", %{})
    for r <- Jason.decode!(text)["requests"] || [], do: r["call_id"]
  end

  # the hook's question, as `hub antigravity-hook` asks it
  defp mail(number, root \\ nil, agent \\ nil) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(
      sock,
      Map.reject(
        %{"type" => "mail", "session" => number, "root" => root, "agent" => agent},
        &is_nil(elem(&1, 1))
      )
    )

    reply = recv(sock)
    :gen_tcp.close(sock)
    reply
  end

  # an `ask`'s warning (the result's own field)
  defp ask_warning(sock, args) do
    ref = tool(sock, "ask", Map.merge(%{"request" => "ping"}, args))

    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r["warning"]
      other -> flunk("no result: #{inspect(other)}")
    end
  end

  # the MCP server's own connection under `agy`: the process, no number
  defp holder_conn(name) do
    attach(name,
      harness: "antigravity",
      push_kinds: @kinds,
      session_agent: @process,
      holder: true
    )
  end

  defp settled!, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  describe "the key and the number" do
    test "a conversation id is a thread of its process: PID@START#<id>, within 80 bytes" do
      key = Hub.AgentProc.key(thread(@a))
      assert key == "4000500@Mon Jan  1 00:00:00 2001#" <> @a
      assert Hub.AgentProc.thread(key) == @a

      long =
        Hub.AgentProc.key(%{
          "pid" => 9_999_999_999,
          "started" => "Wed Sep 30 23:59:59 2026",
          "thread" => @a
        })

      assert byte_size(long) <= 80

      # anything but a UUID or an Amp thread is no key
      for bad <- ["not-a-uuid", @a <> "0", "../" <> @a, String.replace(@a, "-", "")],
          do: assert(Hub.AgentProc.key(thread(bad)) == nil, bad)
    end

    test "antigravity:<id> from a call is fresh; a root that is another number makes a child" do
      stated = &Hub.Numbers.stated/1
      base = %{"session" => n(@a), "session_from" => "call", "session_agent" => thread(@a)}

      assert %{number: "antigravity:" <> @a, from: "call", child: false} = stated.(base)
      assert %{child: false} = stated.(Map.put(base, "session_root", n(@a)))
      assert %{child: true} = stated.(Map.put(base, "session_root", n(@b)))
      # a root of another harness, or malformed, says nothing
      assert %{child: false} = stated.(Map.put(base, "session_root", "amp:T-1"))
      assert %{child: false} = stated.(Map.put(base, "session_root", "antigravity:"))
      assert %{child: false} = stated.(Map.put(base, "session_root", 7))
    end
  end

  describe "one agy process, its conversations" do
    test "two conversations under the process's name: a request binds to the one that takes it, and neither moves the other" do
      caller = attach("caller")
      a = conversation("work-antigravity", @a)
      b = conversation("work-antigravity", @b)
      key = Hub.AgentProc.key(@process)
      assert Hub.Numbers.current(key <> "#" <> @a) == n(@a)
      assert Hub.Numbers.current(key <> "#" <> @b) == n(@b)

      {id, _} = ask!(caller, "work-antigravity")
      assert inbox_ids(a) == [id]
      # the reply is written before the request is marked delivered and bound (`send_inbox`)
      assert eventually(fn -> call(id).to_session == n(@a) end)
      assert inbox_ids(b) == []
      refute Hub.Numbers.ended?(n(@a))
      refute Hub.Numbers.ended?(n(@b))
    end

    test "a child takes no new request to the name, and its inbox lists only what is bound to it" do
      caller = attach("caller")
      child = conversation("work-antigravity", @child, root: @a, push: true)
      assert Hub.Numbers.child?(n(@child))

      {id, _} = ask!(caller, "work-antigravity")
      settled!()
      assert call(id).status == "pending"
      assert inbox_ids(child) == []

      # its parent takes it
      parent = conversation("work-antigravity", @a)
      assert inbox_ids(parent) == [id]

      # bound to the child's number: the child's
      {own, _} = ask!(caller, "work-antigravity", %{"session" => n(@child)})
      assert call(own).to_session == n(@child)
      # delivered to the child, by its push or its inbox: a connection writes an inbox reply
      # first and marks it taken after (`Hub.Conn.send_inbox/5`), so wait for both, not either;
      # a request taken and not yet answered stays in the inbox listing
      assert eventually(fn -> inbox_ids(child) == [own] and call(own).status == "delivered" end)
    end

    test "a child gets no line said to the name: its parent does" do
      caller = attach("caller")
      child = conversation("work-antigravity", @child, root: @a)
      {_, false} = call_tool(caller, "say", %{"to" => "work-antigravity", "text" => "MARK"})
      settled!()

      {text, false} = call_tool(child, "inbox", %{})
      assert (Jason.decode!(text)["lines"] || []) == []

      parent = conversation("work-antigravity", @a)
      {text, false} = call_tool(parent, "inbox", %{})
      assert [%{"text" => "MARK"}] = Jason.decode!(text)["lines"]
    end

    test "a child is not listed among the name's sessions in agents; a call can still be bound to it" do
      caller = attach("caller")
      _a = conversation("work-antigravity", @a)
      _child = conversation("work-antigravity", @child, root: @a)
      assert eventually(fn -> Hub.Numbers.child?(n(@child)) end)

      assert [%{number: number}] = Hub.Presence.sessions("work-antigravity").sessions
      assert number == n(@a)
      assert Hub.Presence.sessions("work-antigravity").unnumbered == 0

      {text, false} = call_tool(caller, "agents", %{"full" => true})

      listed = Jason.decode!(text)["endpoints"] |> Enum.find(&(&1["name"] == "work-antigravity"))
      assert [%{"session" => only}] = listed["sessions"]
      assert only == n(@a)
      refute text =~ @child

      {_id, reply} = ask!(caller, "work-antigravity", %{"session" => n(@child)})
      assert reply =~ "It is bound to work-antigravity's session"
      refute reply =~ "not connected"
    end

    test "a follow-up to a conversation whose connection closed while its agy runs: told at its next step, not 'not connected'" do
      caller = attach("caller")
      _held = holder_conn("work-antigravity")
      a = conversation("work-antigravity", @a)
      {first, _} = ask!(caller, "work-antigravity")
      assert inbox_ids(a) == [first]
      assert eventually(fn -> call(first).to_session == n(@a) end)
      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)
      # the agy process runs on: its number is still current
      assert Hub.Numbers.current?(n(@a))

      reply = ask_warning(caller, %{"to" => "work-antigravity", "re" => first})
      assert reply =~ "is an Antigravity conversation"
      refute reply =~ "not connected"
    end

    test "ask --session to a conversation whose connection closed while its agy runs: bound to it, by its short too" do
      caller = attach("caller")
      held = holder_conn("work-antigravity")
      a = conversation("work-antigravity", @a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) != [] end)
      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)
      assert Hub.Numbers.current?(n(@a))
      # not listed as a running session
      assert Hub.Presence.sessions("work-antigravity").sessions == []

      short = String.slice(@a, -6, 6)

      for s <- [n(@a), short] do
        {id, reply} = ask!(caller, "work-antigravity", %{"session" => s})
        assert reply =~ "It is bound to work-antigravity's session"
        assert call(id).to_session == n(@a)
      end

      # it is not picked for another name
      _other = attach("other-antigravity")

      {text, true} =
        call_tool(caller, "ask", %{
          "to" => "other-antigravity",
          "request" => "x",
          "session" => short
        })

      assert text =~ "nothing was sent"

      # its agy gone: the number is no longer current, and the pick is refused
      :gen_tcp.close(held)
      assert eventually(fn -> not Hub.Presence.agent_present?(Hub.AgentProc.key(thread(@a))) end)
      Hub.Numbers.gone(Hub.AgentProc.key(thread(@a)))
      settled!()
      refute Hub.Numbers.current?(n(@a))

      {text, true} =
        call_tool(caller, "ask", %{
          "to" => "work-antigravity",
          "request" => "x",
          "session" => short
        })

      assert text =~ "has no session running now"
    end

    test "a child's own ask: the answer comes back to it" do
      child = conversation("work-antigravity", @child, root: @a)
      _peer = attach("peer")
      {id, _} = ask!(child, "peer")
      assert call(id).from_session == n(@child)
      {:ok, _} = Hub.answer(id, "peer", "done")
      {text, false} = call_tool(child, "inbox", %{})
      assert [%{"call_id" => ^id}] = Jason.decode!(text)["answers"]
    end
  end

  describe "the hook's question: mail" do
    test "no connection: a request bound to the number is new; the mark changes with the next; read, nothing is new" do
      caller = attach("caller")
      a = conversation("work-antigravity", @a)
      {first, _} = ask!(caller, "work-antigravity", %{"session" => n(@a)})
      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)

      assert %{"type" => "mail", "new" => true, "mark" => mark} = mail(n(@a))
      assert mark =~ ~r/\A[0-9a-f]{16}\z/
      # nothing taken: asked again, the same
      assert %{"new" => true, "mark" => ^mark} = mail(n(@a))
      assert call(first).status == "pending"

      # unbound, to the name a call bound to the number was for (no connection says it now)
      {_second, _} = ask!(caller, "work-antigravity")
      assert %{"new" => true, "mark" => other} = mail(n(@a))
      assert other != mark

      a = conversation("work-antigravity", @a)
      assert length(inbox_ids(a)) == 2
      # marked once the reply reached the client
      assert eventually(fn -> mail(n(@a))["new"] == false end)
    end

    test "a new request to the name is mail for a top-level conversation of it, not for a child" do
      caller = attach("caller")
      _a = conversation("work-antigravity", @a)
      _child = conversation("work-antigravity", @child, root: @a)
      ask!(caller, "work-antigravity")
      settled!()

      assert %{"new" => true} = mail(n(@a))
      assert %{"new" => false} = mail(n(@child))
      # the hook says it is a child, whether or not the hub has seen it
      assert %{"new" => false} = mail(n(@b), n(@a))
    end

    test "an answer to the conversation's ask is mail until it is read" do
      a = conversation("work-antigravity", @a)
      _peer = attach("peer")
      {id, _} = ask!(a, "peer")
      assert %{"new" => false} = mail(n(@a))
      {:ok, _} = Hub.answer(id, "peer", "done")
      assert %{"new" => true} = mail(n(@a))
      {_, false} = call_tool(a, "inbox", %{})
      assert eventually(fn -> mail(n(@a))["new"] == false end)
    end

    test "what inbox shows once is mail until read: a line, a note, a withdrawal, a hold, an undelivered call, a callee not running" do
      caller = attach("caller")
      a = conversation("work-antigravity", @a)
      mail = fn -> mail(n(@a), nil, @process) end

      read! = fn ->
        {_, false} = call_tool(a, "inbox", %{})
        assert eventually(fn -> mail.()["new"] == false end)
      end

      # a line said to the name
      {_, false} = call_tool(caller, "say", %{"to" => "work-antigravity", "text" => "GATE"})
      settled!()
      assert %{"new" => true} = mail.()
      read!.()

      # a request it has: a note on it, then its withdrawal
      {id, _} = ask!(caller, "work-antigravity")
      read!.()
      {_, false} = call_tool(caller, "note", %{"call_id" => id, "text" => "more"})
      assert %{"new" => true} = mail.()
      read!.()
      {_, false} = call_tool(caller, "cancel", %{"call_id" => id})
      assert %{"new" => true} = mail.()
      read!.()

      # its own calls: one held by the callee, one whose callee's session is not running
      peer =
        attach("peer",
          harness: "antigravity",
          session: n(@b),
          session_from: "call",
          session_agent: %{
            "pid" => 4_000_502,
            "started" => "Mon Jan  1 00:00:00 2001",
            "thread" => @b
          }
        )

      {held, _} = ask!(a, "peer")
      {gone, _} = ask!(a, "peer")
      assert inbox_ids(peer) == [held, gone]
      {_, false} = call_tool(peer, "hold", %{"call_id" => held, "text" => "approve?"})
      assert %{"new" => true} = mail.()
      read!.()

      :gen_tcp.close(peer)
      assert eventually(fn -> not Hub.Presence.serving?(n(@b)) end)
      :ets.match_delete(Hub.Numbers, {:_, n(@b), :_, :_})
      :ok = Hub.not_running(n(@b), :gone)
      assert %{"new" => true} = mail.()
      read!.()

      # one not delivered in time
      {late, _} = ask!(a, "peer")
      now = DateTime.utc_now()
      Hub.repo().update_all(from(c in Call, where: c.id == ^late), set: [undelivered_at: now])
      assert %{"new" => true} = mail.()
      read!.()
    end

    test "a conversation resumed in another agy reads under that process's name: the old name's mail is not its" do
      caller = attach("caller")
      a = conversation("work-antigravity", @a)
      {bound, _} = ask!(caller, "work-antigravity", %{"session" => n(@a)})
      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)
      ask!(caller, "work-antigravity")
      settled!()
      # still known by its old name, with no process said
      assert %{"new" => true} = mail(n(@a))

      # the folder name is held elsewhere: the new agy holds the next one
      other = %{"pid" => 4_000_503, "started" => "Mon Jan  1 00:00:00 2001"}

      _held =
        attach("work-antigravity-2",
          harness: "antigravity",
          session_agent: other,
          holder: true
        )

      assert %{"new" => false} = mail(n(@a), nil, other)

      # what its inbox there shows is what the hook counts
      resumed =
        attach("work-antigravity-2",
          harness: "antigravity",
          session: n(@a),
          session_from: "call",
          session_agent: Map.put(other, "thread", @a)
        )

      assert inbox_ids(resumed) == []
      assert call(bound).status == "pending"
      assert %{"new" => false} = mail(n(@a), nil, other)

      ask!(caller, "work-antigravity-2")
      settled!()
      assert %{"new" => true} = mail(n(@a), nil, other)
    end

    test "a number the hub never saw has nothing; one that is not a number is refused" do
      assert %{"new" => false} = mail(n(@b))
      assert %{"type" => "rejected"} = mail("antigravity:../x")
      assert %{"type" => "rejected"} = mail(nil)
    end
  end

  describe "the name an agy process holds (its MCP server's own connection)" do
    # what the MCP server under `agy` attaches at its start: the process, no number, a holder
    defp holder(name, opts \\ []) do
      attach(name,
        harness: "antigravity",
        push: Keyword.get(opts, :push, false),
        push_kinds: @kinds,
        session_agent: Keyword.get(opts, :process, @process),
        holder: true
      )
    end

    test "a request to the name is queued, and the asker told the truth; the holder is offered nothing, nor counted as a session" do
      caller = attach("caller")
      # even one that asked for pushes takes nothing
      held = holder("work-antigravity", push: true)
      assert Hub.Presence.online?("work-antigravity")

      assert %{sessions: [], unnumbered: 0} = Hub.Presence.sessions("work-antigravity")

      reply = ask_warning(caller, %{"to" => "work-antigravity"})

      assert reply =~
               "work-antigravity is an Antigravity session: this is read when a conversation there checks its inbox"

      [id] = Hub.repo().all(from c in Call, select: c.id)
      settled!()
      assert call(id).status == "pending"

      # a mark said after it is the next thing the holder could see: nothing came before
      {_, false} = call_tool(caller, "say", %{"to" => "work-antigravity", "text" => "MARK"})
      settled!()
      assert {:error, :timeout} = :gen_tcp.recv(held, 0, 300)
    end

    test "a conversation's inbox takes it and binds it to its number; a child's does not" do
      caller = attach("caller")
      _held = holder("work-antigravity")
      {id, _} = ask!(caller, "work-antigravity")

      child = conversation("work-antigravity", @child, root: @a)
      assert inbox_ids(child) == []
      assert call(id).to_session == nil

      a = conversation("work-antigravity", @a)
      assert inbox_ids(a) == [id]
      assert eventually(fn -> call(id).to_session == n(@a) end)
      assert call(id).status == "delivered"
    end

    test "mail for a conversation that never attached: yes by its process's name; not for another process, nor for a child" do
      caller = attach("caller")
      _held = holder("work-antigravity")
      other = %{"pid" => 4_000_501, "started" => "Mon Jan  1 00:00:00 2001"}
      _other_held = holder("elsewhere-antigravity", process: other)
      ask!(caller, "work-antigravity")
      settled!()

      assert %{"new" => true, "mark" => mark} = mail(n(@a), nil, @process)
      # the number alone does not know the name
      assert %{"new" => false} = mail(n(@a))
      assert %{"new" => false} = mail(n(@a), nil, other)
      assert %{"new" => false} = mail(n(@child), n(@a), @process)

      # the mark covers both sets: a request bound to the number changes it
      a = conversation("work-antigravity", @a)
      {_bound, _} = ask!(caller, "work-antigravity", %{"session" => n(@a)})
      :gen_tcp.close(a)
      assert %{"new" => true, "mark" => other_mark} = mail(n(@a), nil, @process)
      assert other_mark != mark
    end

    test "the holder's end, the agy process's: its conversations are told as before" do
      caller = attach("caller")
      held = holder("work-antigravity")
      a = conversation("work-antigravity", @a)
      {id, _} = ask!(caller, "work-antigravity", %{"session" => n(@a)})
      :gen_tcp.close(a)
      settled!()
      # the process still holds its name, and counts as running for the gone check (its
      # conversations' numbers end only when no connection of it is left)
      assert Hub.Numbers.process(Hub.AgentProc.key(@process)) in Hub.Presence.agent_processes()
      assert call(id).status == "pending"

      :gen_tcp.close(held)
      assert eventually(fn -> not Hub.Presence.online?("work-antigravity") end)
      refute Hub.Numbers.process(Hub.AgentProc.key(@process)) in Hub.Presence.agent_processes()
    end
  end

  describe "a hub command in the agent's terminal: the name its agy holds" do
    # what the client asks before it attaches, from a terminal where `ps` shows no `agy` above
    defp session_name(number) do
      {:ok, sock} =
        :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
          :binary,
          packet: :line,
          active: false
        ])

      send_line(sock, %{"type" => "session_name", "session" => number})
      reply = recv(sock)
      :gen_tcp.close(sock)
      reply
    end

    test "the name the conversation's agy holds, also once its connection closed; the command then attaches as it" do
      held = holder_conn("work-antigravity")
      a = conversation("work-antigravity", @a)
      assert session_name(n(@a)) == %{"type" => "session_name", "name" => "work-antigravity"}

      :gen_tcp.close(a)
      assert eventually(fn -> Hub.Presence.names_of(n(@a)) == [] end)
      assert session_name(n(@a))["name"] == "work-antigravity"

      # the command: that name with its secret, the number from the terminal's variable
      caller = attach("caller")
      cli = attach("work-antigravity", session: n(@a), session_from: "env")
      assert is_port(cli)
      {id, _} = ask!(caller, "work-antigravity", %{"session" => String.slice(@a, -6, 6)})
      assert inbox_ids(cli) == [id]

      # its agy gone: nothing to tell
      :gen_tcp.close(cli)
      :gen_tcp.close(held)
      assert eventually(fn -> not Hub.Presence.agent_present?(Hub.AgentProc.key(thread(@a))) end)
      Hub.Numbers.gone(Hub.AgentProc.key(thread(@a)))
      settled!()
      assert session_name(n(@a))["name"] == nil
    end

    # A stand-in `agy`: zsh started through a link of that name (what `ps` shows as its
    # command), which asks each hook question it is given with `nc`, its child: the hub reads
    # `nc`'s pid from the socket and walks up from there with its own `ps`.
    defp stand_in(command \\ "agy") do
      dir =
        Path.join(System.tmp_dir!(), "agy-#{System.pid()}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      exe = Path.join(dir, command)
      File.ln_s!("/bin/zsh", exe)
      script = ~S(while IFS= read -r f; do /usr/bin/nc -U "$1" < "$f"; print -r -- "<END>"; done)

      port =
        Port.open({:spawn_executable, exe}, [
          :binary,
          :exit_status,
          args: ["-f", "-c", script, command, Hub.Socket.socket_path()]
        ])

      {:os_pid, pid} = Port.info(port, :os_pid)
      {:ok, started} = Hub.AgentProc.started_at(pid)

      # the port closes with the test's process, and the stand-in ends at its input's end
      on_exit(fn -> File.rm_rf!(dir) end)

      %{port: port, dir: dir, agent: %{"pid" => pid, "started" => started}}
    end

    defp key_of(%{agent: agent}), do: Hub.AgentProc.key(agent)

    # the hook's question, asked by the stand-in's child, naming `agent` (its own by default)
    defp hook_mail(stand_in, number, agent \\ nil) do
      request = Path.join(stand_in.dir, "q-#{System.unique_integer([:positive])}.json")
      msg = %{"type" => "mail", "session" => number, "agent" => agent || stand_in.agent}
      File.write!(request, Jason.encode!(msg) <> "\n")
      Port.command(stand_in.port, request <> "\n")
      [line | _] = stand_in.port |> answer("") |> String.split("\n", trim: true)
      Jason.decode!(line)
    end

    defp answer(port, acc) do
      if String.contains?(acc, "<END>") do
        acc
      else
        receive do
          {^port, {:data, data}} -> answer(port, acc <> data)
        after
          5_000 -> flunk("no answer from the stand-in: #{inspect(acc)}")
        end
      end
    end

    defp held_by(stand_in, name) do
      attach(name,
        harness: "antigravity",
        push_kinds: @kinds,
        session_agent: stand_in.agent,
        holder: true
      )
    end

    test "before any hub tool call: the name from the hook's question, asked from under its agy; nothing else made" do
      agy = stand_in()
      _held = held_by(agy, "first-antigravity")

      assert session_name(n(@b))["name"] == nil
      endpoints = Hub.repo().aggregate(Hub.Endpoint, :count)

      assert %{"type" => "mail", "new" => false} = hook_mail(agy, n(@b))
      assert session_name(n(@b))["name"] == "first-antigravity"

      # no number, no session, no row: only the mark
      refute Hub.Numbers.current?(n(@b))
      assert Hub.Presence.sessions("first-antigravity").sessions == []
      assert Hub.repo().aggregate(Hub.Endpoint, :count) == endpoints

      # checked once: the same question again needs no check
      refute Hub.Numbers.seen_check?(n(@b), key_of(agy))
    end

    test "a verified hook retries a failed return write and protects the call across a second restart" do
      caller = attach("caller")
      old = conversation("first", @b)
      {id, _} = ask!(caller, "first")
      assert inbox_ids(old) == [id]
      assert eventually(fn -> call(id).status == "delivered" end)
      :gen_tcp.close(old)
      assert eventually(fn -> not Hub.Presence.serving?(n(@b)) end)
      settled!()
      :ets.delete_all_objects(Hub.Numbers)

      agy = stand_in()

      Hub.repo().query!(
        "CREATE TEMP TRIGGER refuse_hook BEFORE INSERT ON hub_events WHEN NEW.kind='session_process' BEGIN SELECT RAISE(ABORT, 'refused'); END"
      )

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"type" => "mail"} = hook_mail(agy, n(@b))
        assert eventually(fn -> Hub.Numbers.retry_process?(n(@b), key_of(agy)) end)
      end)

      Hub.repo().query!("DROP TRIGGER temp.refuse_hook")
      refute Hub.Numbers.seen_check?(n(@b), key_of(agy))
      assert %{"type" => "mail"} = hook_mail(agy, n(@b))
      assert eventually(fn -> not Hub.Numbers.retry_process?(n(@b), key_of(agy)) end)
      assert Hub.Numbers.seen_under(n(@b)) == key_of(agy)
      refute Hub.Numbers.current?(n(@b))
      :ets.delete_all_objects(Hub.Numbers)
      Hub.recover_sessions(DateTime.utc_now(), 0)
      assert Hub.inbox("caller").not_running == []
      assert call(id).to_session == n(@b)
    end

    test "a question that names an agy the asker is not under marks nothing, and is not checked again" do
      agy = stand_in()
      _held = held_by(agy, "first-antigravity")

      # this test's BEAM asks, naming the stand-in: a real agy, but not above the asker
      assert %{"type" => "mail"} = mail(n(@b), nil, agy.agent)
      assert session_name(n(@b))["name"] == nil
      assert Hub.Numbers.seen_under(n(@b)) == nil
      refute Hub.Numbers.seen_check?(n(@b), key_of(agy))
    end

    test "an ancestor of the asker that does not call itself agy marks nothing" do
      shell = stand_in("shell")
      _held = held_by(shell, "first-antigravity")

      assert %{"type" => "mail"} = hook_mail(shell, n(@b))
      assert Hub.Numbers.seen_under(n(@b)) == nil
      assert session_name(n(@b))["name"] == nil
    end

    test "a claim repeated is no newer: the current number attached after it still wins" do
      agy = stand_in()
      _mine = held_by(agy, "first-antigravity")

      assert %{"type" => "mail"} = hook_mail(agy, n(@a))
      assert session_name(n(@a))["name"] == "first-antigravity"

      # the conversation's own server attaches under another agy afterwards: newer
      Process.sleep(2)
      _held = holder_conn("work-antigravity")
      _a = conversation("work-antigravity", @a)
      assert session_name(n(@a))["name"] == "work-antigravity"

      # the same claim again changes nothing
      Process.sleep(2)
      assert %{"type" => "mail"} = hook_mail(agy, n(@a))
      assert session_name(n(@a))["name"] == "work-antigravity"
    end

    test "a newer mark whose process holds no connection is passed over" do
      _held = holder_conn("work-antigravity")
      _a = conversation("work-antigravity", @a)
      Process.sleep(2)
      # marked under a stand-in that holds no hub name
      agy = stand_in()
      assert %{"type" => "mail"} = hook_mail(agy, n(@a))
      assert Hub.Numbers.seen_under(n(@a)) == key_of(agy)
      assert session_name(n(@a))["name"] == "work-antigravity"
    end

    test "resumed under another agy: the process told last wins" do
      _held = holder_conn("work-antigravity")
      _a = conversation("work-antigravity", @a)
      assert session_name(n(@a))["name"] == "work-antigravity"

      agy = stand_in()
      _mine = held_by(agy, "first-antigravity")
      Process.sleep(2)
      assert %{"type" => "mail"} = hook_mail(agy, n(@a))
      assert session_name(n(@a))["name"] == "first-antigravity"
    end

    test "an ended conversation: a mark from before the end does not count, one from after it does" do
      agy = stand_in()
      _held = held_by(agy, "first-antigravity")
      assert %{"type" => "mail"} = hook_mail(agy, n(@b))
      assert session_name(n(@b))["name"] == "first-antigravity"

      Process.sleep(2)
      Hub.Numbers.ended(n(@b), :gone)
      assert session_name(n(@b))["name"] == nil

      # its hook asks again after the end (a resume): checked again, and it counts
      Process.sleep(2)
      assert Hub.Numbers.seen_check?(n(@b), key_of(agy))
      assert %{"type" => "mail"} = hook_mail(agy, n(@b))
      assert session_name(n(@b))["name"] == "first-antigravity"
    end

    test "marks only for an agy conversation id, and at most a thousand of them" do
      process = "4000500@Mon Jan 1 00:00:00 2001"
      Hub.Numbers.seen("antigravity:not-a-uuid", process)
      assert Hub.Numbers.seen_under("antigravity:not-a-uuid") == nil
      refute Hub.Numbers.seen_check?("antigravity:not-a-uuid", process)

      ids =
        for i <- 1..1_001,
            do: n("00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(i), 12, "0"))

      # the first one checked and marked: dropped for room, its check goes with it
      Hub.Numbers.checked(hd(ids), "4000501@Mon Jan 1 00:00:00 2001", :passed)
      Hub.Numbers.seen(hd(ids), process)
      Process.sleep(2)
      for id <- tl(ids), do: Hub.Numbers.seen(id, process)
      marks = :ets.select_count(Hub.Numbers, [{{{:seen, :_}, :_, :_, :_}, [], [true]}])
      assert marks <= 1_000
      assert Hub.Numbers.seen_under(hd(ids)) == nil
      assert Hub.Numbers.seen_check?(hd(ids), "4000501@Mon Jan 1 00:00:00 2001")
      assert Hub.Numbers.seen_under(List.last(ids)) == process
    end

    test "a pair checked in the last hour is not checked again, passed, failed or not made" do
      for {outcome, i} <- [passed: 1, failed: 2, error: 3] do
        number = n("00000000-0000-4000-8000-00000000000#{i}")
        process = "4000502@Mon Jan 1 00:00:00 2001"
        assert Hub.Numbers.seen_check?(number, process)
        Hub.Numbers.checked(number, process, outcome)
        refute Hub.Numbers.seen_check?(number, process)
      end
    end

    test "one check at a time: a question while another runs goes without one, and is checked later" do
      agy = stand_in()
      _held = held_by(agy, "first-antigravity")

      # this test's process holds the hub's one check
      assert Hub.Numbers.check_start()
      assert %{"type" => "mail"} = hook_mail(agy, n(@b))
      assert session_name(n(@b))["name"] == nil
      assert Hub.Numbers.seen_check?(n(@b), key_of(agy))

      Hub.Numbers.check_done()
      assert %{"type" => "mail"} = hook_mail(agy, n(@b))
      assert session_name(n(@b))["name"] == "first-antigravity"
    end

    test "the walk up: within 16 steps, no cycle, a start and a command that match" do
      started = "Mon Jan 1 00:00:00 2001"
      target = "100@" <> started

      # 100 agy <- 101 <- 102 <- ... <- 100 + depth
      chain = fn depth ->
        Map.new(0..depth, fn
          0 -> {100, {1, started, "agy"}}
          i -> {100 + i, {100 + i - 1, started, "zsh"}}
        end)
      end

      assert Hub.AgentProc.above_in?(chain.(16), 116, target)
      refute Hub.AgentProc.above_in?(chain.(17), 117, target)
      # a hook that agy runs itself: one step
      assert Hub.AgentProc.above_in?(chain.(1), 101, target)
      # another start, another command
      refute Hub.AgentProc.above_in?(chain.(1), 101, "100@Tue Jan 2 00:00:00 2001")

      refute Hub.AgentProc.above_in?(
               %{100 => {1, started, "zsh"}, 101 => {100, started, "nc"}},
               101,
               target
             )

      # a cycle, a ppid 0, an unknown pid
      refute Hub.AgentProc.above_in?(
               %{
                 100 => {1, started, "agy"},
                 101 => {102, started, "a"},
                 102 => {101, started, "b"}
               },
               101,
               target
             )

      refute Hub.AgentProc.above_in?(
               %{100 => {1, started, "agy"}, 101 => {0, started, "a"}},
               101,
               target
             )

      refute Hub.AgentProc.above_in?(chain.(3), 999, target)
    end

    test "nothing to tell: a conversation the hub never saw, another harness's number, two names in one agy" do
      _held = holder_conn("work-antigravity")
      assert session_name(n(@b))["name"] == nil
      assert session_name("claude:" <> @a)["name"] == nil
      assert %{"type" => "rejected"} = session_name(nil)
      assert %{"type" => "rejected"} = session_name("antigravity:../" <> @a)

      _a = conversation("work-antigravity", @a)
      _b = conversation("other-antigravity", @b)
      assert eventually(fn -> Hub.Presence.names_of(n(@b)) != [] end)
      assert session_name(n(@a))["name"] == nil
    end
  end

  describe "what an asker is told" do
    test "an ask to an Antigravity name: read at its next hub tool or model call, and nothing wakes an idle one" do
      caller = attach("caller")
      a = conversation("work-antigravity", @a)
      assert Hub.Presence.listening("work-antigravity") == "none"

      reply = ask_warning(caller, %{"to" => "work-antigravity", "request" => "ping"})

      assert reply =~
               "work-antigravity is an Antigravity session: this is read when a conversation there checks its inbox; " <>
                 "with the hub hook, a conversation is told of it at its next model call or turn end."

      assert reply =~ "An idle conversation that does not wait in `listen` is not woken"

      :gen_tcp.close(a)
      assert eventually(fn -> not Hub.Presence.online?("work-antigravity") end)

      reply = ask_warning(caller, %{"to" => "work-antigravity", "request" => "ping"})

      assert reply =~
               "work-antigravity is an Antigravity session (offline now): this is read when"
    end

    test "bound to one conversation: the same, for that conversation" do
      caller = attach("caller")
      _a = conversation("work-antigravity", @a)

      reply = ask_warning(caller, %{"to" => "work-antigravity", "session" => n(@a)})

      assert reply =~
               ~r/work-antigravity's session \S+ is an Antigravity conversation: this is read/
    end
  end
end
