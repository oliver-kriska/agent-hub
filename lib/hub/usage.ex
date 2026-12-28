defmodule Hub.Usage do
  @moduledoc """
  How the hub is used, for `hub stats`: three parts `Hub.Stats.summary/1` puts beside its
  own. Counts, times, ids and names only, and the hub's own log lines with paths and numbers
  left out.

  - `used`: how often. The window's totals, the same per day (the hub's local days) and per
    name: requests, lines, notes, channel posts, answers, how many names and sessions.
  - `ignored`: what got no reaction. Requests taken and then silent for `after_minutes` or
    more, requests expired or cancelled, answers given up or taken late, lines not
    shown, and requests whose own text says no answer is needed: a line is for that.
  - `trouble`: failed calls and delivery problems by reason, asks refused at a limit by which,
    and from the hub's own log its starts, crashes, errors and warnings (`log/3`).

  A request's text is read for one thing, whether it says no answer is needed
  (`no_answer_needed?/1`), and a call's `last_error` is matched against the forms the hub
  itself writes (`reason/2`): neither text is in the summary, as both may quote a message.
  """

  import Ecto.Query
  alias Hub.{Call, Event, Stats}

  @listed 50
  # an answer handed back later than this after it was written is `late`, as a request is
  @late_s 300

  # the events counted here; each is read by the (kind, inserted_at) index
  @event_kinds ~w(answered note posted progress held answer_undeliverable call_refused)

  @doc """
  The three parts. `calls` are the window's rows as `Hub.Stats` reads them, `shown` the time
  each line was shown and `taken` the time each request was first taken, by call id. `opts`:
  `now`, `since`, `after_minutes`, `old_before` (an open request asked before it is in
  `Hub.Stats`' `open_old`), `no_answer_needed` (request ids), `log_dir` (nil: no log is kept).
  """
  def parts(calls, shown, taken, opts) do
    {lines, requests} = Enum.split_with(calls, &(&1.status == "said"))
    events = events(opts.since)
    silent = silent(requests, taken, events, opts)

    %{
      used: used(requests, lines, events, silent),
      ignored: ignored(requests, lines, shown, events, silent, opts),
      trouble: %{
        failed: failed(requests),
        delivery_problems: delivery_problems(requests),
        refused: refused(events["call_refused"] || []),
        log: log(opts.log_dir, opts.since, opts.now)
      }
    }
  end

  defp events(since) do
    repo().all(
      from e in Event,
        where: e.kind in ^@event_kinds and e.inserted_at >= ^since,
        order_by: e.id,
        select: %{
          kind: e.kind,
          call_id: e.call_id,
          by: e.sender_principal,
          at: e.inserted_at,
          reason: fragment("json_extract(?, '$.reason')", e.meta)
        }
    )
    |> Enum.group_by(& &1.kind)
  end

  # -- how often used ----------------------------------------------------------------------------

  defp used(requests, lines, events, silent) do
    [answers, notes, posts] = for k <- ~w(answered note posted), do: events[k] || []

    rows =
      for(
        {key, calls} <- [requests: requests, lines: lines],
        c <- calls,
        do: {key, c.inserted_at, c}
      ) ++
        for {key, list} <- [answers: answers, notes: notes, posts: posts],
            e <- list,
            do: {key, e.at, %{from_name: e.by}}

    days =
      rows
      |> Enum.group_by(fn {_, at, _} -> local_day(at) end)
      |> Enum.sort()
      |> Enum.map(fn {day, rows} -> Map.put(counts(rows), :day, day) end)

    rows
    |> counts()
    |> Map.merge(%{days: days, by_name: by_name(requests, lines, notes, posts, silent)})
  end

  # `names` are the ones that did something: asked, said, noted, posted or answered. A session
  # is counted where it asked, said something, or took a request.
  defp counts(rows) do
    by = Enum.frequencies_by(rows, &elem(&1, 0))

    names = rows |> Enum.map(fn {_, _, r} -> r.from_name end) |> distinct()

    sessions =
      rows
      |> Enum.flat_map(fn {_, _, r} -> [r[:from_session], r[:to_session]] end)
      |> distinct()

    for(k <- ~w(requests lines notes posts answers)a, into: %{}, do: {k, by[k] || 0})
    |> Map.merge(%{names: names, sessions: sessions})
  end

  defp distinct(list), do: list |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length()

  # Each name with what it sent and what it did with what it got, the busiest first.
  # `answered`, `silent` (`silent/4`) and the median are of the requests it received in the window.
  defp by_name(requests, lines, notes, posts, silent) do
    sent = Enum.group_by(requests, & &1.from_name)
    received = Enum.group_by(requests, & &1.to_name)
    lines = Enum.group_by(lines, & &1.from_name)
    notes = Enum.frequencies_by(notes, & &1.by)
    posts = Enum.frequencies_by(posts, & &1.by)
    silent = Enum.frequencies_by(silent, & &1.to)

    all =
      [sent, received, lines, notes, posts]
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(fn name ->
        got = received[name] || []
        gave = (sent[name] || []) ++ (lines[name] || [])
        answered = Enum.filter(got, &(&1.status == "answered"))

        times =
          answered
          |> Enum.map(&Stats.span(&1.delivered_at || &1.inserted_at, &1.answered_at))
          |> Enum.reject(&is_nil/1)
          |> Enum.sort()

        %{
          name: name,
          sent: length(sent[name] || []),
          received: length(got),
          answered: length(answered),
          silent: silent[name] || 0,
          lines: length(lines[name] || []),
          notes: notes[name] || 0,
          posts: posts[name] || 0,
          median_answer_s: Stats.percentile(times, 50),
          sessions:
            (Enum.map(gave, & &1.from_session) ++ Enum.map(got, & &1.to_session)) |> distinct()
        }
      end)
      |> Enum.sort_by(&{-(&1.sent + &1.received + &1.lines + &1.notes + &1.posts), &1.name})

    listed = Enum.take(all, @listed)
    harness = listed |> Enum.map(& &1.name) |> Hub.harnesses()

    %{
      names: Enum.map(listed, &Map.put(&1, :harness, harness[&1.name])),
      more: length(all) - length(listed)
    }
  end

  # -- ignored -------------------------------------------------------------------------------------

  defp ignored(requests, lines, shown, events, silent, opts) do
    given_up = MapSet.new(events["answer_undeliverable"] || [], & &1.call_id)
    {expired, cancelled} = {closed(requests, "expired"), closed(requests, "cancelled")}
    back = Enum.filter(requests, &(&1.status in ~w(answered failed)))

    %{
      after_minutes: opts.after_minutes,
      silent: silent_summary(silent),
      expired: expired,
      cancelled: cancelled,
      answers: %{
        given_up: Enum.count(back, &MapSet.member?(given_up, &1.id)),
        given_up_not_taken:
          Enum.count(
            back,
            &(MapSet.member?(given_up, &1.id) and is_nil(&1.answer_delivered_at))
          ),
        late: Enum.count(back, &late_back?/1),
        late_after_s: @late_s
      },
      lines_not_shown:
        Enum.count(
          lines,
          &(not Map.has_key?(shown, &1.id) and
              Stats.span(&1.inserted_at, opts.now) >= opts.after_minutes * 60)
        ),
      no_answer_needed: MapSet.size(opts.no_answer_needed)
    }
  end

  defp closed(requests, status) do
    rows = Enum.filter(requests, &(&1.status == status))
    %{total: length(rows), never_taken: Enum.count(rows, &is_nil(&1.delivered_at))}
  end

  defp late_back?(c), do: (Stats.span(c.answered_at, c.answer_delivered_at) || 0) > @late_s

  # A taken request is silent while its callee shows no sign of it: no answer, no progress, no
  # hold, and no request of its own made for it (`parent_call_id`). A note is no sign: only the
  # caller can write one. Kept when that lasted `after_minutes` or more, by how it stands now:
  # `still` silent and open, `later` (a sign came after all), or `closed` without any.
  # `open_old`: it is also one of the requests open for long, so that a page need not name it twice.
  defp silent(requests, taken, events, %{after_minutes: minutes, now: now, old_before: old}) do
    signs =
      ((events["progress"] || []) ++ (events["held"] || []))
      |> Enum.map(&{&1.call_id, &1.at})
      |> Kernel.++(for c <- requests, c.parent_call_id, do: {c.parent_call_id, c.inserted_at})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for c <- requests, at = taken[c.id] || c.delivered_at do
      answered = if c.status in ~w(answered failed), do: [c.answered_at], else: []

      first =
        (answered ++ (signs[c.id] || []))
        |> Enum.reject(&(is_nil(&1) or DateTime.compare(&1, at) == :lt))
        |> Enum.min(DateTime, fn -> nil end)

      {kind, until} =
        cond do
          first -> {:later, first}
          c.status in Call.open_statuses() -> {:still, now}
          true -> {:closed, c.answered_at || now}
        end

      %{
        kind: kind,
        call_id: c.id,
        from: c.from_name,
        to: c.to_name,
        silent_s: Stats.span(at, until),
        open_old: c.status in Call.open_statuses() and DateTime.compare(c.inserted_at, old) == :lt
      }
    end
    |> Enum.filter(&(&1.silent_s >= minutes * 60))
  end

  defp silent_summary(rows) do
    by = Enum.frequencies_by(rows, & &1.kind)
    # listed: the ones nobody has reacted to, longest silent first
    unanswered =
      rows
      |> Enum.reject(&(&1.kind == :later))
      |> Enum.sort_by(&{&1.kind != :still, -&1.silent_s, &1.call_id})

    %{
      total: length(rows),
      still: by[:still] || 0,
      # counted before the list is cut
      still_not_old: Enum.count(rows, &(&1.kind == :still and not &1.open_old)),
      later: by[:later] || 0,
      closed: by[:closed] || 0,
      calls: unanswered |> Enum.take(@listed) |> Enum.map(&%{&1 | silent_s: round(&1.silent_s)}),
      more: max(length(unanswered) - @listed, 0)
    }
  end

  @doc "Request ids for both the no-answer-needed count and the per-harness exclusions."
  def no_answer_needed(since) do
    # SQLite looks for the words, and only the texts that have them are read here.
    candidates =
      from c in Call,
        where: c.inserted_at >= ^since and c.status != "said",
        where:
          like(c.body, "%no answer%") or like(c.body, "%no reply%") or
            like(c.body, "%no response%"),
        select: {c.id, c.body}

    for {id, body} <- repo().all(candidates), no_answer_needed?(body), into: MapSet.new(), do: id
  end

  # The words as a clause of their own ("FYI, no answer needed." and not "say so when no answer
  # is needed"), and no condition after them ("no answer needed unless it fails").
  @no_answer ~r/(?:\A|[.!?;:,(\n\x{2013}\x{2014}-])\s*(?:fyi[,:]?\s+)?no\s+(?:answer|reply|response)\s+(?:is\s+)?(?:needed|required|necessary|expected)(?:\s+(?:to|for)\s+this(?:\s+(?:message|note|line|one))?)?\s*(?:\z|[.!:;,)\n\x{2013}\x{2014}-])(?!\s*(?:unless|until|till|if|when|except|but|before|only|just)\b)/iu

  @doc """
  Whether a request's text says outright that no answer is needed. Conservative: a text that
  asks for an answer in some case, or only mentions the words, is not counted.
  """
  def no_answer_needed?(text) when is_binary(text), do: Regex.match?(@no_answer, text)

  # -- failed, refused, crashed -------------------------------------------------------------------

  # as the timeline of one call says it (`Hub.Timeline`)
  defp failed(requests) do
    rows = Enum.filter(requests, &(&1.status == "failed"))

    by =
      Enum.frequencies_by(rows, fn c ->
        cond do
          c.answer_from == "hub" -> "not_delivered"
          c.to_kind == "peer" -> "peer_failed"
          c.to_kind in ["amp_thread", "codex_thread"] -> "turn_failed"
          true -> "callee_failed"
        end
      end)

    %{total: length(rows), by_reason: by}
  end

  # asks refused at a limit (`rate_limited`, `open_limit`, `hop_limit`): the ledger has the
  # first one a minute of each sender and limit
  defp refused(events),
    do: %{total: length(events), by_reason: Enum.frequencies_by(events, &(&1.reason || "other"))}

  # calls that met a problem on their way, there or back, by the last one; `not_over`: not taken
  # yet, or closed with an end (an answer, a failure, an expiry) its asker has not been given.
  # The others were taken or closed since: one cancelled before anyone took it never arrived.
  defp delivery_problems(requests) do
    requests
    |> Enum.flat_map(fn c ->
      case reason(c.last_error, c.from_name) do
        nil -> []
        why -> [{why, c}]
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {why, calls} ->
      %{
        reason: why,
        calls: length(calls),
        not_over:
          Enum.count(
            calls,
            &(&1.status == "pending" or
                (&1.status in Call.closed_statuses() and is_nil(&1.answer_delivered_at)))
          )
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.reason})
  end

  # The hub's own wordings, in this order. The text behind them may quote a program's output or
  # an answer, so what is counted is the name of the form, never the text.
  @reasons [
    {~r/\Agave up after \d+ attempts/, "gave up after many attempts"},
    {~r/\A(?:amp|codex) exited /, "a turn's program ended with an error"},
    {~r/ turn timed out/, "a turn ran out of time"},
    {~r/\A(?:Amp turn|Codex turn|Codex ended|the \w+ (?:answer )?turn failed)/, "a turn failed"},
    {~r/ endpoint .*is gone/, "the thread's endpoint is gone"},
    {~r/\Aruntime executable not found/, "a turn's program was not found"},
    {~r/\Arefused by /, "another machine's hub refused it"},
    {~r/ answer was refused/, "another machine's answer was refused"},
    {~r/\Ahub error: /, "an error in the hub"}
  ]

  @doc false
  # Why a delivery failed, from a call's `last_error`: one of a fixed set of texts, or nil when
  # there was no problem. An answer waits for its caller's own `ask` to end: that is no problem.
  def reason(nil, _from), do: nil

  def reason(error, from) do
    cond do
      error =~ ~r/\Aheld by its caller's waiting ask/ ->
        nil

      error =~ ~r/\A\S+ is not connected/ ->
        if String.starts_with?(error, "#{from} "),
          do: "the asker was not there for its answer",
          else: "the callee was not there"

      true ->
        Enum.find_value(@reasons, "another reason", fn {form, name} ->
          if error =~ form, do: name
        end)
    end
  end

  # -- the hub's log ------------------------------------------------------------------------------

  @start "hubd: the hub is up on "
  @upgrade "hub: nothing is running; stopping so that "
  @stop "hubd: the hub was asked to stop"
  @crash "a process crashed "

  @doc """
  What the hub's log in `dir` says of the time from `since` to `now`: its starts, how many of
  them after an upgrade's stop (`upgrades`), how many after a hub that ended without a word
  (`sudden`), crashes, errors and warnings, per day too, and the error and warning lines with
  their numbers left out, the most frequent first. `started` lists the starts themselves, the
  last #{@listed} of them, each with what came before it (`after`).

  `after` is `upgrade`, `stop` (the hub was asked to stop: a person, launchd, the machine going
  down), `nothing` (no such line: a crash of the whole hub, a kill or a power loss) or
  `unknown`: no line either, in a log where no hub before it has written one, as older hubs
  did not. `from` is the first line's time, as the log
  keeps 5 MB at most and may not reach back to `since`. `%{known: false}` when there is no log.
  """
  def log(dir, since, now) do
    files =
      if is_binary(dir),
        do: for(f <- log_files(dir), File.regular?(f), do: f),
        else: []

    lines = files |> Stream.flat_map(&File.stream!/1) |> Stream.flat_map(&log_line/1)
    range = {local_time(since), local_time(now)}

    if files == [],
      do: %{known: false},
      else:
        lines
        |> Enum.reduce(%{first: nil, last: nil, stops?: false, rows: []}, &read(&1, &2, range))
        |> told()
  rescue
    _ in [File.Error, IO.StreamError] -> %{known: false}
  end

  # the moved-aside files first, the oldest of them (the highest number) before the others
  defp log_files(dir) do
    path = Hub.LogFile.path(dir)
    Enum.map((Hub.LogFile.archives() - 1)..0//-1, &"#{path}.#{&1}") ++ [path]
  end

  defp log_line(line) do
    case Regex.run(~r/\A(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\S* \[(\w+)\] (.*)/, line) do
      [_, at, level, text] -> [{at, level, text}]
      _ -> []
    end
  end

  # the times are the hub's local ones, written so that they sort as text
  defp read({at, level, text}, acc, {from, to}) do
    kind =
      cond do
        String.starts_with?(text, @start) ->
          case acc do
            %{last: :upgrade} -> [:starts, :upgrades]
            %{last: :stop} -> [:starts, :stops]
            %{stops?: true} -> [:starts, :sudden]
            _ -> [:starts]
          end

        String.starts_with?(text, @crash) ->
          [:crashes]

        level in ~w(error critical alert emergency) ->
          [:errors]

        level == "warning" ->
          [:warnings]

        true ->
          []
      end

    last =
      cond do
        String.starts_with?(text, @upgrade) -> :upgrade
        # a hub that stops for an upgrade says both
        String.starts_with?(text, @stop) -> if acc.last == :upgrade, do: :upgrade, else: :stop
        # what a hub still writes while it stops
        :starts not in kind -> acc.last
        true -> nil
      end

    stops? = acc.stops? or String.starts_with?(text, @stop)
    acc = %{acc | first: acc.first || at, last: last, stops?: stops?}

    if kind != [] and at >= from and at <= to,
      do: %{acc | rows: [{at, kind, text} | acc.rows]},
      else: acc
  end

  defp told(%{first: first, rows: rows}) do
    days =
      rows
      |> Enum.group_by(fn {at, _, _} -> String.slice(at, 0, 10) end)
      |> Enum.sort()
      |> Enum.map(fn {day, rows} -> Map.put(log_counts(rows), :day, day) end)

    kinds =
      rows
      |> Enum.reject(fn {_, kind, _} -> :starts in kind end)
      |> Enum.group_by(fn {_, [kind], text} -> {kind, bare(text)} end)
      |> Enum.map(fn {{kind, text}, rows} ->
        %{
          kind: kind,
          text: text,
          count: length(rows),
          last_at: rows |> Enum.map(&elem(&1, 0)) |> Enum.max()
        }
      end)
      |> Enum.sort_by(&{-&1.count, &1.text})

    rows
    |> log_counts()
    |> Map.merge(%{
      known: true,
      from: first,
      started:
        for({at, [:starts | rest], _} <- rows, do: %{at: at, after: before_it(rest)})
        |> Enum.take(@listed)
        |> Enum.reverse(),
      days: days,
      lines: Enum.take(kinds, @listed),
      more: max(length(kinds) - @listed, 0)
    })
  end

  defp before_it([:upgrades]), do: "upgrade"
  defp before_it([:stops]), do: "stop"
  defp before_it([:sudden]), do: "nothing"
  defp before_it([]), do: "unknown"

  defp log_counts(rows) do
    by = rows |> Enum.flat_map(&elem(&1, 1)) |> Enum.frequencies()
    for k <- ~w(starts upgrades sudden crashes errors warnings)a, into: %{}, do: {k, by[k] || 0}
  end

  # Equal lines are one, and a report can be passed on: a path names a person and their
  # projects. A line OTP cut in the middle of a character would not go into the reply's JSON.
  defp bare(text) do
    text
    |> String.replace_invalid()
    |> String.replace(~r/(?<![\w.])~?\/[^\s:;,]+(?: Support\/[^\s:;,]+)?/, "PATH")
    |> String.replace(~r/\d+/, "N")
    |> String.slice(0, 200)
  end

  # -- helpers ---------------------------------------------------------------------------------------

  @doc false
  def local_day(at), do: at |> local_time() |> String.slice(0, 10)

  @doc false
  def local_clock(at), do: at |> local_time() |> String.slice(11, 5)

  defp local_time(%DateTime{} = at) do
    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.to_string()
  end

  defp repo, do: Hub.repo()
end
