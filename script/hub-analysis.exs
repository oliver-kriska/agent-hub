# How the hub's deliveries fared in the sessions they went to: a tool for someone who works on
# the hub. It reads the ledger and the hub's log. Only --projects adds Claude Code transcripts:
#
#   mix run --no-start script/hub-analysis.exs [--since TIME] [--until TIME] [--session WHICH]
#       [--db FILE] [--log DIR] [--projects DIR] [--json]
#
#   --since, --until   a date (UTC; --until takes that whole day) or an ISO 8601 time with an
#                      offset; the last 24 hours by default
#   --session          one session: its id, the id's start, or a hub name it had
#   --db               the installed ledger in place (HUB_HOME's when set) or a test ledger
#   --log              the folder of the hub's log (`logs` beside the ledger by default)
#   --projects         one project's transcript folder, or ~/.claude/projects for all projects
#                      with the machine owner's permission. Reads tool inputs and message text
#                      for hub commands, deliveries, call ids and errors. Omit to skip transcripts.
#   --json             everything as one JSON object
#
# The refusals counted in the ledger and the hub's log are the whole hub's, with --session too.
#
# It answers: which deliveries by hook did the model get to see, and which did Claude Code
# withhold; how much do agents poll; what errors did the hub give them; which limits did they
# meet; and which names do not fit the session behind them. `hub stats` has the counts that need
# the ledger alone.
#
# The output holds counts, ids, names, times and the words the hub refuses with, never a
# message's text. What it reads in a transcript is Claude Code's own format, which changes between
# versions: a count of 0 where the ledger has deliveries (`no wake`) may mean that it changed.
#
# The last line runs it; test/script/hub_analysis_test.exs compiles the file without it.

defmodule HubAnalysis do
  @moduledoc false

  @switches [
    since: :string,
    until: :string,
    session: :string,
    db: :string,
    log: :string,
    projects: :string,
    json: :boolean,
    help: :boolean
  ]

  def main(argv) do
    # started without its applications, the project's time zone data is not there: all of
    # this is UTC
    Calendar.put_time_zone_database(Calendar.UTCOnlyTimeZoneDatabase)

    case options(argv) do
      {:ok, opts} ->
        :io.setopts(:standard_io, encoding: :unicode)
        report = report(opts)
        IO.puts(if opts.json, do: JSON.encode!(report), else: HubAnalysis.Text.render(report, opts.projects))

      {:help, text} ->
        IO.puts(text)

      {:error, why} ->
        IO.puts(:stderr, "hub-analysis: #{why}")
        System.halt(2)
    end
  end

  @doc "The options of a command line, with their defaults."
  def options(argv, now \\ DateTime.utc_now()) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches)

    with nil <- opts[:help],
         [] <- args ++ Enum.map(invalid, &elem(&1, 0)),
         {:ok, until} <- time(opts[:until], :end, now),
         {:ok, since} <- time(opts[:since], :start, DateTime.add(until, -86_400, :second)),
         db = opts[:db] || Path.join(data_dir(), "hub.db"),
         {:db, true} <- {:db, File.regular?(db)},
         {:projects, true} <- {:projects, is_nil(opts[:projects]) or File.dir?(opts[:projects])} do
      {:ok,
       %{
         since: since,
         until: until,
         session: opts[:session],
         db: db,
         log: opts[:log] || Path.join(Path.dirname(db), "logs"),
         projects: opts[:projects],
         json: opts[:json] == true
       }}
    else
      true -> {:help, usage()}
      {:db, false} -> {:error, "no ledger at #{opts[:db] || Path.join(data_dir(), "hub.db")}"}
      {:projects, false} -> {:error, "--projects needs a transcript folder"}
      {:error, why} -> {:error, why}
      [unknown | _] -> {:error, "unknown or malformed option: #{unknown} (--help lists them)"}
    end
  end

  # the comment at the top of this file
  defp usage do
    __ENV__.file
    |> File.stream!()
    |> Enum.take_while(&String.starts_with?(&1, "#"))
    |> Enum.map_join(&String.replace(&1, ~r/\A# ?/, ""))
    |> String.trim_trailing()
  end

  defp time(nil, _edge, default), do: {:ok, default}

  defp time(text, edge, _default) do
    case {Date.from_iso8601(text), DateTime.from_iso8601(text)} do
      {{:ok, day}, _} ->
        day = if edge == :end, do: Date.add(day, 1), else: day
        {:ok, DateTime.new!(day, ~T[00:00:00], "Etc/UTC")}

      {_, {:ok, at, _}} ->
        {:ok, at}

      _ ->
        {:error, "#{text} is neither a date nor an ISO 8601 time with an offset"}
    end
  end

  # where an installed hub keeps its data (config/runtime.exs)
  defp data_dir do
    cond do
      dir = System.get_env("HUB_HOME") ->
        dir

      match?({:unix, :darwin}, :os.type()) ->
        Path.expand("~/Library/Application Support/agent-hub")

      true ->
        Path.join(System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"), "agent-hub")
    end
  end

  @doc """
  Whether `session` (HARNESS:ID) is the one that --session asks for: by its id, the id's start,
  or a hub name it had. Every session is, without --session.
  """
  def wanted?(_session, nil, _ledger), do: true

  def wanted?(session, which, ledger) do
    id = session |> String.split(":", parts: 2) |> List.last()

    String.starts_with?(session, which) or String.starts_with?(id, which) or
      Enum.any?(ledger.uses, &(&1.name == which and &1.session == session))
  end

  @doc "The whole report, as plain values."
  def report(opts) do
    ledger = HubAnalysis.Ledger.read(opts)
    log = Hub.Usage.log(opts.log, opts.since, opts.until)

    sessions =
      opts.projects
      |> HubAnalysis.Transcript.files(opts, ledger)
      |> Task.async_stream(&HubAnalysis.Transcript.read(&1, opts, ledger),
        max_concurrency: 4,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, session} -> session end)
      |> Enum.reject(&HubAnalysis.Transcript.empty?/1)
      |> Enum.sort_by(&{-&1.deliveries.total, -&1.tools.all, &1.session})

    errors = errors(sessions)
    read = MapSet.new(sessions, & &1.session)

    %{
      since: opts.since,
      until: opts.until,
      # Only a search can tell us that a transcript was missing from the selected folders.
      no_transcript:
        for {session, calls} <- Enum.sort(ledger.hooks),
            opts.projects != nil,
            session not in read,
            wanted?("claude:" <> session, opts.session, ledger) do
          %{
            session: session,
            names: HubAnalysis.Transcript.names(session, ledger),
            calls: length(calls)
          }
        end,
      deliveries: Enum.map(sessions, &Map.merge(Map.take(&1, [:session, :names]), &1.deliveries)),
      polling: Enum.map(sessions, &Map.merge(Map.take(&1, [:session, :names]), &1.tools)),
      errors: errors,
      limits: limits(errors, ledger.refused),
      names: HubAnalysis.Names.report(ledger, log, opts),
      log: log
    }
  end

  # the same error of several sessions is one line
  defp errors(sessions) do
    for(s <- sessions, e <- s.errors, do: Map.put(e, :session, s.session))
    |> Enum.group_by(&{&1.tool, &1.text})
    |> Enum.map(fn {{tool, text}, all} ->
      %{
        tool: tool,
        text: text,
        count: length(all),
        sessions: all |> Enum.map(& &1.session) |> Enum.uniq() |> length(),
        first: all |> Enum.map(& &1.at) |> Enum.min(),
        last: all |> Enum.map(& &1.at) |> Enum.max()
      }
    end)
    |> Enum.sort_by(&{-&1.count, &1.tool, &1.text})
  end

  # the hub's three limits, by the words it refuses with (lib/hub.ex)
  defp limits(errors, refused) do
    met = fn words -> for(e <- errors, e.text =~ words, do: e.count) |> Enum.sum() end

    %{
      open_calls: met.("too many open calls"),
      hops: met.("request chain limit reached"),
      a_minute: met.("rate limit: "),
      # the ledger has the first refusal a minute of each sender and limit, by its reason,
      # whatever program was refused (hubs up to 0.1.11: only those for calls a minute)
      in_ledger: refused
    }
  end
end

defmodule HubAnalysis.Ledger do
  @moduledoc false
  # The ledger, opened read-only: no statement here can write, and none holds a lock for longer
  # than its own read. It works on the file of a running hub (its write-ahead log is read too,
  # so never open it as immutable) as on a test ledger.
  alias Exqlite.Sqlite3

  @hook "json_extract(e.meta, '$.hook') = 1 AND json_extract(e.meta, '$.session') LIKE 'claude:%'"

  def read(opts) do
    {:ok, db} = Sqlite3.open(opts.db, mode: :readonly)

    try do
      :ok = Sqlite3.execute(db, "PRAGMA busy_timeout = 5000")
      range = [DateTime.to_iso8601(opts.since), DateTime.to_iso8601(opts.until)]

      deliveries =
        rows(
          db,
          "SELECT json_extract(e.meta, '$.session'), e.kind, e.call_id, e.inserted_at FROM hub_events e " <>
            "WHERE e.kind IN ('delivered', 'answer_delivered') AND e.inserted_at >= ?1 " <>
            "AND e.inserted_at < ?2 AND #{@hook} ORDER BY e.id",
          range
        )

      refused =
        for [reason, n] <-
              rows(
                db,
                "SELECT coalesce(json_extract(meta, '$.reason'), 'other'), count(*) FROM hub_events " <>
                  "WHERE kind = 'call_refused' AND inserted_at >= ?1 AND inserted_at < ?2 GROUP BY 1 ORDER BY 1",
                range
              ),
            into: %{},
            do: {reason, n}

      %{
        hooks:
          Enum.group_by(
            deliveries,
            fn [session | _] -> String.replace_prefix(session, "claude:", "") end,
            fn [_, kind, id, at] -> %{kind: kind, call_id: id, at: ms(at)} end
          ),
        refused: refused,
        uses: uses(db),
        calls: calls(db),
        since: hd(range),
        until: List.last(range)
      }
    after
      Sqlite3.close(db)
    end
  end

  # each name a session was at one end of a call under, when first and last, and how often
  defp uses(db) do
    ends =
      "SELECT from_name AS name, from_session AS session, inserted_at AS at FROM hub_calls " <>
        "UNION ALL SELECT to_name, to_session, coalesce(delivered_at, inserted_at) FROM hub_calls"

    for [name, session, first, last, count] <-
          rows(
            db,
            "SELECT name, session, min(at), max(at), count(*) FROM (#{ends}) " <>
              "WHERE session IS NOT NULL GROUP BY name, session ORDER BY min(at)",
            []
          ),
        do: %{name: name, session: session, first: first, last: last, calls: count}
  end

  # when each request was asked and closed, and whether its answer was taken: no text
  defp calls(db) do
    for [id, from, to, status, asked, closed, back] <-
          rows(
            db,
            "SELECT id, from_name, to_name, status, inserted_at, answered_at, answer_delivered_at " <>
              "FROM hub_calls WHERE status != 'said' ORDER BY id",
            []
          ),
        do: %{
          id: id,
          from: from,
          to: to,
          status: status,
          asked: asked,
          closed: closed,
          back: back
        }
  end

  defp rows(db, sql, args) do
    {:ok, statement} = Sqlite3.prepare(db, sql)
    :ok = Sqlite3.bind(statement, args)
    {:ok, rows} = Sqlite3.fetch_all(db, statement)
    :ok = Sqlite3.release(db, statement)
    rows
  end

  def ms(at) do
    {:ok, at, _} = DateTime.from_iso8601(at)
    DateTime.to_unix(at, :millisecond)
  end
end

defmodule HubAnalysis.Transcript do
  @moduledoc false
  # One Claude Code transcript (PROJECT/SESSION.jsonl), a JSON record a line and hundreds of MB
  # long: read line by line, and only the few lines that hold one of the words below decoded.

  # a wake: what a hook that ran in the background said, queued for the model
  @wake "blocking error from command"
  @shown "a delivery from the agent hub"
  @withheld "output withheld"
  @tool_use ~s("tool_use")
  @failed ~s("is_error":true)
  # copies of what other records hold
  @copies [~s({"type":"api-request), ~s({"type":"file-history), ~s({"type":"data-flow)]

  # a delivery in the ledger and its wake in the transcript are at most this far apart
  @near_ms 5_000
  # tools that only hold or wait for others: a run of polls goes on over them
  @containers ~w(REPL Poll)

  def files(nil, _opts, _ledger) do
    IO.puts(:stderr, "hub-analysis: ledger and log only. Add --projects DIR to read transcripts.")
    []
  end

  def files(projects, opts, ledger) do
    since = DateTime.to_unix(opts.since)
    entries = File.ls!(projects)

    # Decide the scope before applying time and session filters. A project with no matches
    # must not widen the search. Treat the supplied path literally, even if it contains '*'.
    folders =
      if Enum.any?(entries, &String.ends_with?(&1, ".jsonl")) do
        [{projects, entries}]
      else
        for entry <- entries,
            dir = Path.join(projects, entry),
            {:ok, %{type: :directory}} <- [File.lstat(dir)],
            {:ok, names} <- [File.ls(dir)],
            do: {dir, names}
      end

    files =
      for {dir, names} <- folders,
          name <- names,
          String.ends_with?(name, ".jsonl"),
          HubAnalysis.wanted?("claude:" <> Path.basename(name, ".jsonl"), opts.session, ledger),
          file = Path.join(dir, name),
          {:ok, %{type: :regular, mtime: time}} <- [File.lstat(file, time: :posix)],
          time >= since,
          do: file

    count = MapSet.size(MapSet.new(files, &Path.dirname/1))

    IO.puts(
      :stderr,
      "hub-analysis: transcript files: #{length(files)}, project folders: #{count}. " <>
        "Reading tool names, inputs and message text for hub commands, deliveries, call ids and " <>
        "the hub's error texts. The report gives counts, not message bodies."
    )

    files
  end

  def empty?(s), do: s.deliveries.total == 0 and s.deliveries.no_wake == 0 and s.tools.hub == 0

  def read(file, opts, ledger) do
    session = Path.basename(file, ".jsonl")

    range =
      {DateTime.to_unix(opts.since, :millisecond), DateTime.to_unix(opts.until, :millisecond)}

    st = %{
      range: range,
      # deliveries by hook the ledger has for this session, until a wake takes them
      due: ledger.hooks[session] || [],
      wakes: [],
      # call ids whose wake was withheld and that no later record holds yet
      hidden: %{},
      found: [],
      ids: %{},
      tools: %{all: 0, hub: 0, status: 0, inbox: 0, waits: 0},
      run: nil,
      longest: nil,
      errors: [],
      words: words(%{})
    }

    st =
      file
      |> File.stream!(read_ahead: 1_000_000)
      |> Enum.reduce(st, &line/2)

    %{
      session: session,
      names: names(session, ledger),
      deliveries: deliveries(st),
      tools: tools(st),
      errors: Enum.reverse(st.errors)
    }
  end

  def names(session, ledger),
    do: for(%{session: "claude:" <> ^session, name: name} <- ledger.uses, uniq: true, do: name)

  # -- one line ---------------------------------------------------------------------------------

  defp line(line, st) do
    if String.starts_with?(line, @copies) or :binary.match(line, st.words) == :nomatch do
      st
    else
      with {:ok, %{"timestamp" => at} = record} <- JSON.decode(line),
           {:ok, at, _} <- DateTime.from_iso8601(to_string(at)),
           at = DateTime.to_unix(at, :millisecond),
           {since, until} = st.range,
           true <- at >= since do
        st = found(st, record, line, at)
        if at < until, do: record(st, record, at), else: st
      else
        _ -> st
      end
    end
  end

  # what a line has to hold to be decoded; the hidden call ids are among it
  defp words(hidden) do
    ids = hidden |> Map.keys() |> Enum.map(&Integer.to_string/1)
    :binary.compile_pattern([@wake, @tool_use, @failed | ids])
  end

  defp record(st, %{"type" => "queue-operation", "operation" => "enqueue", "content" => text}, at)
       when is_binary(text) do
    case Regex.run(~r/#{@wake} "([^"]+)"/, text) do
      [_, event] ->
        cond do
          text =~ @shown -> wake(st, :shown, event, at)
          text =~ @withheld -> wake(st, :withheld, event, at)
          # another program's hook
          true -> st
        end

      nil ->
        st
    end
  end

  defp record(st, %{"type" => "assistant", "message" => %{"content" => items}}, at)
       when is_list(items) do
    Enum.reduce(items, st, fn
      %{"type" => "tool_use", "id" => id, "name" => name} = item, st ->
        if Map.has_key?(st.ids, id), do: st, else: tool(st, id, name, item["input"], at)

      _, st ->
        st
    end)
  end

  defp record(st, %{"type" => "user", "message" => %{"content" => items}}, at)
       when is_list(items) do
    Enum.reduce(items, st, fn
      %{"type" => "tool_result", "tool_use_id" => id, "is_error" => true} = item, st ->
        case st.ids[id] do
          nil -> st
          false -> st
          {tool, by} -> error(st, tool, by, text(item["content"]), at)
        end

      _, st ->
        st
    end)
  end

  defp record(st, _record, _at), do: st

  defp text(content) when is_binary(content), do: content

  defp text(items) when is_list(items),
    do: Enum.map_join(items, "\n", &((is_map(&1) && &1["text"]) || ""))

  defp text(_), do: ""

  # -- wakes ------------------------------------------------------------------------------------------

  defp wake(st, how, event, at) do
    {mine, due} = Enum.split_with(st.due, &(abs(&1.at - at) <= @near_ms))

    st = %{
      st
      | due: due,
        wakes: [%{how: how, event: event, at: at, items: length(mine)} | st.wakes]
    }

    if how == :withheld do
      hidden = for d <- mine, into: st.hidden, do: {d.call_id, at}
      %{st | hidden: hidden, words: words(hidden)}
    else
      st
    end
  end

  # A withheld call id in a later record that the model reads: a tool's result, a message, the
  # next wake. The model's own records do not count, it may name a call it asked itself.
  defp found(st, %{"type" => type}, line, at) when type in ~w(user attachment queue-operation) do
    now = for {id, woken} <- st.hidden, at > woken, mentions?(line, id), do: {id, at - woken}

    if now == [] do
      st
    else
      hidden = Map.drop(st.hidden, Enum.map(now, &elem(&1, 0)))
      %{st | hidden: hidden, found: Enum.map(now, &elem(&1, 1)) ++ st.found, words: words(hidden)}
    end
  end

  defp found(st, _record, _line, _at), do: st

  # As the hub writes it: `"call_id":12` at any depth of quoting, `call 12`, `status 12`. A number
  # alone is not enough, a transcript is full of them; so an id that a script printed in a table
  # of its own is not seen here.
  defp mentions?(line, id) do
    :binary.match(line, Integer.to_string(id)) != :nomatch and
      line =~ ~r/(?:call|call_id|calls|answer|status)[^0-9A-Za-z]{1,12}#{id}(?![0-9])/
  end

  defp deliveries(st) do
    by = Enum.group_by(st.wakes, & &1.how)
    {shown, withheld} = {by[:shown] || [], by[:withheld] || []}

    %{
      total: length(st.wakes),
      shown: length(shown),
      withheld: length(withheld),
      by_event:
        st.wakes
        |> Enum.group_by(& &1.event)
        |> Map.new(fn {event, wakes} ->
          {event,
           %{
             shown: Enum.count(wakes, &(&1.how == :shown)),
             withheld: Enum.count(wakes, &(&1.how == :withheld))
           }}
        end),
      # requests and answers in the withheld wakes, by the ledger; how long until the model
      # could read their call id somewhere else, and the ones it never could
      withheld_calls: length(st.found) + map_size(st.hidden),
      seen_after_s: %{
        median: seconds(Hub.Stats.percentile(Enum.sort(st.found), 50)),
        worst: seconds(Enum.max(st.found, fn -> nil end))
      },
      never_seen: st.hidden |> Map.keys() |> Enum.sort(),
      # in the ledger as handed to this session by a hook, with no wake in the transcript
      no_wake: length(st.due)
    }
  end

  defp seconds(nil), do: nil
  defp seconds(ms), do: ms / 1000

  # -- tool calls ------------------------------------------------------------------------------------

  defp tool(st, id, name, input, at) do
    {what, waits?} = hub_command(name, input)
    poll? = what in ["status", "inbox"]

    count = fn tools, key, yes? ->
      if yes?, do: Map.update!(tools, key, &(&1 + 1)), else: tools
    end

    tools =
      st.tools
      |> count.(:all, name not in @containers)
      |> count.(:hub, what != nil)
      |> count.(:status, what == "status")
      |> count.(:inbox, what == "inbox")
      |> count.(:waits, poll? and waits?)

    by = if name == "Bash", do: :shell, else: :mcp
    st = %{st | tools: tools, ids: Map.put(st.ids, id, what != nil and {what, by})}

    cond do
      name in @containers -> st
      poll? -> run(st, at)
      true -> %{st | run: nil}
    end
  end

  # polls with no other tool call between them
  defp run(st, at) do
    run =
      if st.run,
        do: %{st.run | calls: st.run.calls + 1, to: at},
        else: %{calls: 1, from: at, to: at}

    longest = if st.longest == nil or run.calls > st.longest.calls, do: run, else: st.longest
    %{st | run: run, longest: longest}
  end

  # The hub's command in a tool call, and whether it waits: the MCP server's tools, or the
  # first one of a shell command that runs `hub`. A script's text (REPL) is not read: its calls
  # are records of their own.
  defp hub_command("mcp__hub__" <> tool, input),
    do: {tool, (input || %{})["wait_seconds"] not in [nil, 0]}

  defp hub_command("Bash", %{"command" => command}) when is_binary(command) do
    case Regex.run(
           ~r/(?:^|[\s;&|(`\/])hub(?:\s+--as\s+\S+)?\s+(agents|ask|inbox|answer|cancel|note|progress|hold|status|whoami|post|channel|say|next)\b([^\n;&|]*)/,
           command
         ) do
      [_, what, rest] -> {what, rest =~ "--wait"}
      nil -> {nil, false}
    end
  end

  defp hub_command(_name, _input), do: {nil, false}

  defp tools(st) do
    polls = st.tools.status + st.tools.inbox

    longest =
      st.longest &&
        %{
          calls: st.longest.calls,
          from: iso(st.longest.from),
          minutes: div(st.longest.to - st.longest.from, 60_000)
        }

    Map.merge(st.tools, %{
      share: if(st.tools.all > 0, do: Float.round(100 * polls / st.tools.all, 1), else: 0.0),
      longest_run: longest
    })
  end

  # -- errors ------------------------------------------------------------------------------------------

  # The hub's and its client's own words, and all that is kept of a text: the rest of the line
  # can be a message (the answer of a failed call, the JSON of `hub status N`) or another
  # program's output. A failed shell command without one of them is not counted, as the failure
  # was most likely another program's in the same line.
  @own [
    ~r/too many open calls from [\w.@-]{1,80} \(\d+\)/,
    ~r/request chain limit reached \(\d+ hops\)/,
    ~r/rate limit: /,
    ~r/the hub is not reachable/,
    ~r/no call \d+(?: of yours)?/,
    ~r/call \d+ (?:in `also` )?is already [a-z]{1,12}/,
    ~r/call \d+ is not (?:yours|addressed to you)/,
    ~r/hub refused: /,
    ~r/connection lost/,
    ~r/lists the commands/,
    ~r/does not declare `\w{1,40}`/,
    ~r/no endpoint named/,
    ~r/is not registered/
  ]

  defp error(st, tool, by, text, at) do
    words = Enum.find_value(@own, &Regex.run(&1, text))
    add = &%{st | errors: [%{tool: tool, text: &1, at: iso(at)} | st.errors]}

    cond do
      # numbers as N, so that equal errors are one line
      words != nil -> add.(words |> hd() |> String.replace(~r/\d+/, "N"))
      by == :mcp -> add.("(not one of the hub's known texts)")
      true -> st
    end
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end

defmodule HubAnalysis.Names do
  @moduledoc false
  # Names against the sessions behind them, by the ledger's session numbers (HARNESS:ID).

  @harness ~w(claude amp codex antigravity opencode)

  def report(ledger, log, opts) do
    now =
      Enum.filter(ledger.uses, fn use ->
        use.last >= ledger.since and use.first < ledger.until and
          HubAnalysis.wanted?(use.session, opts.session, ledger)
      end)

    sessions = MapSet.new(now, & &1.session)

    several =
      ledger.uses
      |> Enum.filter(&(&1.session in sessions))
      |> Enum.group_by(& &1.session)
      |> Enum.filter(fn {_, uses} -> length(uses) > 1 end)
      |> Enum.sort()

    %{
      other_harness: Enum.flat_map(now, &other_harness/1),
      several_names:
        Enum.map(several, fn {session, uses} ->
          %{session: session, names: Enum.map(uses, &Map.delete(&1, :session))}
        end),
      renamed:
        Enum.flat_map(several, fn {session, uses} ->
          for [old, new] <- Enum.chunk_every(uses, 2, 1, :discard),
              new.first >= ledger.since and new.first < ledger.until,
              do: renamed(session, old, new, ledger, log)
        end)
    }
  end

  # a name that says one harness while its session is of another
  defp other_harness(%{name: name, session: session} = use) do
    [harness | _] = String.split(session, ":")
    says = name |> String.split(["-", "_"]) |> Enum.filter(&(&1 in @harness)) |> List.last()

    if says != nil and harness in @harness and says != harness,
      do: [%{name: name, says: says, is: harness, session: session, calls: use.calls}],
      else: []
  end

  # What was under way for the old name when the session first used the new one: requests to it
  # that were open then, and answers to its own requests that it had not taken by then.
  defp renamed(session, old, new, ledger, log) do
    at = new.first

    open =
      Enum.filter(
        ledger.calls,
        &(&1.to == old.name and &1.asked < at and (&1.closed == nil or &1.closed > at))
      )

    # one the asker cancelled has no answer to take
    owed =
      Enum.filter(ledger.calls, fn c ->
        c.from == old.name and c.asked < at and (c.back == nil or c.back > at) and
          (c.status != "cancelled" or c.closed > at)
      end)

    ids = fn calls, keep? -> for c <- calls, keep?.(c), do: c.id end

    %{
      session: session,
      from: old.name,
      to: new.name,
      at: at,
      # the old name used again after that: two names at once, not one after the other
      both: old.last > at,
      hub_started_between: started?(log, old.last, at),
      requests_open: length(open),
      requests_still_open: ids.(open, &(&1.status in ~w(pending delivered))),
      requests_closed_unanswered: ids.(open, &(&1.status in ~w(expired cancelled failed))),
      own_not_taken: length(owed),
      own_never_taken: ids.(owed, &(&1.status in ~w(answered expired failed) and &1.back == nil))
    }
  end

  # the log's times are local ones without an offset
  defp started?(%{started: starts}, from, to) do
    {from, to} = {local(from), local(to)}
    Enum.any?(starts, &(&1.at >= from and &1.at <= to))
  end

  defp started?(_log, _from, _to), do: nil

  defp local(at) do
    {:ok, at, _} = DateTime.from_iso8601(at)

    at
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.to_string()
  end
end

defmodule HubAnalysis.Text do
  @moduledoc false
  # The report for a terminal; `--json` has all of it.

  def render(r, projects) do
    [
      "hub analysis from #{time(r.since)} to #{time(r.until)} (UTC)",
      "",
      if(projects, do: transcripts(r), else: "Limits met in the ledger: #{in_ledger(r.limits.in_ledger)}"),
      "",
      "Names that say another harness than their session's",
      other_harness(r.names.other_harness),
      "",
      "Sessions that changed their name, and what was under way for the old one",
      renamed(r.names.renamed),
      "",
      log(r.log)
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp transcripts(r) do
    [
      "Deliveries by hook, by session: shown to the model, or withheld from it by Claude Code",
      deliveries(r.deliveries),
      for(
        s <- r.no_transcript,
        do:
          "  no transcript of #{short(s.session)} (#{name(s.names)}): #{s.calls} calls and answers delivered"
      ),
      "",
      "By the event that armed the listener",
      by_event(r.deliveries),
      "",
      "Polling: calls of hub status and inbox, and their share of the session's tool calls",
      polling(r.polling),
      "",
      "Errors the hub gave agents (numbers as N)",
      errors(r.errors),
      "",
      "Limits met: #{r.limits.open_calls} times too many open calls, #{r.limits.hops} times the chain of requests " <>
        "too long, #{r.limits.a_minute} times too many calls a minute (in the ledger: #{in_ledger(r.limits.in_ledger)})"
    ]
  end

  defp deliveries([]), do: "  none"

  defp deliveries(all) do
    table(
      [
        "session",
        "name",
        "wakes",
        "shown",
        "withheld",
        "calls in those",
        "seen later, median",
        "worst",
        "never seen",
        "no wake"
      ],
      for s <- all, s.total > 0 or s.no_wake > 0 do
        [
          short(s.session),
          name(s.names),
          s.total,
          s.shown,
          s.withheld,
          s.withheld_calls,
          span(s.seen_after_s.median),
          span(s.seen_after_s.worst),
          length(s.never_seen),
          s.no_wake
        ]
      end
    ) ++
      for s <- all, s.never_seen != [] do
        "  never seen by #{short(s.session)}: calls #{Enum.join(s.never_seen, ", ")}"
      end
  end

  defp by_event(sessions) do
    all =
      for(s <- sessions, {event, n} <- s.by_event, do: {event, n})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {event, ns} ->
        [
          event,
          ns |> Enum.map(& &1.shown) |> Enum.sum(),
          ns |> Enum.map(& &1.withheld) |> Enum.sum()
        ]
      end)
      |> Enum.sort_by(fn [event, shown, withheld] -> {-withheld, -shown, event} end)

    table(["event", "shown", "withheld"], all)
  end

  defp polling(all) do
    table(
      [
        "session",
        "name",
        "tool calls",
        "to the hub",
        "status",
        "inbox",
        "that wait",
        "share",
        "longest run"
      ],
      for s <- all, s.hub > 0 do
        run = s.longest_run

        [
          short(s.session),
          name(s.names),
          s.all,
          s.hub,
          s.status,
          s.inbox,
          s.waits,
          "#{s.share} %",
          if(run, do: "#{run.calls} in #{run.minutes} min", else: "none")
        ]
      end
    )
  end

  defp errors(all) do
    {top, rest} = Enum.split(all, 20)

    for(
      e <- top,
      do:
        "  #{e.count}  #{e.tool}: #{e.text}  (#{e.sessions} session(s), #{time(e.first)} to #{time(e.last)})"
    )
    |> or_none()
    |> Kernel.++(if rest == [], do: [], else: ["  #{length(rest)} more (--json lists all)"])
  end

  defp other_harness(all),
    do:
      or_none(
        for n <- all,
            do: "  #{n.name} is #{n.is}, not #{n.says} (#{short(n.session)}, #{n.calls} calls)"
      )

  defp renamed(all) do
    or_none(
      for n <- all do
        "  #{n.from} -> #{n.to} at #{time(n.at)}#{if n.both, do: ", both in use after"}" <>
          "#{if n.hub_started_between, do: ", the hub started in between"}: " <>
          "#{n.requests_open} requests to the old name open then" <>
          ids(n.requests_still_open, "open still") <>
          ids(n.requests_closed_unanswered, "closed unanswered") <>
          "; #{n.own_not_taken} of its own not taken back then" <>
          ids(n.own_never_taken, "never taken")
      end
    )
  end

  defp ids([], _what), do: ""
  defp ids(ids, what), do: " (#{what}: #{Enum.join(ids, ", ")})"

  defp in_ledger(refused) when refused == %{}, do: "none"

  defp in_ledger(refused),
    do: Enum.map_join(refused, ", ", fn {reason, n} -> "#{n} #{reason}" end)

  defp log(%{known: true} = l) do
    [
      "The hub's log: #{l.starts} starts (#{l.upgrades} after an upgrade, #{l.sudden} after a hub that ended without a word), #{l.crashes} crashes, #{l.errors} errors, #{l.warnings} warnings"
      | for(w <- l.lines, do: "  #{w.count}  #{w.text} (last #{w.last_at})")
    ]
  end

  defp log(_), do: "The hub's log: none to read"

  defp or_none([]), do: ["  none"]
  defp or_none(lines), do: lines

  defp table(_head, []), do: ["  none"]

  defp table(head, rows) do
    rows = [head | Enum.map(rows, fn row -> Enum.map(row, &to_string/1) end)]

    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn col -> col |> Enum.map(&String.length/1) |> Enum.max() end)

    for row <- rows do
      cells =
        for {{text, w}, i} <- row |> Enum.zip(widths) |> Enum.with_index() do
          # words start in line, numbers end so
          if i == 0 or Enum.at(head, i) == "name",
            do: String.pad_trailing(text, w),
            else: String.pad_leading(text, w)
        end

      "  " <> Enum.join(cells, "  ")
    end
  end

  # a session's id, or HARNESS:ID, short enough for a column
  defp short(session) do
    case String.split(session, ":", parts: 2) do
      [harness, id] -> "#{harness}:#{String.slice(id, 0, 8)}"
      [id] -> String.slice(id, 0, 8)
    end
  end

  defp name([]), do: "-"
  defp name(names), do: List.last(names)

  defp span(nil), do: "-"
  defp span(s) when s < 60, do: "#{round(s)} s"
  defp span(s) when s < 3600, do: "#{div(round(s), 60)} min"
  defp span(s), do: "#{div(round(s), 3600)} h #{div(rem(round(s), 3600), 60)} min"

  defp time(%DateTime{} = at), do: at |> DateTime.to_iso8601() |> time()
  defp time(at), do: at |> String.slice(0, 16) |> String.replace("T", " ")
end

HubAnalysis.main(System.argv())
