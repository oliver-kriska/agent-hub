defmodule Hub.Test.Helpers do
  @moduledoc false
  # A raw hub socket client, as `priv/hub/hub.exs` speaks it.

  @doc """
  The client script for a test to run (`elixir CLIENT args`): a stub on the script's modules,
  compiled once per run by test_helper.exs. It runs as `elixir priv/hub/hub.exs args` does.
  """
  def client, do: Path.join([Application.fetch_env!(:hub, :test_root), "client", "hub.exs"])

  @doc """
  The checkout's own bin/hub, copied below `tmp` with `client/0` as its script (a launcher starts
  the one it finds beside itself): for a test of what the launcher gives the client.
  """
  def launcher(tmp) do
    hub = Path.join(tmp, "checkout/bin/hub")
    script = Path.join(tmp, "checkout/priv/hub/hub.exs")
    Enum.each([hub, script], &File.mkdir_p!(Path.dirname(&1)))
    File.cp!(Path.expand("../../bin/hub", __DIR__), hub)
    File.cp!(client(), script)
    hub
  end

  # The client refuses to attach in a shared directory such as Linux's /tmp.
  def stand_in_path do
    root = Application.fetch_env!(:hub, :test_root)
    path = Path.join(root, "stand-in-#{System.unique_integer([:positive])}.sock")
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end

  @doc """
  Compiles the client `script` (priv/hub/hub.exs and the part files it lists) into this VM, as
  the release does (rel/hub_client_compile.exs), for a test that calls its functions: once a
  VM, one test module at a time. Raises on a warning, an error or a missing part.
  """
  def compile_client!(script) do
    :global.trans({__MODULE__, self()}, fn ->
      unless Code.ensure_loaded?(HubCli) do
        case apply(client_compile(), :compile, [script]) do
          {:ok, _} -> :ok
          {:error, why} -> raise why
        end
      end

      :ok
    end)
  end

  @doc """
  The client's whole text, for a test that looks for a line in it: priv/hub/hub.exs and then
  the part files it lists, in their order.
  """
  def client_source do
    script = Path.expand("../../priv/hub/hub.exs", __DIR__)
    source = File.read!(script)
    parts = apply(client_compile(), :parts, [source])
    Enum.join([source | Enum.map(parts, &File.read!(Path.join(Path.dirname(script), &1)))], "\n")
  end

  # rel/hub_client_compile.exs, loaded once a VM
  defp client_compile do
    unless Code.ensure_loaded?(HubClientCompile),
      do: Code.require_file(Path.expand("../../rel/hub_client_compile.exs", __DIR__))

    HubClientCompile
  end

  @doc """
  Close every hub socket connection, wait until none is present, then wait for the hub's
  async tasks (dispatches) to finish. A connection is stopped between messages, never
  killed mid-query: a kill drops the shared sandbox connection under whoever waits on it.
  Must run before the sandbox owner stops (`Hub.DataCase` does it for every sync test).
  """
  def stop_connections do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Hub.ConnSup) do
      try do
        GenServer.stop(pid, :normal, 5_000)
      catch
        :exit, _ -> :ok
      end
    end

    eventually(fn -> Registry.select(Hub.Presence, [{{:_, :_, :_}, [], [true]}]) == [] end)
    await_dispatches()

    # what sessions' waits were (`Hub.Presence.listened/2`): a name another test waited with
    # would read as one in a turn
    # the waits, not the hub's start (`Hub.Presence.listened_since/0`)
    if :ets.whereis(Hub.Listened) != :undefined,
      do: :ets.match_delete(Hub.Listened, {{:_, :_}, :_, :_, :_, :_})

    if :ets.whereis(Hub.StatusReads) != :undefined, do: :ets.delete_all_objects(Hub.StatusReads)
  end

  @doc "Wait for dispatches and then the history writes they queued before counting ledger rows."
  def await_dispatches do
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end, 250)
    eventually(fn -> Hub.Timeline.stats().pending == 0 end, 250)
  end

  @doc """
  Run `fun` as a mix task would: without the hub's task supervisor (`Hub.TaskSup`), which
  is started again afterwards (and on exit, should the test process die inside `fun`).
  Stops the hub's connections and waits for its async tasks first, so none is killed
  mid-query.
  """
  def without_task_sup(fun) do
    stop_connections()
    ExUnit.Callbacks.on_exit(fn -> Supervisor.restart_child(Hub.Supervisor, Hub.TaskSup) end)
    :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.TaskSup)

    try do
      nil = Process.whereis(Hub.TaskSup)
      fun.()
    after
      {:ok, _} = Supervisor.restart_child(Hub.Supervisor, Hub.TaskSup)
    end
  end

  @doc """
  Attach as `name` and return the socket (or `{:rejected, reply}`). The name's secret from an
  earlier attach in this test process is sent along (`secret:` overrides it, `nil` sends none),
  and a new one from `welcome` is remembered.
  """
  def attach(name, opts \\ []) do
    case attach_welcome(name, opts) do
      {sock, %{"type" => "welcome"}} -> sock
      {_sock, other} -> {:rejected, other}
    end
  end

  @doc "Like `attach/2`, but returns `{socket, the hub's reply}`."
  def attach_welcome(name, opts \\ []) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false,
        buffer: 16_777_216
      ])

    send_line(
      sock,
      %{
        "type" => "attach",
        "name" => name,
        "harness" => Keyword.get(opts, :harness, "test"),
        "terminal" => Keyword.get(opts, :terminal),
        "push" => Keyword.get(opts, :push, false),
        "register" => Keyword.get(opts, :register, true),
        "secret" => Keyword.get(opts, :secret, secret(name)),
        "takeover" => Keyword.get(opts, :takeover, false),
        "push_kinds" => Keyword.get(opts, :push_kinds),
        "ack" => Keyword.get(opts, :ack),
        "folder" => Keyword.get(opts, :folder),
        "description" => Keyword.get(opts, :description),
        "project" => Keyword.get(opts, :project),
        # a session number (`Hub.Numbers`), where it came from, and its agent process
        "session" => Keyword.get(opts, :session),
        "session_from" => Keyword.get(opts, :session_from),
        "session_agent" => Keyword.get(opts, :session_agent),
        # an Antigravity child's root conversation (`Hub.Numbers.child_of?/2`)
        "session_root" => Keyword.get(opts, :session_root),
        # an Antigravity MCP server's own connection, holding the name for its process
        "holder" => Keyword.get(opts, :holder),
        # an Antigravity MCP server started with `--listen`: it lists the tool `listen`
        "listen" => Keyword.get(opts, :listen),
        # an MCP server under Codex's shared app server (`Hub.Presence.shared/1`)
        "shared" => Keyword.get(opts, :shared),
        # what a connection is ("mcp", "listener") and its client build (`Hub.Presence.clients/1`)
        "role" => Keyword.get(opts, :role),
        "client" => Keyword.get(opts, :client),
        # the Rex pane's block (REX_BLOCK) a session's own MCP server sends (`HubBlock`)
        "block" => Keyword.get(opts, :block),
        # the agent a name the hub chooses is for (sent with no name)
        "agent" => Keyword.get(opts, :agent)
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)
    )

    reply = recv(sock)
    if is_map(reply) and reply["secret"], do: Process.put({:hub_secret, name}, reply["secret"])
    {sock, reply}
  end

  @doc "The secret this test process holds for `name`, if any."
  def secret(name), do: Process.get({:hub_secret, name})

  def tool(sock, name, args, ref \\ nil) do
    ref = ref || "r#{System.unique_integer([:positive])}"
    send_line(sock, %{"type" => "tool", "ref" => ref, "name" => name, "args" => args})
    ref
  end

  @doc "Call a tool and wait for its result (skipping pushed events)."
  def call_tool(sock, name, args, timeout \\ 5_000) do
    ref = tool(sock, name, args)
    await_result(sock, ref, timeout)
  end

  def await_result(sock, ref, timeout \\ 5_000) do
    case recv(sock, timeout) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> {r["text"], r["is_error"]}
      %{"type" => "event"} -> await_result(sock, ref, timeout)
      %{"type" => "accepted", "ref" => ^ref} -> await_result(sock, ref, timeout)
      other -> {:unexpected, other}
    end
  end

  @doc """
  Returns once the hub is done with what it was last sent on `sock`. It writes an `inbox` reply
  first and marks what it handed over after that, and a wait it starts has no reply at all; it
  takes the next line only then. So a test that reads the database after a reply, or offers
  something to a wait it just sent, asks for one more reply first. Not beside a wait on the same
  `sock` that may end meanwhile (its result would come first); an event pushed meanwhile is
  skipped, as `call_tool/4` does.
  """
  def caught_up(sock, timeout \\ 5_000) do
    {_, false} = call_tool(sock, "whoami", %{}, timeout)
    :ok
  end

  def await_event(sock, timeout \\ 5_000) do
    case recv(sock, timeout) do
      %{"type" => "event"} = e -> e
      other -> {:unexpected, other}
    end
  end

  def send_line(sock, value), do: :gen_tcp.send(sock, [JSON.encode!(value), "\n"])

  def recv(sock, timeout \\ 5_000) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, line} -> JSON.decode!(line)
      {:error, reason} -> {:error, reason}
    end
  end

  # Forks, leaves the parent (which exits at once, so the rest is launchd's child), starts a
  # session, then runs the command in it and writes its pid, the group and the exit status
  @detach ~S"""
  use POSIX ();
  my $dir = shift;
  my $prog = shift;
  defined(my $g = fork()) or die "fork: $!";
  exit 0 if $g;
  POSIX::setsid();
  defined(my $c = fork()) or die "fork: $!";
  if (!$c) { exec { $prog } @ARGV or die "exec $prog: $!" }
  sub put { my ($f, $v) = @_; open(my $h, '>', "$dir/$f.tmp") or die; print $h $v; close $h; rename("$dir/$f.tmp", "$dir/$f") }
  put("pid", "$c $$");
  waitpid($c, 0);
  my $s = ($? & 127) ? 128 + ($? & 127) : $? >> 8;
  $SIG{TERM} = 'IGNORE';
  kill('TERM', -$$);
  put("status", $s);
  exit $s;
  """

  @doc """
  A port to `argv` run apart from this test's own processes: its parent is launchd (pid 1),
  as the wait-hook tests start their sessions. The hub's name rules read the processes
  above a client, and the agent running `mix test` (a Claude Code session, say) would be one
  of them: a fake harness started under it is an agent inside another. stdin and the output
  stay the port's. Gives `{pid, port}`, pid the command's; `detached_status/1` gives its exit
  status once the port has closed (the port's own is the forking parent's, 0). `opts` are
  `:cd`, `:env` (`{name, value | nil}`), `:line` (the port's line length, else bytes) and
  `:arg0` (the command's first word as ps shows it, else `exe`); what is left of its process group is ended when it exits, or at test exit.
  """
  def detached_port([exe | args], opts) do
    # this VM's pid too: several `mix test` runs (worktrees) share the temp directory
    dir =
      Path.join(
        System.tmp_dir!(),
        "hub-detach-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(dir)
    # registered first: a command that never writes its pid still has its directory removed.
    # The group is signalled only while it is known to be this one's: its leader ends what is
    # left of it before it writes the status, and lives until then, so the id is not reused.
    ExUnit.Callbacks.on_exit(fn ->
      with false <- File.exists?(Path.join(dir, "status")),
           [_pid, group] when group > 1 <- read_pids(dir),
           do: System.cmd("/bin/kill", ["-TERM", "--", "-#{group}"], stderr_to_stdout: true)

      # not rm_rf!: the leader may write its status while this removes the folder
      File.rm_rf(dir)
    end)

    port =
      Port.open(
        {:spawn_executable, System.find_executable("perl")},
        [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-e", @detach, dir, exe, Keyword.get(opts, :arg0, exe) | args],
          cd: Keyword.fetch!(opts, :cd),
          env:
            Enum.map(opts[:env] || [], fn {k, v} ->
              {~c"#{k}", if(v, do: ~c"#{v}", else: false)}
            end)
        ] ++ if(opts[:line], do: [{:line, opts[:line]}], else: [])
      )

    Process.put({:detached, port}, dir)
    [pid, _group] = await_child(fn -> read_pids(dir) end)
    {pid, port}
  end

  defp read_pids(dir) do
    case File.read(Path.join(dir, "pid")) do
      {:ok, text} -> text |> String.split() |> Enum.map(&String.to_integer/1)
      _ -> nil
    end
  end

  @doc """
  The exit status of a `detached_port/2` command, read once its port has closed; for another
  port, `status` (its own).
  """
  def detached_status(port, status \\ nil) do
    if dir = Process.get({:detached, port}) do
      file = Path.join(dir, "status")
      await_child(fn -> File.exists?(file) end)
      file |> File.read!() |> String.to_integer()
    else
      status
    end
  end

  # Waits on a child BEAM (`elixir priv/hub/hub.exs …`, a `hub`/`hook` started in a task, an MCP
  # server on a port). Before test_helper compiled hub.exs once per run, we measured
  # (2026-11-24, 14 cores) from a child's start to its first line, and to its connection caught up
  # in the hub: 1.4-1.5 s alone and beside a whole suite (load 3-5), 8-32 s at load 47-124; the
  # gate at load 25-70 also ran out 15-30 s waits. `eventually`'s default (about 2 s) and a
  # few seconds are below what a loaded run takes.
  #
  # child_wait_ms/0: a child doing what it does at once (starting, printing, connecting,
  # writing a file), where nothing slower would also satisfy the wait. A wider wait only
  # makes a real miss slower; a test that waits more than once needs a timeout past ExUnit's
  # 60 s.
  #
  # attach_wait_ms/0: an MCP server already up (it answered `initialize`) attaching, or attaching
  # again 2 s after a lost connection. After a refused attach it tries again only in 30 s, so
  # this stays well below that and still tells the two apart. A server just started waits with
  # child_wait_ms/0. It counts tries, like `eventually`: a slow check stretches it.
  #
  # Not here, on purpose:
  # - Waits that expect nothing, or bound a time from above (a `Process.sleep` then
  #   `Task.yield(task, 0)`, an elapsed `<` bound, a retry that must come in 2 s and not 30 s,
  #   a hung `codex queue` that must be killed before it ends by itself): widening them would
  #   weaken them.
  # - In-VM dispatch, registry and database waits that don't depend on a child process.
  @child_wait_ms 60_000
  @attach_wait_ms 20_000

  def child_wait_ms, do: @child_wait_ms
  def attach_wait_ms, do: @attach_wait_ms

  @doc "`eventually`, for something a child BEAM does (see `child_wait_ms/0`)."
  def await_child(fun), do: eventually(fun, div(@child_wait_ms, 20))

  @doc "`eventually`, for an MCP server attaching or attaching again (see `attach_wait_ms/0`)."
  def await_attach(fun), do: eventually(fun, div(@attach_wait_ms, 20))

  @doc "Wait until `fun` returns truthy (async dispatch in tests)."
  def eventually(fun, tries \\ 100) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ when tries > 0 ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      other ->
        raise "condition not met: #{inspect(other)}"
    end
  end
end
