defmodule HubMcpRouted do
  @moduledoc """
  OpenCode and Antigravity share this router. OpenCode's plugin stamps the arguments before
  the MCP call (`tool.execute.before`); those keys stop here, before the tool sees them.

  `hub mcp --harness antigravity`: the MCP server Antigravity's CLI starts, one per `agy`
  process, which serves every conversation of that process (its chats, and the subagents they
  start). So a conversation is the session here, not the process: each tool call carries its
  conversation in `_meta` (`antigravity.google/conversation_id`), and the call goes out on that
  conversation's own hub connection (`HubMcp.serve/1`, one process per conversation, opened at
  its first call and closed after `idle_ms/0` with no call and none open; its next call opens
  it again). Its number is `antigravity:<id>`, from the
  call (`call`), keyed by the `agy` process and the conversation (`PID@START#<id>`); its name
  is the process's (`HubName`: `<folder>-antigravity`, or the pane's or HUB_NAME), one for
  every conversation. A subagent's conversation (its root differs from its id) is a number of
  its own under that name, and says its root (`session_root`).

  The process holds its name from the start: one connection of its own (`holder/1`), with no
  number, which sends nothing and takes nothing. Its only work is that the name exists while
  `agy` runs, so a request to it is stored for the conversations' `inbox` instead of refused
  ("nothing holds NAME now"), before any conversation has called the hub, and between the
  turns of an interactive `agy`. It attaches first: `--takeover` is its alone, and the
  conversations get the name's secret from it in memory. A hub that is down at the start
  breaks nothing (`initialize` and `tools/list` need no hub): it tries again every 2 s, and at
  once at each tool call.

  A call without a well-formed conversation id is refused: no connection serves every
  conversation's calls. None of these connections pushes (nothing shows a pushed event in
  Antigravity yet): what comes for a conversation waits for its `inbox`.

  Only under the CLI: started by anything but `agy` (the App's language server, an IDE), every
  tool call is refused with one line and nothing attaches. Not tried there, so not offered.
  """

  @conversation "antigravity.google/conversation_id"
  @root "antigravity.google/root_conversation_id"

  def main(socket, explicit, opts) do
    parent = self()
    spawn_link(HubCli.child(fn -> HubMcp.stdin_loop(parent) end))
    opts = Keyword.put(opts, :push, false)
    opts = if opts[:harness] == "opencode", do: Keyword.delete(opts, :listen), else: opts
    chain = HubProcs.chain()

    state =
      case host(opts[:harness], chain) do
        {:ok, agy} ->
          plan = explicit |> HubName.plan(:mcp, Keyword.put(opts, :chain, chain)) |> HubName.settle(socket)
          holder(%{socket: socket, plan: plan, opts: opts, agy: agy, convs: %{}, refused: nil, holder: nil, secret: nil,
                   waited: false, used: %{}, idle_ms: idle_ms(), holder_wait: 2_000})

        {:no, why} ->
          HubCli.warn(why)
          %{socket: socket, plan: %{name: nil}, opts: opts, agy: nil, convs: %{}, refused: why, holder: nil, secret: nil,
            waited: false, used: %{}, idle_ms: idle_ms(), holder_wait: 2_000}
      end

    sweep_later(state)
    loop(state)
  end

  # Antigravity says nothing when a conversation is over (no hook or MCP message for it; a
  # chat can be resumed, and `Stop` ends a turn, not the chat), so a conversation this server
  # sent no call for in this long loses its connection, and `agents` stops listing it as a
  # running session: a finished chat or subagent, or one waiting for its user. Its next call
  # opens it again under the same number; what came for it meanwhile waits for its `inbox`,
  # and the hook's mail line reaches it as before (it asks by number, with no connection).
  @idle_ms 10 * 60_000

  @doc false
  def idle_ms do
    case Integer.parse(System.get_env("HUB_ANTIGRAVITY_IDLE_MS") || "") do
      {ms, ""} when ms > 0 -> ms
      _ -> @idle_ms
    end
  end

  defp sweep_later(state), do: Process.send_after(self(), :sweep, min(max(div(state.idle_ms, 2), 50), 60_000))

  # Each conversation with no call sent for `idle_ms` is asked whether it holds an open call
  # (an `inbox` or `ask` that waits); one that holds none ends, one that does stays and its
  # time starts again (a long wait just over is not idleness). The router decides: the
  # conversation ends on `:end`, and `:stay` goes to one whose answer came too late, ahead of
  # any call sent to it later. All due conversations are asked at once, and the sweep waits at
  # most 500 ms for all the answers and then at most 2 s for all the ends, however many there are
  # (one stuck in a connect to a hub that does not answer would otherwise cost 500 ms each, and
  # tool calls queue behind the sweep).
  @doc false
  def sweep(state) do
    now = System.monotonic_time(:millisecond)
    due = for {number, pid} <- state.convs, now - Map.get(state.used, number, now) >= state.idle_ms, do: {number, pid}

    asked =
      Map.new(due, fn {number, pid} ->
        ref = Process.monitor(pid)
        send(pid, {:idle?, self(), ref})
        {ref, {number, pid}}
      end)

    {ended, ending, kept} = answers(asked, now + 500, [], %{}, [])
    ends(ending, System.monotonic_time(:millisecond) + 2_000)
    ended = ended ++ Enum.map(ending, fn {_ref, {number, _pid}} -> number end)
    at = System.monotonic_time(:millisecond)

    %{state | convs: Map.drop(state.convs, ended), used: Map.drop(state.used, ended)}
    |> Map.update!(:used, fn used -> Enum.reduce(kept, used, &Map.put(&2, &1, at)) end)
  end

  # The answers to the sweep's question, until all came or the deadline passed: the numbers that
  # ended already, those told to end (their monitor refs, to wait for their ends), and those that
  # stay. One that has not answered by the deadline is told to stay.
  defp answers(asked, _deadline, ended, ending, kept) when map_size(asked) == 0, do: {ended, ending, kept}

  defp answers(asked, deadline, ended, ending, kept) do
    receive do
      {ref, true} when is_map_key(asked, ref) ->
        {{number, pid}, asked} = Map.pop(asked, ref)
        send(pid, {:end, ref})
        answers(asked, deadline, ended, Map.put(ending, ref, {number, pid}), kept)

      {ref, false} when is_map_key(asked, ref) ->
        {{number, _pid}, asked} = Map.pop(asked, ref)
        Process.demonitor(ref, [:flush])
        answers(asked, deadline, ended, ending, [number | kept])

      {:DOWN, ref, _, _, _} when is_map_key(asked, ref) ->
        {{number, _pid}, asked} = Map.pop(asked, ref)
        answers(asked, deadline, [number | ended], ending, kept)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        late =
          for {ref, {number, pid}} <- asked do
            send(pid, {:stay, ref})
            Process.demonitor(ref, [:flush])
            number
          end

        {ended, ending, late ++ kept}
    end
  end

  # The ends of the conversations told to end, until all came or the deadline passed: no news
  # then, so their monitors go.
  defp ends(ending, _deadline) when map_size(ending) == 0, do: :ok

  defp ends(ending, deadline) do
    receive do
      {:DOWN, ref, _, _, _} when is_map_key(ending, ref) -> ends(Map.delete(ending, ref), deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        Enum.each(ending, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
    end
  end

  @doc """
  The attach keys of the process's own connection: no number, and the `agy` process as its
  agent (`session_agent` without a thread), whatever the name's source, so the hub can key it
  `PID@START` and find the name that process holds. With `listen` (the server was started
  with `--listen`): `"listen": true`, so the hub tells the Stop hook to say "call listen" only
  to conversations of an `agy` whose server offers it (one left running across a `--listen`
  setup has none). Without, no key.
  """
  def holder_keys(%{pid: pid, started: started}, listen \\ false) do
    keys = %{session_agent: %{"pid" => pid, "started" => started}, holder: true}
    if listen, do: Map.put(keys, :listen, true), else: keys
  end

  # The process's own connection: `HubMcp` on no stdin, never sent a tool line. The name's
  # first attach, so `--takeover` is its alone.
  defp holder(state) do
    parent = self()
    keys = holder_keys(state.agy, listen?(state))
    opts = state.opts |> Keyword.put(:number, keys) |> Keyword.put(:notify, parent)
    {pid, _} = spawn_monitor(HubCli.child(fn -> HubMcp.serve(HubMcp.init(state.socket, state.plan, opts)) end))
    # `--takeover` is the first start's: a process connection started again (it ended) must
    # not take the name from the conversations that hold it with the secret it handed on
    %{state | holder: pid, opts: Keyword.delete(state.opts, :takeover)}
  end

  # why a process connection ended, for the log: the exception's kind or the exit's, never
  # its state (a crash report would carry it)
  defp why_ended({%{__exception__: true} = e, _stack}), do: inspect(e.__struct__)
  defp why_ended(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp why_ended(_), do: "an exit"

  # at a tool call: a holder that is not attached tries at once; one that ended starts again
  defp poke(%{holder: nil} = state), do: holder(state)
  defp poke(%{holder: pid} = state), do: (send(pid, :poke); state)

  # A conversation attaches after the process connection's first attach, so the name is held
  # by the process (its secret handed on), never first by a conversation. Waited for once: a
  # hub that is down, or a name refused, costs the first call 2 s at most.
  defp await_held(%{secret: nil, waited: false} = state) do
    receive do
      {:held, _name, secret} -> %{state | secret: keep(secret, state.secret), waited: true}
    after
      2_000 -> %{state | waited: true}
    end
  end

  defp await_held(state), do: state

  # the secret the process connection holds, in a closure as `HubMcp` keeps it (a crash report
  # shows a fun, not the secret); a welcome without one keeps the one held
  defp keep(nil, held), do: held
  defp keep(secret, _held), do: fn -> secret end

  defp held(state, secret) do
    if is_binary(secret) and (state.secret == nil or state.secret.() != secret),
      do: Enum.each(state.convs, fn {_, pid} -> send(pid, {:secret, secret}) end)

    %{state | secret: keep(secret, state.secret)}
  end

  defp host("antigravity", chain), do: cli(chain)
  defp host("opencode", chain) do
    case HubName.agent(chain, :cli, []) do
      %{harness: "opencode"} = agent -> {:ok, Map.take(agent, [:pid, :started])}
      _ -> {:no, "Start the hub MCP server from OpenCode with the hub plugin installed. Nothing was sent."}
    end
  end

  @doc """
  The `agy` process this server runs under (`%{pid, started}`), or `{:no, why}`: the
  nearest process above it that is not a shell or launcher must be `agy`.
  """
  def cli({:ok, list}) do
    case Enum.find(list, fn {_, comm, _, _} -> not HubProcs.launcher?(comm) end) do
      {pid, "agy", started, _args} -> {:ok, %{pid: pid, started: started}}
      {pid, comm, _, _} -> {:no, refusal("this server runs under #{comm} (pid #{pid}), not under `agy`")}
      nil -> {:no, refusal("no program above this server, only shells and launchers")}
    end
  end

  def cli(_), do: {:no, refusal("this server's parent processes could not be listed (ps)")}

  defp refusal(why),
    do: "the hub supports the Antigravity CLI (`agy`) only for now: #{why}, so this server " <>
          "is attached to no hub, and this call was not sent."

  @doc """
  The attach keys of one conversation's number (`HubNumber.wire/1`'s, with `session_root`
  for a subagent's), or nil for an id the hub would not take.
  """
  def number(%{pid: pid, started: started}, id, root) do
    if id = HubNumber.antigravity_id(id) do
      root = HubNumber.antigravity_id(root)

      %{session: "antigravity:" <> id, session_from: "call",
        session_agent: %{"pid" => pid, "started" => started, "thread" => id},
        session_root: if(root && root != id, do: "antigravity:" <> root)}
      |> Map.reject(fn {_, v} -> is_nil(v) end)
    end
  end

  @doc "A tool call's conversation and its root, from its `_meta` (nil when absent)."
  def conversation(params) do
    case params do
      %{"_meta" => %{} = meta} -> {meta[@conversation], meta[@root]}
      _ -> {nil, nil}
    end
  end

  defp stdin_loop(parent) do
    case IO.read(:stdio, :line) do
      line when is_binary(line) -> send(parent, {:stdin, line}); stdin_loop(parent)
      _ -> send(parent, :eof)
    end
  end

  defp loop(state) do
    receive do
      {:stdin, line} -> loop(HubMcp.safely(String.trim(line), state, &line/2))
      :eof -> :erlang.halt(0, flush_timeout: 1_000)
      # the name and secret the process connection holds: the conversations attach with it,
      # also those started before it changed (refused with the old one after a `--takeover`)
      {:held, _name, secret} -> loop(held(%{state | holder_wait: 2_000}, secret))
      :sweep ->
        state = sweep(state)
        sweep_later(state)
        loop(state)
      # the process connection ended (it should not): started again by itself, after 2 s and
      # longer each time it ends again soon (at most a minute), or at the next tool call. It
      # must be there with no call: the hook's listen line depends on it (`"listen": true`)
      {:DOWN, _, :process, pid, reason} when pid == state.holder ->
        log("the process connection ended (#{why_ended(reason)}); it starts again in #{div(state.holder_wait, 1_000)} s")
        Process.send_after(self(), :holder, state.holder_wait)
        loop(%{state | holder: nil, holder_wait: min(state.holder_wait * 2, 60_000)})

      :holder -> loop(if(state.holder == nil and state.agy != nil, do: holder(state), else: state))
      # a conversation's process ended (it should not): its next call opens it again
      {:DOWN, _, :process, pid, _} ->
        gone = for {number, ^pid} <- state.convs, do: number
        loop(%{state | convs: Map.drop(state.convs, gone), used: Map.drop(state.used, gone)})
      _ -> loop(state)
    end
  end

  defp line("", state), do: state

  defp line(line, state) do
    case HubMcp.check(line) do
      {:error, reply} ->
        out(reply)
        state

      {:ok, %{"method" => "initialize", "id" => id} = m} ->
        respond(id, %{"protocolVersion" => HubMcp.protocol_version(m),
                      "capabilities" => %{"tools" => %{}}, "serverInfo" => %{"name" => "hub", "version" => "0.1.26"},
                      "instructions" => instructions(state)})
        state

      {:ok, %{"method" => "tools/list", "id" => id}} ->
        respond(id, %{"tools" => tools(state)})
        state

      {:ok, %{"method" => "ping", "id" => id}} ->
        respond(id, %{})
        state

      {:ok, %{"method" => "tools/call", "id" => id, "params" => %{} = p} = m} ->
        if state.opts[:harness] == "opencode", do: opencode_call(id, p, m, state), else: call(id, p, line, state)

      # a call given up: its conversation's process knows it (the others ignore the id)
      {:ok, %{"method" => "notifications/cancelled"}} ->
        Enum.each(state.convs, fn {_, pid} -> send(pid, {:stdin, line}) end)
        state

      {:ok, %{"method" => "tools/call", "id" => id}} ->
        out(HubMcp.invalid_call(id))
        state

      {:ok, %{"id" => id, "method" => _}} ->
        out(%{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => -32601, "message" => "Method not found"}})
        state

      _ ->
        state
    end
  end

  @doc """
  The tools this server offers: the hub's, and `listen` when the install listens (`--listen`,
  written by `hub setup --antigravity` together with `tools.listen.background: "always"` and
  a `timeoutSeconds` above the wait, so a `listen` runs as a background task and is not cut).
  """
  def tools(state), do: HubMcp.tools() ++ if(listen?(state), do: [listen_tool()], else: [])

  defp listen?(state), do: state.opts[:listen] == true

  @doc "The `listen` tool: no arguments; it returns only when something new came."
  def listen_tool do
    %{"name" => "listen",
      "description" =>
        "Wait in the background for the next new item for this conversation (a request, an answer, a " <>
          "withdrawn request, a line or a note) and return when one arrives; then read it with `inbox`. " <>
          "Call it when your work for now is done and nothing else is running, at most once at a time. " <>
          "It does not return on a timer. If it ends in an error, do not call it again on your own: " <>
          "you are told when to call it.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}}
  end

  @opencode_id ~r/\Ases_[A-Za-z0-9]{1,40}\z/
  defp opencode_id?(id), do: is_binary(id) and Regex.match?(@opencode_id, id)

  defp opencode_call(id, p, m, state) do
    args = p["arguments"]
    cond do
      state.refused -> result(id, state.refused); state
      p["name"] not in HubCli.tool_names() -> result(id, "unknown tool #{inspect_name(p["name"])}"); state
      not is_map(args) or not opencode_id?(args["_hub_session"]) or not opencode_id?(args["_hub_root"]) ->
        result(id, "Missing OpenCode session ID. Nothing was sent. Check the plugin with `hub doctor`. Ask your user to restore it with `hub setup --opencode` or finish removing the hub with `hub setup --remove-opencode`, then restart OpenCode.")
        state
      true ->
        session = args["_hub_session"]
        root = args["_hub_root"]
        keys = opencode_keys(state.agy, session)
        keys = if root == session, do: keys, else: Map.put(keys, :session_root, "opencode:" <> root)
        line = JSON.encode!(put_in(m, ["params", "arguments"], opencode_args(p["name"], args)))
        state |> poke() |> send_to(keys, line)
    end
  end

  # Some OpenCode models fill every optional field. Strip their placeholders before
  # client-side block lookups and feature checks. Zero is a real channel cursor.
  defp opencode_args(tool, args) do
    optional = case tool do
      "ask" -> ~w(session re replaces parent_call_id deadline_s wait_seconds)
      "tell" -> ~w(re quiet if_idle)
      "answer" -> ~w(also)
      "inbox" -> ~w(wait_seconds)
      "status" -> ~w(call_id overdue_minutes wait_seconds)
      "channel" -> ~w(last)
      _ -> []
    end

    Map.reject(args, fn
      {key, _} when key in ["_hub_session", "_hub_root"] -> true
      {"to", ""} when tool in ["ask", "tell"] -> true
      {"block", ""} when tool == "agents" -> true
      {"after", ""} when tool == "channel" -> true
      {key, value} -> value in [nil, "", 0, []] and key in optional
    end)
  end

  defp opencode_keys(agent, id) do
    %{session: "opencode:" <> id, session_from: "plugin",
      session_agent: %{"pid" => agent.pid, "started" => agent.started, "thread" => id}}
  end

  # One helper per plugin, one socket per participating root. Keep paused chats attached:
  # even after the MCP server sweeps an idle connection, a sibling is not the only chat.
  # The plugin replays the set on reconnect. No mail or agent text crosses this pipe.
  def opencode_listen(socket, explicit) do
    parent = self()
    spawn_link(HubCli.child(fn -> stdin_loop(parent) end))
    chain = HubProcs.chain()
    with {:ok, agent} <- host("opencode", chain),
         nil <- HubCli.socket_path_error(socket),
         false <- System.get_env("HUB_LISTEN") == "off" do
      plan = explicit |> HubName.plan(:mcp, chain: chain, harness: "opencode") |> HubName.settle(socket)
      send(self(), :starting)
      oc_loop(%{socket: socket, folder: File.cwd!(), agent: agent, plan: plan, chats: %{}})
    else
      _ -> :ok
    end
  end

  # No sockets and no repeated runtime starts while the folder is off. Exit when
  # it is enabled again so the plugin restores the current chats and idle states.
  defp oc_off(state) do
    for {_, chat} <- state.chats, do: :gen_tcp.close(chat.sock)
    IO.puts("off")
    Process.send_after(self(), :enabled, 2_000)
    oc_disabled(state.socket, state.folder)
  end

  defp oc_disabled(socket, folder) do
    receive do
      :eof -> :ok
      :enabled ->
        if ListenOff.why_off(socket, folder) do
          Process.send_after(self(), :enabled, 2_000)
          oc_disabled(socket, folder)
        end
      _ -> oc_disabled(socket, folder)
    end
  end

  defp oc_loop(state) do
    receive do
      :eof -> :ok
      check when check in [:starting, :check] ->
        if ListenOff.why_off(state.socket, state.folder) do
          oc_off(state)
        else
          # The plugin may have a wake from a previous helper that it has not submitted.
          if check == :starting, do: IO.puts("on")
          Process.send_after(self(), :check, 2_000)
          oc_loop(state)
        end
      {:stdin, line} ->
        with nil <- ListenOff.why_off(state.socket, state.folder),
             [cmd, id] when cmd in ~w(pause watch confirm drop) <- String.split(line),
             true <- opencode_id?(id) do
          oc_loop(oc_command(state, cmd, id))
        else
          _ -> oc_off(state)
        end
      {:tcp, sock, line} ->
        if ListenOff.why_off(state.socket, state.folder) do
          oc_off(state)
        else
          oc_reply(state, sock, JSON.decode!(line))
        end
      {:tcp_closed, _} -> :ok
      {:tcp_error, _, _} -> :ok
    end
  end

  defp oc_reply(state, sock, msg) do
    case Enum.find(state.chats, fn {_id, chat} -> chat.sock == sock end) do
      nil -> oc_loop(state)
      {id, %{ref: ref}} ->
        # A pause can cross a committed wake. The plugin defers it until idle.
        # A stale hint, by contrast, has taken nothing and can be ignored.
        cond do
          msg["is_error"] -> :ok
          msg["woke"] -> IO.puts("wake " <> id); oc_loop(oc_command(state, "pause", id))
          msg["ready"] && msg["ref"] == ref -> IO.puts("ready " <> id); oc_loop(put_in(state.chats[id].ref, nil))
          true -> oc_loop(state)
        end
    end
  end

  defp oc_command(state, "drop", id) do
    {chat, chats} = Map.pop(state.chats, id)
    if chat, do: :gen_tcp.close(chat.sock)
    %{state | chats: chats}
  end

  defp oc_command(state, cmd, id) do
    chat = Map.get_lazy(state.chats, id, fn ->
      sock = HubCli.connect!(state.socket)
      attach = %{harness: "opencode", role: "listener", quiet: true, number: opencode_keys(state.agent, id)}
      case HubCli.attach_plan(sock, state.socket, state.plan, attach) do
        {:ok, _, _} -> :inet.setopts(sock, active: true)
        {:error, _} -> System.halt(1)
      end
      %{sock: sock, ref: nil}
    end)

    if chat.ref, do: HubCli.send_line(chat.sock, %{type: "unwait", ref: chat.ref})
    ref = unless cmd == "pause" do
      ref = Integer.to_string(System.unique_integer([:positive]))
      :ok = HubCli.send_line(chat.sock, %{type: "tool", name: "listen", ref: ref, args: %{confirm: cmd == "confirm"}})
      ref
    end
    put_in(state.chats[id], %{chat | ref: ref})
  end

  # Older plugins ask only for an opaque mark to leave a turn-end reminder.
  def opencode_mail(socket, id) do
    with true <- opencode_id?(id),
         nil <- HubCli.socket_path_error(socket),
         nil <- HubCli.trust_error(socket),
         nil <- ListenOff.why_off(socket, File.cwd!()),
         %{"new" => true, "mark" => mark} <- AntigravityHook.mail(socket, "opencode:" <> id, nil, nil),
         true <- is_binary(mark) and Regex.match?(~r/\A[0-9a-f]{16}\z/, mark) do
      IO.puts(mark)
    else
      _ -> :ok
    end
  end

  defp call(id, p, line, state) do
    {conversation, root} = conversation(p)

    cond do
      p["name"] == "listen" and not listen?(state) -> result(id, "unknown tool listen"); state
      # a subagent's work ends with its result to the parent: nothing for it to wait for
      p["name"] == "listen" and child?(conversation, root) ->
        result(id, "listen is for a conversation of its own, not a subagent's; nothing was sent.")
        state
      p["name"] not in ["listen" | HubCli.tool_names()] -> result(id, "unknown tool #{inspect_name(p["name"])}"); state
      state.refused -> result(id, state.refused); state
      number = number(state.agy, conversation, root) -> state |> poke() |> send_to(number, line)
      true ->
        result(id, "this call carries no Antigravity conversation id (`_meta` \"#{@conversation}\"), " <>
                     "so the hub cannot tell whose it is; it was not sent.")
        state
    end
  end

  defp child?(conversation, root) do
    with id when is_binary(id) <- HubNumber.antigravity_id(conversation),
         root when is_binary(root) <- HubNumber.antigravity_id(root),
         do: root != id,
         else: (_ -> false)
  end

  defp inspect_name(name) when is_binary(name), do: name
  defp inspect_name(name), do: inspect(name)

  # the conversation's process, started at its first call
  defp send_to(state, %{session: number} = keys, line) do
    {pid, state} =
      case state.convs do
        %{^number => pid} ->
          {pid, state}

        _ ->
          # the process connection said the name the hub chose (the same for every
          # conversation) and took it over if asked: a conversation would lock it out with a
          # secret it never reads. It attaches with the secret the process connection holds.
          state = await_held(state)
          opts = state.opts |> Keyword.put(:number, keys) |> Keyword.put(:quiet, true) |> Keyword.delete(:takeover)
          opts = if state.secret, do: Keyword.put(opts, :secret, state.secret.()), else: opts
          {pid, _} = spawn_monitor(HubCli.child(fn -> HubMcp.serve(HubMcp.init(state.socket, state.plan, opts)) end))
          {pid, put_in(state.convs[number], pid)}
      end

    send(pid, {:stdin, line})
    put_in(state.used[number], System.monotonic_time(:millisecond))
  end

  defp instructions(%{refused: why}) when is_binary(why), do: why

  defp instructions(state) do
    HubMcp.instructions(state.plan.name, false) <> HubMcp.plan_text(state.plan) <>
      " Each conversation (and each subagent's) is a session of its own on the hub: what you ask " <>
      "is answered to this conversation, and `inbox` lists what came for it and for your name." <>
      if(listen?(state),
        do: " Listening is on: when your work for now is done and nothing else runs, call `listen` " <>
              "once; it waits in the background and returns when something new arrives for you.",
        else: "")
  end

  defp result(id, text), do: respond(id, %{"content" => [%{"type" => "text", "text" => text}], "isError" => true})
  defp respond(id, result), do: out(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
  defp out(map), do: HubMcp.out(map)
  defp log(msg), do: IO.write(:stderr, "[hub-mcp] " <> HubCli.terminal(msg) <> "\n")
end

defmodule AgyTerminal do
  @moduledoc false
  # A CLI command typed in an `agy` agent's terminal without --as. ps shows no process above
  # that terminal (the probe of 2026-12-07), so neither a folder nor a pane names it, and a
  # HUB_NAME there is whoever started `agy`'s. The hub knows which name the conversation's
  # `agy` holds (its MCP server's: `session_name`), so the command attaches as that name, with
  # its secret from this user's store, and with the conversation's number (`env`, as before).
  # Only with the conversation's variable and no agent above (`HubNumber`'s own test); a
  # command with an agent above names itself as before (`HubName`: `agy` there names it from
  # its folder, the name its MCP server has too).
  #
  # When the hub knows no name, or this user has no secret for it, the command goes on as it
  # did, with one line saying why. A hub that does not answer the question or cannot be
  # reached, or a socket the attach would refuse anyway: as before, saying nothing (the attach
  # then says what is wrong).
  #
  # The hub's answer chooses which of this user's secrets the command sends, and only to that
  # same socket, after the same trust check as the attach: a program that could answer in the
  # hub's place runs as this user, and reads those files anyway. Source `session` arms no
  # listener (`HubArm`), as a typed command's name does not.

  @doc "The name to use: `explicit` itself, or `{name, \"session\"}` from the hub."
  def explicit(_socket, {_name, "as"} = explicit), do: explicit

  def explicit(socket, explicit) do
    with number when is_binary(number) <- HubNumber.antigravity_env(),
         true <- HubNumber.agentless?() do
      case ask(socket, number) do
        {:ok, name} when is_binary(name) ->
          cond do
            not Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, name) ->
              HubCli.warn("the hub gave no valid name for this agy conversation; #{fallback(explicit)}")
              explicit

            HubCli.read_secret(socket, name) ->
              {name, "session"}

            true ->
              HubCli.warn("this agy conversation's hub name is #{name}, but its secret is not in this " <>
                            "user's store; #{fallback(explicit)}")
              explicit
          end

        {:ok, nil} ->
          HubCli.warn("the hub knows no name for this agy conversation yet (its hub server has not " <>
                        "connected for it); #{fallback(explicit)}")
          explicit

        _ ->
          explicit
      end
    else
      _ -> explicit
    end
  end

  defp fallback({name, "env"}), do: "using HUB_NAME (#{name})"
  defp fallback(_), do: "naming this command as without agy"

  # One question on a connection of its own, 2 s at most each way (a local socket): `:no` for
  # anything but the hub's answer. Read-only; `hub doctor` asks it too (`HubDoctor.caller_name/5`).
  @doc false
  def ask(socket, number) do
    with nil <- HubCli.socket_path_error(socket),
         {:ok, sock} <- :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false], 2_000) do
      try do
        with nil <- HubCli.trust_error(socket),
             :ok <- HubCli.send_line(sock, %{"type" => "session_name", "session" => number}),
             {:ok, %{"type" => "session_name", "name" => name}} when is_binary(name) or is_nil(name) <-
               HubCli.recv(sock, 2_000) do
          {:ok, name}
        else
          _ -> :no
        end
      after
        :gen_tcp.close(sock)
      end
    else
      _ -> :no
    end
  end
end

defmodule AntigravityHook do
  @moduledoc false
  # `hub antigravity-hook`: Antigravity's PreInvocation and Stop hook (the named hook `hub` in
  # ~/.gemini/config/hooks.json, `hub setup --antigravity`). An idle Antigravity conversation
  # is woken from outside only while it waits in the hub's `listen` (with `--listen`, below);
  # otherwise the hub's mail is read when the conversation next calls a hub tool. This hook
  # makes the next model call, or the end of a turn, say that there is some, once per
  # arrival, and with `--listen` tells a turn that ends to call `listen`.
  #
  # It reads the hook's JSON on stdin and keeps only `hookEventName`, `conversationId`,
  # `rootConversationId`, Stop's `fullyIdle`, `continuationActive` and `terminationReason`, and
  # the agent's folder (`cwd`, else the first of `workspacePaths`) for `hub listen off`
  # (nothing else is read or logged: not the user's input, not the transcript). It asks the hub one question on a fresh connection, without attaching (the
  # hub's `mail`): whether the conversation's number `antigravity:<id>` has something it has
  # not read, a yes or no and an opaque mark that changes when the unread set does. When yes
  # and the mark is not the one it last reminded this conversation of, it answers with one
  # fixed line and records the mark: PreInvocation injects it as a system message, Stop
  # continues the turn with it as the reason. The line never holds a peer's text, a sender or
  # a count. An agent that ignores the line is not reminded again until the mark changes, so
  # a Stop hook never loops; nor does Stop continue a turn a Stop hook already continued
  # (`continuationActive`), one with background work still running (`fullyIdle` false), or
  # one that did not end normally (`terminationReason` other than NO_TOOL_CALL: the user
  # cancelled, an error, a limit).
  #
  # A child conversation (its root is another) asks for its own number as a child: the hub
  # counts only what is bound to it. The last mark per conversation is a small file under
  # `hub/antigravity/` next to the socket (0600, written by an exclusive temp file and a
  # rename, in a directory checked like the names directory); files older than a week go.
  #
  # A conversation that never called a hub tool has no connection, so the hub knows nothing
  # of its number; but the MCP server of its `agy` process holds the name from its start. So
  # a top-level conversation's question also states that process (`agy/1`: the hook's parent,
  # found by `ps -p` on its own ancestors), and the hub counts a request to the name that
  # process holds that no conversation has taken yet. A child never states it. Without `ps`
  # the question is the number's alone.
  #
  # Listening (`--listen`, which `hub setup --antigravity --listen` writes into the hook's
  # command; the MCP server then offers `listen`, run as a background task): a Stop says to
  # call `listen` after the work for this turn is done, including any work from new mail.
  # The Stop after that reminder cannot say it again. Only when the turn ended as
  # a turn does (`terminationReason` NO_TOOL_CALL or none), not continued by a Stop hook
  # already (`continuationActive`; the probe of 2026-12-08 saw it false at the end of a turn a
  # background return started), in a conversation that is not a subagent's, when the hub's
  # `mail` reply says no `listen` of it waits (`listening` false: a hub without `listen` sends
  # no key, and one that did not answer none), and not turned off for the agent's folder or
  # the process (`ListenOff`: `hub listen off`, HUB_LISTEN=off; a list that cannot be trusted
  # turns it off too). Not `fullyIdle`: it is false for any background work, the person's own
  # timer or command too. So the line comes once per idle period: the turn it continues ends
  # with `continuationActive` set, or with a `listen` waiting.
  #
  # It never approves anything: it is registered for no tool event and answers no
  # `decision` but Stop's "continue". It waits at most 1 s for its input, 0.7 s for `ps` and
  # 2 s for the hub, and is silent when the hub is down or anything else fails: it prints one
  # JSON object (`{}` when it has nothing to say) and exits 0. The mark is recorded just
  # before the line is printed: a hook stopped between the two loses that one reminder.

  @budget_ms 2_000
  @read_ms 1_000
  # finding its `agy` (`agy/1`): at most this long, and this many steps up
  @ps_ms 700
  @steps 6
  @max_input 16_777_216
  @mark ~r/\A[0-9a-f]{16}\z/
  @keep_s 7 * 24 * 3600
  @line "You have hub mail: call the hub's inbox tool."
  # fixed: no data from the hub or the conversation in it
  @listen_line "Hub listening is on for this conversation: call the hub's listen tool now. " <>
                 "It waits in the background and returns when something new arrives for you; " <>
                 "then read it with the hub's inbox tool."

  def run(socket, listen? \\ false) do
    # a task that fails is a message, not this process's end
    Process.flag(:trap_exit, true)
    # one printer: the first object it is given is the only output, then the VM halts
    printer =
      spawn(fn ->
        receive do
          {:print, out} ->
            # raises when Antigravity has closed the pipe already: the VM halts all the same
            try do
              IO.write(JSON.encode!(out) <> "\n")
            catch
              _, _ -> :ok
            end

            System.halt(0)
        end
      end)

    # a last guard past every bound below (stdin 1 s, the hub 2 s): Antigravity stops a hook
    # at its own timeout (5 s)
    spawn(fn ->
      Process.sleep(@read_ms + @ps_ms + @budget_ms + 500)
      send(printer, {:print, %{}})
      # past the printer too: no hook process stays
      Process.sleep(500)
      :erlang.halt(0, flush: false)
    end)

    out =
      try do
        respond(socket, read_input(), &agy/0, listen: listen?)
      catch
        _, _ -> %{}
      end

    send(printer, {:print, out})
    Process.sleep(:infinity)
  end

  def line, do: @line
  def listen_line, do: @listen_line

  @doc """
  What the hook prints for `input` (the hook's JSON), asking the hub at `socket`: a map,
  empty when it has nothing to say. `listen: true`: this install listens (`--listen`).
  """
  def respond(socket, input, agy \\ &agy/0, opts \\ []) do
    with {:ok, event} <- event(input),
         {:ok, id} <- id(input["conversationId"]),
         mail? = go_on?(event, input),
         root = root(input["rootConversationId"], id),
         true <- mail? or listen_stop?(event, input, root, opts),
         # the hub's own socket only, as every other question to it (`HubCli.trust_error/1`)
         nil <- HubCli.trust_error(socket) do
      # a child is told only of what is bound to it: its process's name does not count
      agent = if(is_nil(root), do: agy.())
      reply = mail(socket, number(id), root && number(root), agent)
      listen = listen?(socket, event, input, root, reply, opts)
      reminder = mail? && remind(socket, event, id, reply)

      cond do
        reminder && listen ->
          %{reminder | "reason" => @line <> " When your work for now is done and nothing else is running, call the hub's listen tool once as your last step."}
        reminder -> reminder
        listen -> %{"decision" => "continue", "reason" => @listen_line}
        true -> %{}
      end
    else
      _ -> %{}
    end
  end

  # the mail line, once per mark: nil when there is nothing new to remind of
  defp remind(socket, event, id, reply) do
    with {:ok, mark} <- mark(reply),
         dir = dir(socket),
         true <- last(dir, id) != mark,
         :ok <- remember(dir, id, mark) do
      say(event)
    else
      _ -> nil
    end
  end

  # the hub's `mail` reply with something unread: {:ok, mark}
  defp mark(%{"type" => "mail", "new" => true, "mark" => mark}) when is_binary(mark) do
    if Regex.match?(@mark, mark), do: {:ok, mark}, else: :none
  end

  defp mark(_reply), do: :none

  # A Stop that may say to call `listen`, before the hub is asked: listening, a top-level
  # conversation, a turn that ended as a turn does and was not continued by a Stop hook already.
  # Not `fullyIdle`: it is false for any background work (the person's own timer or command
  # too), so it cannot tell a waiting `listen`; the hub's `listening` does.
  defp listen_stop?("Stop", input, nil = _root, opts) do
    opts[:listen] == true and input["continuationActive"] != true and
      input["terminationReason"] in [nil, "", "NO_TOOL_CALL"]
  end

  defp listen_stop?(_event, _input, _root, _opts), do: false

  # Whether a Stop says to call `listen` (the moduledoc's conditions): the hub says no `listen`
  # of this conversation waits (`listening` false; a hub without listen sends no key, and one
  # that did not answer none: a `listen` then would only fail), and not turned off here
  defp listen?(socket, event, input, root, reply, opts) do
    listen_stop?(event, input, root, opts) and match?(%{"listening" => false}, reply) and
      listen_on?(socket, folder(input))
  end

  defp listen_on?(socket, folder) do
    case folder do
      nil -> System.get_env("HUB_LISTEN") != "off" and ListenOff.read(socket) == {:ok, []}
      folder -> ListenOff.why_off(socket, folder) == nil
    end
  end

  # the agent's folder: `cwd`, else the first workspace (empty when it has none)
  defp folder(input) do
    Enum.find([input["cwd"] | List.wrap(input["workspacePaths"])], fn f ->
      is_binary(f) and f != "" and Path.type(f) == :absolute
    end)
  end

  def dir(socket), do: Path.join([Path.dirname(socket), "hub", "antigravity"])

  defp event(%{"hookEventName" => e}) when e in ["PreInvocation", "Stop"], do: {:ok, e}
  defp event(_), do: :skip

  defp id(id) do
    case HubNumber.antigravity_id(id) do
      nil -> :skip
      id -> {:ok, id}
    end
  end

  # a root that is not a conversation id, or this one: a conversation of its own
  defp root(root, id) do
    case id(root) do
      {:ok, ^id} -> nil
      {:ok, root} -> root
      _ -> nil
    end
  end

  defp number(id), do: "antigravity:" <> id

  # Stop: only a turn that ended as a turn does, with nothing running and not continued by a
  # Stop hook already
  defp go_on?("Stop", input) do
    input["continuationActive"] != true and input["fullyIdle"] != false and
      input["terminationReason"] in [nil, "", "NO_TOOL_CALL"]
  end

  defp go_on?(_, _input), do: true

  defp say("PreInvocation"), do: %{"injectSteps" => [%{"systemMessage" => %{"systemMessage" => @line}}]}
  defp say("Stop"), do: %{"decision" => "continue", "reason" => @line}

  # the hub's `mail` reply (a map), or nil when it failed
  def mail(socket, number, root, agent) do
    task =
      Task.async(fn ->
        with {:ok, sock} <- :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false], @budget_ms) do
          try do
            msg =
              Map.reject(%{"type" => "mail", "session" => number, "root" => root, "agent" => agent},
                fn {_, v} -> is_nil(v) end)

            with :ok <- HubCli.send_line(sock, msg),
                 {:ok, line} <- :gen_tcp.recv(sock, 0, @budget_ms),
                 {:ok, %{"type" => "mail"} = reply} <- JSON.decode(line) do
              reply
            else
              _ -> nil
            end
          after
            :gen_tcp.close(sock)
          end
        end
      end)

    case Task.yield(task, @budget_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, %{} = reply} -> reply
      _ -> nil
    end
  end

  @doc """
  The `agy` process above process `pid` (this hook's own by default): `%{"pid", "started"}`,
  `started` as `ps -o lstart` gives it in the C locale and UTC with single spaces (as the MCP
  server's `session_agent` has it), or nil when there is none within #{@steps} steps, `ps`
  fails, or it takes longer than #{@ps_ms} ms. Antigravity runs a hook through `sh -c`, so a
  shell or two may sit between. `ps -p` on its own ancestors only, one at a time.
  """
  def agy(pid \\ String.to_integer(System.pid())) do
    task =
      Task.async(fn ->
        with {:ok, ppid, _, _} <- proc(pid), do: up(ppid, @steps)
      end)

    case Task.yield(task, @ps_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, %{} = agy} -> agy
      _ -> nil
    end
  end

  # process `pid` if it is agy, else the first agy above it: one `ps` per step
  defp up(_pid, 0), do: nil
  defp up(pid, _steps) when pid <= 1, do: nil

  defp up(pid, steps) do
    case proc(pid) do
      {:ok, _, started, "agy"} -> %{"pid" => pid, "started" => started}
      {:ok, ppid, _, _} -> up(ppid, steps - 1)
      _ -> nil
    end
  end

  # process `pid`: its parent, its start and its command's name
  defp proc(pid) do
    case System.cmd(HubProcs.ps(), ["-o", "ppid=,lstart=,comm=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}, {"TZ", "UTC"}], stderr_to_stdout: true) do
      {out, 0} ->
        case String.split(String.trim(out), ~r/\s+/, parts: 7) do
          [ppid, w, mon, day, time, year, comm] ->
            case Integer.parse(ppid) do
              {ppid, ""} ->
                {:ok, ppid, Enum.join([w, mon, day, time, year], " "),
                 comm |> String.trim() |> Path.basename() |> String.trim_leading("-")}

              _ ->
                :error
            end

          _ ->
            :error
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  @doc "The mark this hook last reminded conversation `id` of, or nil."
  def last(dir, id) do
    case CodexHook.get(Path.join(dir, id)) do
      %{"version" => 1, "mark" => mark} when is_binary(mark) -> mark
      _ -> nil
    end
  end

  defp remember(dir, id, mark) do
    with nil <- HubCli.hub_dir_error(dir),
         :ok <- CodexHook.put(Path.join(dir, id), JSON.encode!(%{"version" => 1, "mark" => mark})) do
      prune(dir, id)
      :ok
    end
  end

  # marks of conversations not reminded for a week, and temp files a halted hook left behind;
  # a random 200 of them when there are more (`HubCli.some/2`)
  defp prune(dir, keep) do
    now = System.os_time(:second)

    with {:ok, names} <- File.ls(dir) do
      for name <- HubCli.some(names, 200), name != keep do
        path = Path.join(dir, name)

        with {:ok, %File.Stat{type: :regular, mtime: mtime}} <- File.lstat(path, time: :posix) do
          old = now - mtime

          cond do
            String.contains?(name, "~") and old > 60 -> File.rm(path)
            HubNumber.antigravity_id(name) == name and old > @keep_s -> File.rm(path)
            true -> :ok
          end
        end
      end
    end

    :ok
  end

  # The keys it uses of the hook's JSON on stdin, read and decoded within 1 s; no more than
  # one character past the cap is read.
  defp read_input do
    task =
      Task.async(fn ->
        with text when is_binary(text) and byte_size(text) <= @max_input <- IO.read(:stdio, @max_input + 1),
             {:ok, %{} = input} <- JSON.decode(text) do
          # the folder keys too: without them `hub listen off` for one folder was off everywhere
          Map.take(input, ~w(hookEventName conversationId rootConversationId continuationActive fullyIdle terminationReason
                             cwd workspacePaths))
        else
          _ -> %{}
        end
      end)

    case Task.yield(task, @read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, %{} = input} -> input
      _ -> %{}
    end
  end
end
