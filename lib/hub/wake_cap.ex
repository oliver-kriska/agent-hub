defmodule Hub.WakeCap do
  @moduledoc """
  How often other names may wake one listening session: at most `limit/0` hand-overs in a
  rolling hour (`max_wakes_per_hour`, env `HUB_MAX_WAKES_PER_HOUR`, default 30; 0: off),
  per session number, or per name for a connection without one (`key/1`).

  A wake is one hand-over to a connection: one reply to a wait (`inbox`/`next` with a wait,
  which the Claude Code hook is), however many items it carries, or one pushed event.
  A `status` wait counts a signal about other mail without taking it (`signal/3`), never
  the start or end of a hold on the watched call. Only
  what other names start counts: #{Enum.join(~w(request cancelled note line held), ", ")}.
  Answers, `undelivered` and `not_running` are about the session's own calls: never counted,
  never held; over the cap a wait's batch carries them alone, and what other names sent stays
  held (else two capped sessions that answer and ask back would wake each other). A plain
  `inbox` (no wait) is neither. One item offered to two connections of one session counts
  once; another item on the same call (a later note, a second hold) is a wake of its own
  (`item/1`).

  Over the cap nothing is dropped or refused: the connection does not take the item, so it
  stays in `inbox` (a request stays pending and unbound). The window rolls by itself:
  - a waiting connection has its own timer (`Hub.Conn`), which hands the whole inbox over as
    one batch once a wake is free;
  - for a push connection this counter keeps one timer per session (`{:free, key, tag}`):
    when a wake is free it offers the session's held items again (`drain/2`): its requests
    one by one, oldest first, then the other kinds through the sweep's re-offers. An item
    that comes in the moment a wake frees can take it first: nothing makes it wait.

  Who is told: the sender once per call (`wake_capped` on the call, for its `status` and the
  `undelivered` notice), and only if no connection of the name took it in that offer round;
  the owner once per session per window (`wake_cap_reached`, an event with no call, in
  `tail`); the receiving session once per hold, on the batch or the first
  pushed item that ends it. A batch says what it carries each time; a push says it once a
  window at most.

  Counted in memory, in this process: a hub restart forgets the count, and a looping sender
  then gets another `limit/0`. `held` is what was not taken since the cap was reached; a batch
  clears it (`release/1`), a push takes items out one by one, and the drain drops calls that
  closed or went elsewhere meanwhile. It holds calls, not items: a request and a later note on
  one call count once (`hub held`, `agents` and the notice say calls), and taking either takes
  the call out while the other may still wait; the drain's and the sweep's re-offers read the
  database by kind, so that one still comes. It is forgotten after two windows in which
  nothing was taken or held for the session, with no wake in the last one (the session went away).

  Wakes use the monotonic clock; "until about" times are the wall clock plus what is left.
  On macOS the BEAM reads CLOCK_UPTIME_RAW, which stops while the machine sleeps: a sleep
  stretches the window by its length (from the clock's man page; not measured).

  Asked inside a connection's offer, so a counter that does not answer within
  500 ms counts nothing and holds nothing: a delivery is never stopped by it.
  """
  use GenServer
  require Logger
  import Ecto.Query

  @default 30
  @counted ~w(request cancelled note line held)

  # a drain that did not empty the held set is tried again after this, doubling, at most
  # @retry_max (a push connection that refuses for another reason spins no loop)
  @retry_ms 2_000
  @retry_max 60_000

  @doc "The default cap: wakes per session per rolling hour."
  def default, do: @default

  @doc "The cap in force: `max_wakes_per_hour` in the hub's config (0: off)."
  def limit, do: Keyword.get(Hub.config(), :max_wakes_per_hour, @default)

  @doc false
  # The window's length: an hour, shorter only in tests.
  def window_ms, do: Keyword.get(Hub.config(), :wake_window_ms, 3_600_000)

  @doc "Whether an event of `kind` counts against the receiving session's cap."
  def counted?(kind), do: kind in @counted

  @doc "Whose cap a connection's hand-overs count against: its session number, else its name."
  def key(ep), do: key(ep.name, Hub.Numbers.of(ep))

  defp key(name, nil), do: {:name, name}
  defp key(_name, number), do: {:session, number}

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc """
  What identifies one offered item (an event's `meta`), so two connections of one session
  count it once: its kind, its call, and its note or hold. Nil for a kind that is not counted.
  """
  def item(%{"kind" => kind} = meta),
    do: item({kind, meta["call_id"], meta["note_id"] || meta["held_at"]})

  def item({kind, call_id, detail}) do
    with true <- counted?(kind), id when is_integer(id) <- int(call_id) do
      {kind, id, detail}
    else
      _ -> nil
    end
  end

  def item(_meta), do: nil

  defp int(id) when is_integer(id), do: id

  defp int(id) when is_binary(id) do
    case Integer.parse(id) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  @doc """
  Count one wake for `key` (a connection of `name`), for one pushed or waited `item`
  (`item/1`), or for a batch (nil):
  - `{:ok, token, notice}`: `token` undoes the take (`give_back/2`), leaving a wake shared
    with a status wait counted; `notice` (else nil) for the first pushed item after a hold,
    once a window at most (`notice/1` renders it);
  - `:already`: this item was counted for the session already (another of its connections);
  - `{:capped, free_in_ms}`: nothing counted, `limit/0` wakes are in the window already;
  - `:uncounted`: the cap is off, or the counter did not answer: deliver, nothing to give back.
  """
  def take(key, name, item \\ nil), do: ask({:take, key, name, item}, :uncounted)

  @doc """
  One passive status signal. Any uncounted or already counted item can wake it for free.
  It takes no mail, so it must leave held calls and their notices for the listener.
  """
  def signal(name, number, items) do
    items = MapSet.new(items, &item/1)

    if nil in items,
      do: :uncounted,
      else: ask({:signal, key(name, number), name, items}, :uncounted)
  end

  @doc """
  The wake `take/3` counted as `token` was not used (the item was late, or the write failed):
  it goes back, and so does what that take changed (the item's place among the held, the
  notice).
  """
  def give_back(key, token) when is_reference(token) or elem(token, 0) == :shared do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:give_back, key, token})
    :ok
  end

  def give_back(_key, _token), do: :ok

  @doc """
  The wake `take/3` counted as `token` goes back, and only the wake: its item was taken and
  told in the turn of another item taken with it (a joined Codex push). So the item is not
  held again, and a notice its take gave was said in that turn and is not owed again.
  """
  def give_back_wake(key, token) when is_reference(token) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:give_back_wake, key, token})
    :ok
  end

  def give_back_wake(_key, _token), do: :ok

  @doc """
  Items of the calls `call_ids` stay where they are for `name`'s cap. Each call's sender is
  told once (`wake_capped`), and the owner once per window (`wake_cap_reached`); `:async`
  logs from a task, for a connection inside an offer. Returns `{:first | :again,
  free_in_ms}`: `:first` when a call was not held before.

  `:defer`, for a connection inside an offer round: the owner is told from a task, the senders
  not yet: the third element is what `tell/1` tells them (nil: nothing), once the round ends
  with no connection of the name taking the item (another session may take it in the same
  round, and then nothing was held).
  """
  def held(key, name, call_ids, how) do
    case ask({:hold, key, name, List.wrap(call_ids), how != :defer}, nil) do
      {first, until, free_in, new, reached?} when how == :defer ->
        if reached?, do: start_task(fn -> log_held([], key, name, until, true) end)
        {first, free_in, if(new != [], do: {new, key, name, until})}

      {first, until, free_in, new, reached?} ->
        log = fn -> log_held(new, key, name, until, reached?) end

        if new != [] or reached? do
          if how == :async, do: start_task(log), else: log.()
        end

        {first, free_in}

      # the counter did not answer: look again in a while, not at once
      nil when how == :defer ->
        {:again, 5_000, nil}

      nil ->
        {:again, 5_000}
    end
  end

  @doc "Tells the senders what a session's cap held (`held/4`, `:defer`), from a task."
  def tell(told) do
    case Enum.reject(told, &is_nil/1) do
      [] ->
        :ok

      told ->
        start_task(fn ->
          for {new, key, name, until} <- told, do: log_held(new, key, name, until, false)
        end)

        :ok
    end
  end

  # the task's pid, or nil
  defp start_task(fun) do
    case Task.Supervisor.start_child(Hub.TaskSup, fun) do
      {:ok, pid} -> pid
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp draining?(entry), do: is_pid(entry[:drain]) and Process.alive?(entry.drain)

  defp log_held(new, key, name, until, reached?) do
    session = number(key)
    who = if session, do: "#{name}'s session #{session}", else: name
    now = DateTime.utc_now()

    if reached? do
      Hub.log(
        nil,
        "wake_cap_reached",
        %{kind: "hub", principal: "wake_cap", via: Hub.host()},
        "#{who} reached its wake cap (#{limit()} wakes in a rolling hour, counted since the hub " <>
          "started) at #{clock(now)} UTC; what other names sent it then waited for a wake to free, " <>
          "about #{clock(until)} UTC",
        %{to: name, session: session, until: DateTime.to_iso8601(until), limit: limit()}
      )
    end

    # once per call, however often it is held again (a later note, another session of the name)
    told = told(new)

    for id <- new, id not in told do
      Hub.log(
        id,
        "wake_capped",
        %{kind: "hub", principal: "wake_cap", via: Hub.host()},
        "held at #{clock(now)} UTC by #{who}'s wake cap (#{limit()} wakes in a rolling hour); " <>
          "a wake was due to free at about #{clock(until)} UTC",
        %{to: name, session: session, until: DateTime.to_iso8601(until), limit: limit()}
      )
    end

    :ok
  rescue
    e -> Logger.error("hub: logging the wake cap for #{name} failed: #{Exception.message(e)}")
  end

  defp told([]), do: []

  defp told(ids),
    do:
      Hub.repo().all(
        from e in Hub.Event,
          where: e.call_id in ^ids and e.kind == "wake_capped",
          distinct: true,
          select: e.call_id
      )

  @doc """
  A batch for `key` carries what the cap held: `%{held: n, since: DateTime}` once, then nil
  until the cap holds something again.
  """
  def release(key), do: ask({:release, key}, nil)

  @doc """
  What the cap holds for `key` now, left held: `%{held: n, since: DateTime}`, or nil when it
  holds nothing.
  """
  def held_now(key), do: ask({:held_now, key}, nil)

  @doc """
  What the cap holds for `key` now: `:none`; `:free` (items held, and a wake is free); or
  `:full` (items held, and the window is full).
  """
  def holding(key), do: ask({:holding, key}, :none)

  @doc "The calls still held for `key` are only those of `live` (the others closed, or went elsewhere)."
  def keep(key, live), do: ask({:keep, key, MapSet.new(live)}, :ok)

  @doc "The line that tells a session what its cap held (`release/1`, `take/3`), or nil."
  # an item taken on its own while the cap still holds others (`Hub.Conn`: a request another
  # session of the name could take is not declined for the batch)
  def notice(%{held: n, since: since, beside: true}) do
    "#{n} #{if n == 1, do: "call", else: "calls"} held by this session's wake cap " <>
      "(#{limit()} wakes in a rolling hour) since #{clock(since)} UTC " <>
      "#{if n == 1, do: "is", else: "are"} still held: they come with this session's next wait " <>
      "once a wake is free, and `inbox` lists them now"
  end

  def notice(%{held: n, since: since} = notice) do
    upto = if notice[:pushed], do: "since", else: "from"

    "#{n} #{if n == 1, do: "call was", else: "calls were"} held by this session's wake cap " <>
      "(#{limit()} wakes in a rolling hour) #{upto} #{clock(since)}" <>
      if(notice[:pushed],
        do: " UTC; this is one of them, and `inbox` lists the others still open",
        else: " to #{clock(DateTime.utc_now())} UTC"
      )
  end

  # a batch over the cap that carries only the session's own items (`Hub.Tools`)
  def notice(%{still: n, free_in: free_in}) when n > 0 do
    until = DateTime.add(DateTime.utc_now(), free_in, :millisecond)

    stay = if n == 1, do: "call of other names stays", else: "calls of other names stay"

    "#{n} #{stay} held by this session's wake cap (#{limit()} wakes in a rolling hour); " <>
      "a wake frees at about #{clock(until)} UTC"
  end

  def notice(_), do: nil

  @doc """
  The sessions capped now: `%{name, session, held, until}` each (`session` nil for a name),
  for `agents` and `hub held`.
  """
  def capped, do: ask(:capped, [])

  @doc """
  Of the cap keys `keys` (`key/1`), those whose window is full now, whether or not they hold
  anything yet: `%{key => when a wake frees}`. Counts nothing (what `ask` and `status` say of
  a callee, `Hub.Tools.callee/2`); `%{}` with the cap off or the counter not answering.
  """
  def full(keys), do: ask({:full, keys}, %{})

  @doc "The capped entries of `name` (`capped/0`)."
  def capped(name), do: Enum.filter(capped(), &(&1.name == name))

  @doc """
  `agents`' `wake_cap` field per name, from one `capped/0` list, for the names the cap holds
  items for now. The count is this hub's since it started, and it says so.
  """
  def agents_fields(list \\ capped()) do
    list
    |> Enum.group_by(& &1.name)
    |> Map.new(fn {name, entries} ->
      {name,
       Enum.map_join(entries, "; ", fn c ->
         "#{if c.session, do: "session #{c.session}: ", else: ""}#{c.held} held; a wake frees " <>
           "at about #{clock(c.until)} UTC"
       end) <> " (#{limit()} wakes in a rolling hour, counted since the hub started)"}
    end)
  end

  @doc """
  A wake is free for `key` again while it holds items for a push connection: its held calls
  that are still for it are offered again (`Hub.reoffer/2`: requests one by one, oldest
  first, then the sweep's re-offers of the other kinds), after the ones that closed or went
  elsewhere are dropped.
  """
  def drain(key, name) do
    number = number(key)
    keep(key, live(Hub.inbox(name, number)))
    Hub.reoffer(name, number)
  rescue
    e ->
      Logger.error(
        "hub: offering what the wake cap held for #{name} failed: #{Exception.message(e)}"
      )
  end

  @doc """
  The calls of an `inbox` (`Hub.inbox/2`) that the cap counts and could hold: pending
  requests, notes not shown, cancels, lines (not a quiet one: it wakes nothing) and holds.
  """
  def live(inbox) do
    lines = Enum.reject(Map.get(inbox, :lines, []), &Map.get(&1, :quiet, false))

    for(c <- inbox.requests, c.status == "pending", do: c.id) ++
      Enum.map(inbox.cancelled ++ lines ++ Map.get(inbox, :held, []), & &1.id) ++
      for(n <- Map.get(inbox, :notes, []), not n.shown, do: n.call_id)
  end

  defp ask(msg, default) do
    limit = limit()
    # how long a caller waits on the counter: half a second (longer only in tests)
    timeout = Keyword.get(Hub.config(), :wake_cap_timeout_ms, 500)

    # the deadline travels with it: a call the caller stopped waiting for changes nothing
    deadline = System.monotonic_time(:millisecond) + timeout

    # `:late`: it reached the counter past the deadline, just before the call's own timeout
    with true <- limit > 0 and Process.whereis(__MODULE__) != nil,
         reply when reply != :late <-
           GenServer.call(__MODULE__, {msg, limit, window_ms(), deadline}, timeout) do
      reply
    else
      _ -> default
    end
  catch
    # a stuck or restarting counter never stops a delivery
    :exit, _ -> default
  end

  @doc """
  Whether a reminder to an idle session may go out now (`Hub.still_open/3`): one in `gap` ms,
  all sessions together, so that many resumed at once are not all woken at once. The others ask
  again with their next wait.
  """
  def reminder?(gap) do
    GenServer.call(__MODULE__, {:reminder, gap}, 500)
  catch
    :exit, _ -> false
  end

  defp clock(at), do: Calendar.strftime(at, "%H:%M")

  defp number({:session, n}), do: n
  defp number(_), do: nil

  @impl true
  def init(state), do: {:ok, state}

  # kept beside the state, whose keys are the sessions
  @impl true
  def handle_call({:reminder, gap}, _from, state) do
    now = System.monotonic_time(:millisecond)
    last = Process.get(:last_reminder)
    free? = last == nil or now - last >= gap
    if free?, do: Process.put(:last_reminder, now)
    {:reply, free?, state}
  end

  def handle_call({msg, max, window, deadline}, _from, state) do
    # read here, not by the callers, so the wakes stay in order
    now = System.monotonic_time(:millisecond)

    # the caller has given up (`ask/2` timed out): counting or holding now would count a wake
    # nobody gives back; its reply is dropped anyway
    if now >= deadline do
      {:reply, :late, state}
    else
      state = prune(state, now, window)
      {reply, state} = run(msg, now, max, window, state)
      {:reply, reply, state}
    end
  end

  @impl true
  def handle_cast({:give_back, key, token}, state) do
    with %{^key => entry} <- state,
         {%{at: at, undo: undo}, wakes} <- pop_wake(entry.wakes, token) do
      entry = %{entry | wakes: wakes}

      # what that take changed: the item is held again (and a push timer carries it), and a
      # notice it gave is owed again, unless a later take told one since
      entry =
        if undo.held?,
          do:
            arm(
              %{
                entry
                | held: MapSet.put(entry.held, undo.call_id),
                  since: entry.since || undo.since
              },
              key,
              @retry_ms
            ),
          else: entry

      entry =
        if undo.told? and entry.told_at == at, do: %{entry | told_at: undo.told_at}, else: entry

      {:noreply, Map.put(state, key, entry)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:give_back_wake, key, token}, state) do
    with %{^key => entry} <- state,
         {_wake, wakes} <- pop_wake(entry.wakes, token) do
      {:noreply, Map.put(state, key, %{entry | wakes: wakes})}
    else
      _ -> {:noreply, state}
    end
  end

  # A failed push can owe a held notice even though status already used the wake.
  # A joined push gives back only a wake of its own, so give_back_wake/2 ignores this token.
  defp pop_wake(wakes, {:shared, take}), do: {take, wakes}

  defp pop_wake(wakes, token) do
    case Enum.split_with(wakes, &(&1.token == token)) do
      {[wake], rest} -> {wake, rest}
      _ -> nil
    end
  end

  # A session's push timer (`arm/3`): a wake may be free. Only the entry's current timer
  # counts (`tag`): one replaced after it fired still delivers its message.
  @impl true
  def handle_info({:free, key, tag}, state) do
    cap = limit()
    window = window_ms()
    now = System.monotonic_time(:millisecond)
    state = prune(state, now, window)

    case state do
      %{^key => %{held: held, tag: ^tag} = entry} when cap > 0 ->
        entry = %{entry | timer: nil, tag: nil}

        cond do
          MapSet.size(held) == 0 ->
            {:noreply, Map.put(state, key, entry)}

          # nothing pushes for it now: its waits have timers of their own, and a connection
          # that attaches is woken (`Hub.wake/2`)
          not Hub.Presence.pushes_for?(entry.name, number(key)) ->
            {:noreply, Map.put(state, key, entry)}

          length(entry.wakes) >= cap ->
            {:noreply, Map.put(state, key, arm(entry, key, free_in(entry, now, window) + 1))}

          true ->
            # one drain per session at a time: a second beside a slow one would offer a newer
            # request before the first got to it
            drain =
              if draining?(entry),
                do: entry.drain,
                else: start_task(fn -> drain(key, entry.name) end)

            retry = min(max(entry.retry * 2, @retry_ms), @retry_max)

            {:noreply,
             Map.put(state, key, arm(Map.merge(entry, %{retry: retry, drain: drain}), key, retry))}
        end

      # the cap was turned off meanwhile: the timer is spent, so a later `arm/3` arms anew
      %{^key => %{tag: ^tag} = entry} ->
        {:noreply, Map.put(state, key, %{entry | timer: nil, tag: nil})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # one timer per entry; a sooner deadline replaces a later one (a retry backed off to 60 s
  # does not keep a freshly held item from a wake free sooner)
  defp arm(%{timer: nil} = entry, key, ms) do
    tag = make_ref()
    %{entry | timer: Process.send_after(self(), {:free, key, tag}, max(ms, 1)), tag: tag}
  end

  defp arm(%{timer: timer} = entry, key, ms) do
    case Process.read_timer(timer) do
      left when is_integer(left) and left <= ms ->
        entry

      # it fired: its message is on the way, and drains or re-arms when it comes
      false ->
        entry

      _ ->
        Process.cancel_timer(timer)
        arm(%{entry | timer: nil, tag: nil}, key, ms)
    end
  end

  defp entry(state, key, name),
    do:
      Map.get(state, key, %{
        name: name,
        wakes: [],
        held: MapSet.new(),
        since: nil,
        told_at: nil,
        reached_at: nil,
        seen_at: nil,
        timer: nil,
        tag: nil,
        retry: 0,
        drain: nil
      })

  defp run({mode, key, name, offered}, now, max, window, state) when mode in [:take, :signal] do
    entry = entry(state, key, name)
    item = if mode == :take, do: offered, else: Enum.at(offered, 0)
    call_id = if mode == :take && item, do: elem(item, 1)
    held? = call_id != nil and MapSet.member?(entry.held, call_id)

    counted? =
      case mode do
        :signal -> Enum.any?(entry.wakes, &(&1.item in offered))
        :take -> item != nil and Enum.any?(entry.wakes, &(&1.item == item))
      end

    cond do
      counted? and not held? ->
        {:already, state}

      not counted? and length(entry.wakes) >= max ->
        {{:capped, free_in(entry, now, window)}, state}

      true ->
        # the first pushed item after a hold says what was held, once a window at most
        tell? =
          held? and entry.since != nil and
            (is_nil(entry.told_at) or now - entry.told_at >= window)

        notice =
          if tell?, do: %{held: MapSet.size(entry.held), since: entry.since, pushed: true}

        token = make_ref()

        wake = %{
          at: now,
          item: item,
          token: token,
          undo: %{
            call_id: call_id,
            held?: held?,
            since: entry.since,
            told?: tell?,
            told_at: entry.told_at
          }
        }

        # A signal took no mail. The listener still takes the held call and its notice,
        # but must neither charge another wake nor refund the signal if its write fails.
        {token, wakes} =
          if counted?, do: {{:shared, wake}, entry.wakes}, else: {token, entry.wakes ++ [wake]}

        entry = %{
          drop_held(entry, call_id)
          | name: name,
            wakes: wakes,
            told_at: if(tell?, do: now, else: entry.told_at),
            seen_at: now,
            retry: 0
        }

        {{:ok, token, notice}, Map.put(state, key, entry)}
    end
  end

  defp run({:hold, key, name, call_ids, mark?}, now, max, window, state) do
    entry = entry(state, key, name)

    new =
      call_ids
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(entry.held, &1))

    # the senders not told yet, whichever session of the name held their call (two sessions
    # holding one call at once log once; the ledger check in `log_held/5` covers a restart).
    # A deferred hold (`:defer`) marks nothing: its round may end with another session taking
    # the call, and then a later hold must still tell; `log_held/5`'s check dedupes it.
    told = Map.get(state, :told, %{})
    tell = Enum.reject(new, &Map.has_key?(told, &1))

    state =
      if mark?, do: Map.put(state, :told, Map.merge(told, Map.new(tell, &{&1, now}))), else: state

    free_in = free_in(entry, now, window)
    until = DateTime.add(DateTime.utc_now(), free_in, :millisecond)
    # the owner hears once a window at most
    reached? = new != [] and (is_nil(entry.reached_at) or now - entry.reached_at >= window)

    entry = %{
      entry
      | held: Enum.into(new, entry.held),
        since: entry.since || DateTime.utc_now(),
        reached_at: if(reached?, do: now, else: entry.reached_at),
        seen_at: now
    }

    # held while the window is full: try again as the oldest wake leaves it; a hold with a
    # wake free (one given back meanwhile) never arms a timer sooner than a retry
    ms = if length(entry.wakes) >= max, do: free_in + 1, else: Kernel.max(entry.retry, @retry_ms)
    first = if new == [], do: :again, else: :first
    {{first, until, free_in, tell, reached?}, Map.put(state, key, arm(entry, key, ms))}
  end

  defp run({:release, key}, _now, _max, _window, state) do
    case state do
      %{^key => %{since: %DateTime{} = since} = entry} ->
        if entry.timer, do: Process.cancel_timer(entry.timer)

        {%{held: MapSet.size(entry.held), since: since},
         Map.put(state, key, %{
           entry
           | held: MapSet.new(),
             since: nil,
             timer: nil,
             tag: nil,
             retry: 0
         })}

      _ ->
        {nil, state}
    end
  end

  defp run({:held_now, key}, _now, _max, _window, state) do
    case state do
      %{^key => %{held: held, since: %DateTime{} = since}} ->
        if MapSet.size(held) > 0,
          do: {%{held: MapSet.size(held), since: since}, state},
          else: {nil, state}

      _ ->
        {nil, state}
    end
  end

  defp run({:holding, key}, _now, max, _window, state) do
    case state do
      %{^key => %{held: held, wakes: wakes}} ->
        cond do
          MapSet.size(held) == 0 -> {:none, state}
          length(wakes) >= max -> {:full, state}
          true -> {:free, state}
        end

      _ ->
        {:none, state}
    end
  end

  defp run({:keep, key, live}, _now, _max, _window, state) do
    case state do
      %{^key => entry} ->
        held = MapSet.intersection(entry.held, live)
        entry = %{entry | held: held}

        entry =
          if MapSet.size(held) == 0, do: %{entry | since: nil, retry: 0}, else: entry

        {:ok, Map.put(state, key, entry)}

      _ ->
        {:ok, state}
    end
  end

  defp run({:full, keys}, now, max, window, state) do
    full =
      for key <- keys,
          %{wakes: wakes} = entry <- [state[key]],
          length(wakes) >= max,
          into: %{},
          do: {key, DateTime.add(DateTime.utc_now(), free_in(entry, now, window), :millisecond)}

    {full, state}
  end

  defp run(:capped, now, max, window, state) do
    list =
      for {{_, _} = key, entry} <- state,
          length(entry.wakes) >= max,
          MapSet.size(entry.held) > 0 do
        %{
          name: entry.name,
          session: number(key),
          held: MapSet.size(entry.held),
          until: DateTime.add(DateTime.utc_now(), free_in(entry, now, window), :millisecond)
        }
      end

    {Enum.sort_by(list, &{&1.name, &1.session}), state}
  end

  defp drop_held(entry, nil), do: entry

  defp drop_held(entry, call_id) do
    held = MapSet.delete(entry.held, call_id)

    if MapSet.size(held) == 0,
      do: %{entry | held: held, since: nil},
      else: %{entry | held: held}
  end

  # ms until the oldest wake in the window leaves it (0 when one is free)
  defp free_in(%{wakes: [%{at: oldest} | _]}, now, window), do: max(oldest + window - now, 0)
  defp free_in(_entry, _now, _window), do: 0

  # Wakes that left the window go; an entry with none left goes too, unless it holds items:
  # those wait for the batch or the pushes that carry them. Two windows with nothing taken or
  # held for the session, none is coming (it went away): forgotten.
  defp prune(state, now, window) do
    Enum.reduce(state, %{}, fn
      # the calls whose senders were told, remembered two windows
      {:told, told}, acc ->
        Map.put(acc, :told, Map.reject(told, fn {_, t} -> t + 2 * window <= now end))

      {key, entry}, acc ->
        wakes = Enum.drop_while(entry.wakes, &(&1.at + window <= now))

        # the owner's event of this window is remembered while the window lasts
        reached? = is_integer(entry.reached_at) and entry.reached_at + window > now

        if wakes == [] and not reached? and
             (MapSet.size(entry.held) == 0 or is_nil(entry.seen_at) or
                now - entry.seen_at >= 2 * window) do
          if entry.timer, do: Process.cancel_timer(entry.timer)
          acc
        else
          Map.put(acc, key, %{entry | wakes: wakes})
        end
    end)
  end
end
