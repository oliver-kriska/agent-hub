defmodule Hub.Timeline do
  @moduledoc "The local delivery history of one call, without any of its text."
  # Losing diagnostics until the next start is preferable to spending the hub's restarts.
  use GenServer, restart: :temporary
  import Ecto.Query
  require Logger

  # Only this process writes diagnostics, so they can occupy one pool connection at most.
  # Reserve rows before sending: a limit inside handle_cast wouldn't bound the mailbox.
  @limit 256
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :public])
    :ets.insert(__MODULE__, {:rows, 0, 0})
    {:ok, nil}
  end

  @doc "Diagnostic rows pending (including the current write) and dropped since writer start."
  def stats do
    [{:rows, pending, dropped}] = :ets.lookup(__MODULE__, :rows)
    %{pending: pending, dropped: dropped}
  end

  def diagnostic_kinds, do: ~w(offered acknowledged unconfirmed retry session_process)

  # A socket write isn't necessarily a delivery. Never put a database wait between
  # the write and the client's ack (or between that ack and the dispatcher's reply).
  # Stamp here, before handing the small, text-free rows to the writer. The socket ref
  # belongs to the client and may be reused, so give each offer its own local id.
  def offered(%{"kind" => item, "call_id" => id} = meta, via, ack) do
    with id when is_integer(id) <- number(id) do
      info =
        if item == "note",
          do: %{item: item, note_id: number(meta["note_id"])},
          else: %{item: item}

      offers([{id, info}], via, ack, DateTime.utc_now())
    else
      _ -> []
    end
  end

  def offered(_, _, _), do: []

  defp number(id) when is_binary(id) do
    with {n, ""} <- Integer.parse(id), true <- Hub.call_id?(n), do: n, else: (_ -> nil)
  end

  defp number(_), do: nil

  def batch(batch, via, ack, at \\ DateTime.utc_now()) do
    # An inbox also repeats open requests. Only new mail is an offer.
    notes = Enum.reject(batch[:notes] || [], & &1.shown) |> Enum.group_by(& &1.call_id, & &1.id)

    requests =
      for c <- batch.requests, c.status == "pending" or Map.has_key?(notes, c.id) do
        item = if c.status == "pending", do: "request", else: "note"
        {c.id, if(notes[c.id], do: %{item: item, note_ids: notes[c.id]}, else: %{item: item})}
      end

    other =
      for {key, item} <- [
            answers: "answer",
            cancelled: "cancelled",
            undelivered: "undelivered",
            lines: "line",
            held: "held",
            not_running: "not_running"
          ],
          c <- Map.get(batch, key, []),
          do: {c.id, %{item: item}}

    offers(requests ++ other, via, ack, at)
  end

  defp offers(items, via, ack, at) do
    rows =
      for {id, item} <- items do
        offer = Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)
        {id, "offered", Map.merge(item, %{offer: offer, via: via, ack: ack})}
      end

    record(rows, at)
    for {id, _, meta} <- rows, do: {id, meta.offer}
  end

  def finish(offers, result, shown \\ nil, at \\ DateTime.utc_now()) do
    record(
      for {id, offer} <- offers do
        case if(is_list(shown) and id not in shown, do: "not_shown", else: result) do
          :ack -> {id, "acknowledged", %{offer: offer}}
          :joined -> {id, "acknowledged", %{offer: offer, joined: true}}
          reason -> {id, "unconfirmed", %{offer: offer, reason: reason}}
        end
      end,
      at
    )
  end

  defp record(rows, at \\ DateTime.utc_now())
  defp record([], _at), do: :ok

  defp record(rows, at) do
    case :ets.whereis(__MODULE__) do
      :undefined ->
        # A standalone mix task has no hub tree or socket deadline.
        if Application.get_env(:hub, :role) == :cli, do: insert(rows, at)

      table ->
        enqueue(table, rows, at)
    end
  end

  defp enqueue(table, rows, at) do
    n = length(rows)
    # Use this table's owner, never a replacement writer with a fresh counter.
    pid = :ets.info(table, :owner)

    if :ets.update_counter(table, :rows, {2, n}) <= @limit do
      GenServer.cast(pid, {rows, at})
    else
      :ets.update_counter(table, :rows, [{2, -n}, {3, n}])
    end
  rescue
    # The writer exited between lookup and reservation. Delivery still goes ahead.
    ArgumentError -> :ok
  end

  @impl true
  def handle_cast({rows, at}, state) do
    n = length(rows)
    dropped = if insert(rows, at) == :error, do: n, else: 0
    :ets.update_counter(__MODULE__, :rows, [{2, -n}, {3, dropped}])
    {:noreply, state}
  end

  defp insert(rows, at) do
    entries =
      for {id, kind, meta} <- rows do
        %{
          call_id: id,
          kind: kind,
          sender_kind: "hub",
          sender_principal: "dispatch",
          sender_via: Hub.host(),
          meta: meta,
          inserted_at: at
        }
      end

    Hub.repo().insert_all(Hub.Event, entries)
    :ok
  rescue
    # No failure in this optional write should stop delivery, even in a standalone mix task.
    e -> write_failed(e.__struct__)
  catch
    kind, _ -> write_failed(kind)
  end

  # Once a minute per writer (or standalone task). An error message can contain row values.
  defp write_failed(kind) do
    now = System.monotonic_time(:second)
    last = Process.get({__MODULE__, :warned_at})

    if is_nil(last) or now - last >= 60 do
      Process.put({__MODULE__, :warned_at}, now)
      Logger.warning("hub: could not record delivery history: #{inspect(kind)}")
    end

    :error
  end

  # Only the dispatcher knows which retries were scheduled. Never copy last_error:
  # even a transport error can include the input or the other side's answer.
  def retry(id, item, delay, reason) do
    record([{id, "retry", %{item: item, reason: reason, delay_s: delay}}])
  end

  # The allowlist is also the boundary for imported ledgers. Never return a raw
  # event, arbitrary metadata, a session id, or the number of a related call.
  @steps ~w(delivered answered cancelled answer_delivered answer_dropped answer_refused
            answer_undeliverable answer_not_taken not_delivered held held_shown resumed progress
            wake_capped not_running not_running_shown undelivered undelivered_again undelivered_last
            undelivered_shown undelivered_again_shown undelivered_last_shown
            cancel_shown line_shown line_dropped reminded amp_thread_busy codex_thread_busy amp_turn_failed
            codex_turn_failed amp_turn_orphaned codex_turn_orphaned answer_turn_failed)

  def read(call) do
    events =
      Hub.repo().all(
        from e in Hub.Event,
          where: e.call_id == ^call.id,
          order_by: [e.inserted_at, e.id],
          select: {e.id, e.kind, e.inserted_at, e.meta}
      )

    steps =
      for {id, kind, at, meta} <- events,
          step = step(kind, id, meta || %{}, call),
          do: Map.put(step, :at, at)

    if Enum.any?(events, fn {_, k, _, m} -> k in ["request", "line"] and m["timeline"] == true end),
       do: steps,
       else: [%{kind: "earlier_steps_not_recorded"} | steps]
  end

  defp step(kind, _, _, _) when kind in ~w(request line), do: %{kind: "queued"}
  defp step("note", id, _, _), do: %{kind: "note", note_id: id}
  defp step("expired", _, _, _), do: %{kind: "expired", reason: "deadline"}

  defp step("failed", _, _, call) do
    reason =
      cond do
        call.answer_from == "hub" -> "not_delivered"
        call.to_kind == "peer" -> "peer_failed"
        call.to_kind in ["amp_thread", "codex_thread"] -> "turn_failed"
        true -> "callee_failed"
      end

    %{kind: "failed", reason: reason}
  end

  defp step(kind, _, m, _) when kind in ~w(offered acknowledged unconfirmed retry note_shown) do
    Map.filter(m, fn
      {"item", v} ->
        v in ~w(request note answer held line cancelled undelivered not_running)

      {"with", v} ->
        v in ~w(request note inbox)

      {"via", v} ->
        v in ~w(push listener hook inbox)

      {"offer", v} ->
        is_binary(v) and Regex.match?(~r/\A[A-Za-z0-9_-]{8}\z/, v)

      {k, v} when k in ~w(ack joined) ->
        is_boolean(v)

      {k, v} when k in ~w(note_id delay_s) ->
        is_integer(v)

      {"note_ids", v} ->
        is_list(v) and Enum.all?(v, &is_integer/1)

      {"reason", v} ->
        v in ~w(closed timeout refused not_shown held_by_wait no_listener not_taken peer_unavailable dispatch_error turn_failed)

      _ ->
        false
    end)
    |> Map.put(:kind, kind)
  end

  defp step(kind, _, %{"hook" => true}, _) when kind in ~w(delivered answer_delivered),
    do: %{kind: kind, via: "hook"}

  defp step(kind, _, m, _) when kind in @steps do
    case m["how"] do
      how when how in ~w(push inbox) -> %{kind: kind, via: how}
      "waiting" -> %{kind: kind, via: "listener"}
      _ -> %{kind: kind}
    end
  end

  defp step(_, _, _, _), do: nil
end
