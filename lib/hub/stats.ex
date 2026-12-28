defmodule Hub.Stats do
  @moduledoc """
  A read-only summary of the ledger for `hub stats`: is the hub working. Counts, times and
  names only, never a request's, answer's or line's text; this hub's ledger, including calls
  peers sent here.

  For the last `days` days or the window starting at `since`:
  - `requests` and `lines`: how many, and how they stand now;
  - `delivery`: from `ask` to the callee taking it, by the callee's harness;
  - `answers_by_harness`: how many requests were taken and answered, and the median time
    from one to the other, excluding requests that say no answer is needed;
  - `between_harnesses`: the window's messages by the harness that wrote them and the one they
    went to, and how many went from one harness to another (`between/1`);
  - `answer`: from delivery to the answer; `answer_back`: from the answer to the asker
    taking it; `line_shown`: from `say` to the line being shown; `line_delay`: the same for
    quiet and waking lines and those said `if_idle` apart (how many shown, the median and the
    worst), as a quiet line waits for its receiver's next delivery or read;
  - `taken`: the requests taken, how many of them later than 5 minutes after the ask,
    the median and 90th percentile of ask to taken, by the kind of session that took them
    (`taken_kind/2`), and of the late ones how many had the callee active on the hub in
    between (it asked, answered or said something: a long turn, not an absent session);
  and, whatever their age:
  - `open_old`: open calls asked more than `older_minutes` ago, each with the age of its last
    `progress` line, and how many of all of them are `silent`: not held for a person, and no
    progress in the last `older_minutes`;
  - `retried`: requests with at least `attempts` delivery attempts, open now or asked in the
    window;
  - `unheard`: names online, other than people, with nothing listening and something waiting
    (`Hub.Presence.listening/1`, `Hub.waiting/0`);
  - `directory`: names known, online, offline, and offline names unseen for 7 days;
  - `reclaimed_often`: folder names taken again more than 10 times in the last hour
    (`reclaimed_often/1`), with their harness and how much those claims closed;
  - `all_time`: how much the hub was used since its first message (`all_time/1`);
  and how the hub is used, from `Hub.Usage`: `used` (how often, per day and name), `ignored`
  (what got no reaction within `overdue_minutes`) and `trouble` (failed, refused, crashed).
  `ignored.unshown` lists the lines not shown, each with why where the hub knows it
  (`why_unshown/1`).

  Each list is cut at 50, with how many more. Nothing is written or marked.
  """

  import Ecto.Query
  alias Hub.{Call, Endpoint, Event}

  @listed 50
  @unseen_days 7

  @delivery [{"under_10s", 10}, {"10s_to_5min", 300}, {"over_5min", nil}]
  @answer [{"under_1min", 60}, {"1_to_10min", 600}, {"10_to_60min", 3600}, {"over_1h", nil}]
  @back [{"under_10s", 10}, {"10s_to_1min", 60}, {"over_1min", nil}]
  @shown [{"under_10s", 10}, {"later", nil}]
  # a request taken later than this after its ask is `late`
  @late_s 300
  # A folder name taken again more often than this in one hour is named
  # (`reclaimed_often/1`): on a working hub a name is taken again a few times a day at most;
  # a program that starts a harness in one folder every minute makes 30 or more an hour.
  @reclaims_per_hour 10
  # the claims of each name in the last hour (`reclaim_logged/2`), and how many are kept; and
  # under `{:closed, name, second}` how much a claim closed (`reclaim_closed/2`)
  @reclaims Module.concat(__MODULE__, Reclaims)
  @claims_kept 200
  # what one name writes to another; a channel post goes to no one name
  @written [:requests, :answers, :lines, :notes]
  # an end of a message that is no known harness: nobody said which, or a name used only by the
  # `hub` command (a person, a script, or a session under a name of its own)
  @no_harness ["unknown", "cli"]
  # the late requests whose callee is looked up at once

  @doc """
  The defaults: a day's window, open calls older than an hour, ten attempts, half an hour
  without a sign of a taken request.
  """
  def defaults, do: %{days: 1, older_minutes: 60, attempts: 10, overdue_minutes: 30}

  @max_days 90
  @ranges %{
    "days" => 1..@max_days,
    "older_minutes" => 1..10_080,
    "attempts" => 1..10_000,
    "overdue_minutes" => 1..10_080
  }

  @doc """
  The options of a `stats` question (`days` or `since`, `older_minutes`, `attempts`,
  `overdue_minutes`; each left out is its default): `{:ok, opts}` or `{:error, why}`.
  `now` (UTC) is for tests.
  """
  def options(msg, now \\ DateTime.utc_now())

  def options(%{"since" => since, "days" => days}, _now)
      when not is_nil(since) and not is_nil(days),
      do: {:error, "stats: use either --since or --days, not both"}

  def options(%{"since" => text} = msg, now) when not is_nil(text) do
    with {:ok, opts} <- options(Map.delete(msg, "since"), now),
         {:ok, since} <- start_time(text, now) do
      cond do
        DateTime.compare(since, now) == :gt ->
          {:error, later_than_now(text, since, now)}

        DateTime.compare(since, DateTime.add(now, -@max_days, :day)) == :lt ->
          {:error, "stats: --since must be within the last #{@max_days} days"}

        true ->
          {:ok, Map.put(opts, :since, since)}
      end
    end
  end

  def options(msg, _now) when is_map(msg) do
    Enum.reduce_while(@ranges, {:ok, %{}}, fn {key, range}, {:ok, acc} ->
      case msg[key] do
        nil ->
          {:cont, {:ok, acc}}

        n when is_integer(n) ->
          if n in range,
            do: {:cont, {:ok, Map.put(acc, String.to_existing_atom(key), n)}},
            else: {:halt, {:error, out_of_range(key, range)}}

        _ ->
          {:halt, {:error, out_of_range(key, range)}}
      end
    end)
  end

  defp out_of_range(key, first..last//_),
    do: "stats: #{key} is a whole number from #{first} to #{last}"

  @bad_time "stats: --since takes today's local HH:MM or an ISO 8601 time with an offset"

  defp start_time(<<_::16, ?:, _::16>> = clock, now) do
    {today, _} = local(now)

    with {:ok, time} <- Time.from_iso8601(clock <> ":00"),
         [utc] <- :calendar.local_time_to_universal_time_dst({today, Time.to_erl(time)}) do
      DateTime.from_naive(NaiveDateTime.from_erl!(utc), "Etc/UTC")
    else
      # A skipped or repeated local minute needs an explicit offset.
      _ -> {:error, @bad_time}
    end
  end

  defp start_time(text, _now) do
    case is_binary(text) && DateTime.from_iso8601(text) do
      {:ok, at, _} -> {:ok, at}
      _ -> {:error, @bad_time}
    end
  end

  # HH:MM is today's, so one later than now most likely means yesterday's: written out, as
  # `options/2` takes it.
  defp later_than_now(<<_::16, ?:, _::16>> = clock, _since, now) do
    {today, {hour, minute, _}} = local(now)
    yesterday = today |> Date.from_erl!() |> Date.add(-1)

    "stats: --since #{clock} is later than now (#{two(hour)}:#{two(minute)}), and HH:MM is " <>
      "today's; for yesterday give the date too: --since #{with_offset(yesterday, clock)}"
  end

  defp later_than_now(_text, since, now) do
    "stats: --since #{DateTime.to_iso8601(since)} is later than now " <>
      "(#{now |> DateTime.truncate(:second) |> DateTime.to_iso8601()})"
  end

  # A local minute as ISO 8601. One that the clocks skipped has no offset of its own: UTC's.
  defp with_offset(date, clock) do
    local = NaiveDateTime.new!(date, Time.from_iso8601!(clock <> ":00"))

    case local |> NaiveDateTime.to_erl() |> :calendar.local_time_to_universal_time_dst() do
      [utc | _] ->
        minutes = local |> NaiveDateTime.diff(NaiveDateTime.from_erl!(utc)) |> div(60)
        sign = if minutes < 0, do: "-", else: "+"
        ahead = abs(minutes)
        "#{NaiveDateTime.to_iso8601(local)}#{sign}#{two(div(ahead, 60))}:#{two(rem(ahead, 60))}"

      [] ->
        NaiveDateTime.to_iso8601(local) <> "Z"
    end
  end

  defp local(%DateTime{} = at) do
    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
  end

  defp two(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc """
  The summary as a map of plain values (JSON-ready). `opts`: `days` (1 to 90) or `since` (UTC),
  `older_minutes` and `overdue_minutes` (1 to 10 080), `attempts` (1 to 10 000), `now` and
  `log_dir` (for tests).
  """
  def summary(opts \\ %{}) do
    %{opts: o, now: now, since: since, requests: requests, lines: lines} = read = read(opts)
    %{shown: shown, how: how, harness: harness, usage: usage} = read
    unshown = unshown(lines, shown, o.overdue_minutes, now)
    by_harness = Enum.group_by(requests, &(harness[&1.to_name] || &1.to_kind || "unknown"))

    %{
      host: Hub.host(),
      now: now,
      since: since,
      days: if(is_nil(o[:since]), do: o.days),
      older_minutes: o.older_minutes,
      attempts: o.attempts,
      requests: request_counts(requests),
      lines: line_counts(lines, shown),
      delivery:
        Map.new(by_harness, fn {h, rows} ->
          {h, buckets(rows, &span(&1.inserted_at, &1.delivered_at), @delivery)}
        end),
      answers_by_harness:
        Map.new(by_harness, fn {h, rows} -> {h, answers(rows, read.no_answer_needed)} end),
      between_harnesses: between(read),
      # answered calls only: every close stamps `answered_at` (expiry, cancel, failure) and a
      # cancel hands back at once; the rest count as not answered
      answer: buckets(requests, &answer_span/1, @answer),
      answer_back:
        buckets(
          Enum.filter(requests, &(&1.status == "answered")),
          &span(&1.answered_at, &1.answer_delivered_at),
          @back,
          "not_yet"
        ),
      line_shown: line_shown(lines, shown),
      line_delay: line_delay(lines, shown, quiet_lines(since)),
      taken: taken(requests, how, harness),
      open_old: open_old(now, o.older_minutes),
      retried: retried(since, o.attempts, now),
      unheard: unheard(),
      directory: directory(now),
      reminders: reminders(since),
      reclaimed_often: %{over_per_hour: @reclaims_per_hour, names: reclaimed_often(now)},
      all_time: now |> all_time() |> Map.put(:between_harnesses, between_ever())
    }
    |> Map.merge(usage)
    |> put_in([:ignored, :unshown], unshown)
  end

  @doc """
  The same window for showing to others (`hub stats --share`), with nothing in it that names
  anything of this machine: no hub name, host, folder, session, call id or text. `opts` as in
  `summary/1`, whose numbers these are.

  Every field is written out here, none copied from `summary/1`: what is added there does not
  get out through here. The only texts are dates, `from_time` and the harness names of
  `shared_harness/2`.
  - `period`: `days` (nil with `since`), the local dates `from` and `to`, and with `since`
    `from_time`, its local HH:MM (nil with `days`);
  - `requests`, `names`, `sessions`: counts;
  - `harnesses`: by the callee's harness, the requests, how long until they were taken, and the
    median and 90th percentile of it; `answer`: the same from there to the answer;
  - `between_harnesses`: as in `summary/1`, the pairs by `shared_harness/2`;
  - `lines`: how many, and for waking and quiet ones the median until shown;
  - `days`: for each local day the requests asked on it, and how many of them are answered;
  - `all_time`: since the first message, whatever the window: that day, the messages, the
    requests and how many of them are answered, and how many went between two harnesses.
  """
  def share(opts \\ %{}) do
    %{opts: o, now: now, since: since, requests: requests, lines: lines} = read = read(opts)
    %{shown: shown, harness: harness, usage: %{used: used}} = read
    period = %{from: Hub.Usage.local_day(since), to: Hub.Usage.local_day(now)}
    # here a line said `if_idle` is a quiet one
    quiet = since |> quiet_lines() |> Map.new(fn {id, _} -> {id, "quiet"} end)
    delay = line_delay(lines, shown, quiet)

    window =
      if o[:since],
        do: %{days: nil, from_time: Hub.Usage.local_clock(since)},
        else: %{days: o.days, from_time: nil}

    %{
      period: Map.merge(period, window),
      requests: request_counts(requests),
      names: used.names,
      sessions: used.sessions,
      harnesses:
        requests
        |> Enum.group_by(&shared_harness(harness[&1.to_name], &1.to_kind))
        |> Map.new(fn {h, rows} ->
          times = times(rows, &span(&1.inserted_at, &1.delivered_at), @delivery, "not_taken")
          replies = answers(rows, read.no_answer_needed)

          {h,
           Map.merge(times, %{
             "requests" => length(rows),
             "taken" => replies.taken,
             "answered" => replies.answered,
             "unanswered" => replies.unanswered,
             "median_answer_s" => replies.median_answer_s
           })}
        end),
      between_harnesses: read |> between() |> shared_between(),
      answer: times(requests, &answer_span/1, @answer, "not_answered"),
      lines: %{
        total: length(lines),
        shown: map_size(shown),
        waking: Map.take(delay["waking"], [:shown, :median_s]),
        quiet: Map.take(delay["quiet"], [:shown, :median_s])
      },
      days: per_day(requests, period),
      all_time: shared_all_time(all_time(now), between_ever())
    }
  end

  defp shared_all_time(a, b) do
    %{
      since: a.since,
      messages: a.messages,
      requests: a.requests,
      answered: a.answered,
      between_harnesses: %{messages: b.messages, across: b.across, unknown: b.unknown}
    }
  end

  # two harnesses of the person's own are both `other`, so `across` is not the sum of its pairs
  defp shared_between(b) do
    pairs =
      for p <- b.pairs, kind <- @written, p[kind] > 0 do
        {{shared_side(p.from), shared_side(p.to)}, kind, p[kind]}
      end

    %{messages: b.messages, across: b.across, unknown: b.unknown, pairs: pairs(pairs)}
  end

  defp shared_side("unknown"), do: "unknown"
  defp shared_side(side), do: shared_harness(side, nil)

  @shared_harnesses ~w(claude amp codex antigravity opencode cli person)

  # A harness is what its client says it is (`hub mcp --harness X`), so it can be a name of the
  # person's own: only the known ones are given.
  defp shared_harness(harness, _kind) when harness in @shared_harnesses, do: harness
  defp shared_harness(_harness, "amp_thread"), do: "amp"
  defp shared_harness(_harness, "codex_thread"), do: "codex"
  defp shared_harness(_harness, _kind), do: "other"

  defp times(rows, span, limits, missing) do
    spans = rows |> Enum.map(span) |> Enum.reject(&is_nil/1) |> Enum.sort()

    rows
    |> buckets(span, limits, missing)
    |> Map.merge(%{"median_s" => percentile(spans, 50), "p90_s" => percentile(spans, 90)})
  end

  defp per_day(requests, %{from: from, to: to}) do
    by = Enum.group_by(requests, &Hub.Usage.local_day(&1.inserted_at))

    for date <- Date.range(Date.from_iso8601!(from), Date.from_iso8601!(to)) do
      date = Date.to_iso8601(date)
      rows = by[date] || []

      %{
        date: date,
        requests: length(rows),
        answered: Enum.count(rows, &(&1.status == "answered"))
      }
    end
  end

  # the window's rows, read once for all the parts
  defp read(opts) do
    o = Map.merge(defaults(), Map.new(opts))
    now = Map.get(o, :now) || DateTime.utc_now()
    since = o[:since] || DateTime.add(now, -o.days, :day)

    calls =
      repo().all(
        from c in Call,
          where: c.inserted_at >= ^since,
          select: %{
            id: c.id,
            status: c.status,
            from_name: c.from_name,
            from_kind: c.from_kind,
            from_via: c.from_via,
            from_session: c.from_session,
            to_name: c.to_name,
            to_kind: c.to_kind,
            to_session: c.to_session,
            parent_call_id: c.parent_call_id,
            answer_from: c.answer_from,
            last_error: c.last_error,
            inserted_at: c.inserted_at,
            delivered_at: c.delivered_at,
            answered_at: c.answered_at,
            answer_delivered_at: c.answer_delivered_at
          }
      )

    {lines, requests} = Enum.split_with(calls, &(&1.status == "said"))
    harness = harnesses(calls)
    # only the lines counted here: one said after the first query is in neither
    shown = since |> shown_at() |> Map.take(Enum.map(lines, & &1.id))
    how = delivered_how(since)
    no_answer_needed = Hub.Usage.no_answer_needed(since)

    usage =
      Hub.Usage.parts(calls, shown, Map.new(how, fn {id, {at, _}} -> {id, at} end), %{
        now: now,
        since: since,
        no_answer_needed: no_answer_needed,
        after_minutes: o.overdue_minutes,
        old_before: old_before(now, o.older_minutes),
        log_dir: Map.get_lazy(o, :log_dir, &Hub.LogFile.kept_in/0)
      })

    %{
      opts: o,
      now: now,
      since: since,
      requests: requests,
      lines: lines,
      no_answer_needed: no_answer_needed,
      harness: harness,
      shown: shown,
      how: how,
      usage: usage
    }
  end

  @doc """
  The requests an idle session was reminded of since `since` (`Hub.still_open/3`), by what came
  after the reminder: `answered`; else `sign`, a progress line or a hold; else `open`, still
  open without one; else `closed`, with no answer (cancelled, expired, failed).
  """
  def reminders(since) do
    rows =
      repo().all(
        from e in Event,
          join: c in Call,
          on: c.id == e.call_id,
          where: e.kind == "reminded" and e.inserted_at >= ^since,
          order_by: [desc: e.id],
          select: {c.id, %{at: e.inserted_at, status: c.status, answered_at: c.answered_at}}
      )
      # the first one, should a request have two
      |> Map.new()

    signs =
      repo().all(
        from e in Event,
          join: s in Event,
          on: s.call_id == e.call_id and s.id > e.id,
          where:
            e.kind == "reminded" and e.inserted_at >= ^since and s.kind in ["progress", "held"],
          distinct: true,
          select: s.call_id
      )
      |> MapSet.new()

    ends =
      Enum.frequencies_by(rows, fn {id, r} ->
        cond do
          r.status == "answered" and DateTime.compare(r.answered_at, r.at) != :lt -> :answered
          id in signs -> :sign
          r.status in Call.open_statuses() -> :open
          true -> :closed
        end
      end)

    Map.merge(%{sent: map_size(rows), answered: 0, sign: 0, open: 0, closed: 0}, ends)
  end

  # the last days `all_time/1` gives one by one
  @recent_days 14

  # One statement, so one state of the ledger: of a message written between two of them the
  # sum would know and its part not.
  @ever """
  SELECT 'status', status, NULL, count(*) FROM hub_calls GROUP BY status
  UNION ALL
  SELECT 'call', NULL, date(inserted_at, 'localtime'), count(*) FROM hub_calls GROUP BY 3
  UNION ALL
  SELECT kind, NULL, date(inserted_at, 'localtime'), count(*) FROM hub_events
  WHERE kind IN ('answered', 'note', 'posted') GROUP BY kind, 3
  """

  @doc """
  How much the hub was used since its first message, whatever the window. The ledger loses no
  call and no event, so this is all of it. A message is a request, an answer, a line, a note or
  a channel post, each counted once.
  - `since`: the local day of the first one (nil: none yet), `days` from it to today, and
    `active_days`, those with a message;
  - `messages`, and what they are: `requests` (`answered`: how many of them are), `answers`,
    `lines`, `notes`, `posts`;
  - `busiest`: the day with most messages; `per_active_day`: their median over the active days;
    `recent`: for each of the last #{@recent_days} days how many;
  - `sessions`: how many are recorded on either end of a call, which does not say that they took
    it; known only from `sessions_since` on (the ledger's calls before it name none);
  - `ledger_bytes`: the database's size.

  Each count is read from an index alone, never a call's row, which holds its text.
  """
  def all_time(now) do
    rows = repo().query!(@ever).rows
    by_status = for ["status", status, _, n] <- rows, into: %{}, do: {status, n}
    calls = by_status |> Map.values() |> Enum.sum()
    lines = Map.get(by_status, "said", 0)
    dated = for [kind, _, day, n] <- rows, kind != "status", do: {kind, day, n}

    sum_by = fn at ->
      Enum.reduce(dated, %{}, fn {_, _, n} = row, acc ->
        Map.update(acc, elem(row, at), n, &(&1 + n))
      end)
    end

    {by_kind, by_day} = {sum_by.(0), sum_by.(1)}

    today = now |> Hub.Usage.local_day() |> Date.from_iso8601!()
    since = by_day |> Map.keys() |> Enum.min(fn -> nil end)

    Map.merge(sessions_ever(), %{
      since: since,
      days: if(since, do: max(Date.diff(today, Date.from_iso8601!(since)) + 1, 1), else: 0),
      active_days: map_size(by_day),
      messages: by_day |> Map.values() |> Enum.sum(),
      requests: calls - lines,
      answered: Map.get(by_status, "answered", 0),
      answers: Map.get(by_kind, "answered", 0),
      lines: lines,
      notes: Map.get(by_kind, "note", 0),
      posts: Map.get(by_kind, "posted", 0),
      busiest: busiest(by_day),
      per_active_day: by_day |> Map.values() |> Enum.sort() |> percentile(50),
      recent:
        for back <- (@recent_days - 1)..0//-1 do
          day = today |> Date.add(-back) |> Date.to_iso8601()
          %{day: day, messages: Map.get(by_day, day, 0)}
        end,
      ledger_bytes: ledger_bytes()
    })
  end

  # the earliest of them when several days had as many
  defp busiest(by_day) when map_size(by_day) == 0, do: nil

  defp busiest(by_day) do
    {day, n} = Enum.min_by(by_day, fn {day, n} -> {-n, day} end)
    %{day: day, messages: n}
  end

  # `+id`: a plain min(id) walks the calls themselves, texts and all, up to the first with a
  # session; this reads the index
  defp sessions_ever do
    [[sessions, first]] =
      repo().query!("""
      SELECT (SELECT count(*) FROM (
                SELECT from_session FROM hub_calls WHERE from_session IS NOT NULL
                UNION SELECT to_session FROM hub_calls WHERE to_session IS NOT NULL)),
             (SELECT inserted_at FROM hub_calls WHERE id = (SELECT min(id) FROM (
                SELECT min(+id) AS id FROM hub_calls WHERE from_session IS NOT NULL
                UNION ALL SELECT min(+id) FROM hub_calls WHERE to_session IS NOT NULL)))
      """).rows

    %{sessions: sessions, sessions_since: first && Hub.Usage.local_day(to_datetime(first))}
  end

  defp ledger_bytes do
    [[bytes]] =
      repo().query!("SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()").rows

    bytes
  end

  @doc "How many times in an hour a name may be taken again before `reclaimed_often/1` names it."
  def reclaims_per_hour, do: @reclaims_per_hour

  @doc """
  The folder names taken again more than #{@reclaims_per_hour} times in the hour before `now`
  (a claim by `Hub.Tools` of a name whose holder is gone: another session's, or the same
  session's in a new process), most first, each
  `%{name, harness, last_hour, closed}`, at most #{@listed}. A program that starts a harness in
  one folder again and again (a script or a schedule running `agy -p`): each run is a new
  session and takes the name, and a request to the name that waited between two runs fails
  (`Hub.reclaimed/1`). `closed` is how many requests, answers and lines those claims closed
  (`reclaim_closed/2`), 0 when none; nil when not known: the events have claims this hub did
  not count, from before it started. Not every claim has its `endpoint_reclaimed` event
  (`reclaim_logged/2`): the count is the larger of the hour's events, read by the
  `(kind, inserted_at)` index, and the claims this hub counted since it started.
  """
  def reclaimed_often(now \\ DateTime.utc_now()) do
    hour_ago = DateTime.add(now, -3600, :second)
    counted = reclaims_counted(DateTime.to_unix(now))

    logged =
      repo().all(
        from e in Event,
          where:
            e.kind == "endpoint_reclaimed" and e.inserted_at >= ^hour_ago and
              e.inserted_at <= ^now,
          select: e.meta
      )
      |> Enum.flat_map(fn
        %{"name" => name} when is_binary(name) -> [name]
        _ -> []
      end)
      |> Enum.frequencies()

    counts =
      logged
      |> Map.merge(counted, fn _, a, b -> max(a, b) end)
      |> Enum.filter(fn {_, n} -> n > @reclaims_per_hour end)
      |> Enum.sort_by(fn {name, n} -> {-n, name} end)
      |> Enum.take(@listed)

    harness = counts |> Enum.map(&elem(&1, 0)) |> Hub.harnesses()
    closed = reclaims_closed(DateTime.to_unix(now))

    for {name, n} <- counts do
      none = if Map.get(logged, name, 0) <= Map.get(counted, name, 0), do: 0

      %{name: name, harness: harness[name], last_hour: n, closed: Map.get(closed, name, none)}
    end
  end

  @doc false
  def create_table do
    if :ets.whereis(@reclaims) == :undefined,
      do: :ets.new(@reclaims, [:named_table, :public, :set])
  end

  @doc """
  Count a claim of `name` (`reclaimed_often/1`) and say how many claims an event logged for it
  now stands for, 0 when none is due: `always`, or the first of the name since this hub started
  or in an hour. Counted in memory: the ledger's events are never changed, so what came in
  between goes with the next one.
  """
  def reclaim_logged(name, always, now \\ System.system_time(:second)) do
    {logged_at, unlogged, claims} =
      case :ets.lookup(@reclaims, name) do
        [{_, logged_at, unlogged, claims}] -> {logged_at, unlogged + 1, claims}
        [] -> {nil, 1, []}
      end

    claims = [now | Enum.filter(claims, &(&1 > now - 3600))] |> Enum.take(@claims_kept)
    due? = always or is_nil(logged_at) or now - logged_at >= 3600

    :ets.insert(
      @reclaims,
      {name, if(due?, do: now, else: logged_at), if(due?, do: 0, else: unlogged), claims}
    )

    if due?, do: unlogged, else: 0
  rescue
    # no hub tree (a mix task): nothing counted
    ArgumentError -> 1
  end

  @doc """
  Count what a claim of `name` closed: requests failed or withdrawn, answers and lines dropped
  (`Hub.reclaimed/1`). In memory and for an hour, as the claims are.
  """
  def reclaim_closed(name, n, now \\ System.system_time(:second))
  def reclaim_closed(_name, 0, _now), do: :ok

  def reclaim_closed(name, n, now) do
    old = [{{{:closed, :_, :"$1"}, :_}, [{:"=<", :"$1", now - 3600}], [true]}]
    :ets.select_delete(@reclaims, old)
    key = {:closed, name, now}
    :ets.update_counter(@reclaims, key, n, {key, 0})
    :ok
  rescue
    # no hub tree (a mix task): nothing counted
    ArgumentError -> :ok
  end

  defp reclaims_closed(now) do
    for {{:closed, name, at}, n} <- :ets.tab2list(@reclaims),
        at > now - 3600 and at <= now,
        reduce: %{},
        do: (closed -> Map.update(closed, name, n, &(&1 + n)))
  rescue
    ArgumentError -> %{}
  end

  defp reclaims_counted(now) do
    for {name, _, _, claims} <- :ets.tab2list(@reclaims),
        n = Enum.count(claims, &(&1 > now - 3600 and &1 <= now)),
        n > 0,
        into: %{},
        do: {name, n}
  rescue
    ArgumentError -> %{}
  end

  # -- requests and lines --------------------------------------------------------------------

  defp request_counts(requests) do
    by = Enum.frequencies_by(requests, & &1.status)

    %{
      total: length(requests),
      answered: Map.get(by, "answered", 0),
      open: Map.get(by, "pending", 0) + Map.get(by, "delivered", 0),
      pending: Map.get(by, "pending", 0),
      expired: Map.get(by, "expired", 0),
      cancelled: Map.get(by, "cancelled", 0),
      failed: Map.get(by, "failed", 0)
    }
  end

  defp line_counts(lines, shown) do
    %{total: length(lines), shown: map_size(shown), not_shown: length(lines) - map_size(shown)}
  end

  defp answer_span(%{status: "answered"} = c),
    do: span(c.delivered_at || c.inserted_at, c.answered_at)

  defp answer_span(_call), do: nil

  defp line_shown(lines, shown) do
    buckets(lines, &span(&1.inserted_at, shown[&1.id]), @shown)
  end

  # From `say` to shown, by how the line was said (`quiet_lines/1`): a waking line is offered at
  # once, a quiet one goes along with its receiver's next delivery or read, and one said
  # `if_idle` wakes a receiver that sits idle, or is shown in its turn.
  defp line_delay(lines, shown, how) do
    by = Enum.group_by(lines, &Map.get(how, &1.id, "waking"))
    Map.new(~w(quiet if_idle waking), &{&1, delay(by[&1] || [], shown)})
  end

  defp delay(lines, shown) do
    spans =
      lines
      |> Enum.map(&span(&1.inserted_at, shown[&1.id]))
      |> Enum.reject(&is_nil/1)
      |> Enum.sort()

    %{
      shown: length(spans),
      not_shown: length(lines) - length(spans),
      median_s: percentile(spans, 50),
      worst_s: List.last(spans)
    }
  end

  # the lines of the window that wake nobody, or only one that sits idle: "quiet" or "if_idle" by
  # id (their `line` event's meta)
  defp quiet_lines(since) do
    repo().all(
      from e in Event,
        join: c in Call,
        on: c.id == e.call_id,
        where:
          c.status == "said" and c.inserted_at >= ^since and e.kind == "line" and
            fragment("json_extract(?, '$.quiet') = 1", e.meta),
        select: {e.call_id, fragment("json_extract(?, '$.if_idle')", e.meta)}
    )
    |> Map.new(fn {id, if_idle} -> {id, if(if_idle == 1, do: "if_idle", else: "quiet")} end)
  end

  # the first `line_shown` of each line said in the window
  defp shown_at(since) do
    repo().all(
      from e in Event,
        join: c in Call,
        on: c.id == e.call_id,
        where:
          c.status == "said" and c.inserted_at >= ^since and e.kind == "line_shown" and
            e.inserted_at >= ^since,
        group_by: e.call_id,
        select: {e.call_id, min(e.inserted_at)}
    )
    |> Map.new(fn {id, at} -> {id, to_datetime(at)} end)
  end

  # -- times -----------------------------------------------------------------------------------

  defp answers(rows, no_answer_needed) do
    taken = for c <- rows, c.delivered_at, not MapSet.member?(no_answer_needed, c.id), do: c
    answered = Enum.filter(taken, &(&1.status == "answered"))
    times = for c <- answered, seconds = answer_span(c), do: seconds

    %{
      taken: length(taken),
      answered: length(answered),
      unanswered: length(taken) - length(answered),
      median_answer_s: percentile(Enum.sort(times), 50)
    }
  end

  # rows counted by the bucket their span falls in; a span not there yet is `never`
  defp buckets(rows, span, limits, missing \\ "never") do
    zero = Map.new([missing | Enum.map(limits, &elem(&1, 0))], &{&1, 0})

    Enum.reduce(rows, zero, fn row, acc ->
      key =
        case span.(row) do
          nil -> missing
          s -> Enum.find_value(limits, fn {k, max} -> if is_nil(max) or s < max, do: k end)
        end

      Map.update!(acc, key, &(&1 + 1))
    end)
  end

  @doc false
  def span(_from, nil), do: nil
  def span(nil, _to), do: nil
  def span(from, to), do: max(DateTime.diff(to, from, :millisecond), 0) / 1000

  # -- between harnesses -------------------------------------------------------------------------

  # The window's messages by the harnesses at their two ends, the busiest pair first. Each is
  # counted once, for the harness that wrote it: a request, a line and a note (only the asker
  # writes one) go from the call's asker to its callee, an answer goes back. `across`: from one
  # harness to another; `unknown`: an end is none the hub knows of (`@no_harness`), so neither
  # across nor within one.
  defp between(%{requests: requests, lines: lines, harness: harness, since: since}) do
    said =
      for {kind, calls} <- [requests: requests, lines: lines], c <- calls do
        {ends(c.from_via, c.from_kind, harness[c.to_name], c.to_kind), kind, 1}
      end

    # written in the window, whenever their call was asked
    written =
      repo().all(
        from e in Event,
          join: c in Call,
          on: c.id == e.call_id,
          left_join: p in Endpoint,
          on: p.name == c.to_name,
          where: e.kind in ["answered", "note"] and e.inserted_at >= ^since,
          group_by: [e.kind, c.from_via, c.from_kind, p.harness, c.to_kind],
          select: {e.kind, c.from_via, c.from_kind, p.harness, c.to_kind, count(e.id)}
      )
      |> Enum.map(fn
        {"note", via, from, harness, to, n} ->
          {ends(via, from, harness, to), :notes, n}

        {"answered", via, from, harness, to, n} ->
          {asker, callee} = ends(via, from, harness, to)
          {{callee, asker}, :answers, n}
      end)

    all = said ++ written
    all |> Enum.map(fn {ends, _, n} -> {ends, n} end) |> crossing() |> Map.put(:pairs, pairs(all))
  end

  # The same of the whole ledger, without the pairs. `from_via` is in no index, so unlike
  # `all_time/1` this reads the row of every call, up to its text, which comes after these
  # columns: what it costs grows with the ledger.
  @between_ever """
  SELECT c.from_via, c.from_kind, p.harness, c.to_kind, count(*)
  FROM hub_calls c LEFT JOIN hub_endpoints p ON p.name = c.to_name GROUP BY 1, 2, 3, 4
  UNION ALL
  SELECT c.from_via, c.from_kind, p.harness, c.to_kind, count(*)
  FROM hub_events e JOIN hub_calls c ON c.id = e.call_id
  LEFT JOIN hub_endpoints p ON p.name = c.to_name
  WHERE e.kind IN ('answered', 'note') GROUP BY 1, 2, 3, 4
  """

  defp between_ever do
    for(
      [via, from, harness, to, n] <- repo().query!(@between_ever).rows,
      do: {ends(via, from, harness, to), n}
    )
    |> crossing()
  end

  defp crossing(rows) do
    sum = fn rows -> rows |> Enum.map(&elem(&1, 1)) |> Enum.sum() end

    {unknown, known} =
      Enum.split_with(rows, fn {{from, to}, _} -> from in @no_harness or to in @no_harness end)

    %{
      messages: sum.(rows),
      across: known |> Enum.filter(fn {{from, to}, _} -> from != to end) |> sum.(),
      unknown: sum.(unknown)
    }
  end

  defp pairs(rows) do
    none = Map.new(@written, &{&1, 0})

    rows
    |> Enum.group_by(&elem(&1, 0), fn {_, kind, n} -> {kind, n} end)
    |> Enum.map(fn {{from, to}, counts} ->
      counts
      |> Enum.reduce(none, fn {kind, n}, acc -> Map.update!(acc, kind, &(&1 + n)) end)
      |> Map.merge(%{
        from: from,
        to: to,
        messages: counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      })
    end)
    |> Enum.sort_by(&{-&1.messages, &1.from, &1.to})
  end

  # The asker's harness is on the call, the callee's is what its name last attached with, as in
  # `delivery`.
  defp ends(via, from_kind, harness, to_kind), do: {side(via, from_kind), side(harness, to_kind)}

  # on another machine: `from_via` has that machine's name, and no harness
  defp side(_harness, "peer"), do: "unknown"
  # a thread the hub runs, whatever a command from its shell attached as
  defp side(_harness, "amp_thread"), do: "amp"
  defp side(_harness, "codex_thread"), do: "codex"
  # a name the hub has forgotten, or one that never said its harness: the hub writes "session"
  # for it, and `hub mcp` without `--harness` attaches as "mcp"
  defp side(harness, _kind) when harness in [nil, "session", "mcp"], do: "unknown"
  defp side(harness, _kind), do: harness

  # -- taken late --------------------------------------------------------------------------------

  defp taken(requests, how, harness) do
    # taken when first delivered: a request delivered again keeps its first time and taker
    taken =
      for c <- requests, c.delivered_at do
        {at, meta} = Map.get(how, c.id, {c.delivered_at, nil})

        %{
          id: c.id,
          to_name: c.to_name,
          to_kind: c.to_kind,
          to_harness: harness[c.to_name],
          asked_at: c.inserted_at,
          taken_at: at,
          how: meta
        }
      end

    late = Enum.filter(taken, &late?/1)
    active = active_between(late)

    by_kind =
      taken
      |> Enum.group_by(&taken_kind(&1, &1.how))
      |> Map.new(fn {kind, rows} -> {kind, taken_summary(rows, active)} end)

    taken
    |> taken_summary(active)
    |> Map.merge(%{late_after_s: @late_s, by_kind: by_kind})
  end

  defp taken_summary(rows, active) do
    spans = rows |> Enum.map(&span(&1.asked_at, &1.taken_at)) |> Enum.sort()
    late = Enum.filter(rows, &late?/1)

    %{
      taken: length(rows),
      late: length(late),
      late_active: Enum.count(late, &MapSet.member?(active, &1.id)),
      median_s: percentile(spans, 50),
      p90_s: percentile(spans, 90)
    }
  end

  defp late?(r), do: span(r.asked_at, r.taken_at) > @late_s

  @doc false
  # nearest rank: the value at or below which p % of them lie; nil when there are none
  def percentile([], _p), do: nil
  def percentile(sorted, p), do: Enum.at(sorted, max(ceil(p * length(sorted) / 100) - 1, 0))

  @doc """
  The kind of session that took a request, from the call and the `delivered` event's meta
  (what the taking connection said at attach, `Hub.Presence.takers/4`, `inbox`):
  `hub_run` (an Amp or Codex thread: the hub runs a turn), `claude_code`,
  `codex_push` (taken by a Codex session's push), `codex_inbox` (taken by a Codex session
  by `inbox` or a wait: a plain `codex`, or one whose push was not on), `amp`,
  `antigravity`, `person` (a registered person reading by CLI), `other` (another harness),
  `unknown` (the ledger does not say: rows from
  before the harness was kept, or a connection that named none, as a `hub` command run from a
  plain shell).
  """
  def taken_kind(%{to_kind: kind}, _how) when kind in ~w(amp_thread codex_thread),
    do: "hub_run"

  # The taking connection says `cli`; only the registered name tells us it is a person.
  def taken_kind(%{to_kind: "session", to_harness: "person"}, _how), do: "person"

  def taken_kind(_call, %{"harness" => "codex"} = how),
    do: if(how["how"] == "push", do: "codex_push", else: "codex_inbox")

  def taken_kind(_call, %{"harness" => h}) when is_binary(h) do
    case h do
      "claude" -> "claude_code"
      "amp" -> "amp"
      "antigravity" -> "antigravity"
      "person" -> "person"
      _ -> "other"
    end
  end

  def taken_kind(_call, _how), do: "unknown"

  # the first `delivered` event of each request asked in the window, when and how: from its
  # calls (by time), then their events (by call), as SQLite keeps a CROSS JOIN's order; newest
  # first, so `Map.new/2` keeps the first (as `Hub`'s `first_events/2` reads them)
  defp delivered_how(since) do
    repo().all(
      from c in Call,
        cross_join: e in Event,
        where:
          c.inserted_at >= ^since and c.status != "said" and e.call_id == c.id and
            e.kind == "delivered",
        order_by: [desc: e.id],
        select: {c.id, e.inserted_at, e.meta}
    )
    |> Map.new(fn {id, at, meta} -> {id, {at, if(is_map(meta), do: meta, else: %{})}} end)
  end

  # The late requests whose callee was active on the hub between the ask and taking it: it
  # asked or said something (a call from its name), or answered a call to it. One read of each
  # kind per callee, over the span of its late requests, by index (`(from_name, inserted_at)`,
  # `(to_name, status)`), and only the times: matched to each request here.
  defp active_between(late) do
    late
    |> Enum.group_by(& &1.to_name)
    |> Enum.flat_map(fn {name, rows} ->
      from = rows |> Enum.map(& &1.asked_at) |> Enum.min(DateTime)
      to = rows |> Enum.map(& &1.taken_at) |> Enum.max(DateTime)
      times = activity(name, from, to)
      for r <- rows, Enum.any?(times, &between?(&1, r.asked_at, r.taken_at)), do: r.id
    end)
    |> MapSet.new()
  end

  defp activity(name, from, to) do
    asked =
      repo().all(
        from o in Call,
          where: o.from_name == ^name and o.inserted_at > ^from and o.inserted_at < ^to,
          select: o.inserted_at
      )

    answered =
      repo().all(
        from a in Call,
          where:
            a.to_name == ^name and a.status == "answered" and a.answered_at > ^from and
              a.answered_at < ^to,
          select: a.answered_at
      )

    asked ++ answered
  end

  defp between?(at, from, to),
    do: DateTime.compare(at, from) == :gt and DateTime.compare(at, to) == :lt

  # -- whatever their age ----------------------------------------------------------------------

  # an open request asked before this is one of `open_old`
  defp old_before(now, minutes), do: DateTime.add(now, -minutes * 60, :second)

  # Counted over all of them. The list takes the silent ones first when it is cut: they are the
  # ones a page marks.
  defp open_old(now, minutes) do
    before = old_before(now, minutes)

    query =
      from c in Call,
        where: c.status in ^Call.open_statuses() and c.inserted_at < ^before

    progress = last_progress(query)

    {silent, rest} =
      from(c in query, order_by: c.id, select: {c.id, c.held_at})
      |> repo().all()
      |> Enum.split_with(fn {id, held_at} ->
        at = progress[id]
        is_nil(held_at) and (is_nil(at) or DateTime.compare(at, before) == :lt)
      end)

    ids = for {id, _} <- Enum.take(silent ++ rest, @listed), do: id
    silent = MapSet.new(silent, &elem(&1, 0))
    %{calls: calls} = listed(from(c in Call, where: c.id in ^ids), now, asc: :id)

    calls =
      for c <- calls do
        at = progress[c.call_id]

        Map.merge(c, %{
          progress_age_s: at && age(at, now),
          silent: MapSet.member?(silent, c.call_id)
        })
      end

    all = MapSet.size(silent) + length(rest)
    %{calls: calls, more: all - length(ids), silent: MapSet.size(silent)}
  end

  # when each of these calls last got a `progress` line; its text stays with the two it concerns
  # (`status`). By the call's index: SQLite may otherwise read every progress event.
  defp last_progress(calls) do
    repo().all(
      from e in Event,
        hints: ["INDEXED BY hub_events_call_id_index"],
        where: e.call_id in subquery(from c in calls, select: c.id) and e.kind == "progress",
        group_by: e.call_id,
        select: {e.call_id, max(e.inserted_at)}
    )
    |> Map.new(fn {id, at} -> {id, to_datetime(at)} end)
  end

  # The lines behind `ignored.lines_not_shown`: those that can still be shown first, then the
  # oldest first.
  defp unshown(lines, shown, minutes, now) do
    late =
      for l <- lines,
          not Map.has_key?(shown, l.id),
          span(l.inserted_at, now) >= minutes * 60,
          do: l.id

    waiting = if late == [], do: MapSet.new(), else: still_offered(now)
    {first, over} = late |> Enum.sort() |> Enum.split_with(&MapSet.member?(waiting, &1))
    listed = Enum.take(first ++ over, @listed)
    rows = repo().all(from c in Call, where: c.id in ^listed) |> Map.new(&{&1.id, &1})

    calls =
      for id <- listed, c = rows[id] do
        %{
          call_id: id,
          from: c.from_name,
          to: c.to_name,
          age_s: age(c.inserted_at, now),
          why: if(MapSet.member?(waiting, id), do: why_unshown(c), else: "over")
        }
      end

    %{calls: calls, more: length(late) - length(listed)}
  end

  defp still_offered(now),
    do: from(c in Hub.unseen_lines_query(now), select: c.id) |> repo().all() |> MapSet.new()

  # Why a line its receiver can still get is not shown yet, from how its receiver stands now
  # (`Hub.Tools.callee/2`):
  # - "offline": no connection to the hub;
  # - "if_idle": it wakes its receiver once that one sits idle, and goes along as a quiet one;
  # - "quiet": it wakes nobody and goes along with what reaches its receiver next;
  # - "antigravity": a conversation that does not wait in `listen`: it is told at its next turn;
  # - "wake_cap": held until its receiver may be woken again;
  # - "listener_ended": its last wait ended, and it gets the line when it waits again;
  # - "not_listening": connected, and nothing there takes a line now;
  # - "listening": something there takes lines and has not taken this one: the one that is stuck.
  # "over", above: a day old, or dropped when another session took the name.
  defp why_unshown(%Call{} = line) do
    marks = Hub.line_marks(line)

    case Hub.Tools.callee(line, :status) do
      %{state: "offline"} -> "offline"
      _ when marks.if_idle -> "if_idle"
      _ when marks.quiet -> "quiet"
      %{state: state} when state in ["antigravity", "wake_cap", "listener_ended"] -> state
      %{state: state} when state in ["waiting", "push"] -> takes_lines(line)
      _ -> "not_listening"
    end
  end

  # a push connection can take requests and no lines (a client older than lines): known of a
  # name, not of one session of it
  defp takes_lines(%Call{to_name: name, to_session: nil}) do
    if Hub.Presence.listening(name, "line") == "none", do: "not_listening", else: "listening"
  end

  defp takes_lines(_bound), do: "listening"

  defp retried(since, attempts, now) do
    query =
      from c in Call,
        where:
          c.status != "said" and c.attempts >= ^attempts and
            (c.status in ^Call.open_statuses() or c.inserted_at >= ^since)

    listed(query, now, desc: :attempts, asc: :id)
  end

  defp listed(query, now, order) do
    total = repo().aggregate(query, :count)

    calls =
      repo().all(
        from c in query,
          order_by: ^order,
          limit: @listed,
          select: %{
            call_id: c.id,
            from: c.from_name,
            to: c.to_name,
            status: c.status,
            attempts: c.attempts,
            asked_at: c.inserted_at,
            held_at: c.held_at
          }
      )
      |> Enum.map(fn c ->
        c
        |> Map.put(:held, c.held_at != nil)
        |> Map.put(:age_s, age(c.asked_at, now))
        |> Map.delete(:held_at)
      end)

    %{calls: calls, more: max(total - length(calls), 0)}
  end

  defp unheard do
    waiting = Hub.waiting()

    names =
      for name <- Enum.sort(Hub.Presence.online_names()),
          n = waiting[name],
          is_integer(n) and n > 0,
          Hub.Presence.listening(name) == "none",
          do: %{name: name, waiting: n}

    # People check manually; no listener is expected, even during a CLI connection.
    harness = Hub.harnesses(Enum.map(names, & &1.name))
    names = Enum.reject(names, &(harness[&1.name] == "person"))

    %{names: Enum.take(names, @listed), more: max(length(names) - @listed, 0)}
  end

  defp directory(now) do
    online = MapSet.new(Hub.Presence.online_names())
    unseen_before = DateTime.add(now, -@unseen_days * 86_400, :second)

    rows =
      repo().all(
        from e in Endpoint, select: %{name: e.name, seen: e.last_seen_at, at: e.updated_at}
      )

    offline = Enum.reject(rows, &MapSet.member?(online, &1.name))

    # connected now (`Hub.Presence`): `agents` also calls hub-run Amp and Codex threads
    # online, which are woken per request and never connected
    %{
      known: length(rows),
      connected: Enum.count(rows, &MapSet.member?(online, &1.name)),
      not_connected: length(offline),
      unseen_7_days:
        Enum.count(offline, &(DateTime.compare(&1.seen || &1.at, unseen_before) == :lt)),
      # folder names the hub forgot after `pruned_after_days` unseen (`Hub.prune_endpoints/1`), ever
      pruned:
        repo().all(from v in Event, where: v.kind == "endpoints_pruned", select: v.meta)
        |> Enum.map(&(&1["count"] || &1[:count] || 0))
        |> Enum.sum(),
      pruned_after_days: Hub.prune_after_days()
    }
  end

  # -- helpers ---------------------------------------------------------------------------------

  defp harnesses(calls) do
    calls |> Enum.map(& &1.to_name) |> Enum.uniq() |> Hub.harnesses()
  end

  defp age(at, now), do: max(DateTime.diff(now, at, :second), 0)

  defp to_datetime(%DateTime{} = at), do: at
  defp to_datetime(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp to_datetime(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> dt
      _ -> at |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!("Etc/UTC")
    end
  end

  defp repo, do: Hub.repo()
end
