defmodule Hub.Export do
  @moduledoc """
  `hub export DIR`: the ledger read for a person who keeps it as files (`HubExport` in
  `priv/hub/client/people.exs` writes them). Like `hub tail` and `hub held` it takes no name, marks
  nothing delivered or shown, writes no event and changes no binding: everything here only
  reads.

  Three kinds of page, each one reply on its own connection (`Hub.Socket`):

    * `threads_page/1`: which threads, in root order, as call ids. A thread is a call with no
      parent here (its root) and every call below it by `parent_call_id`. A parent always has
      a lower id than its child, so the root is the thread's lowest id and the cursor (`after`)
      is the last root sent. A thread is taken when any of its calls was opened in the range;
      it comes whole, with calls outside the range, so its file does not depend on the range.
    * `calls_page/1`: the calls of up to `page_ids/0` ids, and their events in id order. The
      cursor is the last event sent, so a call with many large events comes over several pages.
    * `posts_page/1`: channel posts in id order.

  Pages of ids hold at most 100 calls, in whole threads, and are capped by count only: they
  hold integers, and their first thread always comes whole, so a thread of many thousand calls
  makes one large page of ids. Pages of events and posts hold at most 1000 events or 500 posts
  and stop before 1,000,000 bytes, the way an inbox batch does; one event or post larger than
  that still comes, alone. So no reply grows with what agents said in a thread.

  A run is a snapshot taken page by page: a call opened in a thread after that thread's page
  came is in the next run's file.
  """
  import Ecto.Query

  alias Hub.{Call, Event}

  # SQLite's integers: a larger one would fail the query, not the request
  @max_id 9_223_372_036_854_775_807

  @doc "Calls per threads page, in whole threads (a test sets `:export_page_calls` lower)."
  def page_calls, do: Hub.config()[:export_page_calls] || 100

  @doc "Ids one calls page takes."
  def page_ids, do: Hub.config()[:export_page_ids] || 100

  @doc "Events per calls page."
  def page_events, do: Hub.config()[:export_page_events] || 1000

  @doc "Posts per posts page."
  def page_posts, do: Hub.config()[:export_page_posts] || 500

  @doc "Bytes a page of events or posts stops before, as JSON."
  def page_bytes, do: Hub.config()[:export_page_bytes] || 1_000_000

  @doc """
  The page's options from the request line: `after` (a cursor, 0 or more; default 0),
  `since`/`until` (ISO 8601 times with an offset; `since` inclusive, `until` exclusive) and
  `ids` (call ids, for a calls page). `{:ok, opts}` or `{:error, text}`.
  """
  def options(msg) do
    with {:ok, cursor} <- cursor(msg["after"]),
         {:ok, since} <- time(msg["since"], "since"),
         {:ok, until} <- time(msg["until"], "until"),
         {:ok, ids} <- ids(msg["ids"]) do
      {:ok, %{after: cursor, since: since, until: until, ids: ids}}
    end
  end

  defp cursor(nil), do: {:ok, 0}
  defp cursor(n) when is_integer(n) and n >= 0 and n <= @max_id, do: {:ok, n}
  defp cursor(_), do: {:error, "after must be an id (0 or more)"}

  defp time(nil, _), do: {:ok, nil}

  defp time(text, key) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, "#{key} must be an ISO 8601 time with an offset, e.g. 2026-11-24T00:00:00Z"}
    end
  end

  defp time(_, key), do: {:error, "#{key} must be an ISO 8601 time with an offset"}

  defp ids(nil), do: {:ok, []}

  defp ids(ids) when is_list(ids) do
    cond do
      not Enum.all?(ids, &(is_integer(&1) and &1 > 0 and &1 <= @max_id)) ->
        {:error, "ids must be call ids"}

      length(ids) > page_ids() ->
        {:error, "ids takes at most #{page_ids()} call ids"}

      true ->
        {:ok, Enum.uniq(ids)}
    end
  end

  defp ids(_), do: {:error, "ids must be a list of call ids"}

  @doc """
  The next threads after `opts.after` with a call opened in the range, whole, as ids:
  `%{"threads" => [%{"root" => id, "calls" => [id]}], "next_after" => id, "more" => bool,
  "ids_per_page" => n}`, with each thread's ids in order (the root first).
  """
  def threads_page(opts) do
    max_calls = page_calls()

    {taken, _, more?} =
      opts.after
      |> Stream.unfold(fn cursor ->
        # Only an existing, strictly earlier call is a parent here.
        roots =
          Hub.repo().all(
            from c in Call,
              left_join: p in Call,
              on: p.id == c.parent_call_id and p.id < c.id,
              where: c.id > ^cursor and is_nil(p.id),
              order_by: c.id,
              limit: ^(max_calls + 1),
              select: c.id
          )

        if roots != [], do: {threads(roots, opts), List.last(roots)}
      end)
      |> Stream.concat()
      |> Enum.reduce_while({[], 0, false}, fn {root, ids}, {acc, n, _} ->
        if acc != [] and n + length(ids) > max_calls,
          do: {:halt, {acc, n, true}},
          else: {:cont, {[%{"root" => root, "calls" => ids} | acc], n + length(ids), false}}
      end)

    taken = Enum.reverse(taken)

    %{
      "threads" => taken,
      "next_after" => if(taken == [], do: opts.after, else: List.last(taken)["root"]),
      "more" => more?,
      "ids_per_page" => page_ids()
    }
  end

  @doc """
  The calls of `opts.ids` and their events after `opts.after` (an event id), in id order:
  `%{"calls" => [call], "events" => [event], "next_after" => id, "more" => bool}`. An id that
  is not a call here is left out.
  """
  def calls_page(%{ids: []} = opts),
    do: %{"calls" => [], "events" => [], "next_after" => opts.after, "more" => false}

  def calls_page(opts) do
    calls =
      Hub.repo().all(from c in Call, where: c.id in ^opts.ids, order_by: [asc: c.id])
      |> Enum.map(&call_view/1)

    rows =
      Hub.repo().all(
        from e in Event,
          where: e.call_id in ^opts.ids and e.id > ^opts.after,
          where: e.kind not in ^Hub.Timeline.diagnostic_kinds(),
          order_by: [asc: e.id],
          limit: ^(page_events() + 1)
      )

    {shown, cut?} =
      rows
      |> Enum.take(page_events())
      |> Enum.map(&event_view/1)
      |> fit(json_size(calls))

    %{
      "calls" => calls,
      "events" => shown,
      "next_after" => if(shown == [], do: opts.after, else: List.last(shown)["id"]),
      "more" => cut? or length(rows) > page_events()
    }
  end

  @doc """
  The next channel posts after `opts.after` (an event id) opened in the range:
  `%{"posts" => [post], "next_after" => id, "more" => bool}`.
  """
  def posts_page(opts) do
    rows =
      from(e in Event,
        where: e.id > ^opts.after and e.kind == "posted" and not is_nil(e.channel),
        order_by: [asc: e.id],
        limit: ^(page_posts() + 1)
      )
      |> in_range(opts)
      |> Hub.repo().all()

    views =
      for e <- Enum.take(rows, page_posts()) do
        %{
          "id" => e.id,
          "at" => DateTime.to_iso8601(e.inserted_at),
          "channel" => e.channel,
          "from" => e.sender_principal,
          "text" => e.body
        }
      end

    {shown, cut?} = fit(views, 0)
    next = if shown == [], do: opts.after, else: List.last(shown)["id"]
    %{"posts" => shown, "next_after" => next, "more" => cut? or length(rows) > page_posts()}
  end

  defp in_range(q, %{since: since, until: until}) do
    q = if since, do: where(q, [x], x.inserted_at >= ^since), else: q
    if until, do: where(q, [x], x.inserted_at < ^until), else: q
  end

  # Descend only from this batch of roots, using the parent index. Filter whole trees, not
  # individual calls: a grandchild in range also selects its ancestors and siblings.
  defp threads(roots, opts) do
    seed = from c in Call, where: c.id in ^roots, select: %{root: c.id, id: c.id}

    step =
      from c in Call,
        join: p in "tree",
        on: c.parent_call_id == p.id and c.id > p.id,
        select: %{root: p.root, id: c.id}

    rows = from t in "tree", order_by: [t.root, t.id], select: {t.root, t.id}

    rows =
      if opts.since || opts.until do
        matches =
          from(c in Call, join: t in "tree", on: c.id == t.id, select: t.root) |> in_range(opts)

        where(rows, [t], t.root in subquery(matches))
      else
        rows
      end

    rows
    |> recursive_ctes(true)
    |> with_cte("tree", as: ^union_all(seed, ^step))
    |> Hub.repo().all()
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{root, _} | _] = group -> {root, Enum.map(group, &elem(&1, 1))} end)
  end

  defp call_view(%Call{} = c) do
    %{
      "call_id" => c.id,
      "parent_call_id" => c.parent_call_id,
      "hop" => c.hop,
      "from" => c.from_name,
      "from_kind" => c.from_kind,
      "from_session" => c.from_session,
      "to" => c.to_name,
      "to_kind" => c.to_kind,
      "to_session" => c.to_session,
      "status" => c.status,
      "origin_host" => c.origin_host,
      "opened_at" => iso(c.inserted_at),
      "delivered_at" => iso(c.delivered_at),
      "closed_at" => iso(c.answered_at),
      "deadline_at" => iso(c.deadline_at)
    }
  end

  defp event_view(%Event{} = e) do
    %{
      "id" => e.id,
      "call_id" => e.call_id,
      "at" => iso(e.inserted_at),
      "kind" => e.kind,
      "sender" => e.sender_principal,
      "sender_kind" => e.sender_kind,
      "text" => e.body
    }
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp json_size(term), do: byte_size(JSON.encode!(term))

  # Items in order until the next would pass the byte cap, counting from BYTES (always the
  # first); `cut?` when some were left out.
  defp fit(items, bytes) do
    max_bytes = page_bytes()

    {shown, _} =
      Enum.reduce_while(items, {[], bytes}, fn item, {acc, bytes} ->
        bytes = bytes + json_size(item) + 1

        if acc != [] and bytes > max_bytes,
          do: {:halt, {acc, bytes}},
          else: {:cont, {[item | acc], bytes}}
      end)

    {Enum.reverse(shown), length(shown) < length(items)}
  end
end
