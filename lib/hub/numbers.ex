defmodule Hub.Numbers do
  @moduledoc """
  Session numbers. A number is `<harness>:<session id>` (`claude:…`, `codex:…`, `amp:…`,
  `antigravity:…`): one per harness session, kept across compaction and resume, new after
  Claude Code's `/clear` or a new Codex thread. An Antigravity number is its conversation's id. The first delivery of a request binds the call to the number of the
  connection that took it (`to_session`), or, for a follow-up (`ask --re N`), the number
  call N went to, bound at the ask; the asker's number is bound at the ask (`from_session`). Everything later on that call goes to connections of that number only.
  An end with no number is reached by its name, as before numbers existed.

  A client states its number at attach (`session`), with where it took it from
  (`session_from`): `hook` (a hook's input), `env` (the environment of a command that just
  started), `plugin` (given by the harness's plugin), `call` (it came with the tool call
  itself: Antigravity puts the conversation's id in each call's `_meta`), `start` (the
  environment of a process that has run since its session started, such as an MCP server:
  stale after `/clear`).

  A child session (an Antigravity subagent: its conversation is its own, with its own number)
  states its root's number too (`session_root`). It counts as a child when that differs from
  its own (`child?/1`, kept while the hub runs): its connections are offered, and its readers
  get, only what is bound to its own number (`Hub.Presence`, `Hub.inbox/2`), never a new
  request to the name it shares with its parent.

  A fresh number (`hook`, `env`, `plugin`) always counts. A `start` number is provisional: it
  becomes its agent process's current number only while nothing fresher is known
  (`report/1`): the process has no number yet, no other process has that one, and the hub has
  not seen the session move on from it (`/clear`). Then it counts as a fresh one does: a
  session with the MCP entry and no hook stamps its asks and gets its own answers. A fresh
  report replaces it: the same number changes nothing, another one is a move (the old one
  ends, as at `/clear`), and a fresh report of the number from another process (a resume
  there) takes it from this one, which is then reached by its name. In plain words: without a
  hook, a session that runs `/clear` keeps its old number until a `hub` command in its shell
  reports the new one; what is bound to the old number still reaches that same process. The
  hub cannot tell a stale start-up number from a resumed session's: when it has not seen the
  session move on (a `/clear` it never heard of, one more than 7 days ago, when its mark has
  expired, or one before a hub restart: but a folder name's database record of its process's
  last fresh number drops a start-up number that differs from it, `Hub.Tools.trusted_start/2`,
  and the process has no number until a fresh report, its hook or a `hub` command in its
  shell), or the number's process is gone (`:gone`, as after
  a resume in a new process), a start-up number is taken, and what is bound to it goes to the
  process that stated it. Of two processes that state one start-up number, the first to
  claim it holds it (one claim at a time per number); the other is reached by its name.

  Each agent process (`Hub.AgentProc` key, as the hub stores it) has one current number, from
  its latest fresh report, else from its start-up claim. Every connection of that process counts as that number, so an MCP
  server started before `/clear` follows its session's new number once a hook or a command
  reports it. A process that runs several sessions at once has a key per session (every Amp
  thread, desktop or terminal, every Antigravity conversation: `PID@START#THREAD`), so one
  session's report never moves another's, and such a number never moves: it ends only with
  its process.

  A number is known to have ended only on a positive sign: its process reported another one
  (`/clear`, a new Codex thread), or its process is gone (`closed/1`, and `sweep/0` for a
  process with no connection left: with it every key of that process that has no
  connection, such as an Amp thread left before). Kept in memory
  beside the current numbers (`ended?/1`) until the number is reported again (a resume). A
  session with no connection (between two hook listeners, or in the middle of a turn) has not
  ended. A restart forgets these marks. `Hub.recover_sessions/2` checks the recorded
  processes of open calls separately, without restoring any number or marking it ended.
  """

  import Ecto.Query, only: [from: 2]
  require Logger

  @table __MODULE__
  @fresh ~w(hook env plugin call)
  @froms ["start" | @fresh]
  @format ~r/\A(?:(?:claude|codex|amp|antigravity):[A-Za-z0-9._-]{1,128}|opencode:ses_[A-Za-z0-9]{1,40})\z/
  # as `Hub.Tools` takes an agent key
  @key_bytes 80
  # how long a start-up claim waits for another claim of its number (`claiming/2`)
  @claim_wait_ms 200

  @doc false
  def create_table do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set])
  end

  @doc """
  What an attach states: `%{key: agent key | nil, number: number | nil, from: source | nil,
  start: number | nil, child: boolean}`. `child`: a fresh number whose `session_root` is
  another well-formed number of the same harness. `number` is the connection's own fresh number: nil for none, a
  malformed one, or a provisional one (`start`, said in `from`, the number in `start`, which
  `report/1` may make its process's current one). The key is its agent process's, as the hub stores it
  (`Hub.AgentProc.key/1`): the attach's `agent` (sent with a name the hub chooses), else its
  `session_agent` (sent with the number whatever the name's source). A `session_agent` that
  names a thread of the `agent`'s own process (terminal Amp: its name is the process's, each
  thread its own number) gives its key, the thread's; one of another process is ignored.
  """
  def stated(msg) when is_map(msg) do
    key = key(Hub.AgentProc.key(msg["agent"]), Hub.AgentProc.key(msg["session_agent"]))
    key = if is_binary(key) and byte_size(key) <= @key_bytes, do: key
    number = msg["session"]

    if is_binary(number) and Regex.match?(@format, number) do
      from = if msg["session_from"] in @froms, do: msg["session_from"], else: "start"
      fresh? = from in @fresh

      %{
        key: key,
        number: if(fresh?, do: number),
        from: from,
        start: if(not fresh?, do: number),
        child: fresh? and child_of?(number, msg["session_root"])
      }
    else
      %{key: key, number: nil, from: nil, start: nil, child: false}
    end
  end

  @doc """
  Whether `number` is a child of `root` (both numbers): `root` is well formed, of the same
  harness, and another session's.
  """
  def child_of?(number, root) do
    is_binary(number) and is_binary(root) and root != number and Regex.match?(@format, root) and
      harness(root) == harness(number)
  end

  defp harness(number), do: number |> String.split(":", parts: 2) |> hd()

  @doc """
  Whether `number` is known to be a child session (an attach said so, `stated/1`): it takes
  only what is bound to it. Kept until its process is found gone.
  """
  def child?(number) when is_binary(number), do: lookup({:child, number}) != []
  def child?(_), do: false

  # The number's key: the session's thread of the agent's process, else the agent's, else the
  # session's.
  defp key(agent, session) do
    with session when is_binary(session) <- session,
         thread when is_binary(thread) <- Hub.AgentProc.thread(session),
         true <- is_nil(agent) or agent <> "#" <> thread == session do
      session
    else
      _ -> agent || session
    end
  end

  @doc """
  Record what a connection states (`stated/1`). A fresh number: returns `{:moved, old}` when
  it replaces another current number of that process (the process now serves another session:
  `/clear`, a new thread; the old one is marked ended, `:moved`, before this returns), else
  `:ok`; the number runs (an end known for it is forgotten), and
  another process that held it provisionally holds it no more. A start-up number: taken as its
  process's current one only while nothing fresher is known (`provisional/2`); `:ok`.
  """
  # current first, then the mark cleared: an end of the number checked in between
  # (`Hub.not_running/2`) finds it current and leaves no mark behind. A move marks the old
  # number before it returns, so a start-up claim of it that comes before the caller's
  # `Hub.not_running/2` is refused, and one that came meanwhile is dropped (`ended/2`).
  # (Between `put_current` and `drop_provisional` the number has two holders for a moment;
  # dropping first would leave it with none, which a claim could take.)
  def report(%{key: key, number: number, from: from} = stated) when is_binary(number) do
    if stated[:child], do: mark_child(number)
    result = if is_binary(key), do: put_current(key, number, from), else: :ok
    running(number)
    drop_provisional(number, key)
    with {:moved, old} <- result, do: moved(key, old)
    result
  end

  def report(%{key: key, start: number}) when is_binary(key) and is_binary(number) do
    provisional(key, number)
    :ok
  end

  def report(_), do: :ok

  # the old number of a move: marked, then checked again, as `Hub.not_running/2` does, so one
  # another process holds fresh (a resume there, before or during this) keeps running. In
  # between, a running number has a mark for a moment, as in `Hub.not_running/2`.
  defp moved(key, old) do
    ended(old, :moved)
    if fresh_holder?(key, old), do: running(old)
  end

  # A start-up number (an MCP server's environment) as its process's current one: when the
  # process has no number (never over a fresh one), no process has this one (fresh or
  # provisional: the first claim stays), and the session did not move on from it (`:moved`, a
  # `/clear` the hub saw: that environment is stale). A number whose process is gone (`:gone`)
  # is taken: a resume in a new process keeps its session id; it runs again.
  #
  # Claims of one number go one at a time (`claiming/2`), so of two the second sees the first.
  # Fresh reports and `ended/2` do not wait for it: each writes first and drops claims after,
  # and a claim inserts first and checks for them after (`keep_claim/2`), so one of the two
  # sees the other.
  defp provisional(key, number) do
    claiming(number, fn ->
      unless current?(number), do: keep_claim(key, number)
      :ok
    end)
  end

  @doc false
  # A claim's second step, under the number's lock once its check passed (public for the
  # tests, which drive a fresh report or a move into the gap): inserted, then kept unless a
  # fresh holder or a move came meanwhile. Clears a `:gone` mark only: a `:moved` one written
  # meanwhile stays (its `ended/2` dropped this claim already).
  def keep_claim(key, number) do
    cond do
      lookup(key) == [] and not room_for?(number) ->
        :ok

      not insert_new(key, number, "start", System.system_time(:millisecond)) ->
        :ok

      moved_on?(number) or fresh_holder?(key, number) ->
        :ets.match_delete(@table, {key, number, "start", :_})
        :ok

      true ->
        :ets.match_delete(@table, {{:ended, number}, :gone, :_, :_})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  # another process holds `number` from a fresh report
  defp fresh_holder?(key, number) do
    :ets.select(@table, [
      {{:"$1", number, :"$2", :_},
       [
         {:andalso, {:is_binary, :"$1"},
          {:andalso, {:"=/=", :"$1", key}, {:"=/=", :"$2", "start"}}}
       ], [true]}
    ]) != []
  rescue
    ArgumentError -> false
  end

  @doc false
  # Runs `fun` holding `number`'s claim lock (public for the tests' interleavings): held for a
  # claim's check and insert only, no I/O in between. A lock whose holder died is taken over.
  # One not freed within `:claim_wait_ms` (the attach waits that long at most) counts as a
  # claim refused, and is logged: the process is reached by its name, as when another holds
  # the number.
  def claiming(number, fun) do
    lock = {:claim, number}
    wait_ms = Keyword.get(Hub.config(), :claim_wait_ms, @claim_wait_ms)

    cond do
      # no hub tree (a mix task): nothing to judge against
      :ets.whereis(@table) == :undefined ->
        fun.()

      lock(lock, System.monotonic_time(:millisecond) + wait_ms, 0) ->
        try do
          fun.()
        after
          :ets.delete_object(@table, {lock, self(), nil, nil})
        end

      true ->
        Logger.warning(
          "hub: a start-up claim of #{number} was dropped: another claim of it held the " <>
            "number's lock for #{wait_ms} ms",
          plain: true
        )

        :ok
    end
  end

  # a few yields first (a claim holds it for microseconds), then a millisecond at a time
  defp lock(lock, deadline, tries) do
    cond do
      :ets.insert_new(@table, {lock, self(), nil, nil}) ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        with [{_, pid, _, _} = held] <- lookup(lock),
             false <- Process.alive?(pid),
             do: :ets.delete_object(@table, held)

        if tries < 20, do: :erlang.yield(), else: Process.sleep(1)
        lock(lock, deadline, tries + 1)
    end
  end

  defp moved_on?(number), do: match?([{_, :moved, _, _}], lookup({:ended, number}))

  # A fresh report of `number` by `key` (nil: a connection with no agent key): any other
  # process that held it provisionally does no more (its connections are reached by name).
  # With no key, that may be the reporter's own process: it is then reached by its name and
  # by that connection's own number, which is better than two holders when it is another.
  defp drop_provisional(number, key) do
    :ets.select_delete(@table, [
      {{:"$1", number, "start", :_}, [{:"=/=", :"$1", {:const, key}}], [true]}
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Compare and swap: an entry another report replaced since it was read is read again, so
  # of two reports at once each sees the number the other left, and each move is told.
  defp put_current(key, number, from) do
    now = System.system_time(:millisecond)

    case lookup(key) do
      [] ->
        cond do
          not room_for?(number) -> :ok
          insert_new(key, number, from, now) -> :ok
          true -> put_current(key, number, from)
        end

      [{_, old, _, _} = entry] ->
        if swap(entry, {key, number, from, now}) do
          if old != number, do: {:moved, old}, else: :ok
        else
          put_current(key, number, from)
        end
    end
  end

  @doc "The number a connection counts as now: its process's current one, else its own."
  def of(%{number_key: key, number: own}), do: (is_binary(key) && current(key)) || own
  def of(_), do: nil

  @doc "The current number of agent process `key`, or nil."
  def current(key) when is_binary(key) do
    case lookup(key) do
      [{_, number, _, _}] -> number
      [] -> nil
    end
  end

  def current(_), do: nil

  # an end is kept this long at most (the table lives as long as the hub)
  @ended_ms 7 * 24 * 3_600_000

  # A failed evidence write must not change routing. Retry on the next report of
  # this same process and session, without writing on every successful attach.
  @doc false
  def retry_process?(number, key), do: lookup({:process_retry, {number, key}}) != []

  @doc false
  def process_retry(number, key, retry?) do
    mark = {:process_retry, {number, key}}

    if retry? do
      now = System.system_time(:millisecond)
      if lookup(mark) == [], do: make_room(:process_retry, @ended_ms, now)
      :ets.insert(@table, {mark, true, nil, now})
    else
      :ets.delete(@table, mark)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Where the current number of `key` came from (`hook`, `env`, `plugin`; `start`: provisional), or nil."
  def current_from(key) when is_binary(key) do
    case lookup(key) do
      [{_, _, from, _}] -> from
      [] -> nil
    end
  end

  def current_from(_), do: nil

  # at most this many marks of each kind (a hook's, or one a stated Antigravity number or key
  # makes), the oldest dropped first
  @marks_max 1_000

  @doc """
  The name an Antigravity session last attached under (`named/2`), or nil: its hook asks for
  its mail (`Hub.mail/2`) with no connection too (a resumed conversation before its first
  hub tool call). Kept a week at most, past the connection and the process.
  """
  def name_of("antigravity:" <> _ = number) do
    case lookup({:name, number}) do
      [{_, name, _, _}] -> name
      _ -> nil
    end
  end

  def name_of(_), do: nil

  @doc """
  A connection of agent process `process` (`PID@START`) called `listen`: its MCP server lists
  the tool, whether or not it said so at attach (a listen it kept and sends again after a hub
  restart is such a call). In memory: a hub
  restart forgets it until the next call. `Hub.Presence.offers_listen?/1` counts it while a
  connection of that process is present.
  """
  def listen_called(process) when is_binary(process) do
    now = System.system_time(:millisecond)

    # a process seen first: older rows of ended ones go (`gone/1` drops a process's own), and
    # the oldest beyond the cap
    if lookup({:listen_called, process}) == [] do
      make_room(:listen_called, @ended_ms, now)
      :ets.insert_new(@table, {{:listen_called, process}, true, nil, now})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Whether a connection of `process` called `listen` (`listen_called/1`)."
  def listen_called?(process) when is_binary(process), do: lookup({:listen_called, process}) != []

  @doc """
  Record that Antigravity session `number` attached as `name` (`name_of/1`). At most
  #{@marks_max} kept, the oldest dropped first.
  """
  def named("antigravity:" <> _ = number, name) when is_binary(name) do
    now = System.system_time(:millisecond)
    if lookup({:name, number}) == [], do: make_room(:name, @ended_ms, now)
    :ets.insert(@table, {{:name, number}, name, nil, now})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def named(_number, _name), do: :ok

  @doc "Session `number` has ended (`why`: `:moved`, `:gone`): known until it is reported again."
  def ended(number, why) when is_binary(number) do
    now = System.system_time(:millisecond)

    :ets.select_delete(@table, [
      {{{:ended, :_}, :_, :_, :"$1"}, [{:<, :"$1", now - @ended_ms}], [true]}
    ])

    # an Antigravity number's end: at most `@marks_max` of them (a client states any number)
    if agy?(number) and lookup({:ended, number}) == [], do: make_room(:ended, @ended_ms, now)
    :ets.insert(@table, {{:ended, number}, why, nil, now})
    # a session that moved on: a start-up claim of its old number that came meanwhile goes
    if why == :moved, do: drop_provisional(number, nil)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Whether session `number` is known to have ended (`ended/2`)."
  def ended?(number) when is_binary(number), do: lookup({:ended, number}) != []
  def ended?(_), do: false

  @doc """
  How session `number` ended (`:moved`, `:gone`), or nil when no end is known in the last
  7 days (a mark older is pruned only by the next `ended/2`).
  """
  def ended_why(number) when is_binary(number) do
    case lookup({:ended, number}) do
      [{_, why, _, at}] -> if at >= System.system_time(:millisecond) - @ended_ms, do: why
      [] -> nil
    end
  end

  def ended_why(_), do: nil

  @doc "Is `number` some agent process's current number (fresh or provisional)?"
  def current?(number) when is_binary(number) do
    :ets.match_object(@table, {:_, number, :_, :_}, 1) != :"$end_of_table"
  rescue
    ArgumentError -> false
  end

  @doc """
  The Antigravity conversations that last attached as `name` (`name_of/1`) and are still
  their `agy` process's current numbers: its process runs, whether or not the conversation
  has a connection now (one closes after 10 idle minutes).
  """
  def antigravity_of(name) when is_binary(name) do
    :ets.select(@table, [
      {{:"$1", :"$2", :_, :_}, [{:is_binary, :"$1"}, {:is_binary, :"$2"}], [:"$2"]}
    ])
    |> Enum.filter(
      &(String.starts_with?(&1, "antigravity:") and name_of(&1) == name and not ended?(&1))
    )
    |> Enum.uniq()
  rescue
    ArgumentError -> []
  end

  @doc """
  What the hub last woke Antigravity conversation `number` for (`Hub.agy_wake/1`): its unread
  items' ids then, or none. Kept as long as an end is, in memory and in the database
  (`hub_wake_marks`), so a hub restart does not wake a conversation again for what it was
  told of: after one, the stored record is read once and kept in memory.
  """
  def woke(number) when is_binary(number) do
    case lookup({:woke, number}) do
      [{_, ids, _before, _at}] -> ids
      [] -> stored_woke(number)
    end
  end

  defp stored_woke(number) do
    since = System.system_time(:millisecond) - @ended_ms

    case Hub.repo().one(
           from m in "hub_wake_marks",
             where: m.number == ^number and m.at >= ^since,
             select: {type(m.ids, :binary), m.at}
         ) do
      {stored, at} ->
        ids = stored_ids(stored)
        # nothing before it to go back to: `unwoke/2` of a wake from before the restart is moot
        :ets.insert(@table, {{:woke, number}, ids, {ids, nil}, at})
        ids

      nil ->
        []
    end
  end

  # The ids of a wake mark as `store_woke/3` writes them: JSON, each id a list of its tag and
  # its values (`["request", 12]`, `["held", 7, "2026-12-08T10:00:00.000000Z"]`). A record that
  # does not read is no mark, also one in the Erlang term format of 0.1.0-pre.29 to pre.32: a
  # mark only stops a second wake for the same arrival. Tags are matched against the list
  # below, never made into atoms.
  @mark_tags ~w(request answer note cancelled undelivered undelivered_again undelivered_last held not_running restart_notice unheld line previous)a
             |> Map.new(&{Atom.to_string(&1), &1})

  @doc false
  def mark_json(ids) when is_list(ids), do: Jason.encode!(Enum.map(ids, &mark_id/1))

  defp mark_id(id) when is_tuple(id) do
    [tag | values] = Tuple.to_list(id)

    [
      Atom.to_string(tag)
      | Enum.map(values, fn
          %DateTime{} = at -> DateTime.to_iso8601(at)
          value -> value
        end)
    ]
  end

  @doc false
  def stored_ids(stored) do
    with {:ok, list} when is_list(list) <- Jason.decode(stored),
         ids when is_list(ids) <- read_ids(list, []) do
      ids
    else
      _ -> []
    end
  end

  defp read_ids([], acc), do: Enum.reverse(acc)

  defp read_ids([[tag | values] | rest], acc) when is_binary(tag) do
    with {:ok, tag} <- Map.fetch(@mark_tags, tag),
         {:ok, values} <- read_values(tag, values) do
      read_ids(rest, [List.to_tuple([tag | values]) | acc])
    else
      _ -> :error
    end
  end

  defp read_ids(_, _), do: :error

  defp read_values(:held, [id, at]) when is_integer(id) and is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, 0} -> {:ok, [id, at]}
      _ -> :error
    end
  end

  defp read_values(:note, [id, call]) when is_integer(id) and is_integer(call),
    do: {:ok, [id, call]}

  defp read_values(tag, [id]) when tag not in [:held, :note] and is_integer(id), do: {:ok, [id]}
  defp read_values(_tag, _values), do: :error

  # The database first: when it fails, nothing is marked in memory either (the caller's
  # database error goes up, as any other).
  defp store_woke(number, ids, now) do
    Hub.repo().insert_all(
      "hub_wake_marks",
      [%{number: number, ids: mark_json(ids), at: now}],
      on_conflict: {:replace, [:ids, :at]},
      conflict_target: :number
    )

    prune_woke(now)
  end

  # Housekeeping, after the mark is in: a prune the database refuses (busy) is left to the
  # next write, rather than failing a mark that is stored already while memory keeps the old
  # one (`woke/3` would raise before it updates memory).
  defp prune_woke(now) do
    Hub.repo().delete_all(from m in "hub_wake_marks", where: m.at < ^(now - @ended_ms))
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.warning("hub: pruning old wake marks failed: #{Exception.message(e)}")
  end

  @doc """
  Record a wake of `number` for `ids`, counted as `token` (nil: uncounted); the previous record
  is kept for `unwoke/2`.
  """
  def woke(number, ids, token) when is_binary(number) and is_list(ids) do
    now = System.system_time(:millisecond)
    before = woke(number)
    store_woke(number, ids, now)

    :ets.select_delete(@table, [
      {{{:woke, :_}, :_, :_, :"$1"}, [{:<, :"$1", now - @ended_ms}], [true]}
    ])

    :ets.insert(@table, {{:woke, number}, ids, {before, token}, now})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The wake of `number` counted as `token` was not carried out: if it is still the last one, the
  record before it counts again (once: a second call, or one for an older wake, changes nothing).
  """
  def unwoke(number, token) when is_binary(number) and is_reference(token) do
    case lookup({:woke, number}) do
      # memory first: a busy database then leaves only the stored mark behind (a restart
      # reads it back), not the conversation unwoken now
      [{key, _ids, {before, ^token}, at}] ->
        :ets.insert(@table, {key, before, {before, nil}, at})
        store_woke(number, before, at)

      _ ->
        true
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def unwoke(_number, _token), do: :ok

  @doc """
  `items` of a wake of `number` were not carried out: they count as new again, also when a later
  wake was recorded meanwhile (`unwoke/2` undoes the last one alone).
  """
  def unwoke_items(number, items) when is_binary(number) and is_list(items) do
    # memory first, as in `unwoke/2`
    with [{key, ids, _before, at}] <- lookup({:woke, number}) do
      :ets.insert(@table, {key, ids -- items, {ids -- items, nil}, at})
      store_woke(number, ids -- items, at)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # an Antigravity conversation id as `agy` makes them: only those get a hook mark
  @conversation ~r/\Aantigravity:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  # how long a check stands, passed or failed: no new one for that conversation and process
  @checked_ms 60 * 60 * 1000
  # a check that could not be made (no pid, `ps` failed or ran too long): tried again after this
  @check_error_ms 60 * 1000
  # a check still marked as running after this was left by a process that died
  # longer than a `ps` may run (`Hub.AgentProc`, killed after 1 s): a lock is purged only once
  # its holder's `ps` cannot be running any more
  @check_lock_ms 5_000

  @doc """
  Whether the hook's question for Antigravity conversation `number` from under agent process
  `process` (`PID@START`) is worth a check (`Hub.AgentProc.above?/2`): an `agy` conversation
  id, not already marked under that process (`seen_under/1`), and no check of the same pair
  since the conversation last ended, in the last hour (a minute when it could not be made;
  `checked/3`). So one conversation costs at most one check per process an hour, passed or
  failed. A process of the same user that sends a false claim for a pair makes it fail and
  delays the real hook's mark by that hour: it cannot make a mark, only hold one back.
  """
  def seen_check?(number, process) when is_binary(number) and is_binary(process) do
    Regex.match?(@conversation, number) and seen_under(number) != process and
      not checked?(number, process)
  end

  def seen_check?(_number, _process), do: false

  defp checked?(number, process) do
    case lookup({:checked, number, process}) do
      [{_, until, _, at}] -> until > System.system_time(:millisecond) and after_end?(number, at)
      [] -> false
    end
  end

  @doc """
  The pair of `seen_check?/2` was checked: `:passed`, `:failed` or `:error` (not made). At most
  #{@marks_max} kept.
  """
  def checked(number, process, outcome) when is_binary(number) and is_binary(process) do
    if Regex.match?(@conversation, number) do
      now = System.system_time(:millisecond)
      until = now + if(outcome == :error, do: @check_error_ms, else: @checked_ms)
      if lookup({:checked, number, process}) == [], do: make_room(:checked, @checked_ms, now)
      :ets.insert(@table, {{:checked, number, process}, until, nil, now})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Takes the one check the hub runs at a time (`ps` is not run twice at once): true when taken,
  false when another runs (the question is then answered without one, and asked again at the
  next model call). Give it back with `check_done/0`.
  """
  def check_start do
    now = System.system_time(:millisecond)

    :ets.select_delete(@table, [
      {{:check_running, :_, :_, :"$1"}, [{:<, :"$1", now - @check_lock_ms}], [true]}
    ])

    :ets.insert_new(@table, {:check_running, self(), nil, now})
  rescue
    ArgumentError -> false
  end

  @doc "Gives back the check `check_start/0` took."
  def check_done do
    :ets.match_delete(@table, {:check_running, self(), :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Antigravity conversation `number` ran under agent process `process` (`PID@START`): its hook
  asked for its mail from under that `agy` (`Hub.Socket`'s `mail`, checked against the asking
  process's own pid). A mark in memory for `session_name`: it is no number (nothing counts as
  that session, nothing is bound or delivered by it), no name and no row. Written only when it
  changes, so its time is when the hub checked it. Pruned after a week, at most #{@marks_max}
  kept.
  """
  def seen(number, process) when is_binary(number) and is_binary(process) do
    if Regex.match?(@conversation, number) do
      now = System.system_time(:millisecond)
      if lookup({:seen, number}) == [], do: make_room(:seen, @ended_ms, now)
      :ets.insert(@table, {{:seen, number}, process, nil, now})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # before a new mark of `kind` (a hook's, or one a stated number or key makes): drop those
  # older than `max_age`, then the oldest beyond the cap. Of ends, only Antigravity numbers'
  # count (another harness's number is the hub's own to end, at `/clear` or a gone process).
  defp make_room(kind, max_age, now) do
    head = if kind == :checked, do: {:checked, :_, :_}, else: {kind, :_}

    :ets.select_delete(@table, [{{head, :_, :_, :"$1"}, [{:<, :"$1", now - max_age}], [true]}])

    rows =
      :ets.select(@table, [{{head, :_, :_, :_}, [], [:"$_"]}])
      |> Enum.filter(fn {key, _, _, _} -> kind != :ended or agy?(elem(key, 1)) end)

    if length(rows) >= @marks_max do
      rows
      |> Enum.sort_by(&elem(&1, 3))
      |> Enum.take(length(rows) - @marks_max + 1)
      |> Enum.each(&drop_mark/1)
    end
  end

  # a mark dropped for room takes its checks along, so the hook's next question marks it again
  defp drop_mark({{:seen, number} = key, _, _, _}) do
    :ets.delete(@table, key)
    :ets.match_delete(@table, {{:checked, number, :_}, :_, :_, :_})
  end

  defp drop_mark({key, _, _, _}), do: :ets.delete(@table, key)

  @doc """
  The process `seen/2` marked for `number`, or nil. A mark from before the conversation ended
  (`ended/2`) does not count; one from after it does (the conversation resumed under another
  `agy`, and its hook asked from there). Nor does one older than a week.
  """
  def seen_under(number) when is_binary(number) do
    case seen_mark(number) do
      {process, _at} -> process
      nil -> nil
    end
  end

  defp seen_mark(number) do
    with [{_, process, _, at}] <- lookup({:seen, number}),
         true <- at >= System.system_time(:millisecond) - @ended_ms,
         true <- after_end?(number, at) do
      {process, at}
    else
      _ -> nil
    end
  end

  defp after_end?(number, at) do
    case lookup({:ended, number}) do
      [{_, _why, _, ended_at}] -> at > ended_at
      [] -> true
    end
  end

  @doc """
  The agent processes (`PID@START`) Antigravity conversation `number` may run under, newest
  first: its current number's keys (none once it ended) and its hook's mark (`seen_under/1`:
  one from after an end counts), by when the hub was told.
  """
  def processes_by_time(number) when is_binary(number) do
    current =
      if ended?(number),
        do: [],
        else:
          :ets.select(@table, [
            {{:"$1", number, :_, :"$2"}, [{:is_binary, :"$1"}], [{{:"$1", :"$2"}}]}
          ])
          |> Enum.map(fn {key, at} -> {process(key), at} end)

    (current ++ List.wrap(seen_mark(number)))
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  rescue
    ArgumentError -> []
  end

  @doc "Drops the ended mark of `number` (it is running after all)."
  def unended(number) when is_binary(number) do
    running(number)
    :ok
  end

  defp running(number) do
    :ets.delete(@table, {:ended, number})
  rescue
    ArgumentError -> true
  end

  @doc """
  A connection of agent process `key` closed. A moment later (`:gone_check_ms`, the harness
  may close its MCP servers just before it exits), when no connection of that process is
  left and the process is gone, its current number is not running (`Hub.not_running/2`), and
  so is that of every other key of the process (`PID@START`, its threads) with no connection
  left: a thread left while the process ran was checked then and found it alive. A closing
  key with no number of its own (an MCP server of the process) checks its process's others.
  """
  def closed(key) do
    # `false` in the tests' config: a check after a test's end would find no database
    with ms when is_integer(ms) <- Keyword.get(Hub.config(), :gone_check_ms, 2_000),
         true <- numbered?(key),
         pid when is_pid(pid) <- Process.whereis(Hub.TaskSup) do
      Task.Supervisor.start_child(Hub.TaskSup, fn ->
        Process.sleep(ms)
        gone(key)
      end)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def gone(key) do
    # the numbers first: a process with none costs no `ps`
    with true <- numbered?(key),
         false <- Hub.Presence.agent_present?(key),
         false <- Hub.AgentProc.alive?(key) do
      # its own first, then its process's others, each on its own (one whose end cannot be
      # told leaves the rest to be told)
      own = if number = current(key), do: [{key, number}], else: []
      Enum.each(own ++ others(key), &left/1)
      # its `agy` ended: what its calls proved goes with it
      :ets.delete(@table, {:listen_called, process(key)})
    end

    :ok
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub: a session's end could not be told: #{Exception.message(e)}")
  end

  @doc """
  The slow check (`Hub.Sweeper`, every `:numbers_sweep_ms`) for the ends no closing
  connection shows: a process that exited more than `:gone_check_ms` after its last
  connection closed, or one that had no connection at its end (a session whose listener was
  stopped, a shell-only Amp thread). Each agent process with a number and no connection of
  any of its keys goes through `gone/1` with one of them, as if that key's last connection had
  just closed: one liveness check (`ps`) per process, and a process that is gone ends with
  all its keys. A process with a connection is not checked, and a live one is left alone
  (with no connection between two turns it has not ended). A check that cannot be made
  counts as running. Returns the number of processes checked.
  """
  def sweep do
    # one snapshot of the connections; a connection of the process that attaches after it is
    # met by `gone/1`'s liveness check first (a process that is gone cannot connect) and by
    # `left/1`'s presence check per key
    idle = Map.drop(processes(), MapSet.to_list(Hub.Presence.agent_processes()))
    Enum.each(idle, fn {_process, [key | _]} -> gone(key) end)
    map_size(idle)
  end

  @doc "Whether any agent process has a number (a sweep has something to look at)."
  def any? do
    :ets.select(@table, [{{:"$1", :_, :_, :_}, [{:is_binary, :"$1"}], [true]}], 1) !=
      :"$end_of_table"
  rescue
    ArgumentError -> false
  end

  # every numbered key, by its process (`PID@START`, the part before `#`)
  defp processes do
    :ets.select(@table, [{{:"$1", :_, :_, :_}, [{:is_binary, :"$1"}], [:"$1"]}])
    |> Enum.group_by(&process/1)
  rescue
    ArgumentError -> %{}
  end

  @doc "The process part of an agent key (`PID@START`, without a thread)."
  def process(key), do: key |> String.split("#", parts: 2) |> hd()

  # `key`, or another key of its process, has a number (the table is read only when `key`
  # itself has none)
  defp numbered?(key), do: is_binary(current(key)) or others(key) != []

  # The other keys of `key`'s process (`PID@START` and `PID@START#…`) with their numbers: one
  # pass over the table, when a process is found gone or a key with no number closes
  defp others(key) do
    process = process(key)
    prefix = process <> "#"

    :ets.select(@table, [{{:"$1", :"$2", :_, :_}, [{:is_binary, :"$1"}], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {k, _} -> k != key and (k == process or String.starts_with?(k, prefix)) end)
  rescue
    ArgumentError -> []
  end

  # a key of a process that is gone: unless a connection has it, the entry read is forgotten
  # (one a new report put meanwhile stays) and its number is not running. The entry goes
  # first: `Hub.not_running/2` tells nothing while the number is some process's current one.
  # When the end could not be told (its calls not read: a database error), the entry is put
  # back, so the next sweep or close tries again; a retry tells each call once (a call told
  # already is neither read again nor told twice). One that fails leaves the others to be told.
  defp left({key, number}) do
    unless Hub.Presence.agent_present?(key) do
      entry = lookup(key)
      forget_entry(key, number)
      forget_child(number)

      try do
        if Hub.not_running(number, :gone) == :error, do: put_back(entry, number)
      rescue
        e in [DBConnection.ConnectionError, Exqlite.Error] ->
          put_back(entry, number)

          Logger.error("hub: a session's end (#{key}) could not be told: #{Exception.message(e)}")
      end
    end
  end

  # the entry as read, unless a report put another for its key meanwhile
  defp put_back([{_key, number, _from, _at} = entry], number), do: insert_new_entry(entry)
  defp put_back(_entry, _number), do: :ok

  defp insert_new_entry(entry) do
    :ets.insert_new(@table, entry)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forget agent process `key` (it has ended)."
  def forget(key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp forget_child(number) do
    :ets.delete(@table, {:child, number})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp forget_entry(key, number) do
    :ets.match_delete(@table, {key, number, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # the row's shape is the table's (a key that is not a string, as an end's): the selects over
  # agent keys never see it
  # renewed at every attach; one no connection renewed for a week goes (a key-less attach is
  # never `left/1`)
  defp mark_child(number) do
    now = System.system_time(:millisecond)
    if lookup({:child, number}) == [], do: make_room(:child, @ended_ms, now)
    :ets.insert(@table, {{:child, number}, true, nil, now})
  rescue
    ArgumentError -> :ok
  end

  defp agy?(number), do: is_binary(number) and String.starts_with?(number, "antigravity:")

  # Room for one more agent key with Antigravity number `number`: at most `@marks_max` (a
  # client states any conversation and thread). Past them the new key's connection is reached
  # by its name and its own number (as when another process holds that number), and the hub
  # logs it. Read only for a key not yet in the table.
  defp room_for?(number) do
    if agy?(number) do
      held =
        :ets.select(@table, [
          {{:"$1", :"$2", :_, :_}, [{:is_binary, :"$1"}, {:is_binary, :"$2"}], [:"$2"]}
        ])
        |> Enum.count(&agy?/1)

      if held >= @marks_max do
        Logger.warning(
          "hub: #{@marks_max} Antigravity conversations are held already; #{number} is " <>
            "reached by its name",
          plain: true
        )
      end

      held < @marks_max
    else
      true
    end
  rescue
    ArgumentError -> true
  end

  defp lookup(key) do
    :ets.lookup(@table, key)
  rescue
    # no hub tree (a mix task): nothing is known
    ArgumentError -> []
  end

  # true also without the table (a mix task): nothing to judge against there
  defp insert_new(key, number, from, at) do
    :ets.insert_new(@table, {key, number, from, at})
  rescue
    ArgumentError -> true
  end

  # `old` replaced by `new` if it is still there as read (same key)
  defp swap(old, new) do
    :ets.select_replace(@table, [{old, [], [{:const, new}]}]) == 1
  rescue
    ArgumentError -> true
  end
end
