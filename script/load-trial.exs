# The stand-ins, the load and the checks of script/load-trial.sh, which starts the hub, restarts
# it and calls this. By itself it does nothing useful:
#
#   elixir script/load-trial.exs --dir DIR --socket SOCK --db FILE --hub CLI --sessions N \
#     --rate R --time S --seed N [--no-expire] [--eager]
#
# Every stand-in speaks the hub's socket protocol (JSON lines) as the shipped clients do; none
# is an agent and none runs one. A session is one of four kinds:
#
#   push    one connection that takes pushed events and confirms each
#   wait    one connection that waits in its foreground inbox, and again 0.1 to 0.5 s after each
#   hook    an MCP connection that waits in the foreground now and then, and a hook listener
#           beside it under the same session number: it ends with what it took, the session has a
#           turn of 0.5 to 3 s, and a new one starts
#   two     as hook, but two such sessions, each with its own number, share one name
#
# What each stand-in sent and saw is kept in memory with its time. At the end LoadTrial.Check
# holds that against the ledger. The last line runs it; test/script/load_trial_test.exs compiles
# the file without it.

defmodule LoadTrial.Log do
  @moduledoc false
  # what the stand-ins did and saw: {kind, key, map}, written by all of them

  def start do
    :ets.new(__MODULE__, [:named_table, :public, :ordered_set, write_concurrency: true])
    :ok
  end

  def now, do: System.system_time(:millisecond)

  def add(kind, map) do
    key = :erlang.unique_integer([:monotonic, :positive])
    :ets.insert(__MODULE__, {{kind, key}, map})
    key
  end

  def change(kind, key, changes) do
    [{_, map}] = :ets.lookup(__MODULE__, {kind, key})
    :ets.insert(__MODULE__, {{kind, key}, Map.merge(map, changes)})
  end

  def get(kind, key) do
    [{_, map}] = :ets.lookup(__MODULE__, {kind, key})
    Map.put(map, :key, key)
  end

  def all(kind),
    do:
      __MODULE__
      |> :ets.match_object({{kind, :_}, :_})
      |> Enum.map(fn {{_, key}, map} -> Map.put(map, :key, key) end)
end

defmodule LoadTrial.Wire do
  @moduledoc false
  @push_kinds ~w(request answer cancelled note undelivered line held not_running)

  # connects and attaches; {:ok, sock} or {:error, why}. A name's secret comes with its first
  # attach and is kept for the later ones, as the clients keep it.
  def attach(socket, session, more) do
    opts = [:binary, packet: :line, active: false, buffer: 1_048_576]

    with {:ok, sock} <- :gen_tcp.connect({:local, socket}, 0, opts, 5_000) do
      msg =
        %{
          "type" => "attach",
          "name" => session.name,
          "harness" => session.harness,
          "push" => false,
          "register" => true,
          "takeover" => false,
          "session" => session.number,
          "session_from" => "hook"
        }
        |> Map.merge(if s = secret(session.name), do: %{"secret" => s}, else: %{})
        |> Map.merge(
          if more["push"], do: %{"push_kinds" => @push_kinds, "ack" => true}, else: %{}
        )
        |> Map.merge(more)

      with :ok <- send_line(sock, msg),
           {:ok, line} <- :gen_tcp.recv(sock, 0, 60_000),
           %{"type" => "welcome"} = welcome <- JSON.decode!(line) do
        if s = welcome["secret"], do: :persistent_term.put({__MODULE__, session.name}, s)
        {:ok, sock}
      else
        %{"type" => "rejected", "reason" => why} -> close(sock, {:rejected, why})
        {:error, why} -> close(sock, why)
        other -> close(sock, other)
      end
    end
  end

  defp secret(name), do: :persistent_term.get({__MODULE__, name}, nil)

  defp close(sock, why) do
    :gen_tcp.close(sock)
    {:error, why}
  end

  def send_line(sock, map), do: :gen_tcp.send(sock, [JSON.encode!(map), "\n"])

  def tool(sock, ref, name, args, more \\ %{}),
    do:
      send_line(
        sock,
        Map.merge(%{"type" => "tool", "ref" => ref, "name" => name, "args" => args}, more)
      )

  # The items of an inbox text, each as %{item, call_id, text, relisted, status}. An open request
  # the session has already comes again beside what is new: marked so in a listener's batch
  # (it says since when it waits), and in a foreground one, or beside a new note, to be known by its status.
  def items(text, via) do
    case JSON.decode(text) do
      {:ok, %{} = box} -> box_items(box, via)
      _ -> []
    end
  end

  defp box_items(box, via) do
    requests =
      for r <- box["requests"] || [] do
        notes =
          for n <- r["notes"] || [], n["new"] == true, do: item("note", r["call_id"], n["text"])

        noted? = Enum.any?(r["notes"] || [], &(&1["new"] == true))

        relisted =
          r["delivered_before"] == true or
            (r["status"] == "delivered" and (via == "front" or noted?))

        [
          Map.merge(item("request", r["call_id"], r["request"]), %{
            relisted: relisted,
            status: r["status"]
          })
          | notes
        ]
      end

    others =
      for {key, name, text} <- [
            {"answers", "answer", "answer"},
            {"cancelled", "cancelled", "reason"},
            {"lines", "line", "text"},
            {"undelivered", "undelivered", nil},
            {"not_running", "not_running", nil},
            {"held", "held", nil}
          ],
          x <- box[key] || [],
          do: Map.put(item(name, x["call_id"], text && x[text]), :status, x["status"])

    List.flatten(requests) ++ others
  end

  # a pushed event as an item
  def event(%{"meta" => meta, "content" => text}) do
    {id, ""} = Integer.parse(meta["call_id"])
    Map.put(item(meta["kind"], id, text), :status, meta["status"])
  end

  def item(name, id, text),
    do: %{item: name, call_id: id, text: text, relisted: false, status: nil}
end

defmodule LoadTrial.Session do
  @moduledoc false
  # One stand-in session: its MCP connection (tools, pushed events, foreground waits) and what
  # its "agent" does with what comes. It reconnects 2 s after a loss, as the MCP server does:
  # an ask that waits waits on, an answer not confirmed goes again, and of anything else sent and
  # not confirmed it is not known whether the hub has it.
  use GenServer
  alias LoadTrial.{Log, Wire}

  @reconnect_ms 2_000

  def start(session, socket), do: GenServer.start(__MODULE__, {session, socket})
  def send_now(pid, key, what), do: GenServer.cast(pid, {:send, key, what})
  # what the session's hook listener took
  def took(pid, items), do: GenServer.cast(pid, {:took, items})

  @impl true
  def init({session, socket}) do
    st = %{
      s: session,
      socket: socket,
      sock: nil,
      next: 1,
      pending: %{},
      # answers to send once the hub is back, and asks to wait on again
      outbox: [],
      kept: [],
      # the requests this session's agent has taken up
      handled: MapSet.new()
    }

    case connect(st) do
      %{sock: nil} -> {:stop, :no_hub}
      st -> {:ok, st}
    end
  end

  defp connect(st) do
    more = %{"role" => "mcp"}
    more = if st.s.kind == "push", do: Map.put(more, "push", true), else: more

    case Wire.attach(st.socket, st.s, more) do
      {:ok, sock} ->
        :inet.setopts(sock, active: true)
        Log.add(:attached, %{at: Log.now(), session: st.s.id, via: "mcp"})
        %{st | sock: sock} |> resend() |> wait_soon()

      {:error, why} ->
        if match?({:rejected, _}, why),
          do:
            Log.add(:rejected, %{at: Log.now(), session: st.s.id, via: "mcp", why: inspect(why)})

        Process.send_after(self(), :connect, @reconnect_ms)
        %{st | sock: nil}
    end
  end

  defp resend(st) do
    {outbox, kept} = {st.outbox, st.kept}
    st = %{st | outbox: [], kept: []}
    st = Enum.reduce(outbox, st, &answer(&2, &1))

    Enum.reduce(kept, st, fn {key, id, until}, st ->
      left = div(until - Log.now(), 1_000)

      if left >= 1,
        do:
          tool(
            st,
            "await",
            %{"call_id" => id, "wait_seconds" => left},
            {:await, key, id, until},
            %{
              "ack" => true,
              "ends_on" => ["held"]
            }
          ),
        else: st
    end)
  end

  # when this session next waits in the foreground
  defp wait_soon(%{s: %{kind: "push"}} = st), do: st

  # an agent's next tool call comes a moment after the last one's result (eager: at once)
  defp wait_soon(%{s: %{kind: "wait", eager: true}} = st), do: inbox_wait(st, 600, %{})

  defp wait_soon(%{s: %{kind: "wait"}} = st) do
    Process.send_after(self(), {:wait, st.sock}, 100 + :rand.uniform(400))
    st
  end

  defp wait_soon(st) do
    Process.send_after(self(), {:wait, st.sock}, 1_000 + :rand.uniform(4_000))
    st
  end

  defp inbox_wait(st, seconds, more),
    do: tool(st, "inbox", %{"wait_seconds" => seconds}, :inbox, Map.put(more, "ack", true))

  defp tool(st, name, args, what, more \\ %{}) do
    ref = "m#{st.next}"
    # a write that fails is a connection that ended: its tcp_closed settles what is pending
    Wire.tool(st.sock, ref, name, args, more)
    %{st | next: st.next + 1, pending: Map.put(st.pending, ref, what)}
  end

  @impl true
  def handle_cast({:took, items}, st), do: {:noreply, act(st, items)}

  # the client says at once that nothing was sent; the agent tries again in a few seconds
  def handle_cast({:send, key, what}, %{sock: nil} = st) do
    Log.change(:sent, key, %{state: :not_sent})
    Process.send_after(self(), {:send, key, what}, 1_000 + :rand.uniform(2_000))
    {:noreply, st}
  end

  def handle_cast({:send, key, what}, st) do
    Log.change(:sent, key, %{at: Log.now()})

    st =
      case what do
        {:ask, to, body, deadline, 0} ->
          tool(st, "ask", ask_args(to, body, deadline), {:ask, key})

        {:ask, to, body, deadline, wait} ->
          args = Map.put(ask_args(to, body, deadline), "wait_seconds", wait)
          until = Log.now() + wait * 1_000

          tool(st, "ask", args, {:ask_wait, key, nil, until}, %{
            "ack" => true,
            "ends_on" => ["held"]
          })

        {:line, to, body} ->
          tool(st, "say", %{"to" => to, "text" => body}, {:plain, key})

        {:note, id, text} ->
          tool(st, "note", %{"call_id" => id, "text" => text}, {:plain, key})

        {:cancel, id} ->
          tool(st, "cancel", %{"call_id" => id}, {:plain, key})
      end

    {:noreply, st}
  end

  defp ask_args(to, body, nil), do: %{"to" => to, "request" => body}
  defp ask_args(to, body, s), do: %{"to" => to, "request" => body, "deadline_s" => s}

  @impl true
  def handle_info(:connect, st), do: {:noreply, connect(st)}

  def handle_info({:wait, sock}, %{sock: sock} = st) when sock != nil,
    do:
      {:noreply,
       if(st.s.kind == "wait",
         do: inbox_wait(st, 600, %{}),
         else: inbox_wait(st, 2 + :rand.uniform(6), %{"front" => true})
       )}

  def handle_info({:wait, _old}, st), do: {:noreply, st}

  def handle_info({:send, key, what}, st), do: handle_cast({:send, key, what}, st)

  def handle_info({:answer, id, text}, st) do
    key =
      Log.add(:answers, %{
        at: Log.now(),
        session: st.s.id,
        call_id: id,
        text: text,
        state: :sent,
        tries: 0
      })

    {:noreply, answer(st, {key, id, text})}
  end

  def handle_info({:follow, from_key, what}, st) do
    sent = Log.get(:sent, from_key)
    n = LoadTrial.number()

    {type, op} =
      case what do
        :note -> {:note, {:note, sent.call_id, "LT-#{n} a note on LT-#{sent.n}"}}
        :cancel -> {:cancel, {:cancel, sent.call_id}}
      end

    key =
      Log.add(:sent, %{
        at: Log.now(),
        wanted: Log.now(),
        n: n,
        type: type,
        session: st.s.id,
        to: sent.to,
        state: :sent,
        call_id: sent.call_id,
        plan: nil
      })

    handle_cast({:send, key, op}, st)
  end

  def handle_info({:tcp, sock, line}, %{sock: sock} = st),
    do: {:noreply, frame(JSON.decode!(line), st)}

  def handle_info({closed, sock}, %{sock: sock} = st) when closed == :tcp_closed,
    do: {:noreply, lost(st)}

  def handle_info({:tcp_error, sock, _}, %{sock: sock} = st) do
    :gen_tcp.close(sock)
    {:noreply, lost(st)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp lost(st) do
    Log.add(:lost, %{at: Log.now(), session: st.s.id, via: "mcp"})
    Process.send_after(self(), :connect, @reconnect_ms)

    Enum.reduce(Enum.sort(st.pending), %{st | sock: nil, pending: %{}}, fn {_ref, what}, st ->
      case what do
        {:answer, one} ->
          %{st | outbox: st.outbox ++ [one]}

        {:ask_wait, key, id, until} when is_integer(id) ->
          %{st | kept: [{key, id, until} | st.kept]}

        {:await, key, id, until} ->
          %{st | kept: [{key, id, until} | st.kept]}

        {:ask_wait, key, nil, _} ->
          unknown(st, key)

        {:ask, key} ->
          unknown(st, key)

        {:plain, key} ->
          unknown(st, key)

        :inbox ->
          st
      end
    end)
  end

  defp unknown(st, key) do
    Log.change(:sent, key, %{state: :unknown})
    st
  end

  defp answer(%{sock: nil} = st, one), do: %{st | outbox: st.outbox ++ [one]}

  defp answer(st, {key, id, text} = one) do
    Log.change(:answers, key, %{tries: Log.get(:answers, key).tries + 1})
    tool(st, "answer", %{"call_id" => id, "text" => text}, {:answer, one})
  end

  # -- what the hub sends

  defp frame(%{"type" => "event"} = event, st) do
    item = Wire.event(event)
    shown(st.s, "push", [item])
    if ref = event["ref"], do: Wire.send_line(st.sock, %{"type" => "ack", "ref" => ref})
    act(st, [item])
  end

  defp frame(%{"type" => "accepted", "ref" => ref, "call_id" => id}, st) do
    case st.pending[ref] do
      {:ask_wait, key, _, until} ->
        recorded(key, id)
        put_in(st.pending[ref], {:ask_wait, key, id, until})

      _ ->
        st
    end
  end

  defp frame(%{"type" => "tool_result", "ref" => ref} = r, st) do
    {what, pending} = Map.pop(st.pending, ref)
    result(what, r, ref, %{st | pending: pending})
  end

  defp frame(_, st), do: st

  defp result(:inbox, r, ref, st) do
    items = if r["is_error"], do: [], else: Wire.items(r["text"], "front")

    if items != [] do
      shown(st.s, "front", items)
      Wire.send_line(st.sock, %{"type" => "ack", "ref" => ref})
    end

    st |> act(items) |> wait_soon()
  end

  defp result({:ask, key}, r, _ref, st) do
    with false <- r["is_error"] == true, [_, id] <- Regex.run(~r/call (\d+)/, r["text"]) do
      recorded(key, String.to_integer(id))
    else
      _ -> refused(key, r)
    end

    st
  end

  defp result({:ask_wait, key, nil, _}, r, _ref, st) do
    refused(key, r)
    st
  end

  defp result({kind, _key, id, _until}, r, ref, st) when kind in [:ask_wait, :await] do
    cond do
      r["is_error"] == true ->
        Log.add(:errors, %{at: Log.now(), session: st.s.id, call_id: id, text: r["text"]})

      # the wait ran out: the answer comes as any other
      r["timed_out"] == true ->
        :ok

      true ->
        item = Wire.item("answer", id, r["text"])
        shown(st.s, "ask", [%{item | status: r["status"]}])
        Wire.send_line(st.sock, %{"type" => "ack", "ref" => ref})
    end

    st
  end

  defp result({:plain, key}, r, _ref, st) do
    if r["is_error"] == true, do: refused(key, r), else: Log.change(:sent, key, %{state: :ok})
    st
  end

  defp result({:answer, {key, _, _} = one}, r, _ref, st) do
    cond do
      r["is_error"] != true -> Log.change(:answers, key, %{state: :ok})
      r["retry"] == true -> Process.send_after(self(), {:again, one}, 1_000)
      true -> Log.change(:answers, key, %{state: :refused, why: r["text"]})
    end

    st
  end

  defp result(nil, _r, _ref, st), do: st

  defp refused(key, r), do: Log.change(:sent, key, %{state: :refused, why: r["text"]})

  # the asker's own next steps with a call it made
  defp recorded(key, id) do
    Log.change(:sent, key, %{state: :ok, call_id: id})
    sent = Log.get(:sent, key)
    if sent.note, do: Process.send_after(self(), {:follow, key, :note}, 50 + :rand.uniform(500))

    if sent.plan == "slow",
      do: Process.send_after(self(), {:follow, key, :cancel}, 500 + :rand.uniform(5_000))
  end

  def shown(session, via, items) do
    at = Log.now()

    for i <- items,
        do:
          Log.add(
            :shown,
            i
            |> Map.take([:item, :call_id, :relisted, :status, :text])
            |> Map.merge(%{at: at, session: session.id, via: via})
          )
  end

  # the agent: it answers each request once, after a while, as the request's own words say
  defp act(st, items) do
    Enum.reduce(items, st, fn i, st ->
      if i.item == "request" and i.call_id not in st.handled do
        case Regex.run(~r/LT-(\d+) plan=(\w+)/, i.text || "") do
          [_, n, plan] when plan != "never" ->
            think =
              if plan == "slow",
                do: 3_000 + :rand.uniform(4_000),
                else: 100 + :rand.uniform(2_000)

            Process.send_after(
              self(),
              {:answer, i.call_id, "LT-#{n} answered by #{st.s.id}"},
              think
            )

          _ ->
            :ok
        end

        %{st | handled: MapSet.put(st.handled, i.call_id)}
      else
        st
      end
    end)
  end
end

defmodule LoadTrial.Hook do
  @moduledoc false
  # The hook listener of a session: one wait until something comes, the turn that follows, the
  # next listener. While the hub is away it tries again after 1, 2, 4, 8, then 15 s.
  alias LoadTrial.{Log, Session, Wire}

  def start(session, socket, pid), do: spawn(fn -> listen(session, socket, pid) end)

  defp listen(s, socket, pid) do
    items = wait(s, socket, DateTime.to_iso8601(DateTime.utc_now()), 0)
    Session.took(pid, items)
    Process.sleep(500 + :rand.uniform(2_500))
    listen(s, socket, pid)
  end

  defp wait(s, socket, since, tries) do
    with {:ok, sock} <- Wire.attach(socket, s, %{"role" => "listener", "hook" => true}),
         _ = Log.add(:attached, %{at: Log.now(), session: s.id, via: "hook"}),
         args = %{"wait_seconds" => 600, "new_only" => true, "since" => since},
         :ok <- Wire.tool(sock, "1", "inbox", args, %{"ack" => true}),
         {:ok, text} <- result(sock) do
      items = Wire.items(text, "hook")

      if items == [] do
        :gen_tcp.close(sock)
        wait(s, socket, since, 0)
      else
        Session.shown(s, "hook", items)
        Wire.send_line(sock, %{"type" => "ack", "ref" => "1"})
        :gen_tcp.close(sock)
        items
      end
    else
      {:error, why} ->
        if match?({:rejected, _}, why),
          do: Log.add(:rejected, %{at: Log.now(), session: s.id, via: "hook", why: inspect(why)})

        Process.sleep(min(1_000 * Integer.pow(2, tries), 15_000))
        wait(s, socket, since, tries + 1)
    end
  end

  defp result(sock) do
    with {:ok, line} <- :gen_tcp.recv(sock, 0, 630_000) do
      case JSON.decode!(line) do
        %{"type" => "tool_result", "is_error" => true, "text" => why} -> {:error, why}
        %{"type" => "tool_result", "text" => text} -> {:ok, text}
        _ -> result(sock)
      end
    end
  end
end

defmodule LoadTrial.Check do
  @moduledoc false
  # The invariants, on plain data: no hub, no clock. FACTS:
  #
  #   sessions  %{id, name, number, kind}
  #   sent      %{at, n, type: :ask | :line | :note | :cancel, session, to, state, call_id, plan}
  #             state: :ok (the hub confirmed it), :refused, :not_sent (the hub was away),
  #             :unknown (sent, and the connection ended before the hub's word), :sent (no word yet)
  #   answers   %{at, session, call_id, text, state}
  #   shown     %{at, session, via, item, call_id, text, relisted, status}
  #   calls     the ledger's rows; events: its events (both with string keys, times in ms)
  #   down, up  when the hub was told to stop and when it listened again (nil: no restart)
  #   stats     what hub stats --json said, or nil
  #
  # Each check gives %{name, ok, text, cases}; a case is a list of lines, the first one the
  # headline and the rest what is known of the call in order of time.

  @closed ~w(answered failed expired cancelled)

  def run(f) do
    f = index(f)

    [
      recorded(f),
      ended(f),
      told(f),
      answer_once(f),
      one_taker(f),
      right_name(f),
      requests(f),
      lines(f),
      line_repeats(f),
      notes(f),
      withdrawn(f),
      answers(f),
      rejected(f),
      stats(f)
    ]
  end

  defp index(f) do
    Map.merge(f, %{
      session: Map.new(f.sessions, &{&1.id, &1}),
      by_name: Enum.group_by(f.sessions, & &1.name),
      by_call: Enum.group_by(f.shown, &{&1.call_id, &1.item}),
      call: Map.new(f.calls, &{&1["id"], &1}),
      asks: Enum.reject(f.calls, &(&1["status"] == "said")),
      lines: Enum.filter(f.calls, &(&1["status"] == "said")),
      events_of: Enum.group_by(f.events, & &1["call_id"])
    })
  end

  def token(text) do
    case Regex.run(~r/\ALT-(\d+) /, text || "") do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  # -- the checks

  # what the hub confirmed is in its ledger once, what it refused is not, and nothing else is
  defp recorded(f) do
    rows = Enum.group_by(f.calls, &token(&1["body"]))
    sent = for s <- f.sent, s.type in [:ask, :line], do: s
    known = MapSet.new(sent, & &1.n)

    bad =
      for s <- sent,
          n = length(rows[s.n] || []),
          not (case s.state do
                 :ok -> n == 1
                 :unknown -> n <= 1
                 _ -> n == 0
               end),
          do: ["LT-#{s.n} (#{s.type}, #{s.state}) is in the ledger #{n} times"]

    strange =
      for {n, [c | _]} <- rows, n not in known, do: ["call #{c["id"]} was sent by no stand-in"]

    lost = Enum.count(sent, &(&1.state == :unknown and rows[&1.n] == nil))
    unknown = Enum.count(sent, &(&1.state == :unknown))

    check(
      "recorded",
      bad ++ strange,
      "#{length(f.asks)} requests and #{length(f.lines)} lines in the ledger, each once" <>
        if(unknown > 0,
          do: " (#{unknown} cut off by the restart: #{unknown - lost} recorded, #{lost} not)",
          else: ""
        )
    )
  end

  defp ended(f) do
    bad =
      for c <- f.asks,
          c["status"] not in @closed,
          do: story(f, c["id"], "is still #{c["status"]}")

    by = Enum.frequencies_by(f.asks, & &1["status"])
    check("ended", bad, "every request ended: " <> words(by))
  end

  # a withdrawn request's asker withdrew it itself: nothing comes back
  defp told(f) do
    owed = for c <- f.asks, c["status"] in ~w(answered failed expired), do: c

    bad =
      for c <- owed,
          seen(f, c["id"], "answer") == [],
          do: story(f, c["id"], "#{c["status"]}, and its asker was never told")

    check(
      "told",
      bad,
      "the asker of each of the #{length(owed)} answered or expired requests was told"
    )
  end

  defp answer_once(f) do
    twice =
      for {{id, "answer"}, list} <- f.by_call, length(list) > 1, do: {id, cause(list, f), list}

    {known, bad} = Enum.split_with(twice, fn {_, cause, _} -> cause == :front_and_hook end)

    cases =
      for {id, cause, list} <- bad,
          do: story(f, id, "answer shown #{length(list)} times (#{cause_text(cause)})")

    check(
      "answer.once",
      cases,
      if(cases == [], do: "no answer came twice", else: "#{length(cases)} answers came twice") <>
        known_text(known)
    )
  end

  # a request belongs to the session that took it
  defp one_taker(f) do
    bad =
      for {{id, "request"}, list} <- f.by_call,
          takers = list |> Enum.map(& &1.session) |> Enum.uniq(),
          length(takers) > 1,
          do: story(f, id, "taken by #{Enum.join(takers, " and ")}")

    check("one.taker", bad, "no request was shown to two sessions")
  end

  defp right_name(f) do
    bad =
      for x <- f.shown,
          c = f.call[x.call_id],
          s = f.session[x.session],
          why = wrong(x, c, s),
          do: story(f, x.call_id, "#{x.item} shown to #{x.session} (#{s.name}): #{why}")

    lost =
      for x <- f.shown,
          f.call[x.call_id] == nil,
          do: ["#{x.item} of call #{x.call_id}, which is not in the ledger"]

    check(
      "addressee",
      bad ++ lost,
      "each of #{length(f.shown)} deliveries went to the name, and an answer to the session, it was for"
    )
  end

  defp wrong(%{item: item}, c, s) when item in ~w(request line note cancelled),
    do: if(c["to_name"] != s.name, do: "it is for #{c["to_name"]}")

  defp wrong(_, c, s) do
    cond do
      c["from_name"] != s.name -> "it is for #{c["from_name"]}"
      c["from_session"] not in [nil, s.number] -> "#{c["from_session"]} asked"
      true -> nil
    end
  end

  # a request the ledger says was delivered was shown, and one session saw it as new once
  defp requests(f) do
    unseen =
      for c <- f.asks,
          c["delivered_at"],
          seen(f, c["id"], "request") == [],
          do: story(f, c["id"], "delivered in the ledger, shown to nobody")

    again =
      for {{id, "request"}, list} <- f.by_call,
          new = Enum.reject(list, & &1.relisted),
          length(new) > 1,
          length(Enum.uniq_by(new, & &1.session)) == 1,
          do: {id, cause(new, f), new}

    odd =
      for {id, :other, list} <- again,
          do:
            story(
              f,
              id,
              "request shown as new #{length(list)} times to #{hd(list).session}, no known cause"
            )

    check(
      "requests",
      unseen ++ odd,
      "each delivered request was shown; shown as new more than once: #{causes(again)}"
    )
  end

  # A line is shown at least once. It goes to the sessions of its name that listen at that
  # moment; one that comes to listen later is not shown it any more, so of two it can be one.
  defp lines(f) do
    bad =
      for c <- f.lines, seen(f, c["id"], "line") == [], do: story(f, c["id"], "line never shown")

    shared = for c <- f.lines, length(f.by_name[c["to_name"]] || []) > 1, do: c

    one =
      Enum.count(shared, fn c ->
        f |> seen(c["id"], "line") |> Enum.uniq_by(& &1.session) |> length() == 1
      end)

    check(
      "lines",
      bad,
      "each of #{length(f.lines)} lines was shown; of #{length(shared)} to a name with two sessions, #{one} to only one of them"
    )
  end

  # counted by cause; a repeat no cause explains is a finding
  defp line_repeats(f) do
    twice =
      for {{id, "line"}, list} <- f.by_call,
          {_, mine} <- Enum.group_by(list, & &1.session),
          length(mine) > 1,
          do: {id, cause(mine, f), mine}

    bad =
      for {id, cause, list} <- twice,
          cause in [:other, :second_front, :two_pushes],
          do:
            story(
              f,
              id,
              "line shown #{length(list)} times to #{hd(list).session}: #{cause_text(cause)}"
            )

    check("line.twice", bad, "lines shown more than once to one session: #{causes(twice)}")
  end

  # a note reaches the callee unless the call was over by then (the answer's reply names those)
  defp notes(f) do
    sent = for s <- f.sent, s.type == :note, s.state == :ok, do: s

    texts =
      MapSet.new(
        for x <- f.shown,
            x.item == "note",
            [n] <- Regex.scan(~r/LT-\d+(?= a note)/, x.text || ""),
            do: n
      )

    unseen = for s <- sent, "LT-#{s.n}" not in texts, do: s

    # a receiver that did not listen before the call ended never gets it: the asker is told so with
    # the answer; a call that ended without one says nothing of its notes
    {told, unseen} =
      Enum.split_with(unseen, fn s ->
        Enum.any?(seen(f, s.call_id, "answer"), &unshown_note?(&1.text, s.n))
      end)

    {over, bad} =
      Enum.split_with(unseen, fn s -> f.call[s.call_id]["status"] in ["cancelled", "expired"] end)

    check(
      "notes",
      for(
        s <- bad,
        do: story(f, s.call_id, "note LT-#{s.n} never shown, and its asker not told")
      ),
      "#{length(sent)} notes: #{length(sent) - length(told) - length(unseen)} shown, #{length(told)} not shown and the asker told so with the answer, #{length(over)} on a call that ended without an answer first"
    )
  end

  # the hub's word, below an answer, on the notes its answerer never got
  @unshown ~r/\n\n\[hub: \d+ of your notes on this call had not been shown.*\z/s

  defp unshown_note?(text, n) do
    case Regex.run(@unshown, text || "") do
      [word] -> word =~ ~r/LT-#{n}\b/
      _ -> false
    end
  end

  # who had the request is told, once, that its asker withdrew it
  defp withdrawn(f) do
    had = for c <- f.asks, c["status"] == "cancelled", seen(f, c["id"], "request") != [], do: c

    bad =
      for c <- had,
          n = length(seen(f, c["id"], "cancelled")),
          n != 1,
          n == 0 or cause(seen(f, c["id"], "cancelled"), f) == :other,
          do: story(f, c["id"], "withdrawn after it was shown; its session was told #{n} times")

    again =
      for c <- had,
          list = seen(f, c["id"], "cancelled"),
          length(list) > 1,
          do: {c["id"], cause(list, f), list}

    check(
      "withdrawn",
      bad,
      "#{length(had)} requests withdrawn after they were shown, each session was told; more than once: #{causes(again)}"
    )
  end

  # an answer the hub confirmed is the one in the ledger
  defp answers(f) do
    bad =
      for a <- f.answers,
          a.state == :ok,
          c = f.call[a.call_id],
          c["status"] != "answered" or String.replace(c["answer"] || "", @unshown, "") != a.text,
          do:
            story(
              f,
              a.call_id,
              "the hub confirmed #{a.session}'s answer, the ledger says #{c["status"]}"
            )

    open =
      for a <- f.answers,
          a.state == :sent,
          do: story(f, a.call_id, "the answer of #{a.session} got no word from the hub")

    ok = Enum.count(f.answers, &(&1.state == :ok))
    again = Enum.count(f.answers, &(&1.tries > 1))
    refused = Enum.count(f.answers, &(&1.state == :refused))

    check(
      "answers",
      bad ++ open,
      "#{ok} answers confirmed and in the ledger, #{refused} refused (the call was over), #{again} sent again after the restart"
    )
  end

  defp rejected(f) do
    check(
      "attach",
      for(r <- f.rejected, do: ["#{r.session} (#{r.via}) was refused: #{r.why}"]),
      "no stand-in was refused its name"
    )
  end

  # the hub's own count of the same messages
  defp stats(%{stats: nil}),
    do: %{name: "stats", ok: false, text: "hub stats --json gave nothing", cases: []}

  defp stats(f) do
    by = Enum.frequencies_by(f.asks, & &1["status"])
    sent = fn type -> Enum.count(f.sent, &(&1.type == type and &1.state == :ok)) end

    # a note cut off by the restart may have arrived
    unknown_notes = Enum.count(f.sent, &(&1.type == :note and &1.state == :unknown))

    mine = %{
      "requests" => length(f.asks),
      "answered" => by["answered"] || 0,
      "expired" => by["expired"] || 0,
      "cancelled" => by["cancelled"] || 0,
      "answers" => by["answered"] || 0,
      "lines" => length(f.lines),
      "notes" => sent.(:note)
    }

    bad =
      for {what, n} <- Enum.sort(mine),
          theirs = f.stats[what],
          not (theirs == n or
                 (what == "notes" and is_integer(theirs) and theirs in n..(n + unknown_notes))),
          do: ["#{what}: the stand-ins have #{n}, hub stats says #{inspect(theirs)}"]

    check("stats", bad, "hub stats counts the same: " <> words(mine))
  end

  # -- why something was shown twice

  # from what the trial sees: the two showings lie on both sides of the restart; one came by the
  # hook listener and one by the foreground wait or a waiting ask of the same session, at the
  # same moment (known: an item committed just before the first read reaches both); the session
  # confirmed the first and waited again at once, before the hub had marked it; or none of these
  def cause(list, f) do
    [a, b | _] = Enum.sort_by(list, & &1.at)

    cond do
      f.down && a.at <= f.up && b.at >= f.down ->
        :restart

      second_front?(a, b, f) ->
        :second_front

      a.session == b.session and "hook" in [a.via, b.via] and a.via != b.via and
          b.at - a.at <= 1_000 ->
        :front_and_hook

      a.session == b.session and a.via == "front" and b.via == "front" and b.at - a.at <= 250 ->
        :next_wait

      two_pushes?(a, b) ->
        :two_pushes

      true ->
        :other
    end
  end

  # a line to a name whose two sessions both wait in the foreground: the second one's hook gets
  # it too, right after its foreground wait
  defp second_front?(%{item: "line", via: "front"} = a, %{via: "hook"} = b, f) do
    a.session == b.session and
      Enum.any?(
        seen(f, a.call_id, "line"),
        &(&1.via == "front" and &1.session != a.session and &1.at in (a.at - 1_000)..a.at)
      )
  end

  defp second_front?(_, _, _), do: false

  # a line pushed again to the same session at once: the hub offered it from two places
  defp two_pushes?(%{item: "line", via: "push"} = a, %{via: "push"} = b),
    do: a.session == b.session and b.at - a.at <= 1_000

  defp two_pushes?(_, _), do: false

  defp cause_text(:second_front),
    do: "two sessions of the name waited in the foreground, and the second one's hook got it too"

  defp cause_text(:two_pushes), do: "pushed twice to one session within a second"
  defp cause_text(:restart), do: "before and after the restart"
  defp cause_text(:front_and_hook), do: "foreground wait and hook of one session"

  defp cause_text(:next_wait),
    do: "confirmed, and the next wait began before the hub had marked it"

  defp cause_text(:other), do: "no known cause"

  # one case of each kind of repeat, broken or not
  def repeats(f) do
    f = index(f)

    for(
      {{id, item}, list} <- f.by_call,
      item != "note",
      {_, mine} <- Enum.group_by(list, & &1.session),
      new = Enum.reject(mine, & &1.relisted),
      length(new) > 1,
      do: {item, cause(new, f), id, length(new)}
    )
    |> Enum.sort_by(&elem(&1, 2))
    |> Enum.group_by(fn {item, cause, _, _} -> {item, cause} end)
    |> Enum.map(fn {{item, cause}, [{_, _, id, n} | _] = all} ->
      {"#{length(all)} x #{item} twice: #{cause_text(cause)}",
       story(f, id, "#{item} shown #{n} times")}
    end)
  end

  defp causes([]), do: "none"

  defp causes(list),
    do:
      list
      |> Enum.frequencies_by(&elem(&1, 1))
      |> Enum.sort()
      |> Enum.map_join(", ", fn {c, n} -> "#{n} #{cause_text(c)}" end)

  defp known_text([]), do: ""
  defp known_text(list), do: "; known, counted apart: #{causes(list)}"

  # -- a case, told in order of time

  defp story(f, id, headline) do
    zero = f.zero
    c = f.call[id]
    kinds = "#{c["from_name"]} -> #{c["to_name"]}"

    seen =
      for x <- f.shown,
          x.call_id == id,
          do:
            {x.at,
             "#{x.item} shown to #{x.session} by #{x.via}#{if x.relisted, do: " (listed again)"}"}

    # a listener that had just come: its first read may race the hand-over to another
    fresh =
      for x <- f.shown,
          x.call_id == id,
          x.via == "hook",
          a <- f.attached,
          a.via == "hook" and a.session == x.session and a.at in (x.at - 100)..x.at,
          do: {a.at, "#{a.session}'s hook listener attached"}

    ledger =
      for e <- f.events_of[id] || [], do: {e["at"], "ledger: #{e["kind"]}#{offer(e["meta"])}"}

    mine =
      for s <- f.sent, s.call_id == id, do: {s.at, "#{s.session} sent the #{s.type} (#{s.state})"}

    done =
      for a <- f.answers,
          a.call_id == id,
          do: {a.at, "#{a.session} answered (#{a.state}, #{a.tries} tries)"}

    hub =
      if f.down,
        do: [{f.down, "THE HUB IS TOLD TO STOP"}, {f.up, "THE HUB LISTENS AGAIN"}],
        else: []

    ["call #{id} (#{kinds}) #{headline}"] ++
      for {at, what} <-
            Enum.sort_by(seen ++ Enum.uniq(fresh) ++ ledger ++ mine ++ done ++ hub, &elem(&1, 0)),
          do:
            String.pad_leading(:erlang.float_to_binary((at - zero) / 1000, decimals: 3), 9) <>
              " s  " <> what
  end

  defp offer(%{} = m) when map_size(m) > 0 do
    known =
      for k <- ~w(item how via reason offer ack hook along with_main),
          Map.has_key?(m, k),
          do: "#{k} #{inspect(m[k])}"

    if known == [], do: "", else: " (" <> Enum.join(known, ", ") <> ")"
  end

  defp offer(_), do: ""

  defp seen(f, id, item), do: f.by_call[{id, item}] || []
  defp check(name, cases, text), do: %{name: name, ok: cases == [], text: text, cases: cases}
  defp words(map), do: map |> Enum.sort() |> Enum.map_join(", ", fn {k, n} -> "#{n} #{k}" end)
end

defmodule LoadTrial.Numbers do
  @moduledoc false
  # how long deliveries took, and how many there were, before, during and after the restart

  # the first showing to each session, against when it was sent. An answer's clock starts when
  # its session first gave it, also when the hub was away then.
  def deliveries(f) do
    session = Map.new(f.sessions, &{&1.id, &1})
    # from when the session wanted to send it: one kept back while the hub was away counts so
    asked = for s <- f.sent, s.type in [:ask, :line], into: %{}, do: {s.n, s.wanted}
    row = Map.new(f.calls, &{&1["id"], &1})
    answered = f.answers |> Enum.sort_by(& &1.at, :desc) |> Map.new(&{&1.call_id, &1.at})

    f.shown
    |> Enum.filter(&(&1.item in ~w(request line answer)))
    |> Enum.sort_by(& &1.at)
    |> Enum.uniq_by(&{&1.call_id, &1.item, &1.session})
    |> Enum.flat_map(fn x ->
      c = row[x.call_id]

      from =
        if x.item == "answer",
          do: answered[x.call_id],
          else: c && asked[LoadTrial.Check.token(c["body"])]

      # an expired request has no answer to time
      if from,
        do: [
          %{
            item: x.item,
            from: from,
            at: x.at,
            ms: max(x.at - from, 0),
            kind: session[x.session].kind
          }
        ],
        else: []
    end)
  end

  # "during": sent before every stand-in was back, and shown after the hub was told to stop
  def phase(_, %{down: nil}), do: "before"
  def phase(d, f) when d.at < f.down, do: "before"
  def phase(d, f) when d.from <= f.back, do: "during"
  def phase(_, _), do: "after"

  def spread([]), do: nil

  def spread(list) do
    list = Enum.sort(list)
    n = length(list)
    at = fn share -> Enum.at(list, max(ceil(n * share) - 1, 0)) end
    %{n: n, median: at.(0.5), p95: at.(0.95), max: List.last(list)}
  end

  def table(f) do
    all = deliveries(f)
    phases = if f.down, do: ~w(before during after), else: ["before"]

    groups = [
      {"to a session that always listens",
       fn d -> d.kind in ["push", "wait"] and d.item != "answer" end},
      {"to a session with turns (hook)",
       fn d -> d.kind in ["hook", "two"] and d.item != "answer" end},
      {"answer, to one that listens",
       fn d -> d.kind in ["push", "wait"] and d.item == "answer" end},
      {"answer, to one with turns", fn d -> d.kind in ["hook", "two"] and d.item == "answer" end}
    ]

    head = [row(["delivery time in ms", "", "number", "median", "p95", "max"])]

    rows =
      for {what, pick} <- groups, p <- phases do
        case spread(for d <- all, pick.(d), phase(d, f) == p, do: d.ms) do
          nil -> row([what, p, 0, "-", "-", "-"])
          s -> row([what, p, s.n, s.median, s.p95, s.max])
        end
      end

    head ++ rows ++ [""] ++ rates(f, all)
  end

  defp rates(f, _all) do
    spans =
      if f.down,
        do: [{"before", f.zero, f.down}, {"during", f.down, f.back}, {"after", f.back, f.stop}],
        else: [{"before", f.zero, f.stop}]

    [row(["messages a second", "", "seconds", "sent", "shown", ""])] ++
      for {name, from, to} <- spans do
        s = max(to - from, 1) / 1000
        sent = Enum.count(f.sent, &(&1.state in [:ok, :unknown] and &1.at >= from and &1.at < to))
        sent = sent + Enum.count(f.answers, &(&1.at >= from and &1.at < to))
        shown = Enum.count(f.shown, &(&1.at >= from and &1.at < to))

        row([
          "requests, lines, notes, answers",
          name,
          Float.round(s, 1),
          Float.round(sent / s, 2),
          Float.round(shown / s, 2),
          ""
        ])
      end
  end

  defp row([what, phase | cells]),
    do:
      String.trim_trailing(
        String.pad_trailing(what, 34) <>
          String.pad_trailing(phase, 8) <>
          Enum.map_join(cells, "", &String.pad_leading("#{&1}", 9))
      )
end

defmodule LoadTrial do
  @moduledoc false
  alias LoadTrial.{Check, Hook, Log, Numbers, Session}

  @switches [
    dir: :string,
    socket: :string,
    db: :string,
    hub: :string,
    sessions: :integer,
    rate: :float,
    time: :integer,
    seed: :integer,
    expire: :boolean,
    eager: :boolean
  ]

  # requests that expire do so after this many seconds, the least the hub takes
  @deadline_s 60

  def number, do: :counters.add(counter(), 1, 1) && :counters.get(counter(), 1)
  defp counter, do: :persistent_term.get({__MODULE__, :numbers})

  def main(argv) do
    {opts, [], []} = OptionParser.parse(argv, strict: @switches)
    o = Map.new(opts)
    :rand.seed(:exsss, o.seed)
    :persistent_term.put({__MODULE__, :numbers}, :counters.new(1, []))
    Log.start()

    sessions = for s <- sessions(o.sessions), do: Map.put(s, :eager, o[:eager] == true)
    started = for s <- sessions, do: start!(s, o)
    # the hooks' first attaches
    Process.sleep(1_000)
    zero = Log.now()
    {cpu, _} = :erlang.statistics(:runtime)
    note(o, "load", zero)
    load(started, o, zero)
    stop = Log.now()
    {cpu_stop, _} = :erlang.statistics(:runtime)
    note(o, "drain", stop)
    settled = drain(o, stop)

    f = facts(sessions, o, zero, stop)
    checks = Check.run(f) ++ [settled]
    save(f, o)
    report(checks, Map.put(f, :cpu, cpu_stop - cpu), o)
    System.halt(if Enum.all?(checks, & &1.ok), do: 0, else: 1)
  end

  # a file of the trial's folder: how it tells the script where it is, and the other way round
  defp note(o, name, text) do
    path = Path.join(o.dir, name)
    File.write!(path <> ".new", "#{text}\n")
    File.rename!(path <> ".new", path)
  end

  # of ten sessions three push, two wait, two have a hook and three (or so) pairs share a name
  def sessions(count) do
    pairs = div(count * 3, 20)
    singles = count - 2 * pairs
    kinds = Stream.cycle(["push", "hook", "wait", "push"])

    single =
      for {kind, i} <- kinds |> Enum.take(singles) |> Enum.with_index(1),
          do: session("lt-#{kind}-#{i}", "lt-#{kind}-#{i}", kind)

    pair =
      for i <- 1..pairs//1,
          part <- ["a", "b"],
          do: session("lt-two-#{i}#{part}", "lt-two-#{i}", "two")

    single ++ pair
  end

  defp session(id, name, kind),
    do: %{id: id, name: name, kind: kind, number: "claude:#{id}", harness: "claude"}

  defp start!(s, o) do
    {:ok, pid} = Session.start(s, o.socket)
    if s.kind in ["hook", "two"], do: Hook.start(s, o.socket, pid)
    {s, pid}
  end

  # one request or line at each tick, from anyone to anyone else
  defp load(started, o, zero) do
    names = started |> Enum.map(fn {s, _} -> s.name end) |> Enum.uniq()
    count = round(o.time * o.rate)

    for i <- 1..count do
      due = zero + round(i * 1000 / o.rate)
      Process.sleep(max(due - Log.now(), 0))
      {s, pid} = Enum.random(started)
      send_one(s, pid, Enum.random(names -- [s.name]), o)
    end
  end

  defp send_one(s, pid, to, o) do
    n = number()

    if :rand.uniform(100) <= 60 do
      plan = plan(:rand.uniform(100), o[:expire] != false)
      wait = if plan == "answer" and :rand.uniform(4) == 1, do: 20, else: 0
      deadline = if plan == "never", do: @deadline_s
      note = plan in ["answer", "slow"] and :rand.uniform(6) == 1

      key =
        Log.add(:sent, %{
          at: Log.now(),
          wanted: Log.now(),
          n: n,
          type: :ask,
          session: s.id,
          to: to,
          state: :sent,
          call_id: nil,
          plan: plan,
          note: note
        })

      Session.send_now(
        pid,
        key,
        {:ask, to, "LT-#{n} plan=#{plan} from #{s.id} #{filler()}", deadline, wait}
      )
    else
      key =
        Log.add(:sent, %{
          at: Log.now(),
          wanted: Log.now(),
          n: n,
          type: :line,
          session: s.id,
          to: to,
          state: :sent,
          call_id: nil,
          plan: nil,
          note: false
        })

      Session.send_now(pid, key, {:line, to, "LT-#{n} a line from #{s.id} #{filler()}"})
    end
  end

  # answered soon; slowly, and withdrawn by its asker meanwhile; never, so that it expires
  defp plan(n, expire?) when n <= 8 and expire?, do: "never"
  defp plan(n, _) when n <= 22, do: "slow"
  defp plan(_, _), do: "answer"

  defp filler, do: String.duplicate("load ", 10 + :rand.uniform(150))

  # Until the ledger has nothing open or owed, and then 5 s for what comes twice. An expired
  # request takes a minute and the hub's next look; what is still open after that is a finding.
  defp drain(o, stop) do
    limit = stop + if(o[:expire] == false, do: 60, else: @deadline_s + 75) * 1_000
    done = settle(o, limit)
    Process.sleep(5_000)
    took = Float.round((Log.now() - stop) / 1000, 1)

    if done,
      do: %{
        name: "drained",
        ok: true,
        text: "nothing open or owed #{took} s after the last message",
        cases: []
      },
      else: %{
        name: "drained",
        ok: false,
        text: "still open or owed after #{took} s",
        cases: [[inspect(owed(o))]]
      }
  end

  defp settle(o, limit) do
    case owed(o) do
      [] -> true
      _ -> if Log.now() > limit, do: false, else: Process.sleep(1_000) && settle(o, limit)
    end
  end

  defp owed(o) do
    rows(o, """
    SELECT id, status FROM hub_calls c WHERE status IN ('pending', 'delivered')
      OR (status IN ('answered', 'failed', 'expired') AND answer_delivered_at IS NULL)
      OR (status = 'said' AND NOT EXISTS
        (SELECT 1 FROM hub_events e WHERE e.call_id = c.id AND e.kind = 'line_shown'))
    """)
  end

  # the ledger, read in place and read-only
  defp rows(o, sql) do
    {out, 0} =
      System.cmd("sqlite3", ["-readonly", "-json", "-cmd", ".timeout 10000", o.db, sql],
        stderr_to_stdout: true
      )

    if String.trim(out) == "", do: [], else: JSON.decode!(out)
  end

  defp facts(sessions, o, zero, stop) do
    calls =
      for c <- rows(o, "SELECT * FROM hub_calls ORDER BY id"),
          do:
            Map.new(c, fn {k, v} -> {k, if(String.ends_with?(k, "_at"), do: ms(v), else: v)} end)

    events =
      for e <- rows(o, "SELECT call_id, kind, meta, inserted_at FROM hub_events ORDER BY id"),
          do: Map.merge(e, %{"at" => ms(e["inserted_at"]), "meta" => meta(e["meta"])})

    {down, up} =
      case File.read(Path.join(o.dir, "restart")) do
        {:ok, text} -> text |> String.split() |> Enum.map(&String.to_integer/1) |> List.to_tuple()
        _ -> {nil, nil}
      end

    attached = Log.all(:attached)
    id_of = Map.new(calls, &{Check.token(&1["body"]), &1["id"]})

    %{
      sessions: sessions,
      sent:
        for(
          s <- Log.all(:sent),
          do: if(s.type in [:ask, :line], do: %{s | call_id: id_of[s.n]}, else: s)
        ),
      answers: Log.all(:answers),
      shown: Log.all(:shown),
      attached: attached,
      rejected: Log.all(:rejected),
      errors: Log.all(:errors),
      calls: calls,
      events: events,
      zero: zero,
      stop: stop,
      down: down,
      up: up,
      back: down && back(sessions, attached, down),
      stats: stats(o)
    }
  end

  # when the last session was attached again
  defp back(sessions, attached, down) do
    firsts =
      for s <- sessions,
          do:
            attached
            |> Enum.filter(&(&1.session == s.id and &1.via == "mcp" and &1.at > down))
            |> Enum.map(& &1.at)
            |> Enum.min(fn -> down end)

    Enum.max(firsts)
  end

  defp ms(nil), do: nil

  defp ms(text) do
    text = String.replace(text, " ", "T")
    text = if String.ends_with?(text, "Z"), do: text, else: text <> "Z"
    {:ok, at, _} = DateTime.from_iso8601(text)
    DateTime.to_unix(at, :millisecond)
  end

  defp meta(text) when is_binary(text), do: JSON.decode!(text)
  defp meta(_), do: nil

  defp stats(o) do
    with {out, 0} <- System.cmd(o.hub, ["stats", "--json"], stderr_to_stdout: true),
         {:ok, %{} = s} <- JSON.decode(out) do
      File.write!(Path.join(o.dir, "stats.json"), out)
      counts(s)
    else
      _ -> nil
    end
  end

  # the counts of hub stats --json that the stand-ins have too
  def counts(s) do
    pairs = get_in(s, ["between_harnesses", "pairs"]) || []
    of_pairs = fn key -> pairs |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end
    asked = s["requests"] || %{}

    %{
      "requests" => asked["total"],
      "answered" => asked["answered"],
      "expired" => asked["expired"],
      "cancelled" => asked["cancelled"],
      "lines" => get_in(s, ["lines", "total"]),
      "answers" => of_pairs.("answers"),
      "notes" => of_pairs.("notes")
    }
  end

  # everything the checks saw, for a case that needs a closer look
  defp save(f, o),
    do: File.write!(Path.join(o.dir, "facts.json"), JSON.encode!(Map.drop(f, [:events])))

  defp report(checks, f, o) do
    summary =
      for c <- checks do
        text =
          if c.ok,
            do: c.text,
            else: "#{length(c.cases)} broken: " <> (c.cases |> List.first([c.text]) |> hd())

        "#{String.pad_trailing(c.name, 11)} #{if c.ok, do: "ok  ", else: "FAIL"} #{text}\n"
      end

    File.write!(Path.join(o.dir, "summary"), summary, [:append])

    File.write!(
      Path.join(o.dir, "numbers"),
      Enum.map(Numbers.table(f), &[&1, "\n"]) ++ counts_text(f)
    )

    cases =
      for c <- checks,
          not c.ok,
          {one, i} <- Enum.with_index(c.cases, 1),
          do: ["-- #{c.name} #{i}: ", Enum.intersperse(one, "\n   "), "\n"]

    File.write!(Path.join(o.dir, "cases"), cases)

    repeats = for {what, one} <- Check.repeats(f), do: ["-- ", what, ", for one:
   ", Enum.intersperse(one, "
   "), "
"]
    File.write!(Path.join(o.dir, "repeats"), repeats)
  end

  defp counts_text(f) do
    by = Enum.frequencies_by(f.sent, &{&1.type, &1.state})
    line = for {{type, state}, n} <- Enum.sort(by), do: "#{n} #{type} #{state}"

    why =
      f.sent
      |> Enum.filter(&(&1.state == :refused))
      |> Enum.frequencies_by(
        &"#{&1.type}: #{&1[:why] |> to_string() |> String.replace(~r/\d+/, "N") |> String.slice(0, 90)}"
      )

    back =
      if f.down,
        do: [
          "\nrestart: #{f.up - f.down} ms from the stop to the socket, #{f.back - f.down} ms until every session was back"
        ],
        else: []

    [
      "\nsent: ",
      Enum.join(line, ", "),
      back,
      for({w, n} <- why, do: "\nrefused #{n} times: #{w}"),
      if(f.errors != [], do: "\nerrors to a waiting ask: #{length(f.errors)}", else: ""),
      # near all the cores, the stand-ins are what is slow, not the hub
      "\nstand-ins' processor time: #{Float.round(f.cpu / 1000, 1)} s in the " <>
        "#{round((f.stop - f.zero) / 1000)} s of the load " <>
        "(#{round(100 * f.cpu / max(f.stop - f.zero, 1))}% of one core)",
      "\n"
    ]
  end
end

LoadTrial.main(System.argv())
