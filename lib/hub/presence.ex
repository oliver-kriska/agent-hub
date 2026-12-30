defmodule Hub.Presence do
  @moduledoc """
  Live socket connections of attached endpoints, by name (several per name are fine: an MCP
  session plus a CLI call). `offer/2` hands an event to them; a connection takes it if it
  pushes events to its agent, or if one of its tool calls is waiting for it.
  """

  def child_spec(_), do: Registry.child_spec(keys: :duplicate, name: __MODULE__)

  @doc """
  The calling connection is present as `name`. A push connection takes pushed events of the
  `kinds` it declared (`Hub.Tools.push_kinds/1`); the others only what their waits ask for.
  `number`: its agent process's key and the session number it stated (`Hub.Numbers`).
  `seen`: the folder, description and block its attach sent (`Hub.Tools.attach_view/1`), for
  `sessions/1`.
  """
  def register(name, push?, kinds, number \\ %{}, seen \\ %{}) do
    Registry.register(__MODULE__, name, %{
      push: push?,
      kinds: if(push?, do: kinds, else: []),
      number_key: number[:key],
      number: number[:number],
      folder: seen[:folder],
      block: seen[:block],
      description: seen[:description],
      holder: seen[:holder] == true,
      # an MCP server under Codex's shared app server, as its attach said (`shared/1`)
      shared: seen[:shared] == true,
      # an Antigravity MCP server started with `--listen`, which lists the tool `listen`
      offers_listen: seen[:offers_listen] == true,
      # "mcp" or "listener", and the client build that runs it, as its attach said (`clients/1`)
      role: seen[:role],
      client: seen[:client],
      # the harness its attach named (`Hub.Conn`), for `codex_push_only?/2`
      harness: seen[:harness],
      # attach order, for the newest connection's description (`described/1`)
      at: System.unique_integer([:monotonic, :positive])
    })
  end

  @doc """
  Whether what `name` hears of `kind` comes only by Codex push connections (`CodexPush`,
  harness "codex"): one takes it, every one that does is Codex, and no wait is open. Such a
  connection gets no quiet line along (each event it takes is a turn of its own), so a quiet
  line to that name is seen at its next `inbox` read alone.
  """
  def codex_push_only?(name, kind) do
    pushers = for {_pid, v} <- lookup(name), pushes?(v, kind), do: v[:harness]

    pushers != [] and Enum.all?(pushers, &(&1 == "codex")) and
      lookup({:waiting, name}) == []
  end

  @doc """
  The connections of `name`, each `%{"role", "client"}`: what its attach said it is ("mcp",
  "listener", or nil for a CLI command) and the client build it sent. For `hub.doctor`, which
  compares the builds with the install's.
  """
  def clients(name) do
    for {_pid, v} <- lookup(name), do: %{"role" => v[:role], "client" => v[:client]}
  end

  @doc """
  The sessions present as `name` now: one per session number its connections count as
  (`Hub.Numbers.of/1`), each `%{number, key, listening, folder, description, block}`, and how many
  connections count as none (`unnumbered`: a person's shell, an MCP server on its start-up
  number, an older client; such a connection is reached by the name and can take an unbound
  request beside the sessions), with the description one of those sent (`unnumbered_description`:
  a listening one's first, then the newest that sent one).
  A holder (an Antigravity MCP server's own connection, which takes nothing) is neither.
  A child session (a subagent's conversation, `Hub.Numbers.child?/1`) is left out unless
  `children: true`: it takes only what is bound to it and works for its parent, so `agents`
  does not list it; a call can still be bound to it (`--session`).

  `listening` is `listening/1` for that number's connections alone: "push" when one takes
  pushed requests, "waiting" when one has a wait open, else "none". `key` is its agent
  process's (`PID@START`, with `#THREAD` for an Amp thread); `folder` and `description` are
  what its connections' attaches sent, a listening connection's first; `block` the Rex pane's
  block the newest connection that sent one sent (a resumed session's new pane). In memory only.
  """
  def sessions(name, opts \\ []) do
    children? = opts[:children] == true

    waits = MapSet.new(lookup({:waiting, name}), &elem(&1, 0))

    {numbered, rest} =
      lookup(name)
      |> Enum.reject(fn {_pid, v} -> v[:holder] end)
      |> Enum.map(fn {pid, v} -> {Hub.Numbers.of(v), how(pid, v, waits), v} end)
      |> Enum.reject(fn {number, _, _} ->
        not children? and is_binary(number) and Hub.Numbers.child?(number)
      end)
      |> Enum.split_with(fn {number, _, _} -> is_binary(number) end)

    sessions =
      numbered
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {number, conns} -> session(number, conns) end)

    %{sessions: sessions, unnumbered: length(rest), unnumbered_description: described(rest)}
  end

  defp how(pid, v, waits, kind \\ "request") do
    cond do
      pushes?(v, kind) -> "push"
      MapSet.member?(waits, pid) -> "waiting"
      true -> "none"
    end
  end

  @rank %{"push" => 0, "waiting" => 1, "none" => 2}

  defp session(number, conns) do
    [{_, listening, _} | _] = conns = Enum.sort_by(conns, fn {_, how, _} -> @rank[how] end)
    values = Enum.map(conns, &elem(&1, 2))

    %{
      number: number,
      listening: listening,
      key: Enum.find_value(values, & &1[:number_key]),
      folder: Enum.find_value(values, & &1[:folder]),
      description: described(conns),
      block: values |> Enum.sort_by(&(-(&1[:at] || 0))) |> Enum.find_value(& &1[:block])
    }
  end

  # what these connections' attaches sent: a listening connection's first, then the newest
  # connection that sent one (one that sent none is passed by)
  defp described(conns) do
    conns
    |> Enum.sort_by(fn {_, how, v} -> {@rank[how], -(v[:at] || 0)} end)
    |> Enum.find_value(fn {_, _, v} -> v[:description] end)
  end

  def online?(name), do: lookup(name) != []

  @doc """
  Whether another session of `name` than `number` (or a connection with no number) listens
  for requests now: one that takes pushed requests or has a wait open, so the offer round that
  goes on when the caller declines can hand it an unbound request. Not a holder or a child
  session, which take none; not one that listens for nothing (an idle MCP server), which the
  round hands nothing; not one of session `number`'s own: each connection of a session is
  handed what the session is, so its batch showing it too is as usual.
  """
  def listener_beside?(name, number) do
    waits = MapSet.new(lookup({:waiting, name}), &elem(&1, 0))

    Enum.any?(lookup(name), fn {pid, v} ->
      n = Hub.Numbers.of(v)

      pid != self() and not v[:holder] and not (is_binary(n) and Hub.Numbers.child?(n)) and
        not (is_binary(number) and n == number) and how(pid, v, waits) != "none"
    end)
  end

  @doc """
  How a request to `name` reaches it now: "push" (a connection that takes pushed requests: a
  Claude Code channel, the Amp plugin's inbox), "waiting" (a `next` or `inbox --wait` is
  waiting on a connection), or "none" (no connection, or only ones that hear nothing new:
  an MCP server without push, a CLI command, an `ask` waiting for its own answer). Over the
  connections a request not bound to a session is offered to (`reach/2`): a holder and a child
  session take none, so they count for nothing here, as in what `ask` and `status` say.
  """
  def listening(name), do: reach(name, nil).listening

  @doc """
  `listening/1` for an event bound to session `number` (nil: not bound): over the connections
  such an event is offered to, "none" when none of them listens for that kind.
  """
  def listening_in(name, number, kind \\ "request"), do: reach(name, number, kind).listening

  @doc """
  How a request for session `number` (nil: not bound yet) reaches `name` now, over exactly the
  connections `takers/4` offers it to: for a number, that number's and those with no number;
  not bound, all but a child session's. A holder takes nothing. `%{listening, by, listeners,
  numbers}`: the best of "push", "waiting", "none"; the numbers (nil: no number) of the
  connections that listen that way, and of all that listen either way; and the numbers of all
  those connections.
  """
  def reach(name, number), do: reach(name, number, "request")

  defp reach(name, number, kind) do
    waits = MapSet.new(lookup({:waiting, name}), &elem(&1, 0))

    conns =
      lookup(name)
      |> Enum.reject(fn {_pid, v} -> v[:holder] end)
      |> Enum.map(fn {pid, v} -> {how(pid, v, waits, kind), Hub.Numbers.of(v), v.role} end)
      |> Enum.filter(fn {_, n, _} -> for?(number || :bind, n, nil) end)

    # OpenCode can start a turn for name-only mail only with one participating root.
    # Count busy siblings too. An explicit inbox wait still takes mail as usual.
    numbers = conns |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    ambiguous = is_nil(number) and length(numbers) > 1

    conns =
      Enum.map(conns, fn
        {_, "opencode:" <> _ = n, "listener"} when ambiguous -> {"none", n}
        {how, n, _} -> {how, n}
      end)

    listening = conns |> Enum.map(&elem(&1, 0)) |> Enum.min_by(&@rank[&1], fn -> "none" end)
    by = for {how, n} <- conns, how == listening and how != "none", uniq: true, do: n

    listeners = for {how, n} <- conns, how != "none", uniq: true, do: n

    %{
      listening: listening,
      by: by,
      listeners: listeners,
      numbers: numbers
    }
  end

  @doc """
  The same for events of `kind`: "push" when a push connection of `name` takes that kind
  (`hub say` asks for "line"), "waiting" when any connection of `name` waits. For "request",
  `listening/1`, which is what `agents`, `ask` and `status` show.
  """
  def listening(name, "request"), do: listening(name)

  def listening(name, "line"), do: reach(name, nil, "line").listening

  def listening(name, kind) do
    cond do
      Enum.any?(lookup(name), fn {_, v} -> pushes?(v, kind) end) -> "push"
      lookup({:waiting, name}) != [] -> "waiting"
      true -> "none"
    end
  end

  @doc """
  Offer each item to the agent's foreground `inbox` first. If it takes the offer, skip
  the other connections of that session, including its hook. A numbered reader reserves
  unbound requests in its initial batch. For lines and already bound requests, the
  queued offer can still reach the hook too: listing one is not accepting the offer.

  Mark before the read because `offer_each/4` takes its snapshot before it queues the
  offer. A blocked read can delay the hook and other sessions of the name by up to
  11 seconds per item by default (5 seconds to take it, 5 to write and 1 for the reply).
  This does not count as listening until the connection installs the wait (`waiting/2`).
  """
  def front(name, ref), do: Registry.register(__MODULE__, {:front, name}, ref)

  @doc "The calling connection waits for anything new for `name` (its `ref`)."
  def waiting(name, ref), do: Registry.register(__MODULE__, {:waiting, name}, ref)

  @doc "Clear this ref's wait and priority, even if the first read never installed a wait."
  def done_waiting(name, ref) do
    Registry.unregister_match(__MODULE__, {:front, name}, ref)
    Registry.unregister_match(__MODULE__, {:waiting, name}, ref)
  end

  @doc """
  Whether this connection's listener cannot tell how long its session has sat idle, as its last
  wait said (`idle_unknown?`): such a session is not reminded of what it left open.
  """
  def idle_unknown(unknown?) do
    Registry.unregister(__MODULE__, :idle_unknown)
    if unknown?, do: Registry.register(__MODULE__, :idle_unknown, nil)
    :ok
  end

  @doc "How many connections said so (`idle_unknown/1`)."
  def idle_unknown, do: length(lookup(:idle_unknown))

  @doc """
  What this connection's listener last said of its session, for lines said `if_idle`
  (`Hub.say/2`): the word its wait sent (`Hub.Tools`, `inbox`), or "cap" from the hub. "ask"
  says only that it can look, so it keeps the reason said before; nil: it cannot, or no longer
  waits this way. "idle" and "turn" were for the wait that said them alone. Gone with the
  connection.
  """
  def if_idle(name, number, said) do
    key = {:if_idle, name}
    here = for {pid, v} <- lookup(key), pid == self(), v.number == number, do: v

    unless said == "ask" and Enum.any?(here, &(&1.said not in ~w(idle turn))) do
      Registry.unregister(__MODULE__, key)

      if said do
        at = System.monotonic_time(:millisecond)
        Registry.register(__MODULE__, key, %{number: number, said: said, at: at})
      end
    end

    :ok
  end

  @doc """
  What the listeners of `name` that a line for session `to` (nil: not bound) can reach said of
  their sessions (`if_idle/3`): `[%{said, at}]`, `at` in monotonic ms.
  """
  def idle_said(name, to) do
    for {_pid, %{number: n} = v} <- lookup({:if_idle, name}),
        for?(to || :bind, n, nil),
        do: Map.take(v, [:said, :at])
  end

  @doc """
  A line said `if_idle` waits for `name`, session `to`: each listener there that can look is
  told to (`Hub.Conn` ends its open wait with that word; one between two waits finds the line
  at its next).
  """
  def ask_idle(name, to) do
    for {pid, %{number: n}} <- lookup({:if_idle, name}),
        for?(to || :bind, n, nil),
        do: send(pid, :ask_idle)

    :ok
  end

  # Separate from listeners: the task watching a call never takes an offer, even when the
  # session's listener reads and marks it before the task gets to run. No event text crosses.
  def watch_status(name, number, id) do
    Registry.register(__MODULE__, {:status, name}, {number, to_string(id)})
  end

  @doc "Sessions whose passive waits can hear of this request without taking it."
  def status_watchers(%Hub.Call{id: id, to_name: name, to_session: to}) do
    for {_, {number, watched}} <- lookup({:status, name}),
        watched != to_string(id),
        for?(to || :bind, number, nil),
        is_nil(to) or is_binary(number) or Hub.inbox_number(name) in [nil, to],
        uniq: true,
        do: number
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      require Logger
      Logger.error("hub: checking status waits for #{name} failed: #{Exception.message(e)}")
      []
  end

  defp notify_status(name, event, to) do
    for {pid, {number, id}} <- lookup({:status, name}), for?(to, number, nil) do
      case event["meta"] do
        %{"quiet" => true} ->
          :ok

        %{"call_id" => ^id, "kind" => "request"} ->
          :ok

        %{"call_id" => ^id, "kind" => "held"} ->
          send(pid, {:held, event["meta"]["held_at"]})

        %{"call_id" => ^id, "kind" => kind} when kind in ~w(answer cancelled) ->
          send(pid, :changed)

        %{"kind" => "answer", "call_id" => cid, "status" => status} ->
          send(pid, {:other_mail, {"answer", cid, status}, to})

        %{"kind" => kind, "call_id" => cid} = meta ->
          item = {kind, cid, meta["note_id"] || meta["held_at"] || meta["notice"]}
          send(pid, {:other_mail, item, to})

        _ ->
          :ok
      end
    end
  end

  # CLI invocations reconnect. Keep per-call reads and mail identities (never bodies)
  # for no longer than the session's listener history. At the soft limit any session
  # can update existing rows, but a new key must skip reminders rather than repeat them.
  @max_status_reads 50_000
  def repeated_status?(ep, id) do
    key = {{id, ep.name, Hub.Numbers.of(ep)}, :read}
    previous = status_seen(key)
    remember_status(key, true)
    previous == true
  end

  def status_seen(key) do
    guard(fn ->
      case :ets.lookup(Hub.StatusReads, key) do
        [{_, value, _}] -> value
        [] -> if status_full?(), do: :full
      end
    end)
  end

  def remember_status(key, value) do
    guard(fn ->
      size = :ets.info(Hub.StatusReads, :size)

      if size < @max_status_reads or :ets.member(Hub.StatusReads, key) do
        :ets.insert(Hub.StatusReads, {key, value, DateTime.utc_now()})
        if size == @max_status_reads - 1, do: status_full?()
      end
    end)
  end

  defp status_full? do
    full = :ets.info(Hub.StatusReads, :size) >= @max_status_reads

    if full and :ets.insert_new(Hub.Listened, {:status_reads_full, true}) do
      require Logger

      Logger.warning(
        "hub: status reminder limit reached (#{@max_status_reads}); waits skip reminders that no longer fit"
      )
    end

    full
  end

  # The ordered key starts with the call so closing one need not scan all the others.
  def forget_status(id) do
    guard(fn -> :ets.match_delete(Hub.StatusReads, {{{id, :_, :_}, :_}, :_, :_}) end)
  end

  # -- what a session's waits were (in memory, `Hub.Listened`) ---------------------------------
  #
  # By `{name, session number}` (nil: a connection that sends no number): when the first wait
  # for new items (`inbox` with wait_seconds, `next`, a hook) began in that session, and when
  # and why its last one ended. Kept for a day after its last change (`sweep_listened/1`); a hub
  # restart forgets it, so a session in a turn then reads as one with no listener until its
  # next wait.

  @doc false
  def create_listened_table do
    if :ets.whereis(Hub.StatusReads) == :undefined,
      do: :ets.new(Hub.StatusReads, [:named_table, :public, :ordered_set])

    if :ets.whereis(Hub.Listened) == :undefined do
      :ets.new(Hub.Listened, [:named_table, :public, :set])
      :ets.insert(Hub.Listened, {:started, DateTime.utc_now()})
    end
  end

  @doc "Since when the hub knows of waits (its start; nil without the hub tree)."
  def listened_since do
    case guard(fn -> :ets.lookup(Hub.Listened, :started) end) do
      [{:started, at}] -> at
      _ -> nil
    end
  end

  @doc "A wait for new items began on a connection of `name` in session `number`."
  def wait_began(name, number) do
    guard(fn ->
      now = DateTime.utc_now()

      case :ets.lookup(Hub.Listened, {name, number}) do
        [{key, first, ended, why, _}] -> :ets.insert(Hub.Listened, {key, first, ended, why, now})
        [] -> :ets.insert(Hub.Listened, {{name, number}, now, nil, nil, now})
      end
    end)
  end

  @doc """
  That wait ended, and why: "delivered" (it took something new), "timeout" (its own timer),
  "cancelled" (the client gave it up) or "closed" (the connection went).
  """
  def wait_ended(name, number, why) do
    guard(fn ->
      now = DateTime.utc_now()

      case :ets.lookup(Hub.Listened, {name, number}) do
        [{key, first, _, _, _}] -> :ets.insert(Hub.Listened, {key, first, now, why, now})
        [] -> :ok
      end
    end)
  end

  @doc """
  What is known of the waits of `name` in session `number` (nil if it had none since the hub
  started): `%{since: first wait, ended_at: last end or nil, ended: why or nil}`.
  """
  def listened(name, number) do
    case guard(fn -> :ets.lookup(Hub.Listened, {name, number}) end) do
      [{_, first, ended, why, _}] -> %{since: first, ended_at: ended, ended: why}
      _ -> nil
    end
  end

  @doc "What is known of the waits of each of `name`'s sessions: `[{number, listened}]`."
  def listened_all(name) do
    case guard(fn -> :ets.match_object(Hub.Listened, {{name, :_}, :_, :_, :_, :_}) end) do
      rows when is_list(rows) ->
        for {{_, number}, first, ended, why, _} <- rows,
            do: {number, %{since: first, ended_at: ended, ended: why}}

      _ ->
        []
    end
  end

  @doc "Forgets what changed last more than `max_age_s` ago."
  def sweep_listened(max_age_s) do
    cut = DateTime.add(DateTime.utc_now(), -max_age_s, :second)

    # only the row as read: one a wait changed meanwhile stays
    guard(fn ->
      for {_, _, _, _, at} = row <- :ets.tab2list(Hub.Listened),
          DateTime.compare(at, cut) == :lt,
          do: :ets.delete_object(Hub.Listened, row)

      for {_, _, at} = row <- :ets.tab2list(Hub.StatusReads),
          DateTime.compare(at, cut) == :lt,
          do: :ets.delete_object(Hub.StatusReads, row)
    end)

    :ok
  end

  # without the hub tree (a mix task) there is no table
  defp guard(fun) do
    fun.()
  rescue
    ArgumentError -> nil
  end

  @doc """
  The calling connection holds a `listen` of Antigravity conversation `number`: `{seq, ref}`,
  `seq` the order it started in. Gone with the connection's process.
  """
  def listening_for(number, {_seq, _ref} = held),
    do: Registry.register(__MODULE__, {:listen, number}, held)

  @doc "That `listen` ended."
  def done_listening(number, ref),
    do: Registry.unregister_match(__MODULE__, {:listen, number}, {:_, ref})

  @doc "The `listen`s held for conversation `number`: `[{connection pid, {seq, ref}}]`."
  def listens(number) do
    if Process.whereis(__MODULE__), do: Registry.lookup(__MODULE__, {:listen, number}), else: []
  end

  @doc "Whether a `listen` of conversation `number` is held now."
  def listening_for?(number), do: listens(number) != []

  @doc """
  Whether a wait for anything new of session `number` is held under `name` now: a hook's
  listener or an `inbox` that waits, on any connection. Its held `listen`s are none.
  """
  def inbox_waits?(name, number) do
    held = MapSet.new(listens(number), fn {pid, {_seq, ref}} -> {pid, ref} end)

    Enum.any?(lookup({:waiting, name}), fn {pid, ref} ->
      not MapSet.member?(held, {pid, ref}) and session_of(name, pid) == number
    end)
  end

  @doc """
  The calling connection wrote the mail of `name` under its `ref`, and its client has not said
  yet that it showed it. Counted for `ms` at most, or until `handed/2` or the connection's end.
  """
  def handing(name, ref, ms) do
    until = System.monotonic_time(:millisecond) + ms
    Registry.register(__MODULE__, {:handing, name}, {ref, until})
  end

  @doc "The client said so, or the mail was let go."
  def handed(name, ref),
    do: Registry.unregister_match(__MODULE__, {:handing, name}, {ref, :_})

  @doc "Whether mail for session `number` under `name` is being handed over now (`handing/3`)."
  def handing?(name, number) do
    now = System.monotonic_time(:millisecond)

    Enum.any?(lookup({:handing, name}), fn {pid, {_ref, until}} ->
      until > now and session_of(name, pid) == number
    end)
  end

  @doc "The kinds of event a push connection takes for session `number` under `name`."
  def pushed_kinds(name, number) do
    for {_pid, %{push: true, kinds: kinds} = v} <- lookup(name),
        v[:holder] != true and Hub.Numbers.of(v) in [nil, number],
        kind <- kinds,
        uniq: true,
        do: kind
  end

  defp session_of(name, pid) do
    Enum.find_value(lookup(name), fn {p, v} -> if p == pid, do: Hub.Numbers.of(v) end)
  end

  @doc "Names with at least one push connection that takes events of `kind`."
  def push_names(kind) do
    if Process.whereis(__MODULE__) do
      Registry.select(__MODULE__, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.flat_map(fn {name, v} ->
        if is_binary(name) and pushes?(v, kind), do: [name], else: []
      end)
      |> Enum.uniq()
    else
      []
    end
  end

  @doc "The push connections that name `kind`, as `{name, session number or nil}`."
  def push_keys(kind) do
    if Process.whereis(__MODULE__) do
      Registry.select(__MODULE__, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.flat_map(fn {name, v} ->
        if is_binary(name) and pushes?(v, kind), do: [{name, Hub.Numbers.of(v)}], else: []
      end)
      |> Enum.uniq()
    else
      []
    end
  end

  defp pushes?(%{push: true, kinds: kinds}, kind), do: kind in kinds
  defp pushes?(_, _), do: false

  @doc """
  Whether a push connection of `name` takes what is for session `number` (one of that
  number, or one without a number, which is reached by its name).
  """
  def pushes_for?(name, number) do
    Enum.any?(lookup(name), fn {_, v} ->
      v[:push] == true and (is_nil(number) or Hub.Numbers.of(v) in [nil, number])
    end)
  end

  @doc "The session numbers `name`'s connections count as now (`Hub.Numbers`), without nil."
  def numbers(name) do
    lookup(name)
    |> Enum.map(fn {_, v} -> Hub.Numbers.of(v) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  The session numbers of `name`'s connections that listen for requests now (a push connection
  that takes them, or one with a waiting `next`, inbox wait or hook listener), of those a
  request not bound to a session is offered to (`reach/2`). A connection with no number is
  no session: not counted.
  """
  def listening_numbers(name), do: Enum.reject(reach(name, nil).listeners, &is_nil/1)

  @doc "Whether any connection, of any name, counts as session `number` now."
  def serving?(number), do: MapSet.member?(served(), number)

  @doc "The session numbers any connection, of any name, counts as now."
  def served do
    for {_name, v} <- connections(), number = Hub.Numbers.of(v), into: MapSet.new(), do: number
  end

  @doc "Whether a connection of agent process `key` is present (`Hub.Numbers`)."
  def agent_present?(key), do: Enum.any?(connections(), fn {_, v} -> v[:number_key] == key end)

  @doc "The agent processes (`PID@START`, `Hub.Numbers`) some connection belongs to now."
  def agent_processes do
    for {_, %{number_key: key}} <- connections(),
        is_binary(key),
        into: MapSet.new(),
        do: Hub.Numbers.process(key)
  end

  # every connection's `{name, value}` (not the waits)
  defp connections do
    if Process.whereis(__MODULE__) do
      Registry.select(__MODULE__, [{{:"$1", :_, :"$2"}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.filter(fn {name, v} -> is_binary(name) and is_map(v) end)
    else
      []
    end
  end

  @doc """
  The names connections of agent process `process` (`PID@START`, any of its threads too) are
  present under; none for nil.
  """
  def process_names(nil), do: []

  def process_names(process) do
    for {name, %{number_key: key}} <- connections(),
        is_binary(key) and Hub.Numbers.process(key) == process,
        uniq: true,
        do: name
  end

  @doc """
  How many connections of `name` are MCP servers under Codex's shared app server, as their
  attaches said: such a connection has no session number and no push.
  """
  def shared(name), do: Enum.count(lookup(name), fn {_pid, v} -> v[:shared] == true end)

  @doc """
  The names held by connections under Codex's shared app server, each with the folder its
  attach sent: `[{name, folder}]`, a name once per folder (`Hub.SharedMail`).
  """
  def shared_held do
    for {name, %{shared: true, folder: folder}} <- connections(),
        is_binary(folder),
        uniq: true,
        do: {name, folder}
  end

  @doc "Every name with a connection now, each once."
  def online_names, do: connections() |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  @doc "The agent processes (`PID@START`) the connections of `name` belong to, each once."
  def processes(name) do
    for {_pid, %{number_key: key}} <- lookup(name),
        is_binary(key),
        uniq: true,
        do: Hub.Numbers.process(key)
  end

  @doc """
  Whether an `agy` process of `processes` (`PID@START`, nil ones skipped) lists the tool
  `listen` (its MCP server was started with `--listen`), as far as the hub knows: a live
  connection of it said so at attach, or a connection of it called `listen`
  (`Hub.Numbers.listen_called/1`) while one of its connections is present. An `agy` left
  running across a setup that turned listening on, or one whose server is not attached (yet),
  does not: its conversations are not told to call `listen`.
  """
  def offers_listen?(processes) do
    processes = processes |> List.wrap() |> Enum.reject(&is_nil/1)

    processes != [] and
      Enum.any?(connections(), fn {_name, v} ->
        with key when is_binary(key) <- v[:number_key],
             process = Hub.Numbers.process(key),
             true <- process in processes do
          v[:offers_listen] == true or Hub.Numbers.listen_called?(process)
        else
          _ -> false
        end
      end)
  end

  @doc "The names under which connections counting as session `number` are present."
  def names_of(number) do
    for {name, v} <- connections(), Hub.Numbers.of(v) == number, uniq: true, do: name
  end

  @doc "Each connection of `name` that holds a `listen` looks whether to wake its conversation."
  def poke_listens(name) do
    for {pid, _v} <- lookup(name), do: send(pid, :poke_listens)
    :ok
  end

  @doc "Pids of the connections present as `name`."
  def holders(name), do: Enum.map(lookup(name), &elem(&1, 0))

  @doc "Leave presence as `name` (the calling connection)."
  def leave(name) do
    Registry.unregister(__MODULE__, {:front, name})
    Registry.unregister(__MODULE__, {:waiting, name})
    Registry.unregister(__MODULE__, {:if_idle, name})
    Registry.unregister(__MODULE__, name)
  end

  # Mix tasks run without the hub tree: nobody is connected there.
  defp lookup(name) do
    if Process.whereis(__MODULE__), do: Registry.lookup(__MODULE__, name), else: []
  end

  @doc """
  Offer an event to every connection of `name`. Returns how many took it. An answer goes
  first to the connections whose `ask` waits for it, alone when one takes it; so does the
  word that a call is not running (`not_running`), to an `ask` on that call that hears it.

  A connection can be busy for a while: each of its own database steps can wait up to the
  query timeout (30 s) on a busy database. A connection that has not taken the event by the deadline (`:offer_timeout_ms`,
  default 5 s) counts as not delivered, and the caller retries (a session's request or answer
  is retried with backoff and stays in `inbox`). The deadline travels with the offer, so a
  connection that reaches the offer late drops it instead of delivering what the caller has
  already counted as not delivered: the retry is then the only delivery.
  """
  def offer(name, event, to \\ :any), do: taken(takers(name, event, fn -> true end, to))

  # `takers/4` gives a list, or `:held` (an `ask` to several wrote it and holds it unmarked
  # until its result is shown: taken, by one wait) or `:handed_back` (only with a `still_due?`
  # that can say no, which `offer/3` never passes). Its callers only ask `> 0`: shown, or left
  # for `inbox` and the sweep. `:held` counts as taken, so a caller does not take back and
  # offer again, every sweep, what a wait already has.
  @doc false
  def taken(took) when is_list(took), do: length(took)
  def taken(:held), do: 1
  def taken(:handed_back), do: 0

  @doc "An answer offered only to `name`'s connections whose `ask` waits for it (the first round)."
  def offer_waiting(name, event, to \\ :any) do
    # A caller's own cancel or replacement closes its wait without leaving any mail.
    for {pid, {number, id}} <- lookup({:status, name}),
        id == event["meta"]["call_id"],
        for?(to, number, nil),
        do: send(pid, :changed)

    length(offer_each(name, event, :waiting, to))
  end

  @doc """
  `offer/2`, returning how each connection that took the event took it: `%{"how" => "push" |
  "waiting", "harness" => …}` (the harness when the connection said one at attach), with
  `"session"`: the taker's session number, when it has one.

  `to` says which of `name`'s connections it is for (`Hub.Numbers`):
  - `:any`: every one, as before numbers existed;
  - a number: the connections that count as that number, and those without a number;
  - `:bind`: a request not bound to a number yet. Connections are offered it one at a time;
    once one with a number takes it, connections with another number are skipped, so it
    reaches one session.
  A connection without a number is always reached by its name, as before numbers existed
  (an older client, a person's shell, a start-up number the hub did not take): it can take a bound event
  beside the session it is bound to. An answer's first round (the `ask` that waits for it)
  goes by call id alone: the connection waiting on a call is its asker, whatever number it
  counts as now.
  """
  @spec takers(String.t(), map(), (-> boolean()), :any | :bind | String.t()) ::
          [map()] | :handed_back | :held
  def takers(name, event, still_due? \\ fn -> true end, to \\ :any) do
    notify_status(name, event, to)
    Process.put({__MODULE__, :offered}, (Process.get({__MODULE__, :offered}) || 0) + 1)

    # An `ask --wait` for this answer takes it first and alone: the same answer pushed to the
    # name's other connections as well (an Amp plugin's `mcp --push` beside the thread's own
    # `hub ask --wait`) would reach that session twice. Anything else, or an answer no ask
    # took, goes to every connection at once. Left open: an ask that starts waiting between
    # the two rounds gets it in the second, beside the push (twice, as before this change).
    # `still_due?` is asked before that second round of an answer: false (an `await` handed it
    # back meanwhile) returns `:handed_back` and offers it to none. Each connection checks the
    # hold and the delivery mark again when it handles the second round. Another connection can
    # still hand it back between that check and the write.
    # The word that a call is not running goes the same way: an `ask` that waits on that call
    # and hears the word takes it alone (`Hub.Conn`'s `heard/2`), so a session with a push
    # listener beside it is told once; with no such ask, every connection gets it as before.
    # So does a hold: an `ask` on that call that ends at it, or hears it, takes it alone.
    case match?(
           %{"meta" => %{"kind" => kind}} when kind in ["answer", "not_running", "held"],
           event
         ) &&
           offer_each(name, event, :waiting, to) do
      [_ | _] = took -> held(took)
      [] -> if still_due?.(), do: held(offer_each(name, event, :any, to)), else: :handed_back
      false -> offer_each(name, event, :any, to)
    end
  end

  # `:held`: an `ask` to several that confirms (`ack`) wrote the answer and holds it unmarked
  # until its result is shown (`Hub.Conn`); no other connection is offered it meanwhile
  defp held(took) do
    case Enum.reject(took, &(&1 == :held)) do
      [] when took != [] -> :held
      rest -> rest
    end
  end

  @doc """
  How many items this process has offered (`takers/4`) since it last asked; counting starts
  again at 0. For the sweep's line about a slow pass (`Hub.Sweeper`).
  """
  def offered, do: Process.put({__MODULE__, :offered}, 0) || 0

  defp offer_each(name, event, which, to) do
    # One connection at a time, each with its own deadline: a connection stalled on the
    # database does not make the next one (often idle) drop the offer as late.
    # Those with a `front` wait (`front/2`) come first; the other connections of each session
    # whose `front` wait took the item are not offered it (`beside_front?/3`).
    fronts = if which == :waiting, do: MapSet.new(), else: front_pids(name)
    conns = Enum.sort_by(lookup(name), fn {pid, _v} -> not MapSet.member?(fronts, pid) end)

    {took, _bound, told, _front} =
      Enum.reduce(conns, {[], nil, [], []}, fn {pid, v}, {took, bound, told, front} ->
        number = Hub.Numbers.of(v)

        # a holder (an Antigravity MCP server's own connection) takes nothing
        if pid == self() or v[:holder] or (which != :waiting and not for?(to, number, bound)) or
             (event["meta"]["pinned"] == true and number != to) or
             beside_front?(front, number, v[:number_key]) do
          {took, bound, told, front}
        else
          # A report can move this connection while the offer waits in its mailbox.
          # Only a waiting ask goes by call id alone.
          target =
            cond do
              which == :waiting and event["meta"]["pinned"] == true -> {:waiting, number}
              which == :waiting -> :waiting
              to == :bind and is_binary(number) -> {:bind, number}
              true -> {:session, number}
            end

          case offer_one(pid, event, target) do
            [how] ->
              # Keep the number checked before the write, even if it changed during it.
              number = if which == :waiting, do: how["session"] || number, else: number

              how =
                if number, do: Map.put(how, "session", number), else: Map.delete(how, "session")

              front =
                if MapSet.member?(fronts, pid),
                  do: [{number, v[:number_key]} | front],
                  else: front

              {[how | took], bound || number, told, front}

            {:capped, t} ->
              {took, bound, [t | told], front}

            :held ->
              {[:held | took], bound, told, front}

            [] ->
              {took, bound, told, front}
          end
        end
      end)

    # a session's wake cap held it: its sender is told only if no connection took it
    if took == [], do: Hub.WakeCap.tell(told)
    Enum.reverse(took)
  end

  defp front_pids(name) do
    if Process.whereis(__MODULE__),
      do: MapSet.new(Registry.lookup(__MODULE__, {:front, name}), &elem(&1, 0)),
      else: MapSet.new()
  end

  # Whether a connection belongs to a session whose `front` wait took the item: the same
  # session number, or, where one of the two has none (an MCP server on its start-up number),
  # the same agent process. A line goes to every session of the name, so there can be several.
  defp beside_front?(took, number, key), do: Enum.any?(took, &same_session?(&1, number, key))

  defp same_session?({front, _}, number, _) when front != nil and number != nil,
    do: front == number

  defp same_session?({_, front_key}, _number, key), do: is_binary(key) and key == front_key

  # Whether a connection counting as `number` is offered an event for `to`; `bound`: the
  # number of the first connection that took a `:bind` offer.
  # A child session (`Hub.Numbers.child?/1`) takes only what is bound to its own number.
  defp for?(to, number, bound) do
    if is_binary(number) and Hub.Numbers.child?(number),
      do: to == number,
      else: for_any?(to, number, bound)
  end

  defp for_any?(:any, _number, _bound), do: true
  defp for_any?(_to, nil, _bound), do: true
  defp for_any?(:bind, number, bound), do: is_nil(bound) or number == bound
  defp for_any?(to, number, _bound) when is_binary(to), do: number == to

  @doc "`event` offered to the one connection `pid`, of whatever number: whether it took it."
  def offer_to(pid, event), do: offer_one(pid, event, :any) != []

  defp offer_one(pid, event, which) do
    timeout = Hub.config()[:offer_timeout_ms] || 5_000
    deadline = System.monotonic_time(:millisecond) + timeout

    try do
      # After an in-time check the connection writes, and a write to a client that is slow
      # to read can block up to the socket's send timeout. The caller waits that out (plus
      # a second for the reply), so a write that went through is never counted as "not
      # delivered" and sent again; one that times out closes the connection instead.
      grace = Hub.Conn.send_timeout_ms() + 1_000

      case GenServer.call(pid, {:offer, event, deadline, which}, timeout + grace) do
        %{} = how -> [how]
        # a connection that says only that it took it (none does now)
        true -> [%{}]
        # not taken: this session's wake cap held it (`Hub.WakeCap.held/4`, `:defer`)
        {:capped, told} -> {:capped, told}
        :held -> :held
        _ -> []
      end
    catch
      :exit, _ -> []
    end
  end
end
