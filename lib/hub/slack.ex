defmodule Hub.Slack do
  @moduledoc false
  use GenServer
  alias Hub.Slack.{Chat, Enrollment, Threads, Transport}

  @restore_delays [25, 50, 100, 200, 400, 800]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def command(%{"terminal" => true, "harness" => "cli", "op" => op} = m) do
    allowed =
      ~w(type terminal harness op) ++
        case op do
          "check" -> ["call_id"]
          "reach" -> ~w(targets binding)
          "test" -> ["ticket"]
          "verify" -> ~w(person channel users callers days bot_token app_token)
          "setup" -> ~w(person channel users callers days bot_token app_token binding secret)
          _ -> []
        end

    if Map.keys(m) -- allowed == [] and
         (not Map.has_key?(m, "call_id") or Hub.call_id?(m["call_id"])) do
      case GenServer.call(__MODULE__, m, 58_000) do
        {:worker, pid, health} ->
          # Monitor the connection worker itself: off, a disconnect or a failed
          # synthetic post must wake the command without replaying its request.
          GenServer.call(
            pid,
            {op, m["call_id"], health, System.monotonic_time(:millisecond)},
            if(op == "test", do: 116_000, else: 55_000)
          )

        result ->
          result
      end
    else
      {:error, :invalid_command}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def command(_), do: {:error, :invalid_command}

  # Doctor is a snapshot, never a network request on the hub's health path.
  def snapshot do
    case :ets.lookup(__MODULE__, :health) do
      [{_, status}] -> status
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @impl true
  def init(opts) do
    :erlang.process_flag(:sensitive, true)
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected])
    dir = Keyword.get_lazy(opts, :dir, fn -> Path.join(Hub.Setup.data_dir(), "slack") end)

    s = %{
      dir: dir,
      transport: Keyword.get(opts, :transport, Transport),
      worker: nil,
      config: nil,
      delay: 1000,
      timer: nil,
      health: nil,
      ticket: nil
    }

    s = if Enrollment.present?(dir), do: restore(s, @restore_delays), else: s
    {:ok, s}
  end

  @impl true
  def format_status(status), do: Map.new(status, fn {key, _} -> {key, :redacted} end)

  defp restore(s, delays) do
    case safe(fn -> Enrollment.restore(s.dir, s.transport) end) do
      {:ok, grant, config} ->
        enable(s, grant, config, true)

      # A supervisor restart can beat the old worker's SQLite lock release.
      # Recheck the whole enrollment each time. Off cancels the timer.
      {:error, :store_busy} when delays != [] ->
        [delay | rest] = delays
        timer = :erlang.start_timer(delay, self(), {:restore, rest})

        health(%{s | timer: timer}, %{
          status: "connecting",
          connected: false,
          reason: "store_busy"
        })

      {:error, why} ->
        health(s, %{status: "paused", connected: false, reason: code(why)})
    end
  end

  defp enable(s, grant, config, gap) do
    :ets.new(Hub.PersonBridge, [:named_table, :protected])
    :ets.insert(Hub.PersonBridge, [{grant.person, grant}, {:grant, grant}])
    s = %{s | config: Map.put(config, :expires, grant.expires)}

    start_worker(
      health(s, %{status: "connecting", connected: false, last_event: "none", possible_gap: gap})
    )
  end

  defp health(s, status) do
    if status,
      do: :ets.insert(__MODULE__, {:health, status}),
      else: :ets.delete(__MODULE__, :health)

    %{s | health: status}
  end

  defp start_worker(s) do
    owner = self()
    config = s.config

    worker =
      spawn_link(fn ->
        :erlang.process_flag(:sensitive, true)

        case safe(fn -> run(owner, config) end) do
          {:error, {:preflight, why}} -> exit({:stopped, why})
          {:error, why} -> exit({:stopped, why})
        end
      end)

    %{s | worker: worker, timer: nil}
  end

  defp stop_worker(s) do
    if s.timer, do: Process.cancel_timer(s.timer)

    if s.worker do
      ref = Process.monitor(s.worker)
      Process.exit(s.worker, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end

    if s.config, do: :ets.delete(Hub.PersonBridge)
    %{s | worker: nil, config: nil, timer: nil, delay: 1000, ticket: nil}
  end

  @impl true
  def handle_call(%{"op" => "off"}, _, s) do
    s = stop_worker(s)

    case safe(fn -> Enrollment.revoke(s.dir) end) do
      :ok ->
        {:reply, {:ok, %{status: "off"}}, health(s, nil)}

      {:error, _} ->
        {:reply, {:error, :files},
         health(s, %{status: "paused", connected: false, reason: "files"})}
    end
  end

  def handle_call(%{"op" => op} = m, _, s) when op in ["verify", "setup"] do
    result =
      safe(fn ->
        if s.config || Enrollment.present?(s.dir), do: throw({:stop, :already_enrolled})
        {route, binding} = Chat.verify(m, s.transport)

        cond do
          op == "verify" ->
            {:ok,
             Map.take(route, [:team, :channel, :members, :app, :bot])
             |> Map.put(:binding, binding)}

          binding != m["binding"] ->
            {:error, :changed}

          true ->
            Enrollment.create(s.dir, m, route, s.transport)
        end
      end)

    case result do
      {:ok, grant, config} ->
        ticket = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

        {:reply, {:ok, %{status: "enabled", ticket: ticket}},
         enable(%{s | ticket: ticket}, grant, config, false)}

      {:error, why} ->
        {:reply, {:error, code(why)}, s}

      reply ->
        {:reply, reply, s}
    end
  end

  def handle_call(%{"op" => "reach"} = m, _, %{config: config} = s)
      when not is_nil(config) do
    binding = Threads.binding(config.token, config.route)

    result =
      case m do
        %{"binding" => ^binding, "targets" => targets} ->
          safe(fn -> Hub.PersonBridge.set_reach(targets) end)

        %{"targets" => _} ->
          {:error, :changed}

        _ ->
          {:ok,
           Map.put(Map.take(config.route, [:team, :channel, :users, :members]), :binding, binding)}
      end

    {:reply, result, s}
  end

  def handle_call(%{"op" => "check"}, _, %{worker: nil} = s) do
    status = s.health || %{status: "off", connected: false}
    {:reply, {:ok, Map.put(status, :reach, Hub.PersonBridge.reach() != nil)}, s}
  end

  def handle_call(%{"op" => "test", "ticket" => ticket}, _, %{worker: worker, ticket: ticket} = s)
      when is_pid(worker) and is_binary(ticket) do
    {:reply, {:worker, worker, s.health}, %{s | ticket: nil}}
  end

  def handle_call(%{"op" => "check"}, _, %{worker: worker} = s) when is_pid(worker) do
    {:reply, {:worker, worker, s.health}, s}
  end

  def handle_call(_, _, s), do: {:reply, {:error, :unavailable}, s}

  @impl true
  def handle_info({:health, pid, fields}, %{worker: pid} = s) do
    status = Map.merge(s.health, fields)
    status = if fields[:status] == "online", do: Map.delete(status, :reason), else: status
    s = if status.connected, do: %{s | delay: 1000}, else: s
    {:noreply, health(s, status)}
  end

  def handle_info({:EXIT, pid, exit_reason}, %{worker: pid} = s) do
    why =
      case exit_reason do
        {:stopped, why} -> why
        _ -> :disconnected
      end

    s = %{s | worker: nil}

    status =
      Map.merge(s.health, %{
        connected: false,
        status: "paused",
        possible_gap: true,
        reason: code(why)
      })

    s = health(s, Map.drop(status, [:membership, :private, :unshared, :reactions]))

    if why in [:expired, :grant, :store, :history_changed, :delivery_unknown] do
      {:noreply, stop_worker(s)}
    else
      delay =
        case why do
          {:rate_limit, seconds} -> seconds * 1000
          _ -> s.delay
        end

      timer = :erlang.start_timer(delay, self(), :reconnect)
      {:noreply, %{s | timer: timer, delay: min(delay * 2, 60_000)}}
    end
  end

  def handle_info({:timeout, timer, :reconnect}, %{timer: timer} = s) do
    if expired?(s.config), do: {:noreply, stop_worker(s)}, else: {:noreply, start_worker(s)}
  end

  def handle_info({:timeout, timer, {:restore, delays}}, %{timer: timer} = s)
      when is_reference(timer) do
    {:noreply, restore(%{s | timer: nil}, delays)}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s), do: stop_worker(s)

  defp code({:rate_limit, _}), do: "rate_limit"
  defp code(why) when is_atom(why), do: Atom.to_string(why)
  defp code(_), do: "unavailable"

  defp safe(fun) do
    fun.()
  catch
    :throw, {:stop, why} -> {:error, why}
    _, _ -> {:error, :unavailable}
  end

  defp expired?(s), do: s.expires != nil and System.system_time(:millisecond) >= s.expires

  # One serial writer per enrollment. The owner can always revoke it, including
  # while a remote read is stalled. An interrupted send leaves its intent on disk.
  defp run(owner, config) do
    if expired?(config), do: throw({:stop, :expired})
    flags = Chat.audience!(config)
    {socket, app} = Chat.connect(config)
    if app != config.route.app, do: throw({:stop, :app_mismatch})
    s = Map.merge(config, %{socket: socket, events: [], owner_pid: owner, test: nil})
    gap = sync(Map.put(s, :reconnect, true), [])
    s = Map.put(s, :possible_gap, gap)

    report(
      s,
      Map.merge(flags, %{
        status: "online",
        connected: true,
        possible_gap: gap,
        formatting: Chat.formatting()
      })
    )

    Process.send_after(self(), :refresh, 60_000)
    Process.send_after(self(), :tick, 2_000)
    loop(s)
  end

  defp sync(s, events) do
    case Threads.run(%{s | events: events}) do
      :ok -> :ok
      {:ok, gap} -> gap
      {:error, why} -> throw({:stop, why})
    end
  end

  defp report(s, fields), do: send(s.owner_pid, {:health, self(), fields})

  defp loop(%{socket: socket} = s) do
    if expired?(s), do: throw({:stop, :expired})

    receive do
      :tick ->
        sync(s, [])
        Process.send_after(self(), :tick, 2_000)
        loop(s)

      :refresh ->
        report(s, Chat.audience!(s))
        Process.send_after(self(), :refresh, 60_000)
        loop(s)

      {:slack, ^socket, {:error, reason}} ->
        throw({:stop, reason})

      {:slack, ^socket, {:event, envelope}} ->
        report(s, %{last_event: System.system_time(:second)})
        loop(event(s, envelope))

      {:"$gen_call", from, {"check", id, snapshot, _}} ->
        result =
          safe(fn ->
            flags = Map.put(Chat.audience(s), :formatting, Chat.formatting())
            report(s, flags)

            details =
              if id && flags.private && flags.unshared && flags.membership,
                do: Chat.check(s, id),
                else: %{}

            case details do
              {:error, why} ->
                {:error, code(why)}

              _ ->
                {:ok,
                 snapshot
                 |> Map.delete(:reason)
                 |> Map.put(:reach, Hub.PersonBridge.reach() != nil)
                 |> Map.put(:possible_gap, s.possible_gap)
                 |> Map.merge(flags)
                 |> Map.merge(details)
                 |> Map.merge(%{connected: Process.alive?(socket), status: "online"})}
            end
          end)

        GenServer.reply(from, result)
        loop(s)

      {:"$gen_call", from, {"test", _, _, started}} ->
        remaining = 110_000 - (System.monotonic_time(:millisecond) - started)

        if s.test || remaining < 15_000 do
          GenServer.reply(from, {:error, :busy})
          loop(s)
        else
          timer = :erlang.start_timer(remaining, self(), :test)
          Chat.audience!(s)
          key = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

          root =
            Chat.request(
              s,
              {:post, key, nil,
               "Hub connection test. Reply in this thread with a short test message. No agent will receive it."}
            )

          loop(%{s | test: {timer, root, from}})
        end

      {:timeout, timer, :test} ->
        case s.test do
          {^timer, _, from} ->
            GenServer.reply(from, {:ok, %{status: "timed_out"}})
            loop(%{s | test: nil})

          _ ->
            loop(s)
        end
    end
  end

  defp event(s, envelope) do
    case {Threads.reply(s.route, envelope), s.test} do
      {nil, _} ->
        Chat.request(s, {:ack, envelope["envelope_id"]})
        s

      {{root, _, _, _}, {timer, root, from}} ->
        Chat.audience!(s)
        Chat.request(s, {:ack, envelope["envelope_id"]})
        Process.cancel_timer(timer)
        GenServer.reply(from, {:ok, %{status: "reply_seen"}})
        %{s | test: nil}

      _ ->
        sync(s, [envelope])
        s
    end
  end
end
