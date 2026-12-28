defmodule Hub.Tail do
  @moduledoc """
  `hub tail`: the ledger (`hub_events`) read in event-id order, for a person reading along.

  A tail is not an endpoint. Its connection (`{"type":"tail",…}` as the first line,
  `Hub.Conn`) takes no name, is not in `Hub.Presence` or `agents`, marks nothing delivered
  and writes nothing, not even an event of its own: everything here only reads.

  Trust: like every other command on the socket (0600), a tail is open to this OS user only,
  and to anything running as that user, which can read the database file and the names'
  secrets too. It needs no name's secret: it shows every call, as the ledger does.

  The event id is the cursor. SQLite has one writer at a time and a transaction holds it from
  its first write to its commit, so ids become visible in order: reading `id > cursor` again
  later misses nothing and repeats nothing. A client that lost the hub (a restart, an upgrade)
  asks again with `after` set to the last id it printed.

  Each event goes out as one map (`row/2`); fields are only ever added. `channel` is a channel
  post's channel (kind `posted`, `Hub.post/2`), nil for other events; `call_id` is nil for an
  event of no call (an endpoint registered, a call refused, a post).
  """
  import Ecto.Query

  alias Hub.{Call, Event}

  @doc "Events per read; a tail that is behind reads again at once."
  def page_size, do: 200

  @doc "The most scrollback a tail can ask for."
  def max_lines, do: 5_000

  @doc """
  The tail's filter from its first line: `name` (calls to or from it, and its posts), `call`
  (one call) and `channel` (one channel's events, `#` optional). `{:ok, filter}` or
  `{:error, reason}`.
  """
  def filter(msg) do
    with {:ok, name} <- opt_string(msg["name"], "name"),
         {:ok, call} <- opt_int(msg["call"], "call"),
         {:ok, channel} <- opt_channel(msg["channel"]) do
      {:ok, %{name: name, call: call, channel: channel}}
    end
  end

  @doc "The highest event id now (0 for an empty ledger)."
  def last_id, do: Hub.repo().one(from e in Event, select: max(e.id)) || 0

  @doc "Up to a page of events after `cursor`, up to `hi`, that pass `filter`, oldest first."
  def after_id(filter, cursor, hi) do
    filter
    |> query()
    |> where([e], e.id > ^cursor and e.id <= ^hi)
    |> order_by([e], asc: e.id)
    |> limit(^page_size())
    |> rows()
  end

  @doc """
  Where a scrollback of the last `n` events (up to `hi`) that pass `filter` starts: the id
  just before the first of them, as a cursor. Only ids are read; the events themselves then
  come through `after_id/3` a page at a time, so a long scrollback never sits in memory.
  """
  def scrollback_cursor(_filter, n, hi) when n <= 0, do: hi

  def scrollback_cursor(filter, n, hi) do
    ids =
      filter
      |> query()
      |> where([e], e.id <= ^hi)
      |> order_by([e], desc: e.id)
      |> limit(^min(n, max_lines()))
      |> select([e], e.id)

    case Hub.repo().one(from(i in subquery(ids), select: min(i.id))) do
      nil -> hi
      first -> first - 1
    end
  end

  defp query(%{name: name, call: call} = filter) do
    from(e in Event, as: :event, left_join: c in Call, on: c.id == e.call_id, as: :call)
    |> where([e], e.kind not in ^Hub.Timeline.diagnostic_kinds())
    |> by_call(call)
    |> by_name(name)
    |> by_channel(filter[:channel])
  end

  defp by_call(q, nil), do: q
  defp by_call(q, id), do: where(q, [e], e.call_id == ^id)

  defp by_name(q, nil), do: q

  defp by_name(q, name),
    do:
      where(
        q,
        [event: e, call: c],
        c.from_name == ^name or c.to_name == ^name or
          (is_nil(e.call_id) and e.kind == "posted" and e.sender_principal == ^name)
      )

  defp by_channel(q, nil), do: q
  defp by_channel(q, channel), do: where(q, [event: e], e.channel == ^channel)

  defp rows(q) do
    q
    |> select([e, c], {e, c})
    |> Hub.repo().all()
    |> Enum.map(fn {e, c} -> row(e, c) end)
  end

  @doc """
  One event as the tail sends it. `from` → `to` is who said it to whom: the caller to the
  callee for a request or a cancel, the callee back to the caller for an answer or progress,
  either side for a note. An event the hub itself wrote (`sender` "hub": delivered, shown,
  refused, …) carries the call's own direction.
  """
  def row(%Event{} = e, call) do
    {from, to} = parties(e, call)

    %{
      "id" => e.id,
      "at" => DateTime.to_iso8601(e.inserted_at),
      "call_id" => e.call_id,
      "channel" => e.channel,
      "kind" => e.kind,
      "from" => from,
      "to" => if(e.channel && e.kind == "posted", do: "#" <> e.channel, else: to),
      "sender" => e.sender_principal,
      "sender_kind" => e.sender_kind,
      "text" => e.body,
      "meta" => public_meta(e.kind, e.meta || %{})
    }
  end

  defp public_meta(kind, meta) when kind in ~w(request line),
    do: Map.drop(meta, ~w(timeline bound_processes))

  defp public_meta(kind, meta) when kind in ~w(delivered answer_delivered),
    do: Map.drop(meta, ~w(hook bound_processes))

  defp public_meta("note_shown", meta), do: Map.delete(meta, "with")
  defp public_meta(_, meta), do: meta

  defp parties(%Event{sender_kind: "hub"}, %Call{} = c), do: {c.from_name, c.to_name}
  defp parties(%Event{sender_kind: "hub"} = e, nil), do: {"hub", meta_name(e.meta)}

  defp parties(%Event{sender_principal: who}, %Call{} = c) do
    cond do
      who == c.to_name -> {who, c.from_name}
      who == c.from_name -> {who, c.to_name}
      true -> {who, c.to_name}
    end
  end

  defp parties(%Event{sender_principal: who} = e, nil), do: {who, meta_name(e.meta)}

  defp meta_name(%{} = meta), do: meta["name"] || meta["limited"] || meta["to"]
  defp meta_name(_), do: nil

  defp opt_string(nil, _), do: {:ok, nil}
  defp opt_string(v, _) when is_binary(v) and v != "", do: {:ok, v}
  defp opt_string(_, key), do: {:error, "#{key} must be a non-empty string"}

  defp opt_channel(nil), do: {:ok, nil}

  defp opt_channel(v) do
    case Hub.channel_name(v) do
      {:ok, name} -> {:ok, name}
      {:error, _} -> {:error, "channel must be #name: letters, digits, dot, dash or underscore"}
    end
  end

  defp opt_int(nil, _), do: {:ok, nil}
  defp opt_int(v, _) when is_integer(v) and v > 0, do: {:ok, v}
  defp opt_int(_, key), do: {:error, "#{key} must be a positive integer"}
end
