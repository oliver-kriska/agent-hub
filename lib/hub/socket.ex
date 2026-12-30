defmodule Hub.Socket do
  @moduledoc """
  The hub's only listener: a Unix socket (0600, this OS user only; JSON lines). Nothing is
  exposed on the network; other machines are reached through Rex (`Hub.Peers`).

  An endpoint connects with `{"type":"attach","name":…,"harness":…,"push":bool}` as its first
  line: a Claude Code / Amp / Codex session through `priv/hub/hub.exs mcp`, or a one-off CLI
  call. A push connection may add `"push_kinds":[…]`, the kinds of event it renders
  (`Hub.Tools.push_kinds/1`); without it, it gets the four a pre.11 client knows, and the
  welcome says which it gets (`"push_kinds"`). Any attach may add `"folder"`, the client's
  working folder, which `agents` shows for a session (`Hub.Tools.attach/1`). A name is
  owned: the first attach gets a secret (once, in `welcome`; `bin/hub` keeps it in
  `var/hub/names/NAME`), later attaches must send it or take the name over
  (`Hub.Tools.attach/1`). It is stamped as `session` (or its registered kind). Same-user
  trust still bounds this: anyone who can open the socket can read the secret files too, so
  ownership keeps sessions from colliding by mistake, not a hostile local user out.

  Every `welcome` says which build is running (`"build"`, `Hub.Build`), so a client can tell a
  hub that was not restarted after an upgrade, and, from a hub that watches its install
  (`Hub.Upgrade`), what is installed and whether the hub restarts onto it by itself
  (`"upgrade"`), so the client knows which side needs a restart, if any.

  **The wire only grows.** Sessions keep an older `hub mcp` or `next` running across an
  upgrade (`Hub.Upgrade` restarts the hub, never its clients), so a hub must serve the
  clients of earlier releases: message types and fields are only ever added, never removed,
  renamed or given another meaning. test/hub/wire_compat_test.exs pins what a pre.8 client
  sends and reads.
  """
  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def socket_path, do: Application.fetch_env!(:hub, :hub_socket)

  @impl true
  def init(_opts) do
    path = socket_path()

    with {:path, nil} <- {:path, path_error(path)},
         {:ok, lsock} <- open(path) do
      File.chmod!(path, 0o600)
      {:ok, %File.Stat{inode: inode, uid: uid}} = File.lstat(path)

      if why = writable_parent(path, uid) || open_dirs(path, uid),
        do: Logger.warning("hub: " <> why, plain: true)

      me = self()
      acceptor = spawn_link(fn -> accept_loop(lsock, me) end)

      {:ok,
       %{
         lsock: lsock,
         acceptor: acceptor,
         inode: inode,
         silent_timer: nil,
         silent_count: 0,
         silent_pid: nil
       }}
    else
      {:path, why} -> stop(:socket_path_too_long, why)
      {:error, why} -> stop(:listen_failed, why)
    end
  end

  defp stop(tag, why) do
    Logger.error("hub: cannot listen: " <> why)
    {:stop, {tag, why}}
  end

  # Report the first silent client immediately, then at most one count each minute,
  # even if the burst ended before the minute was up. No connection waits for logging.
  @impl true
  def handle_cast({:silent, ms, pid}, %{silent_timer: nil} = state) do
    Logger.info(fn ->
      limit = if rem(ms, 1_000) == 0, do: "#{div(ms, 1_000)} s", else: "#{ms} ms"
      client = if pid, do: " (client PID #{pid})"
      "hub: closed a connection that sent no attach within #{limit}#{client}"
    end)

    {:noreply, silent_minute(state)}
  end

  def handle_cast({:silent, _, pid}, state),
    do:
      {:noreply,
       %{state | silent_count: state.silent_count + 1, silent_pid: pid || state.silent_pid}}

  @impl true
  def handle_info({:timeout, ref, :silent}, %{silent_timer: ref, silent_count: 0} = state),
    do: {:noreply, %{state | silent_timer: nil}}

  def handle_info({:timeout, ref, :silent}, %{silent_timer: ref, silent_count: n} = state) do
    client = if state.silent_pid, do: " (last known client PID #{state.silent_pid})"

    Logger.info(
      "hub: in the last minute closed #{n} more connection#{if n != 1, do: "s"} that sent no attach#{client}"
    )

    {:noreply, silent_minute(state)}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp silent_minute(state),
    do: %{
      state
      | silent_timer: :erlang.start_timer(60_000, self(), :silent),
        silent_count: 0,
        silent_pid: nil
    }

  @doc """
  The reason a Unix socket path cannot be used (`sun_path`: 104 bytes with its NUL on macOS
  and the BSDs, 108 on Linux), or nil. `:gen_tcp` itself only says `:einval` or `:badarg`.
  """
  def path_error(path) do
    limit = if match?({:unix, :linux}, :os.type()), do: 107, else: 103

    if byte_size(path) > limit,
      do:
        "socket path too long (#{byte_size(path)} bytes, limit #{limit}): #{path}; " <>
          "set a shorter `config :hub, hub_socket:`"
  end

  @doc """
  Binds the listening socket at `path`. A file already there is removed only when it is a
  socket nothing answers on (one a dead hub left). If a hub answers, this one refuses rather
  than unlink the live socket from under its attached sessions; anything else (not a socket,
  or it cannot be checked) is left in place too.

  Best effort: two hubs started in the same few microseconds can still both get past the
  check; one started by mistake later cannot.
  """
  def open(path) do
    result =
      with :ok <- mkdirs(dirs(path)),
           {:error, :eaddrinuse} <- listen(path),
           :stale <- probe(path, 1) do
        File.rm(path)
        listen(path)
      end

    case result do
      {:error, reason} when not is_binary(reason) ->
        {:error, "cannot listen on #{path}: #{inspect(reason)}"}

      result ->
        result
    end
  end

  # The socket's directory and hub/names under it (where bin/hub keeps the names' secrets).
  defp dirs(path) do
    dir = Path.dirname(path)
    [dir, Path.join(dir, "hub"), Path.join([dir, "hub", "names"])]
  end

  # Every directory this creates (missing parents too) is 0700; one already there is left as
  # it is: the hub does not chmod what it did not make.
  defp mkdirs(dirs) do
    Enum.reduce_while(dirs, :ok, fn dir, :ok ->
      missing =
        dir
        |> Stream.iterate(&Path.dirname/1)
        |> Enum.take_while(&(not File.exists?(&1)))

      with :ok <- File.mkdir_p(dir),
           :ok <- Enum.reduce_while(missing, :ok, &chmod_private/2) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, "cannot create #{dir}: #{inspect(reason)}"}}
      end
    end)
  end

  defp chmod_private(dir, :ok) do
    case File.chmod(dir, 0o700) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  @doc "Startup advice only. The standalone client makes its own trust check on every connection."
  def writable_parent(path, uid) do
    dir = Path.dirname(path)

    [dir, Hub.Endpoint.real_path(dir)]
    |> Enum.uniq()
    |> Enum.find_value(fn target ->
      target
      |> Path.split()
      |> Enum.scan(&Path.join(&2, &1))
      |> Enum.find_value(fn parent ->
        with {:ok, %File.Stat{mode: mode, uid: owner, type: :directory}} <- File.lstat(parent),
             true <- Bitwise.band(mode, 0o022) != 0,
             sticky = Bitwise.band(mode, 0o1000) != 0,
             true <- not sticky or parent == target do
          fix =
            if owner == uid and not sticky,
              do: "run `chmod go-w #{sh_quote(parent)}`, or ",
              else: ""

          "untrusted socket: #{parent} is writable by group or others; clients will refuse #{path}. " <>
            "For the person running the hub, to fix: #{fix}use a socket in a directory only you can change (--socket, HUB_SOCKET or HUB_HOME)"
        else
          _ -> nil
        end
      end)
    end)
  end

  defp sh_quote(path) do
    if path =~ ~r{\A[A-Za-z0-9_./-]+\z},
      do: path,
      else: "'" <> String.replace(path, "'", ~S('\'')) <> "'"
  end

  @doc """
  One line naming the hub's directories that others could change (writable by group or
  others, or owned by someone other than the hub's user `uid` or root), or nil. Whoever can
  change them can replace the socket or read and plant the names' secrets; `bin/hub` refuses
  to send a secret to a socket whose directory others can change.
  """
  def open_dirs(path, uid) do
    bad =
      for dir <- dirs(path),
          {:ok, %File.Stat{mode: mode, uid: owner}} <- [File.stat(dir)],
          Bitwise.band(mode, 0o022) != 0 or owner not in [uid, 0],
          do: "#{dir} (#{Integer.to_string(Bitwise.band(mode, 0o777), 8)})"

    if bad != [],
      do:
        "directories others can change: #{Enum.join(bad, ", ")}; the socket and the " <>
          "names' secrets are not private there (chmod go-w, or move the socket)"
  end

  defp listen(path),
    do:
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, path},
        packet: :line,
        active: false,
        reuseaddr: true,
        # macOS also answers ECONNREFUSED when the queue is full: a busy hub must not look dead
        backlog: 128,
        buffer: 1_048_576
      ])

  # Only a socket is ever removed (Linux refuses a connect to a plain file with ECONNREFUSED
  # too). The live hub's `Hub.Conn` for the probe stops once it sees the close. A listener that
  # answers is asked once more after 100 ms: a restart of this process in the same BEAM can
  # come before the port of the one that died is closed.
  defp probe(path, retries) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :other}} ->
        connect_probe(path, retries)

      {:ok, %File.Stat{type: type}} ->
        {:error, "#{path} is not a socket (#{type}); left in place"}

      {:error, :enoent} ->
        :stale

      {:error, reason} ->
        cannot_check(path, reason)
    end
  end

  defp connect_probe(path, retries) do
    case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1_000) do
      {:ok, sock} when retries > 0 ->
        :gen_tcp.close(sock)
        Process.sleep(100)
        probe(path, retries - 1)

      {:ok, sock} ->
        :gen_tcp.close(sock)
        {:error, already(path)}

      {:error, reason} when reason in [:econnrefused, :enoent] ->
        :stale

      {:error, reason} ->
        cannot_check(path, reason)
    end
  end

  defp already(path),
    do:
      "a hub is already listening on #{path}; stop it first, or set another " <>
        "`config :hub, hub_socket:`"

  @doc """
  The refusal line when a hub answers on `path`, else nil: the early check of a hub start,
  before it writes anything. Read-only: it connects and closes (the live hub's `Hub.Conn`
  stops at the close); a socket nobody answers on, a missing one or anything it cannot
  check is left for `open/1` to judge.
  """
  def live(path) do
    with {:ok, %File.Stat{type: :other}} <- File.lstat(path),
         {:ok, sock} <- :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 1_000) do
      :gen_tcp.close(sock)
      already(path)
    else
      _ -> nil
    end
  end

  defp cannot_check(path, reason),
    do: {:error, "#{path} exists and cannot be checked (#{inspect(reason)}); left in place"}

  # after a failed accept (no file descriptor left, `:emfile`), before the next try
  @accept_pause_ms 100

  # The VM's poller knows the descriptor limit even when we cannot open another file
  # or start a shell. The port limit is a different number, and excludes regular files.
  defp file_limit do
    Enum.find_value(:erlang.system_info(:check_io), fn poll ->
      if !poll[:fallback], do: poll[:max_fds]
    end)
  end

  @doc false
  def open_files do
    dir = if :os.type() == {:unix, :linux}, do: "/proc/self/fd", else: "/dev/fd"

    case File.ls(dir) do
      # The listing includes the descriptor used to read the directory itself.
      {:ok, entries} -> %{"used" => length(entries) - 1, "limit" => file_limit()}
      {:error, _} -> nil
    end
  end

  @file_errors [:emfile, :enfile]

  # Linked to the listener: it must not die over one connection. Log the first failure
  # and the first file shortage, even if a different failure came first.
  @doc false
  def accept_loop(
        lsock,
        owner,
        accept \\ &:gen_tcp.accept/1,
        failures \\ 0,
        warned_files? \\ false
      ) do
    result =
      case accept.(lsock) do
        {:ok, sock} ->
          with {:error, reason} <- hand_over(sock), do: {:error, {:hand_over, reason}}

        other ->
          other
      end

    case result do
      :ok ->
        if failures > 0, do: Logger.info("hub accepts again, after #{failures} failures")
        accept_loop(lsock, owner, accept)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        shortage? = reason in @file_errors
        if failures == 0 or (shortage? and not warned_files?), do: accept_warning(reason)

        Process.sleep(@accept_pause_ms)
        accept_loop(lsock, owner, accept, failures + 1, warned_files? or shortage?)
    end
  end

  defp accept_warning(reason) when reason in @file_errors do
    why =
      if reason == :emfile,
        do: ":emfile, hub out of open files",
        else: ":enfile, system out of open files"

    limit = file_limit() || "unknown"

    connections =
      try do
        DynamicSupervisor.count_children(Hub.ConnSup).active
      catch
        :exit, _ -> "unknown"
      end

    Logger.warning(
      "hub accept failed: #{why} (hub limit #{limit}, #{connections} connections); close unused sessions or raise the open-file limit; retrying every #{@accept_pause_ms} ms",
      plain: true
    )
  end

  defp accept_warning(reason) do
    Logger.warning(
      "hub accept failed: #{inspect(reason)}; tried again every #{@accept_pause_ms} ms"
    )
  end

  @doc false
  # `sock` to a connection process of its own; one that cannot be handed over is closed
  def hand_over(sock) do
    with {:ok, pid} <- start_conn(sock),
         :ok <- give(sock, pid) do
      send(pid, :go)
      :ok
    else
      {:error, reason, pid} ->
        stop_conn(pid)
        :gen_tcp.close(sock)
        {:error, reason}

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:error, reason}
    end
  end

  defp start_conn(sock) do
    case DynamicSupervisor.start_child(Hub.ConnSup, {Hub.Conn, sock}) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp give(sock, pid) do
    with {:error, reason} <- :gen_tcp.controlling_process(sock, pid), do: {:error, reason, pid}
  end

  defp stop_conn(pid) do
    DynamicSupervisor.terminate_child(Hub.ConnSup, pid)
  catch
    :exit, _ -> Process.exit(pid, :kill)
  end

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.lsock)
    path = socket_path()

    # Only our own file: another hub may have bound this path since.
    case File.lstat(path) do
      {:ok, %File.Stat{inode: inode}} when inode == state.inode -> File.rm(path)
      _ -> :ok
    end
  end
end

defmodule Hub.Conn do
  @moduledoc """
  One socket connection. Before `attach` nothing is accepted. Tool calls are answered
  with `tool_result` (possibly later: `ask` and `inbox` can wait for an answer or a request).
  Events for a pushing connection are written as `{"type":"event",…}`.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Hub.Timeline

  # Ends every refusal or error a busy database caused (see `retry_mark/2`).
  @retry "; retry in a minute"

  # What one connection may hold at once, far above what a client uses: the CLI waits once per
  # connection, a hook listener once, an MCP server once per tool call its harness runs at the
  # same time (a few); `agents` answers in a moment. Past them a tool call is refused, and
  # says the limit.
  @max_waits 64
  @max_async 16

  # A write to a client that does not read blocks this long, then fails and closes the
  # connection (`send_timeout_close`).
  @send_timeout_ms 5_000
  # After this long without confirmation, the result of an `ask` to several or an `await`
  # releases its held answers, and an inbox batch releases its reserved requests.
  @result_ack_ms 60_000
  @no_holds %{waits: %{}, acks: %{}}

  @doc "How long one socket write may block before the connection is closed."
  def send_timeout_ms, do: @send_timeout_ms

  # the lists of calls a batch hands over, by what `hub wait-hook` lists (`HubHeld.lists/0`);
  # not `:previous`, the one line about a previous session's answers, nor `:reminded`, the
  # requests the hub reminds of (`Hub.still_open/3`): both are printed every time
  @shown_lists [
    :requests,
    :answers,
    :cancelled,
    :undelivered,
    :lines,
    :held,
    :not_running
  ]

  def start_link(sock), do: GenServer.start_link(__MODULE__, sock)

  @impl true
  def init(sock),
    do:
      {:ok,
       %{
         sock: sock,
         mode: nil,
         ep: nil,
         push: false,
         push_kinds: [],
         # a push listener that confirms each event (`"ack": true` at attach)
         push_ack: false,
         hook: false,
         read_only: false,
         authenticated: true,
         taken_over: false,
         overflow: false,
         waits: %{},
         # `unwait` frees the wire ref, but its task can still be reading the database.
         stopping: %{},
         # `agents` replies being made in a task (`{:async, fun}`), not sent yet: monitor by task
         async: %{},
         # what a listener that confirms (`ack`) was sent and has not confirmed, by ref:
         # `{:offer, from, how, meta, woke, deadline}` or `{:batch, batch, how}` (taken at its `ack` line,
         # let go by `unconfirmed/1` when the connection ends first)
         acks: %{},
         # the last ring of an event stream, until its client listens again (`events_check/3`)
         rung: nil,
         # quiet lines written with an item in `acks`, by its ref: shown at its ack
         along: %{},
         # answers a wait of an `ask` or `await` here was given, by call id with its ref: the
         # hub marks one only later, and until then this connection's inbox leaves it out
         # (`with_own_answers/1`); dropped when the wait gives it back. Not those in
         # `Hub.HeldAnswers`, which every inbox leaves out
         given: %{},
         tail: nil,
         # what the client said it is at attach (`"harness"`), recorded with what it takes
         harness: nil
       }}

  # A connection of an agent process that closes may be the last sign of that process: when
  # the process is gone a moment later, its session number is not running (`Hub.Numbers`).
  @impl true
  # a refused attach or a taken-over tool call stops with no state (`{:stop, :normal, nil}`)
  def terminate(_reason, nil), do: :ok

  def terminate(_reason, state) do
    unconfirmed(state)
    not_rung(state)

    case state do
      %{mode: :attached, read_only: false, ep: %{number_key: key}} when is_binary(key) ->
        Hub.Numbers.closed(key)

      _ ->
        :ok
    end

    # a wait for new items that the connection's end cut short
    for {_ref, %{type: :any} = wait} <- Map.get(state, :waits, %{}),
        do: wait_ended(state, wait, "closed")

    release_held(Map.get(state, :waits, %{}), Map.get(state, :acks, %{}), @no_holds)
  end

  # When a session's wait for new items began and ended (`Hub.Presence.listened/2`): what `ask`
  # and `status` say of a callee whose listener is gone now. The end goes under the number the
  # wait began as (`listened_as`): one changed meanwhile (`/clear`) would leave it open.
  defp wait_ended(%{ep: %{} = ep}, wait, why) do
    number = if Map.has_key?(wait, :listened_as), do: wait.listened_as, else: Hub.Numbers.of(ep)
    Hub.Presence.wait_ended(ep.name, number, why)
  end

  defp wait_ended(_state, _wait, _why), do: :ok

  # Sent and not confirmed: the listener ended before showing it. Nothing was marked, so it
  # stays where it was (an offer counts as not taken and is retried); its wake was not used.
  defp unconfirmed(%{acks: acks}) do
    Enum.each(acks, fn
      {_ref, {:offer, from, _how, meta, woke, _deadline}} ->
        Timeline.finish(meta.offers, "closed")
        GenServer.reply(from, false)
        give_back(woke)

      {_ref, {:batch, batch, _how}} ->
        Timeline.finish(batch.offers, "closed")
        give_back(batch[:wake_counted])
        Hub.release_inbox(batch)
        Hub.Tools.let_go(batch)
    end)
  end

  defp unconfirmed(_state), do: :ok

  # A partial ack (`shown`: the call ids the listener printed or kept) marks only those; the
  # rest stays unmarked and comes with the next wait. Without it, the whole batch.
  defp shown_only(batch, ids) when is_list(ids) do
    Map.new(batch, fn
      {:notes, ns} -> {:notes, Enum.filter(ns, &(&1.call_id in ids))}
      {k, cs} when k in @shown_lists -> {k, Enum.filter(cs, &(&1.id in ids))}
      other -> other
    end)
  end

  defp shown_only(batch, _ids), do: batch

  @impl true
  def handle_info(:go, state) do
    # A client that stops reading must not stall the hub: a write gives up after 5 s and
    # closes the connection (offers to it then count as not delivered).
    :inet.setopts(state.sock,
      active: :once,
      send_timeout: @send_timeout_ms,
      send_timeout_close: true
    )

    ms = Hub.config()[:hello_timeout_ms] || 10_000
    Process.send_after(self(), {:hello_timeout, ms}, ms)
    {:noreply, state}
  end

  def handle_info({:hello_timeout, ms}, %{mode: nil} = state) do
    GenServer.cast(Hub.Socket, {:silent, ms, Hub.AgentProc.peer_pid(state.sock)})
    :gen_tcp.close(state.sock)
    {:stop, :normal, state}
  end

  def handle_info({:hello_timeout, _}, state), do: {:noreply, state}

  # A line longer than the socket buffer (1 MB) arrives in pieces without a newline: drop
  # them all, and say so once the line ends (the client cannot be answered by ref).
  def handle_info({:tcp, sock, line}, state) do
    state =
      cond do
        not String.ends_with?(line, "\n") ->
          %{state | overflow: true}

        state.overflow ->
          write(sock, %{"type" => "error", "reason" => "line too long (max 1 MB); dropped"})
          %{state | overflow: false}

        true ->
          case JSON.decode(String.trim(line)) do
            {:ok, msg} when is_map(msg) -> handle_msg(msg, state)
            _ -> state
          end
      end

    if state do
      :inet.setopts(sock, active: :once)
      {:noreply, state}
    else
      {:stop, :normal, nil}
    end
  end

  def handle_info({:tcp_closed, _}, state), do: {:stop, :normal, state}
  def handle_info(:write_failed, state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, _, _}, state), do: {:stop, :normal, state}

  # Another session took the name over: leave presence (nothing more is delivered here), end
  # the tool calls still waiting, and refuse the next one with the reason.
  def handle_info(:taken_over, %{mode: :attached} = state) do
    Hub.Presence.leave(state.ep.name)

    # an `ask` to several's held answers: kept in its error result, marked at its `ack`
    state =
      Enum.reduce(state.waits, state, fn {ref, wait}, state ->
        stop_timers(wait)
        if wait.type == :listen, do: Hub.Presence.done_listening(wait.number, ref)
        held? = wait[:ack] == true and map_size(wait[:got] || %{}) > 0
        kept = if held?, do: %{"kept" => true}, else: %{}
        sent? = result(state.sock, ref, taken_over(state.ep), true, kept) == :ok
        hold_answers(state, ref, wait, sent?)
      end)

    {:noreply, %{state | taken_over: true, push: false, waits: %{}}}
  end

  def handle_info(:taken_over, state), do: {:noreply, state}

  # an offer held for its ack whose offerer stopped waiting (`hold_offer/3`): let go, not taken
  # The client may reuse ref after an ack; expire only the offer or result that set the timer.
  def handle_info({:offer_expired, ref, token}, state) do
    case Map.pop(state.acks, ref) do
      {{:offer, ^token, how, meta, woke, _deadline}, acks} ->
        Timeline.finish(meta.offers, "timeout")
        # the one line that shows a push word came too late: an offer held its full time (a
        # long append queue, a slow Amp); the sweep offers the item again
        if how["how"] == "push",
          do:
            Logger.warning(
              "hub: a push offer to #{state.ep.name} (#{meta["kind"]} #{meta["call_id"]}) " <>
                "waited its full time for the client's word; not taken, offered again later",
              plain: true
            )

        give_back(woke)
        {:noreply, along_acked(not_given(%{state | acks: acks}, ref), ref, false)}

      # an `ask` to several (`hold_answers/4`) or an `await` (`hold_outcome/5`) whose result
      # was never confirmed: let go
      {{:batch, %{result_token: ^token, offers: offers}, _} = batch, acks} ->
        Timeline.finish(offers, "timeout")
        state = %{state | acks: acks}
        release_held(%{}, %{ref => batch}, state)
        {:noreply, state}

      {{:batch, %{inbox_token: ^token} = batch, how}, acks} ->
        # Only the reservations expire. A late receipt still confirms unrelated mail.
        ids = MapSet.new(batch.reserved)
        {expired, offers} = Enum.split_with(batch.offers, fn {id, _} -> id in ids end)
        Timeline.finish(expired, "timeout")
        Hub.release_inbox(batch)

        if offers == [] and batch.previous == [] and batch.elsewhere == [] do
          give_back(batch[:wake_counted])
          {:noreply, %{state | acks: acks}}
        else
          rest = batch |> Hub.without_requests(ids) |> Map.drop([:reserved, :inbox_token])
          {:noreply, put_in(state.acks[ref], {:batch, %{rest | offers: offers}, how})}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_expired, ref}, state) do
    case Map.pop(state.waits, ref) do
      {nil, _} ->
        {:noreply, state}

      {%{type: :answers} = wait, waits} ->
        state = %{state | waits: waits}

        case db_safely("ask", fn -> {:reply, Hub.Tools.answers_text(wait), false} end) do
          {:reply, {text, worst}, _} ->
            extra = %{"status" => worst, "timed_out" => true}
            sent? = result(state.sock, ref, text, false, extra) == :ok
            {:noreply, hold_answers(state, ref, wait, sent?)}

          {:reply, text, error?} ->
            result(state.sock, ref, text, error?)
            {:noreply, hold_answers(state, ref, wait, false)}
        end

      {wait, waits} ->
        stop_timers(wait)

        if wait.type == :any, do: Hub.Presence.done_waiting(state.ep.name, ref)
        ep = with_own_answers(state)
        timed_out = db_safely("inbox", fn -> Hub.Tools.wait_timeout(wait, ep) end)

        # a wait that hands something over at its own timer (what the wake cap held) took it,
        # as one that ends at an arrival does; else its time ran out
        ended = if match?({:inbox, _, _}, timed_out), do: "delivered", else: "timeout"
        if wait.type == :any, do: wait_ended(state, wait, ended)

        state =
          case timed_out do
            {:inbox, text, batch} ->
              send_inbox(state, ref, text, batch, wait[:ack])

            {:reply, text, error?} ->
              # An empty inbox or a still-open ask. A call that closed at the deadline
              # has its final status in `extra` below instead.
              result(state.sock, ref, text, error?, %{"timed_out" => not error?})
              state

            {:reply, text, error?, extra} ->
              result(state.sock, ref, text, error?, extra)
              state
          end

        {:noreply, %{state | waits: waits}}
    end
  end

  # A line said `if_idle` waits for this session (`Hub.Presence.ask_idle/2`): a wait whose
  # listener can look ends with that word, and its next wait says what it saw. Not one the wake
  # cap holds back: what the cap holds takes the line along once a wake is free.
  def handle_info(:ask_idle, state) do
    asked = for {ref, %{type: :any, if_idle: true} = wait} <- state.waits, do: {ref, wait}

    waits =
      Enum.reduce(asked, state.waits, fn
        {_ref, %{cap_timer: _}}, waits ->
          Hub.Presence.if_idle(state.ep.name, Hub.Numbers.of(state.ep), "cap")
          waits

        {ref, wait}, waits ->
          stop_timers(wait)
          Hub.Presence.done_waiting(state.ep.name, ref)
          wait_ended(state, wait, "timeout")
          result(state.sock, ref, Hub.Tools.look_text(), false)
          Map.delete(waits, ref)
      end)

    {:noreply, %{state | waits: waits}}
  end

  # A wait held back by the wake cap (`cap_timer/3`): the window has moved, so hand over the
  # batch if a wake is free, or wait for the next one. Nothing new arrives to trigger this.
  # a held `listen` never ends on its timer: it looks again and waits on
  def handle_info({:listen_tick, ref}, state) do
    case state.waits do
      %{^ref => %{type: :listen} = wait} ->
        timer = Process.send_after(self(), {:listen_tick, ref}, wait.poll)
        state = %{state | waits: Map.put(state.waits, ref, %{wait | timer: timer})}
        {:noreply, listen_check(state, ref)}

      _ ->
        {:noreply, state}
    end
  end

  # what another conversation of the name gave back (`Hub.agy_wake_unused/3`, over the cap)
  def handle_info(:poke_listens, state), do: {:noreply, poke_listens(state)}

  def handle_info({:listen_check, ref}, state) do
    state =
      case state.waits do
        %{^ref => wait} -> %{state | waits: Map.put(state.waits, ref, Map.delete(wait, :poked))}
        _ -> state
      end

    {:noreply, listen_check(state, ref)}
  end

  # a newer `listen` of the same conversation took over: this one ends, as a failure
  def handle_info({:listen_replaced, ref}, state) do
    case state.waits do
      %{^ref => %{type: :listen} = wait} ->
        stop_timers(wait)

        result(
          state.sock,
          ref,
          "listen ended: a newer listen of this conversation replaced it, and that one " <>
            "waits on. Do not call `listen` again.",
          true
        )

        {:noreply, listen_done(state, ref, wait)}

      _ ->
        {:noreply, state}
    end
  end

  # A wait may have ended and its client reused the ref before the retry arrived.
  def handle_info({:timeout, timer, {:retry_inbox, ref}}, state) do
    case state.waits do
      %{^ref => %{retry_timer: ^timer} = wait} ->
        state = put_in(state.waits[ref], Map.delete(wait, :retry_timer))

        if wait[:cap_timer],
          do: {:noreply, state},
          else: handle_info({:wake_cap_free, ref}, state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:wake_cap_free, ref}, state) do
    case state.waits do
      %{^ref => %{type: :listen} = wait} ->
        state = %{state | waits: Map.put(state.waits, ref, Map.delete(wait, :cap_timer))}
        {:noreply, listen_check(state, ref)}

      %{^ref => %{type: :any} = wait} ->
        state = %{state | waits: Map.put(state.waits, ref, Map.delete(wait, :cap_timer))}
        wait = Map.delete(wait, :cap_timer)

        ep = with_own_answers(state)

        case db_safely("inbox", fn -> Hub.Tools.wait_freed(wait, ep) end) do
          {:inbox, text, batch} ->
            stop_timers(wait)
            Hub.Presence.done_waiting(state.ep.name, ref)
            wait_ended(state, wait, "delivered")
            state = send_inbox(state, ref, text, batch, wait[:ack])
            {:noreply, %{state | waits: Map.delete(state.waits, ref)}}

          :contended ->
            {:noreply, retry_inbox(state, ref)}

          {:capped, free_in} ->
            state = put_in(state.waits[ref], Map.delete(wait, :batch_request))
            {:noreply, cap_timer(state, ref, free_in)}

          # a busy database: look again shortly
          {:reply, _text, true} ->
            {:noreply, cap_timer(state, ref, 5_000)}

          # nothing new (a plain inbox took it): the next offer to this wait arms the timer again
          :nothing ->
            {:noreply, put_in(state.waits[ref], Map.delete(wait, :batch_request))}
        end

      _ ->
        {:noreply, state}
    end
  end

  # A cancelled wait's ref may already be in use again. Only its own task can finish it.
  def handle_info({:status_result, ref, pid, reply}, state) do
    case state.waits do
      %{^ref => %{type: :status, pid: ^pid, monitor: mon}} ->
        Process.demonitor(mon, [:flush])

        case reply do
          {:reply, text, error?} -> result(state.sock, ref, text, error?)
          {:reply, text, error?, extra} -> result(state.sock, ref, text, error?, extra)
        end

        {:noreply, %{state | waits: Map.delete(state.waits, ref)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({{:status_down, ref}, _, :process, pid, _}, state) do
    state = %{state | stopping: Map.delete(state.stopping, pid)}
    handle_info({:status_result, ref, pid, {:reply, "hub error handling status", true}}, state)
  end

  def handle_info({:async_result, task, ref, text, error?}, state) do
    result(state.sock, ref, text, error?)
    {mon, async} = Map.pop(state.async, task)
    if mon, do: Process.demonitor(mon, [:flush])
    {:noreply, %{state | async: async}}
  end

  def handle_info({:DOWN, _mon, :process, task, _why}, state) when is_map_key(state.async, task),
    do: {:noreply, %{state | async: Map.delete(state.async, task)}}

  def handle_info(:tail_poll, %{mode: :tail} = state), do: tail_poll(state)

  # Crash reports print the last message: an attach line (secret) is redacted there.
  @impl true
  def format_status(%{message: {:tcp, sock, _line}} = status),
    do: %{status | message: {:tcp, sock, "(line redacted)"}}

  def format_status(status), do: status

  # An offer carries the caller's deadline (`Hub.Presence.offer/2`). This connection may reach
  # it late, after its own database work waited on a busy database; by then the caller has
  # counted it as not delivered and will retry, so it is dropped here, or the event would
  # arrive twice. The check comes right before the write, after the wait's own read.
  @impl true
  def handle_call({:offer, event, deadline, which}, from, %{mode: :attached} = state) do
    if moved?(state, which),
      do: {:reply, false, state},
      else: offer(state, from, event, deadline, round_kind(which))
  end

  def handle_call({:offer, _event, _deadline, _which}, _from, state), do: {:reply, false, state}

  defp round_kind({:waiting, _number}), do: :waiting
  defp round_kind(which), do: which

  # Check again after any slow reads: a hook may have reported a new session meanwhile.
  defp moved?(state, {kind, number}) when kind in [:session, :bind, :waiting],
    do: Hub.Numbers.of(state.ep) != number

  defp moved?(_state, _which), do: false

  # Check the deadline after the reservation's database read, just before writing.
  defp reserved?({target, number}, {dispatcher, _}, %{"kind" => "request"} = meta) do
    if target == :bind or Hub.provisional_claim?(number) do
      Hub.reserve_offer(String.to_integer(meta["call_id"]), dispatcher, number)
    else
      true
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub could not check request before delivery: #{Exception.message(e)}")
      false
  end

  defp reserved?(_which, _from, _meta), do: true

  defp offer(state, from, event, deadline, which) do
    meta = event["meta"] || %{}
    # a held `listen` takes nothing from an offer: it looks whether to wake its conversation
    state = poke_listens(state)

    # The first round of an answer (Hub.Presence.offer/2) is for an `ask` waiting on that very
    # call. An `inbox --wait` takes anything, so it may be another process of the same name
    # (a shell beside the Amp thread): it gets the answer only in the second round, with push.
    # An `await` can hold the answer or even confirm it while this offer waits in our mailbox.
    # Return `:held` in either case so it goes into no turn. A retry cannot change a marked row.
    shown? =
      if which != :waiting and meta["kind"] == "answer" do
        id = String.to_integer(meta["call_id"])
        Hub.held_answer?(id) or not Hub.answer_due?(id, meta["status"])
      else
        false
      end

    waits =
      if which == :waiting or shown?,
        do: Map.filter(state.waits, fn {_, w} -> w.type in [:answer, :answers] end),
        else: state.waits

    # It counts as delivered only if the bytes went out; a dead socket hands it back to the
    # hub, which retries (and the endpoint still finds it in `inbox`).
    case heard(state.waits, meta) ||
           Enum.find(waits, fn {_, w} -> Hub.Tools.wants?(w, meta) end) do
      # a call an `ask` waits on is not running, or is held for its callee's user: the client
      # that said it hears the word gets one line, and the wait goes on (an older client skips
      # the frame). Not counted against the wake cap: it is about the session's own call (the
      # one waited on, by an `ask` to one name or to several).
      {:heard, ref} ->
        line = %{"type" => meta["kind"], "ref" => ref, "text" => heard_text(event, meta, state)}
        sent? = not late?(deadline) and write(state.sock, line) == :ok
        if sent?, do: Timeline.offered(meta, "listener", false)
        how({:reply, sent?, state}, state, "waiting")

      {ref, %{type: :answers}} ->
        if late?(deadline),
          do: {:reply, false, state},
          else: answer_part(state, ref, event, meta) |> how(state, "waiting")

      {ref, wait} ->
        batch? = wait.type == :any and not late?(deadline) and batch_now?(state, meta)
        shared? = batch? and shared_request?(state, meta)

        cond do
          late?(deadline) ->
            {:reply, false, state}

          # this session's wake cap holds items: what comes now goes out with them, as one
          # batch, by the cap timer's path (`{:wake_cap_free, ref}`), at once when a wake is
          # free or it is the session's own (an answer); a counted item while the window is
          # full is held below, and the timer already armed carries it
          batch? and not shared? ->
            state =
              if meta["kind"] == "request" do
                put_in(state.waits[ref][:batch_request], String.to_integer(meta["call_id"]))
              else
                state
              end

            {:reply, false, free_now(state, ref)}

          true ->
            case own_wake(state, wait, meta) do
              # over this session's wake cap: not taken, and the wait goes on; its cap timer
              # hands the batch over once a wake is free (the sender is told by the round)
              {:capped, free_in, told} ->
                {:reply, {:capped, told}, cap_timer(state, ref, free_in)}

              # the counter took long: the item is late now
              woke ->
                # an `inbox` wait (`next`, the hook) takes the quiet lines of this session
                # along: shown once written, or for a listener that confirms, at its ack. Read
                # before the deadline is checked: a read that ran past it drops the offer.
                along = if wait.type == :any, do: quiet_along(state), else: []
                # a request taken on its own while the cap holds others says they are coming
                # (read after the take, which let go of this one if it was held)
                wait = if shared?, do: Map.put(wait, :held_beside, held_beside(state)), else: wait
                {text, along} = Hub.Tools.wait_result(wait, event, along)

                reserved = reserved?(which, from, meta)

                if not reserved or late?(deadline) or moved?(state, which) do
                  give_back(woke)
                  state = if reserved, do: state, else: retry_inbox(state, ref)
                  {:reply, false, state}
                else
                  stop_timers(wait)

                  # an `ask` that waited learns how its call ended (`bin/hub ask --wait`'s exit code);
                  # one that ended at a hold, that its call is still open
                  extra =
                    cond do
                      wait.type == :answer and meta["kind"] == "held" ->
                        %{"status" => "delivered", "held" => true}

                      wait.type == :answer ->
                        %{"status" => meta["status"]}

                      true ->
                        %{}
                    end

                  sent? = result(state.sock, ref, text, false, extra) == :ok
                  unless sent?, do: give_back(woke)

                  if wait.type == :any do
                    Hub.Presence.done_waiting(state.ep.name, ref)
                    wait_ended(state, wait, if(sent?, do: "delivered", else: "closed"))
                  end

                  ended = %{state | waits: Map.delete(state.waits, ref)}

                  ended =
                    if sent? and wait.type == :answer and meta["kind"] == "answer",
                      do: given(ended, wait.call_id, ref),
                      else: ended

                  case how({:reply, sent?, ended}, state, "waiting") do
                    # a listener that confirms: taken once it says it showed it
                    {:reply, %{} = took, new} when wait.type in [:any, :answer] and sent? ->
                      if wait[:ack] == true do
                        new = new |> hold_offer(ref, {:offer, from, took, meta, woke, deadline})
                        {:noreply, hold_along(new, ref, along)}
                      else
                        Timeline.offered(meta, listener(state), false)
                        reply_then_mark(from, took, new, along)
                      end

                    reply ->
                      reply
                  end
                end
            end
        end

      nil when shown? ->
        {:reply, :held, state}

      # the first round goes to waiting asks only
      nil when which == :waiting ->
        {:reply, false, state}

      # only the kinds it renders: any other stays in `inbox` (not taken here). Over the wake
      # cap it is not taken either: the counter's timer offers it again once a wake is free
      # (`Hub.WakeCap`), and the first one after a hold says what was held.
      nil when state.push ->
        sent? =
          meta["kind"] in state.push_kinds and not late?(deadline) and
            case wake(state, meta) do
              {:capped, _, told} ->
                {:capped, told}

              {:ok, _token, notice} = woke ->
                # the database's id: its first read after a boot is a query, here only for an
                # event that goes out. Without one (a busy database) the event goes out without
                # a ref, taken at the write
                db = if state.push_ack, do: push_db()
                ref = if db, do: "p#{boot()}-#{System.unique_integer([:positive])}"
                # the quiet lines that go along, read before the deadline is checked as a
                # wait's are: nothing slow follows the write
                {along, event} = push_along(state, with_notice(state, event, notice))

                event =
                  if ref, do: Map.merge(event, %{"ref" => ref, "db" => db}), else: event

                # the event and its lines in one write: all of them out, or the event not
                lines = Enum.map(along, &Hub.Adapter.Session.line_event/1)

                sent? =
                  reserved?(which, from, meta) and not late?(deadline) and
                    not moved?(state, which) and
                    write_all(state.sock, [event | lines]) == :ok

                unless sent?, do: give_back(woke)
                along = if sent?, do: along, else: []

                if sent? and ref, do: {:ack, ref, woke, along}, else: {:sent, sent?, along}
            end

        case sent? do
          # a push listener that confirms: taken at its `ack` line for the event's ref, as a
          # wait's offer is (let go by `unconfirmed/1` when the connection ends first); the
          # quiet lines pushed after it are shown at that ack too
          {:ack, ref, woke, along} ->
            how = taken_how(state, "push")

            state =
              state
              |> hold_offer(ref, {:offer, from, how, meta, woke, deadline})
              |> hold_along(ref, along)

            {:noreply, state}

          {:sent, sent?, along} ->
            if sent?, do: Timeline.offered(meta, "push", false)
            {:reply, reply, state} = how({:reply, sent?, state}, state, "push")
            reply_then_mark(from, reply, state, along)

          # false (a kind this connection does not render, or the offer is late) or
          # `{:capped, told}` (over the wake cap)
          sent? ->
            how({:reply, sent?, state}, state, "push")
        end

      nil ->
        {:reply, false, state}
    end
  end

  # The quiet lines this session has not seen (`Hub.say/2` with `quiet: true`): they wake
  # nothing, so they go along with what reaches it for another reason. A failed read sends
  # none: they wait for the next delivery or `inbox`.
  defp quiet_along(state) do
    # those already written with an item that waits for its ack are not sent twice
    held = state.along |> Map.values() |> List.flatten() |> MapSet.new(& &1.id)

    state.ep.name
    |> Hub.quiet_lines(Hub.Numbers.of(state.ep))
    |> Enum.reject(&MapSet.member?(held, &1.id))
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error(
        "hub: reading quiet lines for #{state.ep.name} failed: #{Exception.message(e)}"
      )

      []
  end

  # What goes with an event pushed to `state`'s connection: `{quiet lines, event}`. To a
  # connection that renders lines, its quiet ones, written in the event's write (each a line
  # event) and not counted against the wake cap: the event woke it.
  #
  # Not to a Codex push connection (`CodexPush`, harness "codex"): it runs `codex queue` for each
  # event it takes, a turn of its own after the running one, so a line pushed along would start
  # a turn. Its event says how many wait instead (`quiet_waiting` in its meta, when any), for
  # the client to name `inbox`, where they are listed.
  defp push_along(%{harness: "codex"} = state, event) do
    n =
      if "line" in state.push_kinds,
        do: Hub.quiet_waiting(state.ep.name, Hub.Numbers.of(state.ep)),
        else: 0

    case n do
      0 ->
        {[], event}

      n ->
        {[], Map.update(event, "meta", %{"quiet_waiting" => n}, &Map.put(&1, "quiet_waiting", n))}
    end
  end

  defp push_along(state, event) do
    if "line" in state.push_kinds, do: {quiet_along(state), event}, else: {[], event}
  end

  # The offerer has its word first: marking the lines shown (a database write each) comes after,
  # so it adds nothing to the time the offerer waits (`Hub.Presence.offer_one/3`).
  defp reply_then_mark(_from, reply, state, []), do: {:reply, reply, state}

  defp reply_then_mark(from, reply, state, along) do
    GenServer.reply(from, reply)
    Hub.lines_shown(along)
    {:noreply, state}
  end

  # Quiet lines written with a result or event that waits for the client's `ack`: shown at that
  # ack (`along_acked/2`); not shown if it never comes, so they go along with a later delivery.
  defp hold_along(state, _ref, []), do: state

  defp hold_along(state, ref, along), do: put_in(state.along[ref], along)

  # `shown?` true at the ack that took the item they went with; false drops them unmarked. A
  # partial ack (`shown`: the call ids the listener printed or kept) marks only those: the
  # rest goes along with a later delivery.
  defp along_acked(state, ref, shown?, ids \\ nil) do
    {along, rest} = Map.pop(state.along, ref, [])
    along = if is_list(ids), do: Enum.filter(along, &(&1.id in ids)), else: along
    if shown?, do: Hub.lines_shown(along)
    %{state | along: rest}
  end

  defp push_db do
    Hub.db_id()
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.warning("hub database id failed, a push goes without a ref: #{Exception.message(e)}")
      nil
  end

  # the `ask` waiting on the call a `not_running` or `held` event is about, when its client
  # hears that word (an `ask` that ends at a hold takes the hold as its result instead)
  defp heard(waits, %{"kind" => kind} = meta) when kind in ~w(not_running held) do
    Enum.find_value(waits, fn {ref, w} ->
      if kind in List.wrap(w[:hears]) and not (kind == "held" and w[:ends_on_held] == true) and
           Hub.Tools.wants?(w, %{meta | "kind" => "answer"}),
         do: {:heard, ref}
    end)
  end

  defp heard(_waits, _meta), do: nil

  # the shell's line for a hold names the call and the callee, not the question (`status` has it)
  defp heard_text(_event, %{"kind" => "held"} = meta, state),
    do: Hub.Tools.held_heard_text(meta, state.ep.name)

  defp heard_text(event, _meta, _state), do: event["content"]

  # A hold of the call an `ask` waits on ends that wait as its answer would: the session's
  # own call, so not counted against its wake cap, as an answer is not
  defp own_wake(_state, %{type: :answer}, %{"kind" => "held"}), do: {:ok, nil, nil}
  defp own_wake(state, _wait, meta), do: wake(state, meta)

  # An item other names started counts against this session's wake cap (`Hub.WakeCap`):
  # `{:ok, counted, notice}` (`counted`: {key, token}, nil when none was; `notice`: what the
  # cap held, for the first item pushed after a hold, else nil), or `{:capped, free_in_ms}`
  # (not counted, and held), or `{:capped, free_in_ms, told}` (not counted, and held; `told`:
  # what the offer round tells the sender if no connection takes it, `Hub.Presence`). An
  # answer to a wait for it (`:answer`, `:answers`) never gets here as a counted kind.
  defp wake(state, meta) do
    case Hub.WakeCap.item(meta) do
      nil ->
        {:ok, nil, nil}

      item ->
        key = Hub.WakeCap.key(state.ep)

        case Hub.WakeCap.take(key, state.ep.name, item) do
          {:capped, _} ->
            {_first, free_in, told} =
              Hub.WakeCap.held(key, state.ep.name, [elem(item, 1)], :defer)

            {:capped, free_in, told}

          {:ok, token, notice} ->
            {:ok, {key, token}, notice}

          # counted for this session already (another of its connections took it), or not
          # counted at all (the cap is off, the counter did not answer): free here
          _ ->
            {:ok, nil, nil}
        end
    end
  end

  # Return it to the session that paid for the wake, even if the connection moved.
  defp give_back({:ok, counted, _}), do: give_back(counted)
  defp give_back({key, token}), do: Hub.WakeCap.give_back(key, token)
  defp give_back(nil), do: :ok

  defp give_back_wake({:ok, {key, token}, _}), do: Hub.WakeCap.give_back_wake(key, token)
  defp give_back_wake({:ok, nil, _}), do: :ok

  # The first item pushed after a hold says, before the hub's frame, what the cap held: a
  # statement of the hub's, as the batch's `wake_cap` field is for a wait. To a Codex session's
  # push the count goes in the meta too (`wake_cap_held`): its client builds its line from the
  # meta and never shows the content (`CodexPush`), and leaves the key out of what it
  # confirms by, as an offer made again carries no notice. Other push clients key on the meta
  # (the Amp plugin): they get none.
  defp with_notice(_state, event, nil), do: event

  defp with_notice(state, %{"content" => content} = event, notice) when is_binary(content) do
    %{event | "content" => "Hub: " <> Hub.WakeCap.notice(notice) <> ".\n\n" <> content}
    |> held_meta(state, notice)
  end

  defp with_notice(state, event, notice), do: held_meta(event, state, notice)

  defp held_meta(event, %{harness: "codex"}, %{held: n}) when is_integer(n) and n > 0,
    do: Map.put(event, "meta", Map.put(event["meta"] || %{}, "wake_cap_held", n))

  defp held_meta(event, _state, _notice), do: event

  defp batch_now?(state, meta) do
    case Hub.WakeCap.holding(Hub.WakeCap.key(state.ep)) do
      :free -> true
      :full -> not Hub.WakeCap.counted?(meta["kind"])
      :none -> false
    end
  end

  # A request another connection of the name may take is taken here, not declined for the
  # batch: the batch reads the inbox while the offer round goes on, and both would show it.
  # What the cap holds stays held, for this session's next batch.
  defp shared_request?(state, %{"kind" => "request"}),
    do: Hub.Presence.listener_beside?(state.ep.name, Hub.Numbers.of(state.ep))

  defp shared_request?(_state, _meta), do: false

  defp held_beside(state) do
    with %{} = held <- Hub.WakeCap.held_now(Hub.WakeCap.key(state.ep)),
         do: Map.put(held, :beside, true)
  end

  # A wait of a session whose cap holds items takes the batch now (`{:wake_cap_free, ref}`).
  defp free_now(state, ref) do
    case state.waits do
      %{^ref => %{cap_timer: :now}} ->
        state

      %{^ref => wait} ->
        if is_reference(timer = wait[:cap_timer]), do: Process.cancel_timer(timer)
        send(self(), {:wake_cap_free, ref})
        %{state | waits: Map.put(state.waits, ref, Map.put(wait, :cap_timer, :now))}

      _ ->
        state
    end
  end

  # A new `listen` of conversation `number`: held first, then an older one on this connection
  # ends (the order they started in decides). Then it looks at once.
  defp listen_start(number, ref, ep) do
    # the call proves the tool: this `agy`'s conversations are told to call `listen` again
    if is_binary(ep.number_key) and String.starts_with?(number, "antigravity:"),
      do: Hub.Numbers.listen_called(Hub.Numbers.process(ep.number_key))

    seq = System.unique_integer([:monotonic])
    Hub.Presence.listening_for(number, {seq, ref})

    # one per connection: an older one here ends. One on another connection (another `agy` that
    # has the conversation open, or a client re-sending its held listen after a hub restart)
    # stays held beside it: the wake marks (`Hub.agy_wake/1`) wake the conversation once.
    for {pid, {other_seq, other}} <- Hub.Presence.listens(number),
        pid == self() and other_seq < seq,
        do: send(pid, {:listen_replaced, other})

    send(self(), {:listen_check, ref})
  end

  # Would the hub wake the conversation now (`Hub.agy_wake/1`)? Then the one result, and the
  # wake given back if it cannot be written. Over the cap it waits for the cap's timer; with
  # nothing new, or a busy database, for the next offer or its own timer.
  defp listen_check(state, ref) do
    case state.waits do
      %{^ref => %{type: :listen, events: true} = wait} ->
        events_check(state, ref, follow_session(wait, ref, state.ep))

      %{^ref => %{type: :listen} = wait} ->
        # A confirmation is good for just this check, never for an arrival after a
        # cap timer, an inbox read or a change of chats.
        {confirm, wait} = Map.pop(wait, :confirm)
        state = put_in(state.waits[ref], wait)
        number = wait.number

        case db_safely("listen", fn ->
               case number do
                 "opencode:" <> _ -> Hub.opencode_wake(state.ep.name, number, confirm)
                 _ -> Hub.agy_wake(number)
               end
             end) do
          :ready ->
            stop_timers(wait)
            state = listen_done(state, ref, wait)
            result(state.sock, ref, "", false, %{"ready" => true})
            state

          # No ack, unlike a push listener that confirms: a result written is a wake given.
          # A cancel that crosses it (the client has dropped the call and sends `unwait` for
          # a ref already answered) loses that one wake rather than risking two. The
          # conversation went on without the listen or ended: a turn that goes on has the
          # hook, whose reminder keeps its own mark, not this one (`mail/3`), and an ended
          # one has nobody to wake. With an ack, a lost ack would wake it a second time for
          # the same mail, a model step for nothing.
          #
          # No longer held before the result goes out: a Stop hook that asks as soon as the
          # conversation has it reads `listening` false.
          %{wake: true} = woke ->
            stop_timers(wait)
            state = listen_done(state, ref, wait)
            text = Hub.Tools.listen_text(woke[:notice])
            sent? = result(state.sock, ref, text, false, %{"woke" => true}) == :ok
            unless sent?, do: Hub.agy_wake_unused(number, woke.undo, woke[:claimed] || [])
            state

          %{wake: false, why: {:capped, free_in}} ->
            cap_timer(state, ref, free_in)

          _ ->
            state
        end

      _ ->
        state
    end
  end

  # The same for a client's event stream (`Hub.events_wake/3`). Its `rung` is kept until the
  # client holds the next `listen`, which says that it wrote the event: a cancel that crosses
  # the ring, or a connection that ends before, gives it back.
  defp events_check(state, ref, %{number: nil} = wait), do: put_in(state.waits[ref], wait)

  defp events_check(state, ref, %{number: number} = wait) do
    name = state.ep.name
    state = put_in(state.waits[ref], wait)

    case db_safely("listen", fn -> Hub.events_wake(name, number, wait[:seen] || %{}) end) do
      %{wake: true} = woke ->
        extra = Map.put(woke_items(woke), "woke", true)
        rung = %{ref: ref, name: name, number: number, undo: woke.undo, items: woke.items}

        # the session may have changed while this read
        if session_number(state.ep) == number do
          stop_timers(wait)
          state = listen_done(state, ref, wait)
          text = Hub.Tools.listen_text(woke[:notice])

          if result(state.sock, ref, text, false, extra) == :ok,
            do: %{state | rung: rung},
            else: not_rung(%{state | rung: rung})
        else
          send(self(), {:listen_check, ref})
          not_rung(%{state | rung: rung})
        end

      %{wake: false, why: {:capped, free_in}} = held ->
        state |> put_in([:waits, ref, :seen], held.seen) |> cap_timer(ref, free_in)

      %{wake: false, why: :settling} = held ->
        Process.send_after(self(), {:listen_check, ref}, held.settle)
        put_in(state.waits[ref][:seen], held.seen)

      _ ->
        put_in(state.waits[ref], Map.delete(wait, :seen))
    end
  end

  defp not_rung(%{rung: %{} = rung} = state) do
    Hub.events_unused(rung.name, rung.number, rung.undo, rung.items)
    %{state | rung: nil}
  end

  defp not_rung(state), do: state

  # An event stream outlives a change of its session's number (a resume, `/clear` where the
  # client keeps the stream): it listens for the number the connection counts as now, and for
  # none while it counts as none, or as a subagent's.
  defp follow_session(%{number: old} = wait, ref, ep) do
    case session_number(ep) do
      ^old ->
        wait

      number ->
        if old, do: Hub.Presence.done_listening(old, ref)
        held = {System.unique_integer([:monotonic]), ref}
        if number, do: Hub.Presence.listening_for(number, held)
        wait |> Map.delete(:seen) |> Map.put(:number, number)
    end
  end

  defp session_number(ep) do
    number = Hub.Numbers.of(ep)
    if is_binary(number) and not Hub.Numbers.child?(number), do: number
  end

  # What waits. Naming it must not cost the ring: a database busy now leaves the event without
  # items, and `inbox` has them all.
  defp woke_items(%{items: ids}) do
    case db_safely("listen", fn -> Hub.wake_items(ids) end) do
      {items, 0} -> %{"items" => items}
      {items, more} -> %{"items" => items, "more" => more}
      _ -> %{"items" => []}
    end
  end

  defp listen_done(state, ref, wait) do
    Hub.Presence.done_waiting(state.ep.name, ref)
    Hub.Presence.done_listening(wait.number, ref)
    %{state | waits: Map.delete(state.waits, ref)}
  end

  # an offer asks each held `listen` to look, once however many come before it looks
  defp poke_listens(state) do
    waits =
      Map.new(state.waits, fn
        {ref, %{type: :listen} = wait} when not is_map_key(wait, :poked) ->
          send(self(), {:listen_check, ref})
          {ref, Map.put(wait, :poked, true)}

        other ->
          other
      end)

    %{state | waits: waits}
  end

  defp stop_timers(%{type: :status, pid: pid}), do: send(pid, :stop)

  # a wait's own timer and its cap timer, if it has one
  defp stop_timers(wait) do
    Process.cancel_timer(wait.timer)
    if is_reference(timer = wait[:cap_timer]), do: Process.cancel_timer(timer)
    if is_reference(timer = wait[:retry_timer]), do: Process.cancel_timer(timer)
  end

  # A competing handoff can be abandoned without a new offer. Re-read without
  # changing dispatch backoff or telling an idle listener it hit its wake cap.
  defp retry_inbox(state, ref) do
    case state.waits[ref] do
      %{type: :any} = wait when not is_map_key(wait, :retry_timer) ->
        put_in(
          state.waits[ref][:retry_timer],
          :erlang.start_timer(500, self(), {:retry_inbox, ref})
        )

      _ ->
        state
    end
  end

  # One cap timer per wait: when it fires, the wait takes what the cap held, if a wake is free.
  defp cap_timer(state, ref, free_in) do
    case state.waits do
      %{^ref => %{cap_timer: _}} ->
        state

      %{^ref => wait} ->
        # never sooner than 100 ms: a counter that cannot say when spins no loop
        timer = Process.send_after(self(), {:wake_cap_free, ref}, max(free_in + 1, 100))
        %{state | waits: Map.put(state.waits, ref, Map.put(wait, :cap_timer, timer))}

      _ ->
        state
    end
  end

  # A taken offer says how this connection took it, for the `delivered` event's meta.
  defp how({:reply, true, new_state}, state, how), do: {:reply, taken_how(state, how), new_state}
  defp how(reply, _state, _how), do: reply

  # with the session number this connection counts as (`Hub.Numbers`), when it has one
  defp taken_how(state, how) do
    taken =
      if state.harness, do: %{"how" => how, "harness" => state.harness}, else: %{"how" => how}

    taken = if state.hook, do: Map.put(taken, "hook", true), else: taken

    case state.ep && Hub.Numbers.of(state.ep) do
      number when is_binary(number) -> Map.put(taken, "session", number)
      _ -> taken
    end
  end

  defp conn_harness(h) when is_binary(h),
    do: if(Regex.match?(~r/\A[A-Za-z0-9._-]{1,40}\z/, h), do: h)

  defp conn_harness(_), do: nil

  # One answer of an `ask` to several callees: its own line now (delivered once written), and
  # the tool's result when it was the last one. A wait with `ack` and `hold` holds it unmarked
  # (`:held`, in `Hub.HeldAnswers`) until the result is shown: the set is taken at the result's
  # `ack` (`hold_answers/4`), let go at a release (`release_held/3`).
  defp answer_part(state, ref, event, meta) do
    wait = state.waits[ref]
    id = String.to_integer(meta["call_id"])

    line = %{
      "type" => "answer",
      "ref" => ref,
      "call_id" => id,
      "status" => meta["status"],
      "text" => event["content"],
      # held until the result's `ack`: a result that does not come so leaves it to come again
      "held_answer" => wait[:ack] == true
    }

    reg? = wait[:ack] == true and match?({:ok, _}, Registry.register(Hub.HeldAnswers, id, nil))

    if write(state.sock, line) == :ok do
      offers = Timeline.offered(meta, "listener", wait[:ack] == true)

      wait =
        if wait[:ack], do: Map.put(wait, :offers, offers ++ (wait[:offers] || [])), else: wait

      wait = %{wait | got: Map.put(wait.got, id, meta["status"])}
      took = if wait[:ack], do: :held, else: true
      # not held: its offerer marks it after this reply
      state = if wait[:ack], do: state, else: given(state, id, ref)

      if map_size(wait.got) == map_size(wait.calls) do
        stop_timers(wait)
        {text, worst} = Hub.Tools.answers_text(wait)
        sent? = result(state.sock, ref, text, false, %{"status" => worst}) == :ok
        state = %{state | waits: Map.delete(state.waits, ref)}
        {:reply, took, hold_answers(state, ref, wait, sent?)}
      else
        {:reply, took, %{state | waits: Map.put(state.waits, ref, wait)}}
      end
    else
      if reg?, do: Registry.unregister(Hub.HeldAnswers, id)
      {:reply, false, state}
    end
  end

  # The answers an `ask` to several with `ack` showed in its result: one batch under the wait's
  # ref, taken at its `ack`, let go (and offered again) by `release_held/3` at an unwait, a
  # close, the next tool call after a takeover, or the 60 s timer.
  # `got` has each call's status, all `Hub.taken/2` needs to mark it.
  defp hold_answers(state, ref, %{ack: true, got: got, offers: offers}, true)
       when map_size(got) > 0 do
    answers = for {id, status} <- got, do: %Hub.Call{id: id, status: status}
    batch = %{requests: [], answers: answers, result_token: result_token(ref), offers: offers}
    put_in(state.acks[ref], {:batch, batch, taken_how(state, "waiting")})
  end

  # a takeover ends every wait in one go: `state` still has this one
  defp hold_answers(state, ref, %{ack: true} = wait, false) do
    release_held(%{ref => wait}, %{}, %{state | waits: Map.delete(state.waits, ref)})
    state
  end

  defp hold_answers(state, _ref, _wait, _sent?), do: state

  # The outcome an `await` found is held the same way: no inbox lists it and no wait or push is
  # given it until the result is confirmed or let go. Registered before the write, which a client
  # that reads slowly can block for `@send_timeout_ms`; a result not written lets go at once.
  # The Registry has one holder per id: refused to a second connection that awaits the same call,
  # whose result then stays unconfirmed beside a normal offer once the first lets go. No client
  # of ours has two.
  defp hold_outcome(state, ref, text, call, how) do
    Registry.register(Hub.HeldAnswers, call.id, nil)
    batch = %{requests: [], answers: [call], result_token: result_token(ref)}

    if result(state.sock, ref, text, false, %{"status" => call.status}) == :ok do
      hold_batch(state, ref, batch, how, "listener")
    else
      release_held(%{}, %{ref => {:batch, Map.put(batch, :offers, []), how}}, state)
      state
    end
  end

  # what a held result's timer names: never confirmed, it is let go (`{:offer_expired, …}`)
  defp result_token(ref) do
    token = make_ref()
    ms = Hub.config()[:result_ack_ms] || @result_ack_ms
    Process.send_after(self(), {:offer_expired, ref, token}, ms)
    token
  end

  # An `ask` to several or an `await` that ended unconfirmed (`unwait`, a close): what it held
  # goes the normal way now (the hook's waiter, push, `inbox`), not at the next retry. Not what
  # another result or `ask` on this connection, in the state that `stays`, still holds.
  defp release_held(waits, acks, stays) do
    for {_, %{offers: offers}} <- waits, do: Timeline.finish(offers, "closed")

    case held_ids(waits, acks) -- held_ids(stays.waits, stays.acks) do
      [] ->
        :ok

      ids ->
        Enum.each(ids, &Registry.unregister(Hub.HeldAnswers, &1))
        db_safely("release", fn -> Hub.reoffer_answers(ids) end)
    end
  end

  defp held_ids(waits, acks) do
    held = for {_, %{type: :answers, ack: true, got: got}} <- waits, id <- Map.keys(got), do: id
    given = for {_, {:batch, %{result_token: _, answers: cs}, _}} <- acks, c <- cs, do: c.id
    Enum.uniq(held ++ given)
  end

  defp late?(deadline), do: System.monotonic_time(:millisecond) > deadline

  # The endpoint a read of this connection's inbox runs with: it says which answers its own
  # `ask` or `await` waits for (`waiting`), and which one of them was given (`given`) that the
  # hub has not marked yet. The offer or the mark may still be on its way when the client's
  # next line is read, and the inbox would list the same answer again (`Hub.inbox/3`).
  defp with_own_answers(state) do
    waiting =
      Enum.flat_map(state.waits, fn
        {_, %{type: :answer, call_id: id}} -> [id]
        # those an `ask` to several has are held, or in `given` (`answer_part/4`)
        {_, %{type: :answers, calls: calls, got: got}} -> Map.keys(calls) -- Map.keys(got)
        _ -> []
      end)

    given = for {id, _ref} <- state.given, Hub.dispatching?(id), do: id
    %{state.ep | own_answers: %{waiting: waiting, given: given}}
  end

  # Those the hub is done with go here; until then they count for nothing.
  defp given(state, id, ref) do
    given = Map.filter(state.given, fn {id, _} -> Hub.dispatching?(id) end)
    %{state | given: Map.put(given, id, ref)}
  end

  defp not_given(state, ref),
    do: %{state | given: Map.reject(state.given, fn {_id, given_to} -> given_to == ref end)}

  # Held until its ack or the connection's end, and no longer than its offerer waits
  # (`Hub.Presence.offer_one/3`): a listener that never says leaves nothing behind, its wake given back.
  defp hold_offer(state, ref, {:offer, from, how, meta, woke, deadline}) do
    wait = deadline + @send_timeout_ms + 1_000 - System.monotonic_time(:millisecond)
    Process.send_after(self(), {:offer_expired, ref, from}, max(wait, 0) + 1)
    via = if how["how"] == "push", do: "push", else: listener(state)
    meta = Map.put(meta, :offers, Timeline.offered(meta, via, true))
    put_in(state.acks[ref], {:offer, from, how, meta, woke, deadline})
  end

  defp listener(state), do: if(state.hook, do: "hook", else: "listener")

  defp hold_batch(state, ref, batch, how, via) do
    batch =
      if batch[:reserved] not in [nil, []] do
        Map.put(batch, :inbox_token, result_token(ref))
      else
        batch
      end

    batch = Map.put(batch, :offers, Timeline.batch(batch, via, true))
    Hub.Presence.handing(state.ep.name, ref, Hub.config()[:result_ack_ms] || @result_ack_ms)
    put_in(state.acks[ref], {:batch, batch, how})
  end

  # per VM: a push ref from before a restart never names one of this hub's (a child passes the
  # plugin's late word on to its new connection)
  defp boot do
    with nil <- :persistent_term.get({__MODULE__, :boot}, nil) do
      boot = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
      :persistent_term.put({__MODULE__, :boot}, boot)
      boot
    end
  end

  # ---------------------------------------------------------------- protocol

  defp handle_msg(%{"type" => "person_slack"} = msg, %{mode: nil} = state) do
    :erlang.process_flag(:sensitive, true)

    case Hub.Slack.command(msg) do
      {:ok, result} ->
        write(state.sock, %{"type" => "slack_ok", "result" => result})
        :gen_tcp.close(state.sock)
        nil

      {:error, reason} when is_atom(reason) or is_binary(reason) ->
        reject(state, to_string(reason))

      _ ->
        reject(state, "unavailable")
    end
  catch
    _, _ -> reject(state, "unavailable")
  end

  # One frame, no attach or presence. Do not echo the bearer or a database error.
  defp handle_msg(%{"type" => "person_bridge"} = msg, %{mode: nil} = state) do
    case Hub.PersonBridge.handle(msg) do
      {:ok, response} ->
        write(state.sock, response)
        :gen_tcp.close(state.sock)
        nil

      {:error, reason} ->
        reject(state, reason)
    end
  rescue
    _ -> reject(state, "bridge read refused")
  end

  # Registration has no presence or welcome. An older hub rejects this first line
  # instead of silently creating an ordinary session. Never log the supplied secret.
  defp handle_msg(%{"type" => "person_add"} = msg, %{mode: nil} = state) do
    Hub.Tools.add_person(msg)
  rescue
    e -> reject(state, "hub error checking or adding a person" <> retry_if_busy(e))
  else
    # A failed write after commit is never a rejection: the client must keep its secret.
    :ok ->
      write(state.sock, %{"type" => "person_ok"})
      :gen_tcp.close(state.sock)
      nil

    {:error, reason} ->
      reject(state, reason)
  end

  # The attach line carries the name's secret: a failure here is logged by its message only,
  # never with the line (see also `format_status/1`).
  defp handle_msg(%{"type" => "attach"} = msg, %{mode: nil} = state) do
    attach(msg, %{state | harness: conn_harness(msg["harness"])})
  rescue
    e ->
      Logger.error("hub attach of #{inspect(msg["name"])} failed: #{Exception.message(e)}")
      reject(state, "hub error attaching" <> retry_if_busy(e))
  end

  # the listener showed what this ref sent: an offer is taken now, a batch marked
  defp handle_msg(%{"type" => "ack", "ref" => ref} = msg, %{mode: :attached} = state) do
    refused? = msg["taken"] == false

    case Map.pop(state.acks, ref) do
      # refused (`"taken": false`) is a word for a pushed event only: a wait's offer or an inbox
      # batch was printed to its session, so such a line is no ack at all (kept as it was)
      {{:offer, _, how, _, _, _}, _} when refused? and :erlang.map_get("how", how) != "push" ->
        state

      {{:batch, _, _}, _} when refused? ->
        state

      # later than its offerer waits (`Hub.Presence.offer_one/3`): counted as not taken there
      # and offered again, so its wake is not used either; refused (the Amp plugin's word for
      # one it may have shown already): not taken, at once, so the offerer does not wait it out
      {{:offer, from, how, meta, woke, deadline}, acks} ->
        taken? =
          cond do
            late?(deadline + @send_timeout_ms + 1_000) ->
              Timeline.finish(meta.offers, "timeout")
              give_back(woke)
              false

            refused? ->
              Timeline.finish(meta.offers, "refused")
              GenServer.reply(from, false)
              give_back(woke)
              if meta["kind"] == "answer", do: Hub.answer_refused_async(meta["call_id"], self())
              false

            true ->
              Timeline.finish(meta.offers, if(msg["joined"] == true, do: :joined, else: :ack))
              GenServer.reply(from, how)
              # taken, and told in the turn of another item taken with it (the Codex push joins
              # what waits together): one turn counts one wake, so this item's goes back; only
              # the wake: the item was taken, and a held notice it carried was said in that turn
              if msg["joined"] == true and is_map(how) and how["how"] == "push",
                do: give_back_wake(woke)

              true
          end

        state = %{state | acks: acks}
        state = if taken?, do: state, else: not_given(state, ref)
        along_acked(state, ref, taken?, msg["shown"])

      {{:batch, batch, how}, acks} ->
        Hub.Presence.handed(state.ep.name, ref)
        at = DateTime.utc_now()
        shown = shown_only(batch, msg["shown"])
        taken(shown, how)
        Hub.release_inbox(batch)
        Timeline.finish(batch.offers, :ack, msg["shown"], at)
        Enum.each(batch.answers, &Registry.unregister(Hub.HeldAnswers, &1.id))
        # A late answer replaces an expiry under the same id. It may have met the hold
        # before this ack, which only marks the expiry. Let it through without a minute's wait.
        if batch[:result_token] do
          expired = for c <- shown.answers, c.status == "expired", do: c.id
          if expired != [], do: db_safely("release", fn -> Hub.reoffer_late_answers(expired) end)
        end

        # lines said `if_idle`, and none shown: the session changed as its listener was to print
        # them, so it was not woken with them
        if batch[:if_idle] == true and msg["shown"] == [], do: give_back(batch[:wake_counted])
        Hub.Tools.let_go(batch)
        %{state | acks: acks}

      {nil, _} ->
        state
    end
  end

  # the client gave up the tool call `ref` (MCP `notifications/cancelled`): its wait ends with
  # nothing written, and what was written and not yet confirmed is put back as on a close
  defp handle_msg(%{"type" => "unwait", "ref" => ref}, %{mode: :attached} = state) do
    {wait, waits} = Map.pop(state.waits, ref)
    if wait, do: stop_timers(wait)
    state = if wait[:type] == :status, do: put_in(state.stopping[wait.pid], true), else: state
    if wait[:type] in [:any, :listen], do: Hub.Presence.done_waiting(state.ep.name, ref)
    if wait[:type] == :any, do: wait_ended(state, wait, "cancelled")
    if wait[:type] == :listen, do: Hub.Presence.done_listening(wait.number, ref)
    state = if match?(%{rung: %{ref: ^ref}}, state), do: not_rung(state), else: state
    {held, acks} = Map.split(state.acks, [ref])
    if held != %{}, do: Hub.Presence.handed(state.ep.name, ref)
    unconfirmed(%{state | acks: held})
    state = %{state | waits: waits, acks: acks}
    release_held(if(wait, do: %{ref => wait}, else: %{}), held, state)
    along_acked(not_given(state, ref), ref, false)
  end

  defp handle_msg(%{"type" => "tool", "ref" => ref}, %{mode: :attached, taken_over: true} = state) do
    result(state.sock, ref, taken_over(state.ep), true)
    :gen_tcp.close(state.sock)
    # it ends with no state: what it held unconfirmed is let go here, not in terminate
    unconfirmed(state)
    release_held(%{}, state.acks, @no_holds)
    nil
  end

  # A ref still open here (a wait, or a result not confirmed) names that one: a second call
  # under it would orphan the first's timers and held answers. Clients number their refs.
  defp handle_msg(
         %{"type" => "tool", "ref" => ref, "name" => name},
         %{mode: :attached, waits: waits, acks: acks} = state
       )
       when is_map_key(waits, ref) or is_map_key(acks, ref) do
    result(
      state.sock,
      ref,
      "#{tool_name(name)} refused: ref #{inspect(ref)} is still open on this connection (a wait, or a " <>
        "result not confirmed yet); give each tool call a ref of its own",
      true
    )

    state
  end

  defp handle_msg(
         %{"type" => "tool", "ref" => ref, "name" => name} = msg,
         %{mode: :attached} = state
       ) do
    unless state.read_only, do: touch(state.ep.name)
    front? = name == "inbox" and msg["front"] == true and Hub.Tools.waits?(name, msg["args"])

    reply =
      try do
        cond do
          state.read_only and name not in Hub.Tools.read_only() ->
            {:reply, "#{tool_name(name)} needs an attached (registered) connection", true}

          map_size(state.waits) + map_size(state.stopping) >= @max_waits and
              Hub.Tools.waits?(name, msg["args"] || %{}) ->
            {:reply,
             "#{name} refused: this connection already holds #{@max_waits} open waits, the " <>
               "most one connection may; let one end first (its answer, its time, or `unwait`)",
             true}

          name == "agents" and map_size(state.async) >= @max_async ->
            {:reply,
             "agents refused: this connection already has #{@max_async} `agents` calls " <>
               "being answered, the most one connection may; wait for their results", true}

          not state.authenticated and name not in Hub.Tools.secretless() ->
            {:reply,
             "#{state.ep.name} is owned by another session; #{tool_name(name)} needs its secret " <>
               "(bin/hub keeps it in hub/names/#{state.ep.name} next to the hub socket)", true}

          # A read-only attach is outside presence and hears no takeover. Check the
          # current owner for each private read, including before starting a long wait.
          state.read_only and name not in Hub.Tools.secretless() and
              not Hub.Tools.holds?(state.ep.name, state.ep.secret_hash) ->
            {:reply, taken_over(state.ep), true}

          true ->
            if front?, do: Hub.Presence.front(state.ep.name, ref)
            Hub.Tools.run(name, msg["args"] || %{}, with_own_answers(state))
        end
      rescue
        e ->
          Logger.error("hub tool #{tool_name(name)} failed: #{Exception.message(e)}")
          {:reply, "hub error handling #{tool_name(name)}" <> retry_if_busy(e), true}
      end

    # Only an installed wait keeps its priority. This also clears it on a failed read.
    if front? and not match?({:wait, _, _, _}, reply),
      do: Hub.Presence.done_waiting(state.ep.name, ref)

    case reply do
      {:reply, text, error?} ->
        result(state.sock, ref, text, error?)
        state

      {:reply, text, error?, extra} ->
        result(state.sock, ref, text, error?, extra)
        state

      # a closed call's outcome for `await`: handed back only if the client got it, and with
      # `ack` only once it says it showed it (as a batch: no offerer waits on it)
      {:outcome, text, call} ->
        how = taken_how(state, "waiting")

        if msg["ack"] == true do
          hold_outcome(state, ref, text, call, how)
        else
          if result(state.sock, ref, text, false, %{"status" => call.status}) == :ok,
            do: taken_without_ack(%{requests: [], answers: [call]}, how, "listener")

          state
        end

      # delivered only if the client got it: otherwise it stays in the inbox. A wait that found
      # something new at once (its batch has `wait_since`) was a listener all the same, for
      # what an asker is told of this session (`Hub.Tools.callee/2`): begun and ended now.
      {:inbox, text, batch} ->
        if Map.has_key?(batch, :wait_since) do
          Hub.Presence.wait_began(state.ep.name, Hub.Numbers.of(state.ep))
          wait_ended(state, %{}, "delivered")
        end

        send_inbox(state, ref, text, batch, msg["ack"] == true)

      {:status_wait, id, ms} ->
        owner = self()
        ep = state.ep
        read_only? = state.read_only
        mailbox? = msg["args"]["mailbox"] == true

        case Task.Supervisor.start_child(Hub.TaskSup, fn ->
               reply =
                 db_safely("status", fn ->
                   reply = Hub.Tools.wait_status(id, ms, ep, owner, mailbox?)
                   # Read-only connections are outside presence: no `:taken_over` reaches them.
                   if read_only? and not is_nil(reply) and
                        not Hub.Tools.holds?(ep.name, ep.secret_hash),
                      do: {:reply, taken_over(ep), true},
                      else: reply
                 end)

               if reply, do: send(owner, {:status_result, ref, self(), reply})
             end) do
          {:ok, pid} ->
            mon = Process.monitor(pid, tag: {:status_down, ref})
            put_in(state.waits[ref], %{type: :status, pid: pid, monitor: mon})

          {:error, _} ->
            result(state.sock, ref, "hub error starting status wait", true)
            state
        end

      {:async, fun} ->
        me = self()

        # the result goes back whatever happens in the task, so the count comes down again
        Task.Supervisor.start_child(Hub.TaskSup, fn ->
          {:reply, text, error?} =
            try do
              db_safely(name, fn ->
                {text, error?} = fun.()
                {:reply, text, error?}
              end)
            catch
              kind, reason ->
                Logger.error(
                  "hub tool #{tool_name(name)} failed: #{Exception.format_banner(kind, reason)}"
                )

                {:reply, "hub error handling #{tool_name(name)}", true}
            end

          send(me, {:async_result, self(), ref, text, error?})
        end)
        |> case do
          # watched too: a task killed from outside sends nothing, and the count comes down
          {:ok, pid} -> %{state | async: Map.put(state.async, pid, Process.monitor(pid))}
          _ -> state
        end

      {:wait, wait, ms, then_dispatch} ->
        # An `ask` that waits learns its call id at once, so a client that loses the hub
        # while waiting can say which call to look for (clients skip lines they do not know).
        case wait do
          %{type: :answer, call_id: id} ->
            write(
              state.sock,
              put_if(
                %{"type" => "accepted", "ref" => ref, "call_id" => id},
                wait[:warning],
                "warning",
                wait[:warning]
              )
              # where the callee stands (`Hub.Tools.callee/2`)
              |> put_if(wait[:callee], "callee", wait[:callee])
            )

          %{type: :answers, calls: calls} ->
            ids = calls |> Map.keys() |> Enum.sort()

            write(
              state.sock,
              put_if(
                %{"type" => "accepted", "ref" => ref, "call_ids" => ids},
                wait[:warning],
                "warning",
                wait[:warning]
              )
              |> put_if(wait[:callees] not in [nil, []], "callees", wait[:callees])
            )

          _ ->
            :ok
        end

        # an `ask` (or `await`) of a client that hears `not_running` or `held` gets that word
        # mid-wait and waits on (`heard/2`); one whose client asks `ends_on: ["held"]` (the MCP
        # server: a tool call shows nothing before it returns) ends at a hold of its one call
        # instead. Keys an older hub does not read; an older client sends neither.
        hears = Enum.filter(List.wrap(msg["hears"]), &(&1 in ~w(not_running held)))

        wait =
          if wait.type in [:answer, :answers] and hears != [],
            do: Map.put(wait, :hears, hears),
            else: wait

        wait =
          if wait.type == :answer and "held" in List.wrap(msg["ends_on"]),
            do: Map.put(wait, :ends_on_held, true),
            else: wait

        # a listener that confirms what it showed (`send_inbox/5`, the offer); an `ask` to several
        # only with `hold` too: the MCP client shows its lines in the result, the CLI prints each
        wait =
          if msg["ack"] == true and
               (wait.type in [:any, :answer] or (wait.type == :answers and msg["hold"] == true)),
             do: Map.put(wait, :ack, true),
             else: wait

        tick = if wait.type == :listen, do: :listen_tick, else: :wait_expired
        timer = Process.send_after(self(), {tick, ref}, ms)
        Enum.each(List.wrap(then_dispatch), &Hub.dispatch_async/1)
        # a wait for anything new hears a new request: `agents` lists the name as waiting
        if wait.type in [:any, :listen], do: Hub.Presence.waiting(state.ep.name, ref)

        wait =
          if wait.type == :any do
            number = Hub.Numbers.of(state.ep)
            Hub.Presence.wait_began(state.ep.name, number)
            Map.put(wait, :listened_as, number)
          else
            wait
          end

        if wait.type == :listen, do: listen_start(wait.number, ref, state.ep)
        # an event stream that listens again wrote its last event
        state = if wait[:events], do: %{state | rung: nil}, else: state
        {capped, wait} = Map.pop(wait, :capped)
        {contended, wait} = Map.pop(wait, :contended)
        state = %{state | waits: Map.put(state.waits, ref, Map.put(wait, :timer, timer))}

        cond do
          capped -> cap_timer(state, ref, capped)
          contended -> retry_inbox(state, ref)
          true -> state
        end
    end
  end

  defp handle_msg(%{"type" => "tail"} = msg, %{mode: nil} = state), do: start_tail(msg, state)
  defp handle_msg(%{"type" => "watch"}, %{mode: nil} = state), do: watch(state)
  defp handle_msg(%{"type" => "held"}, %{mode: nil} = state), do: held_list(state)
  defp handle_msg(%{"type" => "online"}, %{mode: nil} = state), do: online_list(state)
  defp handle_msg(%{"type" => "stats"} = msg, %{mode: nil} = state), do: stats(msg, state)
  defp handle_msg(%{"type" => "mail"} = msg, %{mode: nil} = state), do: mail(msg, state)

  defp handle_msg(%{"type" => "shared_mail"} = msg, %{mode: nil} = state),
    do: shared_mail(msg, state)

  defp handle_msg(%{"type" => "session_name"} = msg, %{mode: nil} = state),
    do: session_name(msg, state)

  defp handle_msg(%{"type" => "channels"}, %{mode: nil} = state), do: channels_list(state)
  defp handle_msg(%{"type" => "export"} = msg, %{mode: nil} = state), do: export_page(msg, state)

  # The reason's words are part of the wire: a client reads exactly this text as "a hub that
  # does not know this message" (an older one), so they stay, `hello` included.
  defp handle_msg(_msg, %{mode: nil} = state), do: reject(state, "hello or attach first")
  defp handle_msg(_msg, state), do: state

  # Like tail, available to any reader of the local socket. Never attach or take mail.
  defp watch(state) do
    write(state.sock, Hub.Tools.watch())
    :gen_tcp.close(state.sock)
    nil
  rescue
    _ in [DBConnection.ConnectionError, Exqlite.Error] ->
      reject(state, "hub error reading its ledger" <> @retry)
  end

  # ---------------------------------------------------------------- held

  # `hub held`: every call held now for a person (`Hub.held_calls/0`), as one reply, then the
  # connection closes. Like a tail: no name, no presence, nothing written.
  defp held_list(state) do
    calls =
      for c <- Hub.held_calls() do
        c
        |> Hub.held_view()
        |> Map.new(fn
          {k, %DateTime{} = at} -> {k, DateTime.to_iso8601(at)}
          pair -> pair
        end)
      end

    reply =
      put_upgrade(%{
        "type" => "held_list",
        "host" => Hub.host(),
        "build" => Hub.Build.current(),
        "open_files" => Hub.Socket.open_files(),
        "now" => DateTime.to_iso8601(DateTime.utc_now()),
        "calls" => calls,
        # not holds: items a session's wake cap keeps queued (`Hub.WakeCap`), apart from them
        "wake_capped" =>
          for c <- Hub.WakeCap.capped() do
            %{
              "name" => c.name,
              "session" => c.session,
              "held" => c.held,
              "until" => DateTime.to_iso8601(c.until)
            }
          end
      })
      |> with_reclaims()
      |> with_reminders()
      |> with_programs()

    reply = if slack = Hub.Slack.snapshot(), do: Map.put(reply, "slack", slack), else: reply
    write(state.sock, reply)
    :gen_tcp.close(state.sock)
    nil
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub held failed: #{Exception.message(e)}")
      reject(state, "hub error reading the held calls" <> @retry)
  end

  # Folder names taken again and again (`Hub.Stats.reclaimed_often/1`), for the doctor: a
  # program that starts a harness in one folder over and over. Its read failing costs the held
  # calls nothing: the keys are left out, and the doctor says it does not know.
  defp with_reclaims(reply) do
    rows =
      for r <- Hub.Stats.reclaimed_often() do
        %{
          "name" => r.name,
          "harness" => r.harness,
          "last_hour" => r.last_hour,
          "closed" => r.closed
        }
      end

    Map.merge(reply, %{
      "reclaimed_often" => rows,
      "reclaims_per_hour" => Hub.Stats.reclaims_per_hour()
    })
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.warning("hub held: the names taken again were not read: #{Exception.message(e)}")
      reply
  end

  # After how long an idle session is reminded of a request it left open, and what the last
  # day's reminders came to, for the doctor. Its read failing costs the held calls nothing.
  defp with_reminders(reply) do
    day = Hub.Stats.reminders(DateTime.add(DateTime.utc_now(), -1, :day))

    Map.put(reply, "idle_reminder", %{
      "after_s" => Hub.idle_reminder_after_s(),
      "default" => Hub.idle_reminders(),
      "unknown" => Hub.Presence.idle_unknown(),
      "sent" => day.sent,
      "answered" => day.answered
    })
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.warning("hub held: the reminders were not read: #{Exception.message(e)}")
      reply
  end

  # The programs this hub finds for its thread endpoints (`Hub.Programs`), for the doctor: its
  # own process has another PATH. Null when the read fails, whatever it fails on (it looks at
  # files and settings of the person's, which can hold anything), so that the doctor can tell
  # that from a hub that does not know the question.
  defp with_programs(reply) do
    Map.merge(reply, %{"programs" => Hub.Programs.seen(), "service" => Hub.Programs.service()})
  rescue
    e ->
      # the kind only: a message can hold a path
      Logger.warning(
        "hub held: the thread endpoints' programs were not read (#{inspect(e.__struct__)})"
      )

      Map.put(reply, "programs", nil)
  end

  # ---------------------------------------------------------------- online

  # `hub.doctor`: who is online now, by name: its harness, how many sessions it has
  # (`Hub.Presence.sessions/1`) and how many of them listen; for an Antigravity name also how
  # many `agy` processes hold it and how many of their servers offer `listen`
  # (`Hub.Presence.offers_listen?/1`), so the doctor can name one started before
  # `hub.setup --antigravity --listen`; and how many of its connections are MCP servers under
  # Codex's shared app server (`Hub.Presence.shared/1`), which have no session and no push;
  # and which client build runs each of its MCP servers and listeners (`clients`). One reply, then the connection closes: no name, no
  # presence, nothing written; no folders, descriptions, process keys or session contents.
  defp online_list(state) do
    names = Enum.sort(Hub.Presence.online_names())
    harnesses = Hub.harnesses(names)
    idle = Hub.idle_since(names)
    cutoff = DateTime.add(DateTime.utc_now(), -600, :second)

    # A listener on another session of the same name cannot take bound mail. Only
    # report the symptom to doctor: no session IDs, timestamps or mail contents.
    delayed =
      for {name, session, kind, _, %DateTime{} = at} <- Hub.waiting_groups(),
          DateTime.compare(at, cutoff) == :lt,
          Hub.Presence.listening_in(name, session, kind) != "none",
          into: MapSet.new(),
          do: name

    rows =
      for name <- names do
        %{sessions: sessions} = Hub.Presence.sessions(name)

        row = %{
          "name" => name,
          "harness" => harnesses[name],
          "sessions" => length(sessions),
          "listening" => Enum.count(sessions, &(&1.listening != "none")),
          # MCP servers under Codex's shared app server (`Hub.Presence.shared/1`)
          "shared" => Hub.Presence.shared(name),
          # its MCP servers and listeners, each with its client build (`Hub.Presence.clients/1`)
          "clients" => Hub.Presence.clients(name)
        }

        row =
          cond do
            harnesses[name] == "person" -> row
            name in delayed -> Map.put(row, "mail", "delayed")
            idle[name] && Hub.Presence.listening(name) == "none" -> Map.put(row, "mail", "idle")
            true -> row
          end

        if harnesses[name] == "antigravity" do
          agy = Hub.Presence.processes(name)

          Map.merge(row, %{
            "agy" => length(agy),
            "agy_listen" => Enum.count(agy, &Hub.Presence.offers_listen?([&1]))
          })
        else
          row
        end
      end

    write(state.sock, %{"type" => "online_list", "host" => Hub.host(), "names" => rows})
    :gen_tcp.close(state.sock)
    nil
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub online failed: #{Exception.message(e)}")
      reject(state, "hub error reading who is online" <> @retry)
  end

  # ---------------------------------------------------------------- stats

  # `hub stats`: a read-only summary of this hub's ledger (`Hub.Stats`): counts, times and
  # names, never a message's text. One reply, then the connection closes: no name, no
  # presence, nothing written. With `share` the same without a name of anything here, under a
  # key of its own: a client that asked for it takes no other reply for it.
  defp stats(msg, state) do
    case Hub.Stats.options(msg) do
      {:ok, opts} ->
        part =
          if msg["share"] == true,
            do: %{"share" => Hub.Stats.share(opts)},
            else: %{"stats" => Hub.Stats.summary(opts)}

        write(state.sock, Map.put(part, "type", "stats"))
        :gen_tcp.close(state.sock)
        nil

      {:error, why} ->
        reject(state, why)
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub stats failed: #{Exception.message(e)}")
      reject(state, "hub error reading its ledger" <> @retry)
  end

  # ---------------------------------------------------------------- session_name

  # A `hub` command in an `agy` agent's terminal, where `ps` shows no process above it (the
  # probe of 2026-12-07): which name the `agy` process running conversation `session`
  # (`antigravity:<id>`, from ANTIGRAVITY_CONVERSATION_ID) holds (`Hub.session_name/1`), so the
  # command attaches as that name, with its secret from this user's store, and nobody gives
  # `--as`. One reply, then the connection closes: no name, no presence, nothing written.
  # Anyone who can open the socket may ask (it is this OS user's alone); beyond `agents`, which
  # lists each name's connected sessions with their numbers, it gives the name for a
  # conversation that has no connection now, or a subagent's, to one who knows its id (a UUID).
  # `name` is null when the hub cannot tell: the client then does what it did before. The
  # holder is found by its key: the MCP server sends its `agy` as `session_agent`.
  defp session_name(%{"session" => number}, state) when is_binary(number) do
    if Hub.Numbers.stated(%{"session" => number, "session_from" => "env"}).number do
      write(state.sock, %{"type" => "session_name", "name" => Hub.session_name(number)})
      :gen_tcp.close(state.sock)
      nil
    else
      reject(state, "session_name: not a session number")
    end
  end

  defp session_name(_msg, state), do: reject(state, "session_name: not a session number")

  # ---------------------------------------------------------------- mail

  # `hub antigravity-hook`, before every model call: whether session `session` has something
  # unread (`Hub.mail/2`), one bit and an opaque mark, then the connection closes. The query
  # takes nothing; only a verified process report beside it records evidence for open calls.
  # No name, no presence. Anyone who can open the socket may ask
  # (it is this OS user's alone), and learns no text, sender or count. `root`: the number of
  # the session's root (an Antigravity child states it); another one makes it a child.
  # `agent`: the session's agent process (`pid`, `started`), whose names count too: a
  # conversation that never attached is still reached by the name its `agy` holds.
  # `listening` (whether a `listen` of the conversation waits) is there only when that `agy`'s
  # MCP server lists `listen` (`"listen": true` at its attach).
  defp mail(%{"session" => number} = msg, state) when is_binary(number) do
    if Hub.Numbers.stated(%{"session" => number, "session_from" => "hook"}).number do
      process = process(msg["agent"])
      record? = seen(number, process, state.sock)

      try do
        # A shared OpenCode server cannot tell which chat should see name-only mail at idle.
        # Its reminder is for items already addressed to this conversation only.
        bound_only =
          String.starts_with?(number, "opencode:") or Hub.Numbers.child_of?(number, msg["root"])

        {new?, mark} = Hub.mail(number, bound_only, process)

        # `listening` only when the conversation's `agy` lists the tool `listen` (its MCP server
        # said so at attach): the hook tells a conversation to call `listen` only then, so no
        # key, no line. The `agy` the hook sent, else the newest the number was seen under (an
        # older one that lists `listen` says nothing of a resumed conversation's new `agy`).
        offers? =
          Hub.Presence.offers_listen?(
            process || List.first(Hub.Numbers.processes_by_time(number))
          )

        reply =
          %{"type" => "mail", "new" => new?, "mark" => mark}
          |> put_if(offers?, "listening", Hub.Presence.listening_for?(number))

        write(state.sock, reply)

        :gen_tcp.close(state.sock)
        nil
      rescue
        e in [DBConnection.ConnectionError, Exqlite.Error] ->
          Logger.error("hub mail failed: #{Exception.message(e)}")
          reject(state, "hub error reading the mail" <> @retry)
      after
        if record?, do: Hub.remember_process(number, process)
      end
    else
      reject(state, "mail: not a session number")
    end
  end

  defp mail(_msg, state), do: reject(state, "mail: not a session number")

  # `hub codex-hook` under Codex's shared app server, at a prompt: what waits for the shared
  # names of its folder (`Hub.SharedMail`), counts only, nothing marked. Like `online`: no
  # name, no presence, nothing written.
  defp shared_mail(%{"folder" => folder}, state)
       when is_binary(folder) and byte_size(folder) <= 1024 do
    if String.valid?(folder) and Path.type(folder) == :absolute and
         not String.match?(folder, ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u) do
      write(state.sock, %{"type" => "shared_mail", "names" => Hub.SharedMail.counts(folder)})
      :gen_tcp.close(state.sock)
      nil
    else
      reject(state, "shared_mail: not a folder")
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub shared_mail failed: #{Exception.message(e)}")
      reject(state, "hub error reading the mail" <> @retry)
  end

  defp shared_mail(_msg, state), do: reject(state, "shared_mail: not a folder")

  # An Antigravity conversation's hook asked from under its `agy`: marked in memory for
  # `session_name` (`Hub.Numbers.seen/2`), so a `hub` command in that conversation's terminal
  # finds the name before the conversation has used a hub tool. Only when the hub's own `ps`
  # shows the asking process under that process, and that process calls itself `agy` (the
  # asker's pid comes from the socket, not from the message; `Hub.AgentProc.above?/2`): a
  # process elsewhere that names another `agy`, or its own shell, marks nothing.
  #
  # The check runs before the reply: it needs the asker alive, and the hook exits as soon as
  # it has its answer. It runs once per conversation and process an hour, passed or failed
  # (`Hub.Numbers.seen_check?/2`), and one at a time in the whole hub (another question
  # meanwhile goes without), so the hook waits for it once (one `ps`, about 30 ms, killed after
  # a second), not at every model call. Return whether to record the verified process
  # after releasing the check slot and replying, even on a retry after a failed write.
  defp seen("antigravity:" <> _ = number, process, sock) when is_binary(process) do
    if Hub.Numbers.seen_check?(number, process) and Hub.Numbers.check_start() do
      try do
        case Hub.AgentProc.above?(Hub.AgentProc.peer_pid(sock), process) do
          true ->
            Hub.Numbers.seen(number, process)
            Hub.Numbers.checked(number, process, :passed)
            true

          false ->
            Hub.Numbers.checked(number, process, :failed)
            false

          :error ->
            Hub.Numbers.checked(number, process, :error)
            false
        end
      after
        Hub.Numbers.check_done()
      end
    else
      Hub.Numbers.seen_under(number) == process and Hub.Numbers.retry_process?(number, process)
    end
  end

  defp seen(_number, _process, _sock), do: false

  # the agent process a hook stated (`PID@START`), or nil
  defp process(agent) do
    case Hub.AgentProc.key(agent) do
      key when is_binary(key) -> Hub.Numbers.process(key)
      _ -> nil
    end
  end

  # ---------------------------------------------------------------- channels

  # `hub channels`: every channel with a post (`Hub.channels/0`), as one reply, then the
  # connection closes. Like `held`: no name, no presence, nothing written.
  defp channels_list(state) do
    channels =
      for c <- Hub.channels() do
        %{
          "channel" => c.channel,
          "last_at" => DateTime.to_iso8601(c.last_at),
          "posts_day" => c.posts_day
        }
      end

    reply =
      put_upgrade(%{
        "type" => "channels_list",
        "host" => Hub.host(),
        "build" => Hub.Build.current(),
        "now" => DateTime.to_iso8601(DateTime.utc_now()),
        "channels" => channels
      })

    write(state.sock, reply)
    :gen_tcp.close(state.sock)
    nil
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub channels failed: #{Exception.message(e)}")
      reject(state, "hub error reading the channels" <> @retry)
  end

  # ---------------------------------------------------------------- export

  # `hub export DIR` (`Hub.Export`): one page of threads as call ids (`"what": "threads"`, the
  # default), of calls and their events (`"calls"`) or of channel posts (`"posts"`), as one
  # reply, then the connection closes. Like `held`: no name, no presence, nothing written. The
  # reply names the hub's data folder and socket, which the client refuses to write into.
  defp export_page(msg, state) do
    with {:ok, opts} <- Hub.Export.options(msg),
         {:ok, page} <- export_what(msg["what"], opts) do
      reply =
        page
        |> Map.merge(%{
          "type" => "export_page",
          "host" => Hub.host(),
          "build" => Hub.Build.current(),
          "data_dirs" => export_data_dirs()
        })
        |> put_upgrade()

      write(state.sock, reply)
      :gen_tcp.close(state.sock)
      nil
    else
      {:error, why} -> reject(state, why)
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub export failed: #{Exception.message(e)}")
      reject(state, "hub error reading the ledger" <> @retry)
  end

  defp export_what(what, opts) when what in [nil, "threads"],
    do: {:ok, Hub.Export.threads_page(opts)}

  defp export_what("calls", opts), do: {:ok, Hub.Export.calls_page(opts)}
  defp export_what("posts", opts), do: {:ok, Hub.Export.posts_page(opts)}
  defp export_what(_, _), do: {:error, "what must be threads, calls or posts"}

  defp export_data_dirs do
    db = Hub.repo().config()[:database]

    [db && Path.dirname(Path.expand(db)), Path.dirname(Path.expand(Hub.Socket.socket_path()))]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------- tail

  # `hub tail` (Hub.Tail): no name, no presence, nothing written; this connection only reads
  # the ledger and writes it out. Lines it gets after the first are ignored. A client that
  # stops reading blocks only this process, for at most `send_timeout_ms`; then the write
  # fails and the connection closes (`write/2`). Nothing is queued for it in the hub: the
  # next read starts from its cursor, so a client that comes back asks again from its last
  # printed id and loses nothing.
  defp start_tail(msg, state) do
    with {:ok, filter} <- Hub.Tail.filter(msg),
         {:ok, cursor} <- tail_cursor(msg["after"]),
         {:ok, n} <- tail_lines(msg["n"]) do
      # Read first: a database error refuses the tail before anything else is written.
      last = Hub.Tail.last_id()

      # Without `after`: from just before the last n events; the reads page through them.
      cursor = cursor || Hub.Tail.scrollback_cursor(filter, n, last)

      welcome =
        %{
          "type" => "tail_welcome",
          "host" => Hub.host(),
          "build" => Hub.Build.current(),
          "hub_pid" => System.pid(),
          "last_id" => last,
          # a client filtering by channel checks this: an older hub ignores the filter
          "channels" => true
        }
        |> put_upgrade()

      tail = %{filter: filter, cursor: cursor, follow: msg["follow"] != false, caught_up: false}

      if write(state.sock, welcome) == :ok do
        send(self(), :tail_poll)
        %{state | mode: :tail, tail: tail}
      else
        nil
      end
    else
      {:error, reason} -> reject(state, "tail: " <> reason)
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub tail failed: #{Exception.message(e)}")
      reject(state, "hub error starting the tail" <> @retry)
  end

  defp tail_cursor(nil), do: {:ok, nil}
  defp tail_cursor(id) when is_integer(id) and id >= 0, do: {:ok, id}
  defp tail_cursor(_), do: {:error, "after must be an event id (0 or more)"}

  defp tail_lines(nil), do: {:ok, 50}
  defp tail_lines(n) when is_integer(n) and n >= 0, do: {:ok, min(n, Hub.Tail.max_lines())}
  defp tail_lines(_), do: {:error, "n must be a number of events (0 or more)"}

  # One read past the cursor. A full page reads again at once (catching up); otherwise the
  # cursor moves to the ledger's end as read before the query (past events the filter left
  # out) and the next read comes after `tail_poll_ms`.
  defp tail_poll(%{tail: tail} = state) do
    hi = Hub.Tail.last_id()
    rows = Hub.Tail.after_id(tail.filter, tail.cursor, hi)
    full? = length(rows) == Hub.Tail.page_size()
    cursor = if full?, do: List.last(rows)["id"], else: max(hi, tail.cursor)

    with :ok <- write_rows(state.sock, rows),
         :ok <- caught_up(state.sock, tail, full?, cursor) do
      tail = %{tail | cursor: cursor, caught_up: tail.caught_up or not full?}

      cond do
        full? -> send(self(), :tail_poll)
        tail.follow -> Process.send_after(self(), :tail_poll, Hub.config()[:tail_poll_ms] || 500)
        true -> :ok
      end

      if tail.caught_up and not tail.follow do
        :gen_tcp.close(state.sock)
        {:stop, :normal, state}
      else
        {:noreply, %{state | tail: tail}}
      end
    else
      {:error, _} ->
        Logger.info("hub: closed a tail that stopped reading (at event #{tail.cursor})")
        {:stop, :normal, state}
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub tail read failed (retrying): #{Exception.message(e)}")
      Process.send_after(self(), :tail_poll, 1_000)
      {:noreply, state}
  end

  # Once, when the scrollback and any catching up are written: where live begins.
  defp caught_up(sock, %{caught_up: false}, false, cursor),
    do: write(sock, %{"type" => "caught_up", "id" => cursor})

  defp caught_up(_sock, _tail, _full?, _cursor), do: :ok

  defp write_rows(sock, rows) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case write(sock, %{"type" => "ledger_event", "event" => row}) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp attach(msg, state) do
    started = System.monotonic_time(:millisecond)

    case Hub.Tools.attach(msg) do
      {:ok, ep, info} ->
        attached(ep, info, msg, state, started)

      {:error, :named_attach_rollback} ->
        Logger.warning("hub: named attach transaction returned :rollback", plain: true)
        reject(state, "the hub could not finish attaching this session" <> @retry)

      {:error, reason} ->
        reject(state, reason)
    end
  end

  # The claim is committed. Whatever fails from here on (a busy database in `holds?` or
  # `wake`), the client does not get a new secret, so it is put back before the error goes on
  # to `handle_msg`'s rescue.
  defp attached(ep, info, msg, state, started) do
    # A read-only connection (`register: false`) is not present for delivery either.
    read_only? = msg["register"] == false
    number = Hub.Tools.trusted_start(ep, Hub.Numbers.stated(msg))
    # an Antigravity MCP server's own connection (`holder`): it holds the name for its `agy`
    # process and takes nothing, so it neither pushes nor counts as listening; only a
    # connection with no number is one
    holder? = msg["holder"] == true and is_nil(number.number)
    push? = msg["push"] == true and not read_only? and not holder?
    kinds = if push?, do: Hub.Tools.push_kinds(msg["push_kinds"]), else: []

    ep = %{
      ep
      | secret_hash: Map.get(info, :hash, ep.secret_hash),
        number: number.number,
        number_from: number.from,
        number_key: number.key,
        mcp: msg["role"] == "mcp"
    }

    # A read-only connection states nothing about its session either. One whose process now
    # serves another session (`/clear`, a new thread) leaves the old number not running.
    unless read_only? do
      previous = Hub.Numbers.current(number.key)

      with {:moved, old} <- Hub.Numbers.report(number),
           do: Hub.not_running_async(old, :moved)

      session = Hub.Numbers.of(ep)

      if is_binary(session) and
           (session != previous or Hub.Numbers.retry_process?(session, number.key)),
         do: Hub.remember_process(session, number.key)

      Hub.Tools.follow_session(ep, number)

      view =
        Hub.Tools.attach_view(msg)
        |> Map.put(:holder, holder?)
        |> Map.put(:harness, state.harness)
        |> Map.put(:offers_listen, msg["listen"] == true)

      Hub.Presence.register(ep.name, push?, kinds, number, view)
      Hub.Numbers.named(number.number, ep.name)

      # what lives on under a name says which name its session has now; one command given
      # another name (`hub --as OLD status N`) does not
      if msg["role"] in ["mcp", "listener"] and ep.kind == "session" and is_binary(session),
        do: Hub.renamed_async(ep.name, session)
    end

    # A takeover that committed between our claim and our presence found nobody to tell.
    if read_only? or Hub.Tools.holds?(ep.name, info.hash) do
      state = %{
        state
        | push_kinds: kinds,
          push_ack: push? and msg["ack"] == true,
          hook: msg["hook"] == true
      }

      send_welcome(ep, info, state, read_only?, push?, started)
    else
      Hub.Presence.leave(ep.name)
      reject(state, "#{ep.name} was taken over while attaching; attach again")
    end
  rescue
    e ->
      Hub.Presence.leave(ep.name)
      if info[:secret], do: lost_welcome(ep.name, info, "the attach failed after the claim")
      reraise e, __STACKTRACE__
  end

  # A new secret is committed before the welcome carries it out. If the client is gone by then
  # (it waits 60 s; see `attach_deadline_ms`) or the write fails, nobody holds the secret, so
  # the rotation is put back instead of locking the name until a `--takeover`. A busy database
  # can make each step of an attach take up to the query timeout (30 s), so the hub gives up
  # on a welcome it could only send after `attach_deadline_ms` (45 s), below the client's wait;
  # checked after the last database step, right before the write.
  defp send_welcome(ep, info, state, read_only?, push?, started) do
    # The secret is written here once and nowhere else (no log, no ledger).
    welcome =
      %{
        "type" => "welcome",
        "name" => ep.name,
        "kind" => ep.kind,
        "person" => ep.harness == "person",
        "host" => Hub.host(),
        "build" => Hub.Build.current(),
        # this hub routes by session number: a client's hook listeners may then listen per
        # session under one name (a client sees an older hub by its absence)
        "numbers" => true,
        # `ask` takes `re` and `replaces`: a client must not send them to a hub without this,
        # which would ignore them and open a plain call
        "re" => true,
        # `ask` takes `session` (`--session`): without this, an older hub would ignore it and
        # send the call to whichever session takes it first
        "session" => true,
        # `say` takes `quiet`: without this, an older hub would ignore it and send a line that
        # wakes its receiver
        "quiet_lines" => true,
        # `say` takes `if_idle` too: a client tells its sender when the hub knows only `quiet`,
        # which it sends with it
        "if_idle_lines" => true,
        # `say` takes `re` (the call a line is about, `to` may be left out) and `answer` takes
        # `also`: without these an older hub would refuse the first for want of a name, and
        # ignore the second and leave those calls open
        "say_re" => true,
        "answer_also" => true,
        "status_wait" => true,
        # `status` takes `thread`: an older hub would ignore it and hand over a waiting answer
        "status_thread" => true,
        # an `inbox` that waits may say `front` (`Hub.Presence.front/2`): without this, a
        # client whose session's hook listens lists the inbox and does not wait, as an older
        # hub would hand the same item to both
        "front_wait" => true,
        # whether idle sessions are reminded of what they left open where nobody chose
        # (`hub listen reminders on|off`; nil: never): where they are, the listeners say how long
        # theirs has sat idle
        "idle_reminders" => Hub.idle_reminders()
      }
      |> put_upgrade()
      |> put_if(match?("opencode:" <> _, ep.number), "opencode_session", ep.number)
      |> put_if(info[:source], "source", info[:source])
      |> put_if(info[:secret], "secret", info[:secret])
      |> put_if(info[:took_over], "took_over", %{"connected_holders" => info[:holders]})
      |> put_if(push?, "push_kinds", state.push_kinds)
      |> put_listening(ep)

    # Woken before the welcome: once a client sees it, wake has picked what was waiting, so
    # calls the client makes next are not dispatched twice. Its offers to this connection
    # queue behind this message, so they still arrive after the welcome.
    unless read_only?, do: Hub.wake(ep.name, Hub.Numbers.of(ep))
    deadline = Hub.config()[:attach_deadline_ms] || 45_000

    if info[:secret] && System.monotonic_time(:millisecond) - started > deadline do
      unless read_only?, do: Hub.Presence.leave(ep.name)
      lost_welcome(ep.name, info, "the hub took too long")
      reject(state, "the hub took too long to attach #{ep.name} (database busy)" <> @retry)
    else
      with {:error, reason} <- write(state.sock, welcome), true <- is_binary(info[:secret]) do
        # a claim of a folder name nobody held, by a session that has ended already
        ended? =
          info[:reclaimed] == true and reason in [:closed, :epipe, :enotconn, :econnreset]

        lost_welcome(ep.name, info, "the write failed", ended?)
      end

      attached_state(ep, info, state, read_only?, push?)
    end
  end

  defp attached_state(ep, info, state, read_only?, push?) do
    %{
      state
      | mode: :attached,
        ep: ep,
        push: push?,
        read_only: read_only?,
        authenticated: Map.get(info, :authenticated, true)
    }
  end

  # `ended?`: a short run took a folder name whose session was gone, and closed its connection
  # before the welcome. No running session loses the name by it: said, not warned of.
  defp lost_welcome(name, info, why, ended? \\ false) do
    undone? = Hub.Tools.undo_rotation(name, info)

    cond do
      undone? and ended? ->
        Logger.info(
          "hub: the session that took #{name} closed its connection before the hub's answer " <>
            "reached it; its new secret was withdrawn, and no running session held the name",
          plain: true
        )

      undone? ->
        Logger.warning(
          "hub: the welcome for #{name} did not reach the client (#{why}); its new secret was " <>
            "withdrawn and the name's previous owner (if any) holds it again",
          plain: true
        )

      true ->
        Logger.warning(
          "hub: the welcome for #{name} did not reach the client (#{why}); " <>
            "the name has changed hands since, nothing to undo",
          plain: true
        )
    end
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error(
        "hub: the welcome for #{name} did not reach the client (#{why}) and its new secret " <>
          "could not be withdrawn (#{Exception.message(e)}); attach with --takeover to use the name"
      )
  end

  defp taken_over(%{secret_hash: nil, name: name}) do
    "Another session claimed #{name} after this connection opened. Attach again with its secret."
  end

  defp taken_over(ep) do
    "#{ep.name} was taken over by another session (--takeover); this connection no longer " <>
      "holds the name and its calls stopped. Attach again with the new secret, or take the " <>
      "name back with --takeover."
  end

  defp put_upgrade(map) do
    case Hub.Upgrade.status() do
      nil -> map
      status -> Map.put(map, "upgrade", status)
    end
  end

  # An Amp desktop thread's name (its key names the thread): whether anything listens for it,
  # so the thread's shell can say so when it is nothing (its hub plugin loaded before an
  # upgrade, still listening under the folder's name). Only there: a Claude Code session
  # listens between turns, and has no connection while its shell runs a command.
  defp put_listening(welcome, ep) do
    if Hub.AgentProc.thread(ep.agent_key),
      do: Map.put(welcome, "listening", Hub.Presence.listening_in(ep.name, Hub.Numbers.of(ep))),
      else: welcome
  end

  defp put_if(map, nil, _key, _value), do: map
  defp put_if(map, false, _key, _value), do: map
  defp put_if(map, _, key, value), do: Map.put(map, key, value)

  defp reject(state, reason) do
    write(state.sock, retry_mark(%{"type" => "rejected", "reason" => reason}, reason))
    :gen_tcp.close(state.sock)
    nil
  end

  # The database work a connection does outside a tool's own rescue. A failure there (the
  # database busy past the pool's queue limit) fails this one reply, not the connection and
  # every wait on it.
  # Database errors only: a programming error still crashes the connection.
  defp db_safely(name, fun) do
    fun.()
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub tool #{tool_name(name)} failed: #{Exception.message(e)}")
      {:reply, "hub error handling #{tool_name(name)}" <> @retry, true}
  end

  # An inbox reply holds the dispatch slots of the requests it lists not yet delivered, from
  # before the write until they are marked delivered: the sweep's `undelivered` notice never
  # goes out for a request this reply has just written (`Hub.holding/2`).
  # Dispatch slots last to the write. A numbered reader's separate reservation of each
  # unbound request lasts until the mark, including the wait for confirmation, if any.
  defp send_inbox(state, ref, text, batch, ack) do
    pending = for c <- batch.requests, c.status == "pending", do: c.id
    via = if Map.has_key?(batch, :wait_since), do: listener(state), else: "inbox"

    Hub.holding(pending, fn ->
      cond do
        result(state.sock, ref, text, false) != :ok ->
          # the wake this batch counted (`Hub.Tools`) was not used
          Hub.release_inbox(batch)
          give_back(batch[:wake_counted])
          state

        ack == true ->
          hold_batch(state, ref, batch, taken_how(state, "inbox"), via)

        true ->
          taken_without_ack(batch, taken_how(state, "inbox"), via)
          Hub.release_inbox(batch)
          state
      end
    end)
  end

  # Keep the delivery mark first in line for the database once the client has its reply.
  defp taken_without_ack(batch, how, via) do
    at = DateTime.utc_now()
    taken(batch, how)
    Timeline.batch(batch, via, false, at)
  end

  # The reply reached the client; if marking it taken fails, the requests stay listed and the
  # answers are handed out again (at least once), so only log it.
  defp taken(batch, how) do
    Hub.taken(batch, how)
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub could not mark an inbox reply as taken: #{Exception.message(e)}")
  end

  # last_seen only: a call goes on without it.
  defp touch(name) do
    Hub.touch(name)
  rescue
    e in [DBConnection.ConnectionError, Exqlite.Error] ->
      Logger.error("hub could not record last_seen for #{name}: #{Exception.message(e)}")
  end

  defp result(sock, ref, text, error?, extra \\ %{}) do
    line =
      Map.merge(extra, %{
        "type" => "tool_result",
        "ref" => ref,
        "text" => text,
        "is_error" => error?
      })

    write(sock, if(error?, do: retry_mark(line, text), else: line))
  end

  # A refusal or error that a busy database caused, not the request: the same request may work
  # later. `"retry": true` tells a client (`bin/hub next`) to keep going instead of ending.
  defp retry_mark(line, text) when is_binary(text) do
    if String.ends_with?(text, @retry), do: Map.put(line, "retry", true), else: line
  end

  defp retry_mark(line, _text), do: line

  # A tool's name as the client sent it, for a log line or an error reply: one printable line
  # of at most 64 characters (control, format and separator characters become "?"); a value
  # that is not a string is shown as such, so the line itself cannot raise.
  @doc false
  def tool_name(name) when is_binary(name) do
    name
    |> String.replace_invalid("?")
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "?")
    |> String.slice(0, 64)
  end

  def tool_name(name), do: name |> inspect(limit: 5, printable_limit: 64) |> tool_name()

  # Only a busy database is worth retrying (and marked so); a programming error would fail
  # the same way every time, so `next` should end on it.
  defp retry_if_busy(%DBConnection.ConnectionError{}), do: @retry
  defp retry_if_busy(%Exqlite.Error{}), do: @retry
  defp retry_if_busy(_), do: ""

  # A failed write (closed, or `send_timeout` hit) ends the connection: it leaves Presence,
  # so nothing more is offered to a client that is gone.
  defp write(sock, map), do: write_all(sock, [map])

  # several lines in one write: all out, or the write failed
  defp write_all(sock, maps) do
    with {:error, _} = error <- :gen_tcp.send(sock, Enum.map(maps, &[JSON.encode!(&1), "\n"])) do
      send(self(), :write_failed)
      error
    end
  end
end
