defmodule Hub.Thread do
  @moduledoc """
  One conversation through the hub, for humans: a root call, every call made on its
  behalf (linked by `parent_call_id`), and how each was answered.

  Read-only, built from `hub_calls` (and the notes callers added, `Hub.notes/1`); the hub never
  looks inside a client app.

  `rows/1` flattens the tree once; `Hub.Thread.Render` draws the rows as plain text, ANSI
  or SVG, so every rendering shows the same thing.
  """
  import Ecto.Query
  alias Hub.Call

  @max_up 50
  @max_calls 500

  @doc "Build the thread containing `call_id` (any call in it; the root is found)."
  def build(call_id) when is_integer(call_id) do
    case Hub.repo().get(Call, call_id) do
      nil ->
        {:error, "no call #{call_id}"}

      call ->
        root = root(call, 0)
        calls = descendants([root.id], [root], MapSet.new([root.id]))
        by_parent = Enum.group_by(calls, & &1.parent_call_id)
        notes = Hub.notes(Enum.map(calls, & &1.id)) |> Enum.group_by(& &1.call_id)
        tree = node(root, {by_parent, notes})
        {:ok, %{root: tree, calls: length(calls), now: DateTime.utc_now()}}
    end
  end

  defp root(%Call{parent_call_id: nil} = call, _), do: call
  defp root(call, depth) when depth >= @max_up, do: call

  defp root(call, depth) do
    case Hub.repo().get(Call, call.parent_call_id) do
      nil -> call
      parent -> root(parent, depth + 1)
    end
  end

  defp descendants([], acc, _seen), do: acc

  defp descendants(ids, acc, seen) do
    children =
      Hub.repo().all(from c in Call, where: c.parent_call_id in ^ids, order_by: c.id)
      |> Enum.reject(&MapSet.member?(seen, &1.id))
      |> Enum.take(max(@max_calls - length(acc), 0))

    seen = Enum.reduce(children, seen, &MapSet.put(&2, &1.id))
    descendants(Enum.map(children, & &1.id), acc ++ children, seen)
  end

  defp node(call, {by_parent, notes} = index) do
    %{
      call: call,
      notes: Map.get(notes, call.id, []),
      children: for(c <- Map.get(by_parent, call.id, []), do: node(c, index))
    }
  end

  # ---------------------------------------------------------------- rows

  @doc """
  Flatten to rows: `%{type, depth, guides, last?, kids?, title, status, meta, text}`.
  `guides` has one boolean per ancestor level: does a line continue down at that level.
  """
  def rows(%{root: root, calls: count, now: now}) do
    c = root.call

    header = %{
      type: :header,
      depth: 0,
      guides: [],
      last?: true,
      kids?: false,
      title: "thread ##{c.id}",
      status: nil,
      meta:
        "started #{clock(c.inserted_at)} by #{c.from_name} (#{c.from_kind})" <>
          " · #{count} call#{if count == 1, do: "", else: "s"}" <>
          " · depth #{max_hop(root)}/#{Hub.max_hops()}",
      text: nil
    }

    [header | call_rows(root, 0, [], true, now)]
  end

  defp call_rows(%{call: c} = node, depth, guides, last?, now) do
    kids = call_kids(node)

    row = %{
      type: :call,
      depth: depth,
      guides: guides,
      last?: last?,
      kids?: kids != [],
      title: "##{c.id}  #{c.from_name} → #{c.to_name}#{peer(c)}",
      status: c.status,
      meta: "hop #{c.hop} · #{call_span(c, now)}",
      text: quote_line(c.body)
    }

    [row | kid_rows(kids, depth + 1, child_guides(guides, depth, last?), now)]
  end

  # A line (`hub say`) is never open and never answered: when it was said, no span.
  defp call_span(%{status: "said"} = c, _now), do: "said #{clock(c.inserted_at)}"
  defp call_span(c, now), do: span(c.inserted_at, c.answered_at, now)

  # A node's children, in order: the caller's notes, the calls made on its behalf, the answer.
  defp call_kids(%{call: c, children: children} = node) do
    Enum.map(Map.get(node, :notes, []), &{:note, &1}) ++
      Enum.map(children, &{:call, &1}) ++
      if(c.answer || c.status in Call.closed_statuses(), do: [{:answer, c}], else: [])
  end

  defp kid_rows(kids, depth, guides, now) do
    n = length(kids)

    kids
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {kid, i} -> kid_row(kid, depth, guides, i == n, now) end)
  end

  defp kid_row({:call, node}, depth, guides, last?, now),
    do: call_rows(node, depth, guides, last?, now)

  defp kid_row({:note, n}, depth, guides, last?, _now) do
    [
      %{
        type: :note,
        depth: depth,
        guides: guides,
        last?: last?,
        kids?: false,
        title: "+ note from the caller",
        status: nil,
        meta: "#{clock(n.at)} · " <> if(n.shown, do: "shown", else: "not shown"),
        text: quote_line(n.text)
      }
    ]
  end

  defp kid_row({:answer, c}, depth, guides, last?, _now) do
    handed =
      cond do
        c.answer_delivered_at ->
          "handed back #{clock(c.answer_delivered_at)}"

        c.from_via == "person_bridge" ->
          "in the person's inbox; check Slack delivery separately"

        Hub.gave_up?(c) ->
          "gave up handing back (#{quote_line(c.last_error, false)}); in the caller's inbox"

        true ->
          "not handed back yet"
      end

    [
      %{
        type: :answer,
        depth: depth,
        guides: guides,
        last?: last?,
        kids?: false,
        title: "⇒ answer#{if c.answer_from, do: " from #{c.answer_from}", else: ""}",
        status: nil,
        meta: handed,
        text: quote_line(c.answer || "(no answer: #{c.status})")
      }
    ]
  end

  # The root has no branch of its own, so its children hang off level 0 directly.
  defp child_guides(guides, 0, _last?), do: guides
  defp child_guides(guides, _depth, last?), do: guides ++ [not last?]

  defp max_hop(%{call: c, children: children}),
    do: Enum.reduce(children, c.hop, fn n, acc -> max(acc, max_hop(n)) end)

  defp peer(%Call{origin_host: nil}), do: ""
  defp peer(%Call{origin_host: host, origin_call_id: id}), do: "  (from #{host} call ##{id})"

  @doc """
  The whole answer of `call_id`, as a block to print under the tree, when the tree's quote
  does not show it as written (the quote is one line of at most 96 characters: a longer or
  multi-line answer); nil otherwise. A held or undelivered answer's notice points to
  `mix hub.thread N`, so this is where it is read in full, as `printable/1` text.
  """
  def full_answer(call_id) when is_integer(call_id) do
    case Hub.repo().get(Call, call_id) do
      %Call{answer: answer} = call when is_binary(answer) ->
        text = printable(answer)

        if quote_line(text, false) != String.trim(text) do
          from = if call.answer_from, do: " from #{call.answer_from}", else: ""
          "Answer to call ##{call.id}#{from} (#{call.status}), in full:\n\n#{String.trim(text)}\n"
        end

      _ ->
        nil
    end
  end

  @doc """
  Text another agent wrote, safe to print on a person's terminal: invalid UTF-8 and control
  and format characters (terminal escapes, bidi overrides, line separators) are dropped;
  line breaks and tabs are kept.
  """
  def printable(text) when is_binary(text) do
    text
    |> String.replace_invalid("")
    |> String.replace(~r/(?![\n\t])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "")
  end

  @doc false
  def quote_line(text, quoted? \\ true)
  def quote_line(nil, _), do: nil

  def quote_line(text, quoted?) do
    line =
      text
      |> printable()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "```")))
      |> Enum.join(" ")

    # Code points, not graphemes: a letter with thousands of combining marks is one grapheme.
    cps = String.codepoints(line)
    line = if length(cps) > 96, do: Enum.join(Enum.take(cps, 95)) <> "…", else: line
    if quoted?, do: "\"#{line}\"", else: line
  end

  @doc false
  def clock(nil), do: "?"
  def clock(%DateTime{} = t), do: Calendar.strftime(t, "%H:%M:%SZ")
  def clock(%NaiveDateTime{} = t), do: Calendar.strftime(t, "%H:%M:%SZ")

  @doc false
  def span(nil, _, _), do: nil

  def span(from, nil, now), do: "open " <> duration(DateTime.diff(now, utc(from), :millisecond))
  def span(from, to, _now), do: duration(DateTime.diff(utc(to), utc(from), :millisecond))

  defp utc(%DateTime{} = t), do: t
  defp utc(%NaiveDateTime{} = t), do: DateTime.from_naive!(t, "Etc/UTC")

  defp duration(ms) when ms < 60_000, do: "#{Float.round(max(ms, 0) / 1000, 1)}s"
  defp duration(ms) when ms < 3_600_000, do: "#{div(ms, 60_000)}m#{div(rem(ms, 60_000), 1000)}s"
  defp duration(ms), do: "#{div(ms, 3_600_000)}h#{div(rem(ms, 3_600_000), 60_000)}m"
end
