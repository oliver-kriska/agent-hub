defmodule Tail do
  @moduledoc false
  # `tail`: what agents say to each other through the hub, read along by a person. Read-only:
  # it takes no name (--as and HUB_NAME are not used), is not an endpoint, sends no secret and
  # changes nothing. The hub sends the ledger (`hub_events`) in event-id order: first the last
  # -n events (default 50) or those after --after ID, then each new one as it is written.
  # One line per event (`line/2`); --json prints each event as one JSON object instead.
  #
  # Following, a lost connection (a hub restart, an upgrade, or the hub closing a tail that
  # stopped reading for 5 s) is not the end: it reconnects (0.5 s doubling to 5 s, until
  # Ctrl-C) and asks for the events after the last one it printed, so nothing is missed and
  # nothing is printed twice. --no-follow prints the scrollback and exits 0. A hub that cannot
  # be reached when it starts, or that refuses, ends it with the reason and exit 1.
  #
  # Text comes from agents: escape sequences, controls and format characters are dropped
  # before printing (`clean/1`). In --json they stay inside strings, escaped (`json/1`).

  @backoff_ms [500, 1_000, 2_000, 5_000]

  def run(socket, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    {width, tty?} = terminal_width()
    # UTF-8 out whatever the locale (a release's stdout without LANG would print \x{2192})
    :io.setopts(:standard_io, encoding: :unicode)

    st = %{socket: socket, follow: opts[:follow] != false, n: opts[:lines] || 50,
           cursor: opts[:after], name: opts[:name], call: opts[:call], channel: opts[:channel], full: opts[:full] == true,
           json: opts[:json] == true, width: width, color: tty? and System.get_env("NO_COLOR") in [nil, ""],
           hub_pid: nil}

    loop(st, nil, 0)
  end

  # `lost`: why the last session ended (nil until one was up); retried only while following.
  defp loop(st, lost, tries) do
    case session(st, lost) do
      {:lost, why, st, up?} when st.follow and (up? or lost != nil) ->
        if lost == nil, do: HubCli.warn("lost the hub (#{why}); reconnecting (Ctrl-C to stop)")
        tries = if up?, do: 0, else: tries
        Process.sleep(Enum.at(@backoff_ms, tries, List.last(@backoff_ms)))
        loop(st, why, tries + 1)

      {:lost, why, _st, _up?} ->
        HubCli.die(why)
    end
  end

  defp session(st, lost) do
    first =
      %{"type" => "tail", "after" => st.cursor, "n" => st.n, "name" => st.name, "call" => st.call,
        "channel" => st.channel, "follow" => st.follow}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, w, sock} <- HubCli.read_query(st.socket, first) do
      Process.put({HubCli, :hub_build}, w["build"])
      Process.put({HubCli, :hub_upgrade}, w["upgrade"])
      # an older hub ignores a filter it does not know and would show every event
      if st.channel && w["channels"] != true,
        do: HubCli.die("the hub at #{st.socket} runs a version without channels; restart it on this version")
      if lost, do: HubCli.warn(back(st, w))

      if is_integer(st.cursor) and is_integer(w["last_id"]) and st.cursor > w["last_id"],
        do: HubCli.warn("event #{st.cursor} is past the hub's last (#{w["last_id"]}): only events after #{st.cursor} will show")
      HubCli.stale_warning()
      read(sock, %{st | hub_pid: w["hub_pid"]})
    else
      {:ok, %{"type" => "rejected", "reason" => "hello or attach first"}} ->
        HubCli.die("the hub at #{st.socket} runs a version without tail; restart it on this version")

      {:ok, %{"type" => "rejected", "retry" => true, "reason" => why}} ->
        {:lost, why, st, false}

      {:ok, %{"type" => "rejected", "reason" => why}} ->
        HubCli.die("hub refused: #{why}")

      {:ok, other} ->
        HubCli.die("unexpected reply from the hub: #{inspect(other)}")

      {:unreachable, reason} ->
        {:lost, HubCli.unreachable(st.socket, reason), st, false}

      {:error, reason} ->
        {:lost, "connection lost (#{inspect(reason)})", st, false}
    end
  end

  defp back(st, w) do
    after_id = if st.cursor, do: " after event #{st.cursor}", else: ""

    if w["hub_pid"] == st.hub_pid,
      do: "the hub closed this tail's connection (it does when a tail stops reading for 5 s); continuing#{after_id}",
      else: "the hub is back#{if w["build"], do: " (#{w["build"]})"}; continuing#{after_id}"
  end

  defp read(sock, st) do
    case HubCli.recv(sock, :infinity) do
      {:ok, %{"type" => "ledger_event", "event" => %{"id" => id} = event}} when is_integer(id) ->
        if is_nil(st.cursor) or id > st.cursor, do: show(event, st)
        read(sock, %{st | cursor: max(id, st.cursor || 0)})

      {:ok, %{"type" => "caught_up", "id" => id}} when is_integer(id) ->
        if not st.follow, do: System.halt(0)
        read(sock, %{st | cursor: max(id, st.cursor || 0)})

      {:ok, _other} ->
        read(sock, st)

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:lost, "connection lost (#{inspect(reason)})", st, true}
    end
  end

  defp show(event, st), do: out(if st.json, do: json(event), else: line(event, st))

  # stdout closed (`hub tail | head`): done, quietly
  defp out(text) do
    IO.puts(text)
  rescue
    ErlangError -> System.halt(0)
  end

  @doc """
  One event as one line: local time, call, who → whom, kind, the first line of the text (all
  of it with --full, the rest indented), cut to the terminal's width. An event with no text
  shows its meta as key=value. Colour only on a terminal (and not with NO_COLOR).
  """
  def line(event, st) do
    who =
      case {event["from"], event["to"]} do
        {from, to} when to in [nil, ""] -> name(from)
        {from, to} -> "#{name(from)} → #{name(to)}"
      end

    call = if id = event["call_id"], do: "##{id}", else: "-"
    head = [time(event["at"]), call, who, event["kind"] |> to_string() |> clean()]
    text = body(event)

    {first, rest} =
      case String.split(text, "\n") do
        [first | rest] -> {first, Enum.reject(rest, &(String.trim(&1) == ""))}
      end

    shown = if rest != [] and not st.full, do: first <> " …", else: first
    plain = Enum.join(head ++ [shown], "  ")
    shown = if st.full, do: shown, else: fit(shown, st.width, String.length(plain) - String.length(shown))
    tail = if st.full and rest != [], do: Enum.map(rest, &("\n    " <> &1)), else: []
    parts = if shown == "", do: paint(head, event, st), else: paint(head, event, st) ++ [shown]
    Enum.join(parts, "  ") <> Enum.join(tail)
  end

  defp body(%{"text" => text}) when is_binary(text) and text != "", do: clean(text)

  defp body(%{"meta" => meta}) when is_map(meta) and map_size(meta) > 0,
    do: meta |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Enum.sort() |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{scalar(v)}" end) |> clean() |> String.replace("\n", " ")

  defp body(_), do: ""

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v), do: JSON.encode!(v)

  defp name(nil), do: "?"
  defp name(n), do: n |> to_string() |> clean() |> String.replace("\n", " ")

  # cut to the columns left after the head (nil: not a terminal, never cut)
  defp fit(text, nil, _used), do: text

  defp fit(text, width, used) do
    room = max(width - used, 10)
    if String.length(text) > room, do: String.slice(text, 0, room - 1) <> "…", else: text
  end

  defp paint(head, _event, %{color: false}), do: head

  defp paint([time, call, who, kind], event, _st) do
    kind_color =
      cond do
        event["sender_kind"] == "hub" -> "2"
        kind in ~w(failed cancelled expired) or String.ends_with?(kind, "_failed") -> "31"
        kind == "answered" -> "32"
        kind == "request" -> "33"
        kind in ~w(note progress posted) -> "36"
        true -> "2"
      end

    [sgr(time, "2"), sgr(call, "35"), sgr(who, "1"), sgr(kind, kind_color)]
  end

  defp sgr(text, code), do: "\e[#{code}m#{text}\e[0m"

  # local time; the date too when it is not today
  @doc false
  def time(at) when is_binary(at) do
    with {:ok, utc, _} <- DateTime.from_iso8601(at) do
      {{y, m, d}, {hh, mm, ss}} =
        :calendar.universal_time_to_local_time(NaiveDateTime.to_erl(DateTime.to_naive(utc)))

      {{ty, tm, td}, _} = :calendar.local_time()
      clock = :io_lib.format("~2..0B:~2..0B:~2..0B", [hh, mm, ss]) |> IO.iodata_to_binary()

      if {y, m, d} == {ty, tm, td},
        do: clock,
        else: (:io_lib.format("~4..0B-~2..0B-~2..0B ", [y, m, d]) |> IO.iodata_to_binary()) <> clock
    else
      _ -> "?"
    end
  end

  def time(_), do: "?"

  # Escape sequences go before anything else. A control sequence (CSI: colours, cursor moves,
  # clearing) or a short ESC sequence goes whole, unseen. A string sequence (OSC, DCS, SOS, PM,
  # APC: a window title, a hyperlink, …) carries text the agent on the other side reads, so it
  # is shown after a visible "␛" rather than hidden; one with no terminator loses only its
  # introducer. Then HubCli.terminal/1 drops every other control and format character. Tabs
  # become spaces; carriage returns end a line.
  @control ~r/\e(?:\[[0-?]*[ -\/]*[@-~]|[ -\/]*[0-Z\\`-~])|\x{9b}[0-?]*[ -\/]*[@-~]/u
  @string ~r/(?:\e[\]PX^_]|[\x{90}\x{9d}\x{98}\x{9e}\x{9f}])([^\e\a\x{9c}]*)(?:\a|\e\\|\x{9c})/u

  @doc "Text from the ledger made safe to print: no escape sequence, control or format character."
  def clean(text) do
    text
    |> String.replace_invalid("?")
    |> then(&Regex.replace(@string, &1, fn _, payload -> "␛" <> payload end))
    |> String.replace(@control, "")
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.replace("\t", " ")
    |> HubCli.terminal()
  end

  # JSON escapes C0 already; DEL, C1, line and paragraph separators and format characters
  # (bidi overrides) are escaped too, so the line is safe on a terminal and still the same JSON.
  @json_unsafe ~r/[\x{7f}-\x{9f}\p{Cf}\p{Zl}\p{Zp}]/u

  @doc "One event as one line of JSON, with nothing a terminal would act on left raw."
  def json(event) do
    Regex.replace(@json_unsafe, JSON.encode!(event), fn ch ->
      case String.to_charlist(ch) do
        [cp] when cp > 0xFFFF ->
          v = cp - 0x10000
          esc(0xD800 + Bitwise.bsr(v, 10)) <> esc(0xDC00 + Bitwise.band(v, 0x3FF))

        [cp] ->
          esc(cp)
      end
    end)
  end

  defp esc(cp), do: "\\u" <> String.pad_leading(Integer.to_string(cp, 16) |> String.downcase(), 4, "0")

  @doc false
  # whether stdout is a terminal (HUB_TAIL_COLUMNS stands for one in tests)
  def tty?, do: elem(terminal_width(), 1)

  @doc false
  # the terminal's columns when stdout is one; HUB_TAIL_COLUMNS overrides (tests)
  def terminal_width do
    case Integer.parse(System.get_env("HUB_TAIL_COLUMNS", "")) do
      {n, ""} when n > 0 -> {n, true}
      _ ->
        case :io.columns() do
          {:ok, n} when n > 0 -> {n, true}
          _ -> {nil, false}
        end
    end
  end
end

defmodule ChannelList do
  @moduledoc false
  # `channels`: every channel with a post on this hub, for a person: its name, its last post's
  # time and how many posts it had in the last day, the most recent first. Read-only like
  # `held`: it takes no name, sends no secret and changes nothing. --json prints the hub's
  # list as one JSON object. A channel's posts are read with `channel '#name'` or
  # `tail '#name'`.

  def run(socket, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    :io.setopts(:standard_io, encoding: :unicode)

    with {:ok, %{"type" => "channels_list", "channels" => channels} = list} when is_list(channels) <-
           HubCli.read_query(socket, %{"type" => "channels"}) do
      Process.put({HubCli, :hub_build}, list["build"])
      Process.put({HubCli, :hub_upgrade}, list["upgrade"])
      HubCli.stale_warning()
      IO.puts(if opts[:json], do: Tail.json(Map.take(list, ["host", "now", "channels"])), else: text(channels))
      System.halt(0)
    else
      {:ok, %{"type" => "rejected", "reason" => "hello or attach first"}} ->
        HubCli.die("the hub at #{socket} runs a version without channels; restart it on this version")

      {:ok, %{"type" => "rejected", "reason" => why}} ->
        HubCli.die("hub refused: #{why}")

      {:ok, other} ->
        HubCli.die("unexpected reply from the hub: #{inspect(other)}")

      {:error, reason} ->
        HubCli.die("connection lost (#{inspect(reason)})")
    end
  end

  @doc "The list for a person: one line per channel, or one line saying there is none."
  def text([]), do: "no channel has a post on this hub yet"

  def text(channels) do
    Enum.map_join(channels, "\n", fn c ->
      day = c["posts_day"]
      "##{c["channel"] |> to_string() |> Tail.clean()}  last post #{Tail.time(c["last_at"])}  " <>
        "#{day} post#{if day == 1, do: "", else: "s"} in the last day"
    end)
  end
end

defmodule HubBlock do
  @moduledoc false
  # A Rex pane's block id (REX_BLOCK, `block:01a2b10c-0000-…`): a key to look a session's hub
  # name up by, never an address. An MCP server that is its session's own sends it at attach
  # (`HubName.plan/3`, `HubCli.attach_plan/5`); the hub keeps it in memory with the connection
  # and lists it in `agents`' `sessions[].block`, this machine's only. The lookup runs here, on
  # that JSON: `agents --block ID` and the MCP tool's `block` keep the names with a session
  # from that block, and a `block:` target of `ask` or `say` is refused with the name. A
  # session resumed in a new pane keeps its name and lists the new block.

  @min_chars 4

  @doc """
  REX_BLOCK when the client sends it: one line of at most 100 bytes, valid UTF-8, not blank,
  without control, format or line-separator characters (as the hub keeps it); else nil.
  """
  def env, do: valid(System.get_env("REX_BLOCK"))

  @doc false
  def valid(b) when is_binary(b) and byte_size(b) <= 100 do
    if String.valid?(b) and not (b =~ ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u) and String.trim(b) != "", do: b
  end

  def valid(_), do: nil

  @doc "Whether a target names a block (`block:…`, any case) rather than a hub name."
  def target?(to) when is_binary(to), do: Regex.match?(~r/\A\s*block:/i, to)
  def target?(_), do: false

  @doc "The targets of an `ask` or `say` (`to`: a name or a list) that are blocks."
  def targets(tool, args) when tool in ~w(ask say) and is_map(args),
    do: args["to"] |> List.wrap() |> Enum.filter(&target?/1)

  def targets(_tool, _args), do: []

  # what is compared: the id without a leading `block:` and the spaces around it, lower case
  defp key(id), do: ~r/\Ablock:/i |> Regex.replace(String.trim(id), "") |> String.trim() |> String.downcase()

  @doc "Why ID cannot be looked up (fewer than #{@min_chars} characters after `block:`), or nil."
  def id_error(id) when is_binary(id) do
    if String.length(key(id)) < @min_chars,
      do: "a block id needs at least #{@min_chars} characters after `block:` (got #{inspect(id)})"
  end

  def id_error(_id), do: "a block id is a string, such as block:01a2b10c"

  @doc "A block as a person reads it: the first 8 hex digits after `block:`."
  def short(block) do
    k = key(block)

    case String.replace(k, ~r/[^0-9a-f]/, "") do
      "" -> String.slice(k, 0, 8)
      hex -> String.slice(hex, 0, 8)
    end
  end

  @doc """
  The `agents` JSON text with only the endpoints that have a session from block ID, each
  with only those sessions: `{:ok, json_text, names}`, `{:none, line}` when none has one, or
  `:error` when the text is no directory. ID matches a session's block when, without a
  leading `block:` on either, the block starts with it, in any case.
  """
  def only(text, id) do
    case JSON.decode(text) do
      {:ok, %{"endpoints" => list} = json} when is_list(list) ->
        k = key(id)
        found = for %{} = e <- list, (s = matching(e, k)) != [], do: Map.put(e, "sessions", s)

        if found == [],
          do: {:none, none(id)},
          else: {:ok, JSON.encode!(json |> Map.put("endpoints", found) |> Map.delete("left_out")), Enum.map(found, & &1["name"])}

      _ ->
        :error
    end
  end

  defp matching(%{"sessions" => list}, k) when is_list(list),
    do: Enum.filter(list, &(is_map(&1) and is_binary(&1["block"]) and String.starts_with?(key(&1["block"]), k)))

  defp matching(_e, _k), do: []

  @doc "The line for a block no session is attached from."
  def none(id), do: "no session is attached from block #{short(id)}"

  @doc """
  Why `block:` targets are refused, from the `agents` JSON text: for each, the name that
  holds that block now, or that none does.
  """
  def refusal(text, targets) do
    Enum.map_join(targets, "; ", fn to ->
      cond do
        why = id_error(to) -> "#{String.trim(to)} is a Rex block, not a hub name, and #{why}"
        true -> said(only(text, to), to)
      end
    end)
  end

  defp said({:ok, _, [name]}, to), do: "block #{short(to)} is #{name} now: use that name"
  defp said({:ok, _, names}, to), do: "block #{short(to)} is #{Enum.join(names, ", ")} now: use one of those names"
  defp said({:none, line}, _to), do: line
  defp said(:error, to), do: "#{String.trim(to)} is a Rex block, not a hub name"

  @doc "`whoami`'s JSON text with this client's block added, when it has one."
  def whoami(text, nil), do: text

  def whoami(text, block) do
    case JSON.decode(text) do
      {:ok, %{} = who} -> JSON.encode!(Map.put(who, "block", block))
      _ -> text
    end
  end
end

defmodule RexActivity do
  @moduledoc false
  # A pane reports program state, never delivery. Query only the local server this client
  # runs under, and never relay program-supplied messages, titles or process details.
  @apps %{"claude-code" => "claude", "claude" => "claude", "amp" => "amp", "codex" => "codex",
          "antigravity" => "antigravity", "opencode" => "opencode"}
  @block ~r/\Ablock:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/

  # One local Rex process for the listing. Only the JSON argument varies. Resolve full
  # ids, never enumerate panes, and keep process details and task text inside Rex.
  @batch ~S"""
  local attached, panes = {}, {}
  local function read(t)
    local sid = t.session_id
    if not attached[sid] then
      rex.session.attach{session_id=sid}
      attached[sid] = true
    end
    local where = {session_id=sid, block_id=t.block_id}
    local records = rex.block.call("com.superlogical.terminal", "program_status", where).records
    if #records == 0 then return "no_record" end
    local fg = rex.block.call("com.superlogical.terminal", "process", where).foreground
    local result = {}
    for i, r in ipairs(records) do
      local o = r.owner
      local current = o and fg and type(o.pid) == "number" and o.pid > 0 and o.pid % 1 == 0
                      and type(o.name) == "string" and o.name ~= ""
                      and o.pid == fg.pid and o.name == fg.name
      result[i] = {app=r.effective_app or r.app, state=r.state, kind=r.kind,
                   id=r.id and true, current=current or false}
    end
    return result
  end
  local ids = rex.args.ids
  local resolved = rex.call("target.resolve", {kinds={"block"}, queries=ids})
  for i, r in ipairs(resolved.results) do
    local t = r.target
    if r.status == "resolved" and t and t.kind == "block" and t.block_id == ids[i] and t.session_id then
      local ok, result = pcall(read, t)
      if ok then panes[ids[i]] = result end
    end
  end
  return panes
  """

  defp unknown(reason), do: %{"state" => "unknown", "reason" => reason}

  def add(text) do
    with true <- String.contains?(text, "\"block\""),
         {:ok, %{"endpoints" => endpoints} = listing} when is_list(endpoints) <- JSON.decode(text) do
      panes = for e <- endpoints, s <- local(e), is_binary(s["block"]), do: s
      states = read(panes)
      rows = Enum.map(endpoints, fn e ->
        case local(e) do
          [] -> e
          sessions ->
            rows = for s <- sessions, do: Map.put(s, "activity", Map.get(states, s["block"], unknown("no_pane")))
            Map.put(e, "sessions", rows)
        end
      end)
      rows = if listing["compact"] == true, do: Enum.map(rows, &short/1), else: rows
      JSON.encode!(%{listing | "endpoints" => rows})
    else
      _ -> text
    end
  end

  # A compact listing (`Hub.directory_json/1`) kept these two for the reads above alone
  defp short(%{"sessions" => list} = e) when is_list(list) do
    %{e | "sessions" => Enum.map(list, fn s ->
      if is_map(s), do: Map.reject(s, fn {k, v} -> k == "block" or (k == "harness" and v == e["harness"]) end), else: s
    end)}
  end
  defp short(e), do: e

  defp local(%{"kind" => "session", "sessions" => list, "name" => name}) when is_list(list) and is_binary(name),
    do: if(name == "" or String.contains?(name, "@") or not Enum.all?(list, &is_map/1), do: [], else: list)
  defp local(_), do: []

  defp read(panes) do
    groups = Enum.group_by(panes, &String.downcase(&1["block"]))
    targets = for {b, [%{"block" => b, "harness" => h}]} <- groups,
                  is_binary(h), Regex.match?(@block, b), into: %{}, do: {b, h}
    shared = for {_, [_, _ | _] = group} <- groups, s <- group, into: %{}, do: {s["block"], unknown("shared_pane")}
    Map.merge(shared, lookup(targets))
  end

  # Tests give the stand-in Rex time to start even on a loaded machine.
  defp budget_ms do
    case Integer.parse(System.get_env("HUB_REX_ACTIVITY_MS") || "") do
      {ms, ""} when ms > 0 -> min(ms, 4_000)
      _ -> 275
    end
  end

  defp lookup(targets) when map_size(targets) == 0, do: %{}
  defp lookup(targets) do
    with "unix:///" <> _ <- System.get_env("REX_SERVER"),
         {:rex, "/" <> _ = rex} <- {:rex, System.find_executable("rex")} do
      deadline = System.monotonic_time(:millisecond) + budget_ms()
      args = ["do", "--json", "-e", @batch, "--args", JSON.encode!(%{ids: Map.keys(targets)})]
      batch = case run(rex, args, deadline) do
        {:ok, panes} when is_map(panes) -> panes
        _ -> %{}
      end

      # Older Rex versions may not support Lua or one of its methods. Retry only
      # missing panes and spend only what's left of the original budget.
      {found, missing} = Map.split_with(targets, fn {b, _} -> batch[b] == "no_record" or is_list(batch[b]) end)
      states = Map.new(found, fn {b, h} -> {b, batched(batch[b], h)} end)
      Map.merge(states, fallback(rex, missing, deadline))
    else
      {:rex, _} -> Map.new(targets, fn {b, _} -> {b, unknown("rex_not_on_path")} end)
      # not under a local Rex
      _ -> Map.new(targets, fn {b, _} -> {b, unknown("no_rex")} end)
    end
  end

  defp batched("no_record", _), do: unknown("no_record")
  defp batched(records, harness) do
    case activity(records, harness) do
      {:ok, %{"current" => true}, state} -> state
      {:ok, _, _} -> unknown("stale_owner")
      unknown -> unknown
    end
  end

  defp fallback(_rex, targets, _) when map_size(targets) == 0, do: %{}
  defp fallback(rex, targets, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      targets
      |> Task.async_stream(fn {b, h} ->
        HubCli.child(fn -> {b, status(rex, b, h, deadline)} end).()
      end, max_concurrency: 6, ordered: false)
      |> then(fn results -> for {:ok, {b, activity}} <- results, into: %{}, do: {b, activity} end)
    else
      Map.new(targets, fn {b, _} -> {b, unknown("timeout")} end)
    end
  end

  defp status(rex, block, harness, deadline) do
    with {:ok, %{"records" => records}} when is_list(records) <- call(rex, block, "program_status", deadline),
         {:ok, root, activity} <- activity(records, harness),
         {:ok, process} when is_map(process) <- call(rex, block, "process", deadline) do
      if current?(root["owner"], process["foreground"]), do: activity, else: unknown("stale_owner")
    else
      %{"state" => "unknown"} = unknown -> unknown
      :timeout -> unknown("timeout")
      _ -> unknown("read_error")
    end
  end

  # A status can outlive the foreground program. Rex says to compare the name too: pids are reused.
  defp current?(%{"pid" => pid, "name" => name}, %{"pid" => pid, "name" => name})
       when is_integer(pid) and pid > 0 and is_binary(name) and name != "", do: true
  defp current?(_, _), do: false

  defp call(rex, block, method, deadline) do
    args = ["api", "call", "-s", block, "com.superlogical.terminal." <> method, JSON.encode!(%{block_id: block, args: %{}})]
    run(rex, args, deadline)
  end

  defp run(rex, args, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      args = ["--autostart=false", "--timeout", "250ms" | args]
      port = Port.open({:spawn_executable, rex}, [:binary, :exit_status, :stderr_to_stdout, args: args])
      collect(port, deadline, "")
    else
      :timeout
    end
  rescue
    _ in [ArgumentError, ErlangError] -> :error
  end

  # Rex omits the root's id. Even a task id without a slash is a child, not a root.
  defp activity(records, harness) do
    with [root] <- Enum.filter(records, &(is_map(&1) and not Map.has_key?(&1, "id"))),
         true <- is_binary(harness) and app(root) == harness do
      tree = for %{} = r <- records, app(r) == harness, do: r
      active = Enum.find(tree, &(&1["state"] == "blocked")) ||
               Enum.find(tree, &(&1["state"] == "working")) || root
      {:ok, root, state(active)}
    else
      [] -> unknown("no_record")
      false -> unknown("app_mismatch")
      _ -> unknown("several_roots")
    end
  end

  defp app(r), do: @apps[r["effective_app"] || r["app"]]

  defp state(%{"state" => "blocked", "kind" => kind}) when kind in ~w(permission question auth),
    do: %{"state" => "blocked", "kind" => kind}
  defp state(%{"state" => state}) when state in ~w(idle working done blocked error), do: %{"state" => state}
  defp state(_), do: unknown("read_error")

  defp collect(port, deadline, data) do
    receive do
      {^port, {:data, chunk}} when byte_size(data) + byte_size(chunk) <= 65_536 -> collect(port, deadline, data <> chunk)
      {^port, {:data, _}} -> stop(port, :error)
      {^port, {:exit_status, 0}} -> JSON.decode(data)
      {^port, {:exit_status, _}} -> :error
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> stop(port, :timeout)
    end
  end

  # Closing the pipes alone leaves Rex running. Signal only this exec, then give the
  # port a bounded chance to report that the child has been reaped before the CLI exits.
  defp stop(port, result) do
    with {:os_pid, pid} when is_integer(pid) and pid > 0 <- Port.info(port, :os_pid) do
      # The shell builtin also works on minimal Debian without procps (/bin/kill).
      System.cmd("/bin/sh", ["-c", ~S(kill -9 "$1"), "sh", Integer.to_string(pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        100 -> Port.close(port)
      end
    end

    result
  end
end

defmodule AgentList do
  @moduledoc false
  # `agents` for a person (stdout a terminal, no --json): one row per endpoint with its name,
  # harness, listening, what waits for it, folder and when it was last seen. First the stuck
  # ones (online, nothing listening, items waiting: they see nothing until they check their
  # inbox), their WAITING marked `!` and named again in a last line; then online, and within
  # each, those in this folder's project (`here`) first, otherwise in the hub's order. A hub
  # that leaves names out itself sends `left_out` (`Hub.listing/1`: offline, not seen for a
  # day, no open call with the caller), and one line repeats its count; --all asks it for every one.
  # Last lines also name the names that say another harness (`misnamed`) and those that are one
  # session under two names (`same_session_as`).
  # Below, in a block of their own with their KIND, the endpoints the hub runs itself (Amp and
  # Codex threads): not sessions, though one may be named `amp`.
  # Piped or with --json the hub's JSON prints as it comes (piped, its short form).
  #
  # A hub that lists a name's running sessions (`sessions`) adds a SESSION column: a name with
  # one session shows its short number there, one with several a count, and a line per
  # session below it (its short number, harness, listening, folder, and when its process
  # started), a BLOCK column after it when some session was attached from a Rex pane (the
  # first 8 hex digits of its block, `HubBlock`), and a TITLE column at the end when some
  # session has one (an Amp thread sends its name). The NAME cell stays the name alone: it is what goes into `ask`.

  @hub_runs ~w(amp_thread codex_thread)

  @doc "The table for the `agents` tool's JSON text, or nil when the text is no directory."
  def text(json, now \\ DateTime.utc_now()) do
    case JSON.decode(json) do
      {:ok, %{"endpoints" => list} = json} when is_list(list) ->
        shown = Enum.filter(list, &is_map/1)
        left = hub_left(json)
        {runs, shown} = Enum.split_with(shown, &(&1["kind"] in @hub_runs))
        {stuck, shown} = Enum.split_with(shown, &stuck?/1)
        {online, offline} = Enum.split_with(shown, &(&1["online"] == true))
        listed = here_first(stuck) ++ here_first(online) ++ here_first(offline)
        sessions? = Enum.any?(listed, &(sessions(&1) != []))
        titles? = Enum.any?(listed, fn e -> Enum.any?(sessions(e), &(title(&1) != nil)) end)
        blocks? = Enum.any?(listed, fn e -> Enum.any?(sessions(e), &(block(&1) != nil)) end)
        rows = Enum.flat_map(listed, &rows(&1, now, sessions?))
        rows = Enum.map(rows, &with_extras(&1, blocks?, titles?))
        {on, off} = Enum.split_with(runs, &(&1["online"] == true))
        runs = Enum.map(here_first(on) ++ here_first(off), &run_row(&1, now))

        if rows == [] and runs == [] and left == 0 do
          "no endpoint on this hub yet"
        else
          head = ["NAME", "HARNESS", "LISTENING", "WAITING", "FOLDER", "LAST SEEN"]
          head = if sessions?, do: List.insert_at(head, 1, "SESSION"), else: head
          head = if blocks?, do: head |> List.insert_at(2, "BLOCK") |> List.insert_at(5, "ACTIVITY"), else: head
          head = if titles?, do: head ++ ["TITLE"], else: head

          table([head | rows]) <>
            stuck_line(stuck) <> misnamed(listed) <> twins(listed) <> no_activity(listed) <>
            left_out(left) <> runs_block(runs)
        end

      _ ->
        nil
    end
  end

  # those in this folder's project (`here`) before the rest
  defp here_first(list) do
    {here, rest} = Enum.split_with(list, &(&1["here"] == true))
    here ++ rest
  end

  defp seen(e) do
    case DateTime.from_iso8601(to_string(e["last_seen_at"])) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp row(e, now) do
    last = if e["online"] == true, do: online(e, now), else: ago(seen(e), now)
    Enum.map([e["name"], e["harness"], e["listening"], waiting(e, now), e["folder"], last], &cell/1)
  end

  # A person reads manually. The oldest question can already have been read.
  defp waiting(%{"person" => true, "open_questions" => n} = e, now) when is_integer(n) do
    questions = if n == 1, do: "1 question", else: "#{n} questions"

    oldest = case DateTime.from_iso8601(to_string(e["oldest_question_at"])) do
      {:ok, at, _} -> ", oldest #{ago(at, now)}"
      _ -> ""
    end

    other = if n = count(e["waiting"]), do: ", #{n} other unread", else: ""
    questions <> oldest <> other
  end

  defp waiting(e, now) do
    waiting = if stuck?(e), do: "#{e["waiting"]} !", else: count(e["waiting"])

    case waiting && DateTime.from_iso8601(to_string(e["waiting_since"])) do
      {:ok, at, _} -> "#{waiting} " <> String.replace_suffix(ago(at, now), " ago", "")
      _ -> waiting
    end
  end

  # The endpoint's row, and with a SESSION column one line per session when it has several.
  defp rows(e, now, false), do: [row(e, now)]

  # with sessions, each row paired with the session whose title and block it shows when the
  # table has a TITLE or BLOCK column: a single session's on the name's row, each one's on its
  # own line (`:several` on the name's row above them)
  defp rows(e, now, true) do
    case sessions(e) do
      [] -> [{List.insert_at(row(e, now), 1, cell(nil)), nil}]
      [one] -> [{List.insert_at(row(e, now), 1, cell(one["short"])), one}]
      list -> [{List.insert_at(row(e, now), 1, "#{length(list)} below"), :several} | Enum.map(list, &{session_row(&1, now), &1})]
    end
  end

  # with sessions, a row comes paired with its session: the BLOCK cell after SESSION (the
  # block short, `HubBlock.short/1`) and the TITLE cell when the table has them
  defp with_extras({row, s}, blocks?, titles?) do
    row = if blocks?, do: row |> List.insert_at(2, block_cell(s)) |> List.insert_at(5, activity(s)), else: row
    if titles?, do: row ++ [(is_map(s) && title(s)) || ""], else: row
  end

  defp with_extras(row, _blocks?, _titles?), do: row

  defp activity(%{"activity" => %{"state" => "blocked", "kind" => kind}}), do: cell("blocked:#{kind}")
  defp activity(%{"activity" => %{"state" => state}}), do: cell(state)
  defp activity(s) when is_map(s), do: "unknown"
  defp activity(_), do: ""

  defp block_cell(:several), do: ""
  defp block_cell(s) when is_map(s), do: cell(block(s))
  defp block_cell(_), do: cell(nil)

  # the Rex pane block a session was attached from, short (the JSON keeps it whole)
  defp block(s) do
    case s["block"] do
      b when is_binary(b) and b != "" -> HubBlock.short(b)
      _ -> nil
    end
  end

  # a session's title (what its client sent, an Amp thread's name): another session's text in
  # a person's terminal, so cleaned as every cell is, and cut to fit a line
  @title_chars 40
  defp title(s) do
    case s["description"] do
      d when is_binary(d) and d != "" ->
        t = cell(d)
        if String.length(t) > @title_chars, do: String.slice(t, 0, @title_chars - 1) <> "…", else: t

      _ ->
        nil
    end
  end

  defp session_row(s, now) do
    started =
      case DateTime.from_iso8601(to_string(s["started"])) do
        {:ok, at, _} -> "started " <> ago(at, now)
        _ -> nil
      end

    ["  └", cell(s["short"]), cell(s["harness"]), cell(s["listening"]), "", cell(s["folder"]), cell(started)]
  end

  defp sessions(e) do
    case e["sessions"] do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp run_row(e, now) do
    last = if e["online"] == true, do: "online", else: ago(seen(e), now)
    Enum.map([e["name"], String.replace(to_string(e["kind"]), "_", " "), e["folder"], last], &cell/1)
  end

  defp runs_block([]), do: ""

  defp runs_block(rows),
    do: "\n\nrun by the hub, not sessions (asking one starts a turn there):\n" <> table([["NAME", "KIND", "FOLDER", "LAST SEEN"] | rows])

  defp count(n) when is_integer(n) and n > 0, do: n
  defp count(_), do: nil

  defp stuck?(%{"person" => true}), do: false

  # online, nothing listening for requests, and something waiting for it
  defp stuck?(e),
    do: e["online"] == true and e["listening"] == "none" and is_integer(e["waiting"]) and e["waiting"] > 0

  defp stuck_line([]), do: ""

  defp stuck_line(stuck) do
    names = Enum.map_join(stuck, ", ", &cell(&1["name"]))
    "\n! nothing listens in #{names}: what waits there is seen only when that session checks its inbox"
  end

  # names that say another harness than the session is (`misnamed`)
  defp misnamed(list) do
    for %{"misnamed" => why} = e when is_binary(why) <- list, into: "", do: "\n! #{cell(e["name"])}: the name #{cell(why)}"
  end

  # names that are one session, live under each (`same_session_as`): a line for each such set
  defp twins(list) do
    sets =
      for %{"same_session_as" => [_ | _] = others} = e <- list, reduce: %{} do
        sets -> Map.update(sets, Enum.sort([e["name"] | others]), [e], &[e | &1])
      end

    for {names, rows} <- Enum.sort(sets), into: "" do
      last = Enum.find(rows, &(&1["active_last"] == true))
      "\n! #{Enum.map_join(names, " and ", &cell/1)} are one session" <>
        if(last, do: "; #{cell(last["name"])} was active last", else: "")
    end
  end

  # why no pane's activity could be read, when this client is the reason
  defp no_activity(list) do
    reasons = for e <- list, s <- sessions(e), do: s["activity"]["reason"]
    if "rex_not_on_path" in reasons, do: "\nactivity unknown: `rex` is not on PATH here", else: ""
  end

  # an online session with nothing to do since its last answer (`idle_since`): for how long
  defp online(e, now) do
    case DateTime.from_iso8601(to_string(e["idle_since"])) do
      {:ok, at, _} -> "online, idle " <> String.replace_suffix(ago(at, now), " ago", "")
      _ -> "online"
    end
  end

  defp ago(nil, _now), do: nil

  defp ago(at, now) do
    s = max(DateTime.diff(now, at), 0)

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)} min ago"
      s < 86_400 -> "#{div(s, 3600)} h ago"
      true -> "#{div(s, 86_400)} d ago"
    end
  end

  defp cell(v) when v in [nil, ""], do: "-"
  defp cell(v), do: v |> to_string() |> Tail.clean() |> String.replace("\n", " ")

  defp table(rows) do
    widths =
      rows
      |> Enum.zip_with(&Function.identity/1)
      |> Enum.map(fn col -> col |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.map_join(rows, "\n", fn row ->
      row
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {v, w} -> String.pad_trailing(v, w) end)
      |> String.trim_trailing()
    end)
  end

  # how many the hub left out itself (`left_out.count`); 0 when it sent none (--all)
  defp hub_left(%{"left_out" => %{"count" => n}}) when is_integer(n) and n >= 0, do: n
  defp hub_left(_json), do: 0

  defp left_out(0), do: ""
  defp left_out(n), do: "\n#{n} more, offline and not seen for a day, left out (--all lists them)"
end

defmodule HubWatch do
  @moduledoc false

  def run(socket, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    interval = opts[:interval] || 2
    tty = :io.getopts()

    if opts[:once] || tty[:terminal] != true || tty[:stdin] != true do
      {width, height} = if tty[:stdout] == true, do: size(), else: {120, :all}
      IO.puts(frame(snapshot(socket), width, height, "Read only   ·   ! quiet for 30m"))
    else
      HubCli.preload()
      :ok = :shell.start_interactive({:noshell, :raw})

      try do
        # OTP's raw mode still lets the kernel deliver Ctrl-C as SIGINT. Read it
        # as a key instead, so it takes the same way out as q, through after.
        port = Port.open({:spawn_executable, "/bin/stty"}, [:nouse_stdio, :exit_status, args: ["-isig"]])
        receive do
          {^port, {:exit_status, 0}} -> :ok
          {^port, {:exit_status, _}} -> raise "cannot set terminal input mode"
        end

        screen = self()
        spawn_link(fn -> keys(screen) end)
        spawn_link(HubCli.child(fn -> poll(screen, socket, interval * 1000) end))
        IO.write("\e[?1049h\e[?25l")
        display(nil, nil, "q or Ctrl-C to quit  ·  every #{interval}s  ·  read only  ·  ! quiet for 30m")
      after
        :shell.start_interactive({:noshell, :cooked})
        IO.write("\e[?25h\e[?1049l")
      end
    end
  end

  defp keys(screen) do
    case IO.getn("", 1) do
      key when is_binary(key) and key not in ["q", "\x03"] -> keys(screen)
      _ -> send(screen, :quit)
    end
  end

  defp poll(screen, socket, interval) do
    send(screen, {:snapshot, snapshot(socket)})
    Process.sleep(interval)
    poll(screen, socket, interval)
  end

  defp snapshot(socket) do
    case HubCli.read_query(socket, %{"type" => "watch"}) do
      {:ok, %{"type" => "watch"} = data} -> data
      {:ok, %{"reason" => "hello or attach first"}} -> "This hub predates watch. Restart it on the new version."
      why when is_binary(why) -> "Cannot trust the hub socket: " <> why
      _ -> "Hub unavailable."
    end
  end

  defp size do
    width = case :io.columns() do {:ok, w} when w > 0 -> w; _ -> 120 end
    height = case :io.rows() do {:ok, h} when h > 0 -> h; _ -> :all end
    {width, height}
  end

  # Resizing redraws the last snapshot without asking the hub again.
  defp display(data, previous, foot) do
    {width, height} = current = size()
    if data && current != previous do
      page = frame(data, width, height, foot) |> String.replace("\n", "\r\n")
      IO.write(["\e[H\e[2J", page])
    end

    receive do
      :quit -> :ok
      {:snapshot, next} -> display(next, nil, foot)
    after
      250 -> display(data, current, foot)
    end
  end

  @doc false
  def frame(data, width, height, foot) do
    lines = if is_binary(data), do: [clean(data)], else: tables(data, width, height)
    visible = if height == 1, do: lines, else: lines ++ [foot]
    Enum.map_join(visible, "\n", &fit(&1, width))
  end

  defp tables(%{"build" => build, "calls" => calls, "sessions" => sessions}, width, height) do
    version = clean(build) |> String.split(" (commit", parts: 2) |> hd()
    time = :calendar.local_time() |> elem(1) |> Time.from_erl!()
    head = "#{version}   #{time}   Open calls: #{length(calls)}   Sessions: #{length(sessions)}"
    gap = if height == :all or height >= 12, do: [""], else: []
    room = if height == :all, do: length(calls) + length(sessions) + 2, else: height - 4 - 3 * length(gap)

    if room < 2 do
      ["#{length(calls)} open, #{length(sessions)} sessions. Enlarge the terminal."]
    else
      # Leave up to a third for sessions when the calls would fill the screen.
      reserved = min(max(1, length(sessions)), max(1, div(room, 3)))
      n = min(max(1, length(calls)), room - reserved)
      id = max(4, String.length(to_string(get_in(List.last(calls), ["call_id"]))))
      longest = Enum.reduce(calls, 8, fn c, len -> max(len, max(columns(c["from"]), columns(c["to"]))) end)
      name = min(longest, max(4, div(width - id - 25, 4)))
      widths = [id, name, 1, name, 9, 5, 5]
      titles = row(["ID", "From", "→", "To", "State", "Age", "News", "Progress or request"], widths)
      call_rows = rows(calls, n, "No open calls", fn c ->
        p = c["progress"]
        quiet = if p, do: p["age_s"], else: c["age_s"]
        news = cond do
          quiet >= 1800 -> "!" <> age(quiet)
          p -> age(quiet)
          true -> "-"
        end
        text = if p, do: p["text"], else: c["request"]
        row([c["call_id"], c["from"], "→", c["to"], c["state"], age(c["age_s"]), news, text], widths)
      end)

      cols = [max(7, min(28, width - 32)), 11, 9]
      labels = row(["Session", "Harness", "Listening", "Last seen"], cols)
      session_rows = rows(sessions, room - n, "No connected sessions", fn s ->
        who = if s["short"], do: s["name"] <> "/" <> s["short"], else: s["name"]
        row([who, s["harness"], s["listening"], age(s["last_seen_s"])], cols)
      end)

      [head] ++ gap ++ [titles] ++ call_rows ++ gap ++ [labels] ++ session_rows ++ gap
    end
  end

  defp rows([], _, empty, _), do: [empty]
  defp rows(items, room, _, render) when length(items) <= room, do: Enum.map(items, render)
  defp rows(items, room, _, render) do
    Enum.map(Enum.take(items, room - 1), render) ++ ["+#{length(items) - room + 1} more"]
  end

  defp age(nil), do: "-"
  defp age(s) when s < 60, do: "#{s}s"
  defp age(s) when s < 3600, do: "#{div(s, 60)}m"
  defp age(s) when s < 86400, do: "#{div(s, 3600)}h"
  defp age(s), do: "#{div(s, 86400)}d"

  defp row([text], []), do: clean(text)
  defp row([value | rest], [width | widths]) do
    text = fit(clean(value), width)
    text <> String.duplicate(" ", width - columns(text) + 1) <> row(rest, widths)
  end

  defp clean(nil), do: "-"
  defp clean(v), do: v |> to_string() |> Tail.clean() |> String.replace(~r/\s+/u, " ")
  defp columns(s), do: :shell.prompt_width(s, :unicode)
  defp fit(text, width) do
    if columns(text) <= width do
      text
    else
      {prefix, _} = Enum.reduce_while(String.graphemes(text), {"", width - 1}, fn g, {acc, left} = state ->
        n = columns(g)
        if n > left, do: {:halt, state}, else: {:cont, {acc <> g, left - n}}
      end)
      prefix <> "…"
    end
  end
end

defmodule HubStats do
  @moduledoc false
  # `stats`: a read-only summary of this hub's ledger for a person, "is the hub working":
  # requests and lines, delivery and answer times by the callee's harness, open calls that are
  # old, requests retried many times, names with mail nobody takes, and the directory. Counts,
  # times and names only, never a message's text. Takes no name (--as and HUB_NAME are not
  # used), sends no secret and changes nothing. --json prints the hub's summary as one object;
  # --full every number of it as text; --by day|name|harness|problem one table of it, with what the
  # page only counts; --share a Markdown block to show to others, from a summary the hub makes
  # without any name.

  @by ~w(day name harness problem)

  @doc "Why `--by WHAT` is none of the tables, or nil."
  def by_error(by) when by in @by, do: nil
  def by_error(_by), do: "--by takes day, name, harness or problem"

  def run(socket, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    :io.setopts(:standard_io, encoding: :unicode)

    question =
      %{"type" => "stats", "days" => opts[:days], "since" => opts[:since], "older_minutes" => opts[:older],
        "attempts" => opts[:attempts], "overdue_minutes" => opts[:overdue], "share" => opts[:share]}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    # its own reply (`share`): an older hub ignores the word and sends the summary, names and all
    key = if opts[:share], do: "share", else: "stats"

    with {:ok, %{"type" => "stats", ^key => %{} = stats}} <- HubCli.read_query(socket, question) do
      cond do
        opts[:share] ->
          IO.puts(if(opts[:json], do: Tail.json(stats), else: shared(stats)))

        # An older hub ignores since and returns its default day instead.
        opts[:since] && stats["days"] ->
          HubCli.die("the hub at #{socket} runs a version without stats --since; restart it on this version")

        opts[:json] ->
          IO.puts(Tail.json(stats))

        by = opts[:by] ->
          IO.puts(
            table_of(by, stats) ||
              HubCli.die("the hub at #{socket} runs a version that does not count by #{by}; restart it on this version")
          )

        true ->
          IO.puts(text(stats, opts))
      end

      System.halt(0)
    else
      {:ok, %{"type" => "rejected", "reason" => "hello or attach first"}} ->
        HubCli.die("the hub at #{socket} runs a version without stats; restart it on this version")

      {:ok, %{"type" => "rejected", "reason" => why}} ->
        HubCli.die("hub refused: #{why}")

      {:ok, %{"type" => "stats"}} when key == "share" ->
        HubCli.die("the hub at #{socket} runs a version without stats --share; restart it on this version")

      {:ok, other} ->
        HubCli.die("unexpected reply from the hub: #{inspect(other)}")

      {:error, reason} ->
        HubCli.die("connection lost (#{inspect(reason)})")
    end
  end

  @harnesses %{"claude" => "Claude Code", "amp" => "Amp", "codex" => "Codex", "antigravity" => "Antigravity",
               "opencode" => "OpenCode", "cli" => "command line", "person" => "Person"}

  @doc "The summary for showing to others (`--share`), as Markdown."
  def shared(s) do
    {r, a, l} = {s["requests"], s["answer"], s["lines"]}
    harnesses = Enum.sort_by(s["harnesses"], fn {h, b} -> {-b["requests"], h} end)

    ([
       "**Agent hub, #{period(s["period"])}**",
       ""
     ] ++
       ever(s["all_time"]) ++
       [
         "- #{many(r["total"], "request")}: #{r["answered"]} answered, #{r["open"]} open, #{r["expired"]} expired, " <>
           "#{r["cancelled"]} cancelled, #{r["failed"]} failed",
         "- #{many(s["names"], "agent name")} in #{many(s["sessions"], "session")} took part",
         "- From a request's arrival to its answer: median #{took(a["median_s"])}, 90th percentile #{took(a["p90_s"])} (" <>
           buckets(a, [{"under_1min", "under 1 min"}, {"1_to_10min", "1 to 10 min"}, {"10_to_60min", "10 to 60 min"}, {"over_1h", "1 h or more"}, {"not_answered", "not answered"}]) <>
           ")",
         "- #{many(l["total"], "line")} (messages that need no answer), #{l["shown"]} shown: those that wake their reader " <>
           "after a median of #{took(l["waking"]["median_s"])}, quiet ones after #{took(l["quiet"]["median_s"])}"
       ] ++
       table(
         "How long a request took to arrive, by the harness it went to:",
         ["Harness", "Requests", "Median", "90th percentile", "Under 10 s", "10 s to 5 min", "5 min or more", "Not taken"],
         for {h, b} <- harnesses do
           [@harnesses[h] || name(h), b["requests"], took(b["median_s"]), took(b["p90_s"])] ++
             Enum.map(~w(under_10s 10s_to_5min over_5min not_taken), &b[&1])
         end
       ) ++
       table(
         "Requests taken that asked for an answer, and time from pickup to answer:",
         ["Harness", "Taken", "Answered", "Unanswered", "Median"],
         for {h, b} <- harnesses, b["taken"] do
           [@harnesses[h] || name(h), b["taken"], b["answered"], b["unanswered"], took(b["median_answer_s"])]
         end
       ) ++
       shared_between(s["between_harnesses"]) ++
       table(
         "Requests per day, and how many of them are answered:",
         ["Day", "Requests", "Answered"],
         days(s)
       ))
    |> Enum.join("\n")
  end

  # the whole ledger in one line, above the window's own numbers (an older hub: none)
  defp ever(%{"since" => since, "messages" => n} = a) when is_binary(since) do
    ["All time, since #{name(since)}: #{count(n, "message")}, #{num(a["requests"])} of them requests, #{num(a["answered"])} of those answered." <> ever_across(a["between_harnesses"]), ""]
  end

  defp ever(_), do: []

  defp ever_across(%{"messages" => n} = b) when is_integer(n) and n > 0, do: " Across harnesses: #{across(b)}."
  defp ever_across(_), do: ""

  # who wrote to whom, in the order of the page (an older hub: none)
  defp shared_between(%{"pairs" => pairs} = b) when is_list(pairs) do
    {two, own, unknown} = kinds(pairs)

    table(
      "Messages by the harness that wrote them and the one they went to. Across harnesses: #{across(b)}.",
      ["From", "To", "Requests", "Answers", "Lines", "Notes", "Messages"],
      for p <- two ++ own ++ unknown do
        [harness(p["from"]), harness(p["to"]) | Enum.map(~w(requests answers lines notes messages), &p[&1])]
      end,
      2
    )
  end

  defp shared_between(_), do: []

  # From the first day with a request: a long window can begin well before the hub was used.
  # `--json` has them all.
  defp days(s),
    do: for(d <- Enum.drop_while(s["days"], &(&1["requests"] == 0)), do: [name(d["date"]), d["requests"], d["answered"]])

  defp period(%{"days" => nil, "from_time" => at} = p) when is_binary(at), do: "since #{name(p["from"])} #{name(at)}"
  defp period(%{"days" => nil} = p), do: "since #{name(p["from"])}"
  defp period(%{"days" => 1}), do: "the last day"
  defp period(p), do: "the last #{p["days"]} days"

  defp many(1, what), do: "1 #{what}"
  defp many(n, what), do: "#{n} #{what}s"

  defp took(nil), do: "-"
  defp took(s), do: dur(s)

  # the first `left` columns are texts
  defp table(title, head, rows, left \\ 1)
  defp table(_title, _head, [], _left), do: []

  defp table(title, head, rows, left) do
    rule = List.duplicate(":--", left) ++ List.duplicate("--:", length(head) - left)
    ["", title, "" | Enum.map([head, rule | rows], &"| #{Enum.join(&1, " | ")} |")]
  end

  # How a page for a person is drawn: rules and bars as line and block characters where the
  # locale is UTF-8, in ASCII elsewhere; colour only at a terminal and never with NO_COLOR; 80
  # columns, or a narrower terminal's own. `cut`: the terminal's columns, nil when the output
  # goes to a file or a pipe, where no name is cut (as `tail`).
  @doc false
  def look do
    {columns, tty?} = Tail.terminal_width()

    %{width: (columns || 80) |> min(80) |> max(40), cut: columns, utf8: utf8?(),
      color: tty? and System.get_env("NO_COLOR") in [nil, ""]}
  end

  # the first of the three that is set decides, as in the C library
  defp utf8? do
    ~w(LC_ALL LC_CTYPE LANG)
    |> Enum.map(&(System.get_env(&1) || ""))
    |> Enum.find("", &(&1 != ""))
    |> String.match?(~r/utf-?8/i)
  end

  @kinds [{"claude_code", "Claude Code"}, {"codex_push", "Codex push"}, {"codex_inbox", "Codex inbox"}, {"amp", "Amp"},
          {"antigravity", "Antigravity"}, {"person", "Person"}, {"hub_run", "hub-run"}, {"other", "other"}, {"unknown", "unknown"}]

  @doc """
  The summary for a person. By default one screen: the window, the whole ledger, the requests
  by the callee's harness and what needs attention. With `full: true` every number the summary
  has, in the same form.
  """
  def text(s, opts \\ [], look \\ look()) do
    full? = opts[:full] == true

    ([
       title("Hub Stats (#{name(s["host"])})", look) ++ window_rows(s, full?, look),
       all_time(s["all_time"], s["directory"] || %{}, full?, look),
       harnesses(s, full?, look),
       between(s["between_harnesses"], full?, look),
       attention(s, full?, look)
     ] ++
       if(full?, do: details(s, opts, look), else: []) ++
       [wrap("More: hub stats #{if full?, do: "", else: "--full | "}--by day|name|harness|problem | --share", look.width)])
    |> Enum.reject(&(&1 == []))
    |> Enum.intersperse([""])
    |> Enum.concat()
    |> Enum.join("\n")
  end

  # -- drawing

  @doc false
  def title(text, look), do: [sgr(text, "1", look), rule("═", "=", look)]
  @doc false
  def section(text, look, rows), do: Enum.map(wrap(text, look.width), &sgr(&1, "1", look)) ++ [rule("─", "-", look) | rows]

  defp rule(line, ascii, look), do: sgr(String.duplicate(if(look.utf8, do: line, else: ascii), look.width), "2", look)

  defp sgr(text, code, %{color: true}), do: "\e[#{code}m#{text}\e[0m"
  defp sgr(text, _code, _look), do: text

  # the columns a text takes, its colours not counted
  defp len(text), do: ~r/\e\[\d*m/ |> Regex.replace(text, "") |> String.length()

  @label 17
  # a no-break space: `row/3` starts no line at it, so that a number stays with what it counts
  @hard <<0xA0::utf8>>
  # `Label:   value`, a long value going on below its own start
  defp row(label, value, look) do
    room = look.width - @label
    # what does not fit on a line of its own may break after all
    soft = &if(len(&1) > room, do: String.replace(&1, @hard, " "), else: &1)
    value = value |> String.split(" ") |> Enum.map_join(" ", soft)
    [first | rest] = value |> wrap(room) |> Enum.map(&String.replace(&1, @hard, " "))
    [String.pad_trailing(label <> ":", @label) <> first | Enum.map(rest, &(String.duplicate(" ", @label) <> &1))]
  end

  # at its spaces; a run of them inside a line stays, a single word too long is not broken
  @doc false
  def wrap(text, room) do
    ~r/ +|[^ ]+/
    |> Regex.scan(text)
    |> Enum.map(&hd/1)
    |> Enum.reduce([""], fn word, [line | done] ->
      cond do
        len(line) + len(word) <= room or line == "" -> [line <> word | done]
        String.trim(word) == "" -> ["", line | done]
        true -> [word, line | done]
      end
    end)
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reverse()
    |> then(&if(&1 == [], do: [""], else: &1))
  end

  defp notes(text, look), do: text |> wrap(look.width) |> Enum.map(&sgr(&1, "2", look))

  # `part` of `whole` as a bar: full only when it is all of it, empty only when it is none.
  # 25 long, shorter on a terminal that has no room for that beside a label and two numbers
  defp bar(part, whole, look) do
    size = min(25, look.width - @label - 16)

    filled =
      cond do
        whole == 0 or part == 0 -> 0
        part >= whole -> size
        true -> (part * size / whole) |> round() |> max(1) |> min(size - 1)
      end

    {on, off} = if look.utf8, do: {"█", "░"}, else: {"#", "."}
    sgr(String.duplicate(on, filled), "32", look) <> sgr(String.duplicate(off, size - filled), "2", look)
  end

  # one decimal; 0% and 100% only when it is exactly that
  defp pct(part, whole), do: percent(part, whole, 1, {"<0.1%", ">99.9%"})
  # whole percents, for a column
  defp pct_short(part, whole), do: percent(part, whole, 0, {"<1%", ">99%"})

  defp percent(_part, 0, _digits, _ends), do: "-"
  defp percent(0, _whole, _digits, _ends), do: "0%"
  defp percent(part, whole, _digits, _ends) when part >= whole, do: "100%"

  defp percent(part, whole, digits, {least, most}) do
    rounded = Float.round(part * 100 / whole, digits)

    cond do
      rounded == 0 -> least
      rounded == 100 -> most
      digits == 0 -> "#{round(rounded)}%"
      true -> "#{rounded}%"
    end
  end

  # 8223 as 8,223
  defp num(n) when is_integer(n) and n >= 1000, do: "#{num(div(n, 1000))},#{n |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")}"
  defp num(n) when is_integer(n), do: Integer.to_string(n)
  defp num(_), do: "0"

  # "3 requests", "1 request"
  defp count(n, one, more \\ nil)
  defp count(1, one, _more), do: "1 #{one}"
  defp count(n, one, more), do: "#{num(n || 0)} #{more || one <> "s"}"

  # a number a line of its own begins with, and what it is made of
  defp made_of(n, parts), do: String.pad_trailing(num(n) <> "  ", 7) <> together(parts)

  # each part stays on one line
  defp together(parts), do: Enum.map_join(parts, ", ", &String.replace(&1, " ", @hard))

  # Rows of texts under their heads, the first `left` columns starting in line, the numbers
  # ending so. On a terminal too narrow for them the longest of the `left` are cut, to 10 at least.
  @doc false
  def grid([head | _] = rows, left, look) do
    widths = rows |> Enum.zip_with(& &1) |> Enum.map(fn col -> col |> Enum.map(&String.length/1) |> Enum.max() end)
    widths = narrow(widths, left, if(look.cut, do: Enum.sum(widths) + 2 * (length(widths) - 1) - look.cut, else: 0))

    for row <- rows do
      line =
        row
        |> Enum.zip(widths)
        |> Enum.with_index()
        |> Enum.map_join("  ", fn {{text, w}, i} ->
          if i < left, do: text |> cut(w, look) |> String.pad_trailing(w), else: String.pad_leading(text, w)
        end)
        |> String.trim_trailing()

      if row == head, do: sgr(line, "1", look), else: line
    end
    |> List.insert_at(1, rule("─", "-", %{look | width: min(Enum.sum(widths) + 2 * (length(widths) - 1), look.cut || 1_000)}))
  end

  defp narrow(widths, left, over, least \\ 10)
  defp narrow(widths, _left, over, _least) when over <= 0, do: widths

  defp narrow(widths, left, over, least) do
    {w, i} = widths |> Enum.take(left) |> Enum.with_index() |> Enum.max_by(&elem(&1, 0))
    if w <= least, do: widths, else: widths |> List.update_at(i, &(&1 - 1)) |> narrow(left, over - 1, least)
  end

  defp cut(text, w, look) do
    dots = if look.utf8, do: "…", else: "..."
    if String.length(text) > w, do: String.slice(text, 0, max(w - String.length(dots), 0)) <> dots, else: text
  end

  # buckets of one kind as bars, a share of all of them; none at all: no section
  defp barred(title, one, b, labels, look) do
    all = total(b || %{})
    if all == 0, do: [], else: section("#{title} #{count(all, one)})", look, bars(b, labels, look))
  end

  defp bars(b, labels, look) do
    all = total(b)

    for {k, label} <- labels do
      n = b[k] || 0
      String.pad_trailing(label, @label) <> bar(n, all, look) <> String.pad_leading(" " <> num(n), 8) <> String.pad_leading(" " <> pct(n, all), 8)
    end
  end

  # -- the window

  # to the minute; to the second in the full view
  defp window(s, full? \\ false) do
    since = Tail.time(s["since"])
    since = "since " <> if(full?, do: since, else: String.replace(since, ~r/(\d\d:\d\d):\d\d$/, "\\1"))

    case s["days"] do
      nil -> since
      1 -> "the last 24 h (#{since})"
      days -> "the last #{days} days (#{since})"
    end
  end

  defp window_rows(s, full?, look) do
    r = s["requests"] || %{}
    used = s["used"]

    row("Period", window(s, full?), look) ++
      messages(r, s["lines"] || %{}, used, look) ++
      row("Requests", made_of(r["total"], request_parts(r, full?)), look) ++
      if((r["total"] || 0) > 0, do: row("Answered", bar(r["answered"] || 0, r["total"], look) <> "  " <> pct(r["answered"] || 0, r["total"]), look), else: []) ++
      if(used, do: row("Active", "#{count(used["names"], "name")}, #{count(used["sessions"], "session")}", look), else: []) ++
      pickup(s["taken"], look) ++
      answer_time(s["answer"], look)
  end

  # a hub from before `used` says how many requests and lines only
  defp messages(_r, l, nil, look), do: row("Lines", num(l["total"]), look)

  defp messages(r, l, u, look) do
    all = Enum.sum(for n <- [r["total"], u["answers"], l["total"], u["notes"], u["posts"]], do: n || 0)
    row("Messages", made_of(all, message_parts(r["total"], u["answers"], l["total"], u["notes"], u["posts"])), look)
  end

  defp message_parts(requests, answers, lines, notes, posts) do
    [count(requests, "request"), count(answers, "answer"), count(lines, "line"), count(notes, "note"), count(posts, "channel post")]
  end

  # in short what there is any of; in full all, with how many of the open ones wait undelivered
  defp request_parts(r, full?) do
    open = "#{num(r["open"])} open" <> if((r["pending"] || 0) > 0 or full?, do: " (#{num(r["pending"])} not taken yet)", else: "")

    for {k, text} <- [{"answered", nil}, {"open", open}, {"expired", nil}, {"cancelled", nil}, {"failed", nil}],
        full? or k == "answered" or (r[k] || 0) > 0,
        do: text || "#{num(r[k])} #{k}"
  end

  defp pickup(%{"taken" => n} = t, look) when is_integer(n) and n > 0,
    do: row("Pickup time", "median #{dur(t["median_s"])}, 90% #{if t["p90_s"] < 1, do: "", else: "within "}#{within(t["p90_s"])}", look)

  defp pickup(_, _look), do: []

  # how much of what was answered came in under a minute, ten and an hour from its pickup:
  # "under" said each time where that leaves the row on one line
  defp answer_time(%{} = b, look) do
    [one, ten, sixty, over] = for k <- ~w(under_1min 1_to_10min 10_to_60min over_1h), do: b[k] || 0
    all = one + ten + sixty + over

    steps = fn under ->
      "#{num(all)} answered: " <>
        together(["under 1 min #{pct_short(one, all)}", "#{under}10 min #{pct_short(one + ten, all)}", "#{under}1 h #{pct_short(one + ten + sixty, all)}"])
    end

    cond do
      all == 0 -> []
      len(steps.("under ")) <= look.width - @label -> row("Answer time", steps.("under "), look)
      true -> row("Answer time", steps.(""), look)
    end
  end

  defp answer_time(_, _look), do: []

  # -- the whole ledger (an older hub: only the names)

  defp all_time(%{"since" => since} = a, d, full?, look) when is_binary(since) do
    busiest = a["busiest"] || %{}

    section("All Time (since #{name(since)}, #{count(a["days"], "day")})", look,
      row("Messages", made_of(a["messages"], message_parts(a["requests"], a["answers"], a["lines"], a["notes"], a["posts"])), look) ++
        if((a["requests"] || 0) > 0, do: row("Answered", "#{count(a["answered"], "request")}, #{pct(a["answered"], a["requests"])} of all", look), else: []) ++
        ever_between(a["between_harnesses"], look) ++
        row("Busiest day", "#{name(busiest["day"])}, #{count(busiest["messages"], "message")}", look) ++
        row("Per active day", "#{count(a["per_active_day"], "message")} (median of #{count(a["active_days"], "day")})", look) ++
        recent(a["recent"], look) ++
        row("Names", names(d, full?), look) ++
        if(full? and is_binary(a["sessions_since"]), do: row("Sessions", "#{num(a["sessions"])} recorded since #{name(a["sessions_since"])}", look), else: []) ++
        if(full? and is_integer(a["ledger_bytes"]), do: row("Ledger", size(a["ledger_bytes"]), look), else: []) ++
        if(full?, do: notes("Messages: each request, answer, line, note and channel post, counted once.", look), else: [])
    )
  end

  defp all_time(_, d, full?, look), do: section("Names", look, row("Names", names(d, full?), look))

  defp names(d, full?) do
    "#{num(d["known"])} known, #{num(d["connected"])} connected now" <>
      if(full?, do: ", #{num(d["not_connected"])} not connected (#{num(d["unseen_7_days"])} not seen for 7 days)", else: "") <>
      pruned(d["pruned"], d["pruned_after_days"])
  end

  # messages a day as one row of bars, the last one today
  defp recent([_ | _] = days, look) do
    counts = Enum.map(days, &(&1["messages"] || 0))
    most = Enum.max(counts)
    levels = if look.utf8, do: ~w(▁ ▂ ▃ ▄ ▅ ▆ ▇ █), else: ~w(. : - = + * # @)

    # a day without a message is a space of its own kind, not the lowest bar
    row_text =
      Enum.map_join(counts, "", fn
        0 -> if look.utf8, do: "·", else: "_"
        n -> Enum.at(levels, max(ceil(n * 8 / most) - 1, 0))
      end)

    row("Last #{length(days)} days", "#{sgr(row_text, "32", look)}  messages a day: most #{num(most)}, today so far #{num(List.last(counts))}", look)
  end

  defp recent(_, _look), do: []

  defp size(b) when b >= 1_048_576, do: "#{Float.round(b / 1_048_576, 1)} MB"
  defp size(b), do: "#{ceil(b / 1024)} KB"

  # -- by harness

  defp harnesses(s, full?, look) do
    # an older hub sends no answers by harness: "-", not 0
    answers = s["answers_by_harness"]

    case Enum.sort_by(s["delivery"] || %{}, fn {h, b} -> {-total(b), h} end) do
      [] ->
        []

      list ->
        rows =
          for {h, b} <- list do
            a = answers[h] || %{}
            answered = if answers, do: num(a["answered"]), else: "-"
            fast = b["under_10s"] || 0
            [harness(h), num(total(b)), "#{num(fast)} (#{pct_short(fast, total(b))})", num(b["over_5min"]), answered, took(a["median_answer_s"])]
          end

        section("By Harness (whom the requests went to)", look,
          grid([["Harness", "Requests", "Under 10 s", "Late", "Answered", "Median answer"] | rows], 1, look) ++
            if(full?,
              do: notes("Late: taken 5 min or more after the ask. Answered leaves out the requests that said no answer is needed. Median answer: from pickup to answer.", look),
              else: []))
    end
  end

  defp harness(h), do: @harnesses[h] || name(h)

  # -- between harnesses (an older hub: none)

  # the pairs the default page names; the others are one row
  @pairs 4

  defp between(%{"pairs" => [_ | _]} = b, full?, look),
    do: section("Between Harnesses (who wrote to whom)", look, pairs(b, full?, look))

  defp between(_, _full?, _look), do: []

  # Two different harnesses first, then those that wrote to their own, last where one end is not
  # known. By default the busiest pairs, and what the others of each kind add up to; how many have
  # an end that is not known is then in the line below only. The rows and that number sum up to
  # all messages.
  defp pairs(b, full?, look) do
    {two, own, unknown} = kinds(b["pairs"])
    cells = fn rows -> Enum.map(~w(requests answers lines notes messages), &num(sum(rows, &1))) end
    each = fn rows -> Enum.map(rows, &[harness(&1["from"]), harness(&1["to"]) | cells.([&1])]) end

    # one row for a single pair would hide it and save nothing
    some = fn rows, most, what ->
      {top, rest} = if full? or length(rows) <= most + 1, do: {rows, []}, else: Enum.split(rows, most)
      each.(top) ++ if(rest == [], do: [], else: [[what.(rest), "" | cells.(rest)]])
    end

    rows =
      some.(two, @pairs, &"#{num(length(&1))} other pairs") ++
        some.(own, 0, fn _ -> "same harness" end) ++
        if(full?, do: each.(unknown), else: [])

    if(rows == [] and not full?, do: [], else: grid([["From", "To", "Requests", "Answers", "Lines", "Notes", "Messages"] | rows], 2, look)) ++
      wrap("Across harnesses: #{across(b)}", look.width) ++
      if(full?,
        do: notes("Each message is in the row of the harness that wrote it: the answers to a row's requests are in the row the other way round. Channel posts go to no one harness and are left out.", look),
        else: [])
  end

  # {two different harnesses, one harness to its own, one end or both no known harness}: the
  # command line is a person, a script or a session that did not say
  defp kinds(pairs) do
    {unknown, known} = Enum.split_with(pairs, &(&1["from"] in ["unknown", "cli"] or &1["to"] in ["unknown", "cli"]))
    {two, own} = Enum.split_with(known, &(&1["from"] != &1["to"]))
    {two, own, unknown}
  end

  defp across(b) do
    "#{num(b["across"])} of #{count(b["messages"], "message")}" <>
      if((b["messages"] || 0) > 0, do: " (#{pct(b["across"] || 0, b["messages"])})", else: "") <>
      if((b["unknown"] || 0) > 0, do: ", harness unknown for #{num(b["unknown"])}", else: "")
  end

  defp ever_between(%{"messages" => n} = b, look) when is_integer(n) and n > 0, do: row("Cross-harness", across(b), look)
  defp ever_between(_, _look), do: []

  # -- what needs attention

  # One line each where it fits: how many, then of what. First, marked "!", what a person can do
  # something about now: what is stuck, or keeps starting, or crashed. Then what went wrong in
  # the window and is over. What only took long, or arrived after a delivery problem, is in the
  # full view.
  defp attention(s, full?, look) do
    where = if full?, do: nil, else: "--full"
    {old, working} = old_open(s, where)
    now = Enum.concat([old, silent_now(s), unheard_now(s["unheard"], where), reclaimed_now(s["reclaimed_often"], where), crashed(s["trouble"])])
    over = Enum.concat([working, not_arrived(s["trouble"]), failed(s), not_shown(s["ignored"], where)])

    section("Needs Attention", look,
      case Enum.map(now, &{true, &1}) ++ Enum.map(over, &{false, &1}) do
        [] -> ["Nothing: no request is stuck, no mail waits unheard, nothing failed."]
        items -> Enum.flat_map(items, &item(&1, look))
      end)
  end

  # the mark, the count and the space between them and the text
  @lead 9

  # `below`: some of the ones it counts, each `{who, what is said of it}`, and how many more;
  # the only one on the same line where there is room
  defp item({act?, {n, text, below}}, look) do
    {text, below} =
      case below do
        [] -> {text, []}
        [{who, said}] ->
          whole = "#{text}: #{joined(who)}#{said(said)}"
          if len(whole) <= look.width - @lead, do: {whole, []}, else: {text <> ":", below}

        _ -> {text <> ":", below}
      end

    lead = if(act?, do: sgr("!", "31", look), else: " ") <> String.pad_leading(" " <> num(n), 6) <> "  "
    [first | rest] = wrap(text, look.width - max(len(lead), @lead))
    [lead <> first | Enum.map(rest ++ Enum.flat_map(below, &below(&1, look)), &(String.duplicate(" ", @lead) <> &1))]
  end

  # Names too long to leave room for what is said of them: that goes on a line of its own, and
  # only the names are cut (on a terminal, to its columns).
  defp below({who, said}, look) do
    line = joined(who) <> said(said)

    if len(line) <= (look.cut || look.width) - @lead,
      do: [line],
      else: [who |> fit(look) |> joined() | for(l <- wrap(said, look.width - @lead - 2), l != "", do: "  " <> l)]
  end

  defp below(text, look), do: wrap(text, look.width - @lead)

  defp joined([call, from, to]), do: "#{call}  #{from} -> #{to}"
  defp joined([name]), do: name
  defp said(""), do: ""
  defp said(text), do: "  " <> text

  defp fit(who, %{cut: nil}), do: who

  defp fit(who, look) do
    names = Enum.take(who, -2)
    widths = Enum.map(names, &String.length/1)
    over = len(joined(who)) - (look.cut - @lead)
    Enum.drop(who, -2) ++ (names |> Enum.zip_with(narrow(widths, 2, over, 8), &cut(&1, &2, look)))
  end

  @shown 3

  # Open for long, as `{marked, not marked}`: the silent ones apart from those in work (progress
  # in that same time) or held for a person, where nothing is stuck. An older hub does not say
  # which are silent: one row, marked unless it lists them all and each is held.
  defp old_open(%{"open_old" => %{"calls" => [_ | _] = calls} = list} = s, where) do
    all = length(calls) + (list["more"] || 0)
    text = &"#{plural(&1, "request")} open for more than #{s["older_minutes"] || 60} min"

    if n = list["silent"] do
      {silent, rest} = Enum.split_with(calls, &(&1["silent"] == true))
      {old_row(n, "#{text.(n)}, no progress in that time", silent, where), old_row(all - n, text.(all - n) <> working(rest, all - n), rest, where)}
    else
      row = old_row(all, text.(all), Enum.sort_by(calls, &held?/1), where)
      if all == length(calls) and Enum.all?(calls, &held?/1), do: {[], row}, else: {row, []}
    end
  end

  defp old_open(_, _where), do: {[], []}

  defp old_row(0, _text, _calls, _where), do: []

  defp old_row(n, text, calls, where) do
    below = for c <- Enum.take(calls, @shown), do: {who(c), "#{state(c)}, asked #{ago(c["age_s"] || 0)} ago"}
    [{n, text, and_more(below, n, length(calls), where)}]
  end

  defp held?(c), do: c["held"] == true

  # of the ones the hub does not list it is one or the other
  defp working(calls, n) do
    cond do
      length(calls) < n -> ", in work or held"
      Enum.all?(calls, &held?/1) -> ""
      Enum.any?(calls, &held?/1) -> ", in work or held"
      true -> ", in work"
    end
  end

  defp state(%{"held" => true}), do: "held for a person"
  defp state(%{"progress_age_s" => p, "silent" => true}) when is_integer(p), do: "last progress #{ago(p)} ago"
  defp state(%{"progress_age_s" => p}) when is_integer(p), do: "progress #{ago(p)} ago"
  defp state(%{"status" => "pending"}), do: "not taken yet"
  defp state(_), do: "taken, not answered"

  defp who(c), do: [to_string(c["call_id"]), name(c["from"]), name(c["to"])]

  defp plural(1, one), do: one
  defp plural(_n, one), do: one <> "s"

  # `listed`: how many of the `n` the hub sent, 50 at most; `where` (nil: this page, below) has
  # no more of them than that, and is named for no more
  defp and_more([], _n, _listed, _where), do: []

  defp and_more(below, n, listed, where) do
    {left, there} = {n - length(below), listed - length(below)}

    cond do
      left <= 0 -> below
      there <= 0 -> below ++ ["and #{num(left)} more"]
      there >= left -> below ++ ["and #{num(left)} more (#{lists(where, "them")})"]
      true -> below ++ ["and #{num(left)} more (#{lists(where, "#{there} of them")})"]
    end
  end

  defp lists(nil, "them"), do: "listed below"
  defp lists(nil, some), do: "#{some} listed below"
  defp lists(where, what), do: "#{where} lists #{what}"

  # Taken and silent, without the ones open for long, which are counted in their own row. The
  # hub counts them before it cuts its lists. An older one does not: with a list of its cut,
  # nobody can say how many are in both rows, so the row has all of them and says so.
  defp silent_now(%{"ignored" => %{"silent" => %{"calls" => calls} = q} = i} = s) when is_list(calls) do
    old = for c <- get_in(s, ["open_old", "calls"]) || [], into: MapSet.new(), do: c["call_id"]
    rest = Enum.reject(calls, &(&1["kind"] != "still" or &1["open_old"] == true or &1["call_id"] in old))
    cut? = (q["more"] || 0) + (get_in(s, ["open_old", "more"]) || 0) > 0

    {n, note} =
      cond do
        n = q["still_not_old"] -> {n, ""}
        MapSet.size(old) == 0 -> {q["still"] || 0, ""}
        cut? -> {q["still"] || 0, " (some may be counted as open for long too)"}
        true -> {length(rest), ""}
      end

    below = for c <- Enum.take(rest, @shown), do: {who(c), "silent for #{dur(c["silent_s"])}"}
    text = "#{plural(n, "request")} taken, no recorded progress for #{i["after_minutes"]} min or more#{note}"
    if n <= 0, do: [], else: [{n, text, and_more(below, n, length(rest), "--by problem")}]
  end

  defp silent_now(_), do: []

  defp unheard_now(%{"names" => [_ | _] = names} = list, where) do
    n = length(names) + (list["more"] || 0)
    below = for u <- Enum.take(names, @shown), do: {[name(u["name"])], "#{num(u["waiting"])} waiting"}
    [{n, "#{plural(n, "name")} with mail and nothing listening", and_more(below, n, length(names), where)}]
  end

  defp unheard_now(_, _where), do: []

  # only the names whose claims closed something that waited, or where that is not known (an
  # older hub does not say); the others are in the full view's table
  defp reclaimed_now(%{"names" => names} = r, where) when is_list(names) do
    case Enum.reject(names, &(&1["closed"] == 0)) do
      [] ->
        []

      [u] ->
        [{u["last_hour"], "sessions took one folder name in an hour", [{[name(u["name"])], ""}]}]

      names ->
        n = length(names)
        below = for u <- Enum.take(names, @shown), do: {[name(u["name"])], "#{num(u["last_hour"])} sessions"}
        [{n, "folder names, each taken by more than #{r["over_per_hour"] || 10} sessions in an hour", and_more(below, n, n, where)}]
    end
  end

  defp reclaimed_now(_, _where), do: []

  defp crashed(%{"log" => %{"known" => true} = l}) do
    parts =
      for {k, one, more} <- [{"sudden", "sudden end", "sudden ends"}, {"crashes", "crash", "crashes"}, {"errors", "error", "errors"}],
          (l[k] || 0) > 0,
          do: {l[k], count(l[k], one, more)}

    if parts == [],
      do: [],
      else: [{parts |> Enum.map(&elem(&1, 0)) |> Enum.sum(), "in the hub's log: #{Enum.map_join(parts, ", ", &elem(&1, 1))} (--by problem shows them)", []}]
  end

  defp crashed(_), do: []

  defp not_arrived(%{"delivery_problems" => problems}) do
    late = for p <- List.wrap(problems), (p["not_over"] || 0) > 0, do: p

    case sum(late, "not_over") do
      0 -> []
      n -> [{n, "#{plural(n, "request")} still undelivered, there or back: #{Enum.map_join(late, "; ", &"#{name(&1["reason"])} (#{num(&1["not_over"])})")}", []}]
    end
  end

  defp not_arrived(_), do: []

  defp failed(s) do
    r = s["requests"] || %{}
    never = get_in(s, ["ignored", "expired", "never_taken"]) || 0
    refused = get_in(s, ["trouble", "refused"]) || %{}
    limits = for({why, n} <- Enum.sort(refused["by_reason"] || %{}), do: "#{limit(why)} (#{num(n)})") |> Enum.join(", ")

    for {n, text} <- [
          {r["failed"], "#{plural(r["failed"], "request")} failed (--by problem says why)"},
          {r["expired"], "#{plural(r["expired"], "request")} expired without an answer" <> if(never > 0, do: " (#{num(never)} never taken)", else: "")},
          {refused["total"], "#{plural(refused["total"], "ask")} refused at a limit" <> if(limits == "", do: "", else: ": " <> limits)}
        ],
        (n || 0) > 0,
        do: {n, text, []}
  end

  # an older hub counts them and lists none
  defp not_shown(%{"lines_not_shown" => n, "after_minutes" => m} = i, where) when is_integer(n) and n > 0 do
    calls = get_in(i, ["unshown", "calls"]) || []
    below = for c <- Enum.take(calls, @shown), do: {who(c), "said #{ago(c["age_s"] || 0)} ago#{why_unshown(c["why"], "; ")}"}
    [{n, "#{plural(n, "line")} not shown after #{m} min or more", and_more(below, n, length(calls), where)}]
  end

  defp not_shown(_, _where), do: []

  # "it": the line's receiver
  @unshown %{
    "offline" => "not connected now",
    "if_idle" => "shown when it sits idle",
    "quiet" => "quiet, shown with its next delivery",
    "antigravity" => "not woken, shown at its next turn",
    "wake_cap" => "over its wake cap",
    "listener_ended" => "shown when it listens again",
    "not_listening" => "nothing listens there now",
    "listening" => "listens, and has not taken it",
    "over" => "no longer offered"
  }

  # why a line is not shown, where the hub knows it; one a newer hub knows is left out
  defp why_unshown(why, before) do
    case @unshown[why] do
      nil -> ""
      text -> before <> text
    end
  end

  # -- every number: the full view's own sections

  @answer_labels [{"under_1min", "under 1 min"}, {"1_to_10min", "1 to 10 min"}, {"10_to_60min", "10 to 60 min"}, {"over_1h", "1 h or more"}, {"never", "not answered"}]
  @back_labels [{"under_10s", "under 10 s"}, {"10s_to_1min", "10 s to 1 min"}, {"over_1min", "1 min or more"}, {"not_yet", "not yet"}]
  @line_labels [{"under_10s", "under 10 s"}, {"later", "10 s or more"}, {"never", "not yet"}]

  defp details(s, opts, look) do
    [
      barred("Time To Answer (from pickup; shares of all", "request", s["answer"], @answer_labels, look),
      barred("Answers Taken Back (until the asker had it; shares of all", "answer", s["answer_back"], @back_labels, look),
      pickups(s["delivery"], look),
      replies(s["answers_by_harness"], look),
      late(s["taken"], look),
      lines(s, look),
      section("Open And Waiting", look,
        [
          calls("Requests open for more than #{s["older_minutes"] || opts[:older] || 60} min", s["open_old"], look),
          unshown(s["ignored"], look),
          calls("Requests with #{s["attempts"] || opts[:attempts] || 10} delivery attempts or more", s["retried"], look),
          unheard(s["unheard"], look),
          reclaimed(s["reclaimed_often"], look)
        ]
        # an empty line around a list that has rows
        |> Enum.chunk_by(&match?([_], &1))
        |> Enum.flat_map(fn [[_] | _] = lines -> [Enum.concat(lines)]; lists -> lists end)
        |> Enum.reject(&(&1 == []))
        |> Enum.intersperse([""])
        |> Enum.concat()),
      no_reaction(s["ignored"], s["reminders"], look),
      trouble(s["trouble"], look)
    ]
  end

  defp pickups(%{} = delivery, look) when delivery != %{} do
    rows =
      for {h, b} <- Enum.sort_by(delivery, fn {h, b} -> {-total(b), h} end),
          do: [harness(h) | Enum.map(~w(under_10s 10s_to_5min over_5min never), &num(b[&1]))]

    section("Pickup By Harness (from the ask to being taken)", look,
      grid([["Harness", "Under 10 s", "10 s to 5 min", "5 min or more", "Not yet"] | rows], 1, look))
  end

  defp pickups(_, _look), do: []

  defp replies(%{} = answers, look) when answers != %{} do
    rows =
      for {h, b} <- Enum.sort_by(answers, fn {h, b} -> {-b["taken"], h} end),
          do: [harness(h) | Enum.map(~w(taken answered unanswered), &num(b[&1]))] ++ [took(b["median_answer_s"])]

    section("Answers By Harness (requests taken that asked for one)", look,
      grid([["Harness", "Taken", "Answered", "Unanswered", "Median"] | rows], 1, look))
  end

  defp replies(_, _look), do: []

  # requests taken and how many late, by the kind of session that took them (an older hub: none)
  defp late(%{"taken" => n} = t, look) when is_integer(n) do
    cells = fn b -> [num(b["taken"]), num(b["late"]), num(b["late_active"]), dur(b["median_s"]), within(b["p90_s"])] end
    rows = for {k, label} <- @kinds, b = (t["by_kind"] || %{})[k], is_map(b), do: [label | cells.(b)]

    section("Late Pickup By Kind Of Session", look,
      grid([["Session", "Taken", "Late", "Busy", "Median", "90% within"] | rows] ++ [["All" | cells.(t)]], 1, look) ++
        notes("Late: taken more than #{div(t["late_after_s"] || 300, 60)} min after the ask. Busy: of these, the ones whose reader asked, answered or said something meanwhile.", look))
  end

  defp late(_, _look), do: []

  # from `say` to shown, by how the line was said (an older hub: none, or no `if_idle`)
  defp lines(s, look) do
    l = s["lines"] || %{}

    section("Lines (they need no answer#{if (l["total"] || 0) > 0, do: "; shares of all #{num(l["total"])}"})", look,
      row("Said", made_of(l["total"], ["#{num(l["shown"])} shown", "#{num(l["not_shown"])} not shown"]), look) ++
        if(total(s["line_shown"] || %{}) == 0, do: [], else: bars(s["line_shown"], @line_labels, look)) ++
        case s["line_delay"] do
          %{} = delay ->
            rows =
              for {k, what} <- [{"quiet", "quiet"}, {"if_idle", "if idle"}, {"waking", "waking"}], d = delay[k], is_map(d),
                  do: [what, num(d["shown"]), dur(d["median_s"]), dur(d["worst_s"])]

            [""] ++ grid([["Until shown", "Shown", "Median", "Worst"] | rows], 1, look)

          _ ->
            []
        end)
  end

  defp silent_rule(minutes), do: "no answer, progress, hold or child request for #{minutes} min or more"

  defp no_reaction(%{"silent" => %{} = q} = i, reminders, look) do
    a = i["answers"] || %{}
    {e, c} = {i["expired"] || %{}, i["cancelled"] || %{}}
    m = i["after_minutes"]

    section("No Reaction", look,
      row("Silent", "#{count(q["total"], "request")} taken, then #{silent_rule(m)}: #{num(q["later"])} got one later, #{num(q["closed"])} closed without, #{num(q["still"])} open without. Lines and notes do not count.", look) ++
        row("Expired", "#{num(e["total"])} (#{num(e["never_taken"])} never taken)", look) ++
        row("Cancelled", "#{num(c["total"])} (#{num(c["never_taken"])} never taken)", look) ++
        row("Way back", "#{count(a["given_up"], "answer or failure", "answers or failures")} given up as undeliverable (#{num(a["given_up_not_taken"])} still not taken), #{num(a["late"])} taken more than #{div(a["late_after_s"] || 300, 60)} min late", look) ++
        row("Lines", "#{num(i["lines_not_shown"])} not shown after #{m} min", look) ++
        row("Needless", "#{count(i["no_answer_needed"], "request")} that said no answer is needed (say, a line, is for that)", look) ++
        reminded(reminders, look))
  end

  defp no_reaction(_, reminders, look) do
    case reminded(reminders, look) do
      [] -> []
      rows -> section("No Reaction", look, rows)
    end
  end

  # requests an idle session was reminded of, by what came after (an older hub: none)
  defp reminded(%{"sent" => sent} = r, look) do
    row("Reminded", "idle sessions of #{count(sent, "request")} they left open: #{num(r["answered"])} answered after, #{num(r["sign"])} got a progress line or a hold, #{num(r["open"])} open without, #{num(r["closed"])} closed without", look)
  end

  defp reminded(_, _look), do: []

  # A delivery problem is most often an asker that was not there when its answer came: said as
  # what it is, with how many are over. That is not always an arrival: one cancelled is over too.
  defp trouble(%{"failed" => %{} = f} = t, look) do
    problems = List.wrap(t["delivery_problems"])
    {met, left} = {sum(problems, "calls"), sum(problems, "not_over")}
    most = Enum.max_by(problems, & &1["calls"], fn -> nil end)

    section("Trouble", look,
      row("Failed", count(f["total"], "request"), look) ++
        row("On the way", "#{count(met, "request")} met a delivery problem, there or back: #{num(met - left)} taken or closed since, #{num(left)} still undelivered" <>
          if(most, do: "; most often #{name(most["reason"])} (#{num(most["calls"])})", else: ""), look) ++
        row("Refused", "#{count(t["refused"]["total"], "ask")} at a limit", look) ++
        row("Hub's log", log_line(t["log"]), look) ++
        notes("Reasons and the log's own lines: hub stats --by problem", look))
  end

  defp trouble(_, _look), do: []

  defp sum(rows, key), do: rows |> Enum.map(&(&1[key] || 0)) |> Enum.sum()

  defp log_line(%{"known" => true} = l) do
    sudden = if (l["sudden"] || 0) > 0, do: ", #{l["sudden"]} after a hub that ended without a word", else: ""

    "#{count(l["starts"], "start")} (#{num(l["upgrades"])} after an upgrade#{sudden}), #{count(l["crashes"], "crash", "crashes")}, " <>
      "#{count(l["errors"], "error")}, #{count(l["warnings"], "warning")}"
  end

  defp log_line(_), do: "none to read"

  @doc "One table of the summary (`--by`), or nil when the hub sent nothing for it."
  def table_of(by, stats, look \\ look())

  def table_of("day", %{"used" => %{"days" => days}} = s, look) when is_list(days) do
    keys = ~w(requests lines notes posts answers names sessions)
    rows = for d <- days, do: [name(d["day"]) | Enum.map(keys, &num(d[&1]))]
    head = ["Day" | Enum.map(keys, &String.capitalize/1)]
    Enum.join(head_of("Day", s, look) ++ grid([head | rows], 1, look), "\n")
  end

  def table_of("name", %{"used" => %{"by_name" => %{"names" => names} = list}} = s, look) when is_list(names) do
    head = ["Name", "Harness", "Sent", "Received", "Answered", "Silent", "Median answer", "Lines", "Notes", "Posts", "Sessions"]

    rows =
      for n <- names do
        [name(n["name"]), harness(n["harness"] || "unknown")] ++
          Enum.map(~w(sent received answered silent), &num(n[&1])) ++
          [took(n["median_answer_s"])] ++ Enum.map(~w(lines notes posts sessions), &num(n[&1]))
      end

    minutes = get_in(s, ["ignored", "after_minutes"])

    (head_of("Name", s, look) ++
       grid([head | rows], 2, look) ++
       more(list["more"]) ++
       notes("Silent: taken, then #{silent_rule(minutes)}. Lines and notes do not count.", look))
    |> Enum.join("\n")
  end

  def table_of("harness", %{"between_harnesses" => %{"pairs" => pairs} = b} = s, look) when is_list(pairs),
    do: Enum.join(head_of("Harness", s, look) ++ pairs(b, true, look), "\n")

  # one section for each kind of trouble there was any of, the others named in one line
  def table_of("problem", %{"ignored" => %{"silent" => %{"calls" => calls} = q} = i, "trouble" => %{} = t} = s, look)
      when is_list(calls) do
    problems = List.wrap(t["delivery_problems"])
    reasons = fn by, label -> for {why, n} <- Enum.sort(by || %{}), do: [label.(why), num(n)] end

    kinds = [
      {"Silent", length(calls) + (q["more"] || 0), "Taken, then #{silent_rule(i["after_minutes"])}, and none until now or its end. Lines and notes do not count.",
       fn ->
         rows = for c <- calls, do: [to_string(c["call_id"]), name(c["from"]), name(c["to"]), if(c["kind"] == "still", do: "open", else: "closed"), dur(c["silent_s"])]
         grid([["Call", "From", "To", "Now", "Silent for"] | rows], 4, look) ++ more(q["more"])
       end},
      {"Failed", get_in(t, ["failed", "total"]) || 0, "Requests closed as failed.",
       fn -> grid([["Why", "Requests"] | reasons.(get_in(t, ["failed", "by_reason"]), &String.replace(name(&1), "_", " "))], 1, look) end},
      {"Delivery Problems", sum(problems, "calls"), "Requests that met one, there or back, by the last one.",
       fn -> grid([["What", "Requests", "Undelivered"] | for(p <- problems, do: [name(p["reason"]), num(p["calls"]), num(p["not_over"])])], 1, look) end},
      {"Refused", get_in(t, ["refused", "total"]) || 0, "Asks refused at a limit; of each sender the first one a minute is counted.",
       fn -> grid([["Limit", "Asks"] | reasons.(get_in(t, ["refused", "by_reason"]), &limit/1)], 1, look) end}
    ]

    {some, none} = Enum.split_with(kinds, fn {_, n, _, _} -> n > 0 end)

    (head_of("Problem", s, look) ++
       Enum.flat_map(some, fn {what, n, means, rows} -> section("#{what}: #{num(n)}", look, notes(means, look) ++ rows.()) ++ [""] end) ++
       if(none == [], do: [], else: ["None: " <> Enum.map_join(none, ", ", fn {what, _, _, _} -> String.downcase(what) end), ""]) ++
       section("Hub's Log", look, wrap(log_line(t["log"]), look.width) ++ log_table(t["log"], look)))
    |> Enum.join("\n")
  end

  def table_of(_by, _stats, _look), do: nil

  defp head_of(by, s, look), do: title("Hub Stats By #{by} (#{name(s["host"])})", look) ++ row("Period", window(s), look) ++ [""]

  defp limit("rate_limited"), do: "too many calls a minute"
  defp limit("open_limit"), do: "too many open calls"
  defp limit("hop_limit"), do: "the chain of requests too long"
  defp limit(why), do: name(why)

  defp log_table(%{"days" => [_ | _] = days} = l, look) do
    keys = ~w(starts upgrades sudden crashes errors warnings)
    rows = for d <- days, do: [name(d["day"]) | Enum.map(keys, &num(d[&1]))]
    starts = for %{"after" => before, "at" => at} <- List.wrap(l["started"]), before != "upgrade", do: "Started #{name(at)} #{before(before)}"
    lines = for w <- List.wrap(l["lines"]), do: "#{String.pad_leading(num(w["count"]), 5)}  #{name(w["text"])} (last #{name(w["last_at"])})"

    notes("It begins #{name(l["from"])}; a day without any of these is left out.", look) ++
      [""] ++
      grid([["Day" | Enum.map(keys, &String.capitalize/1)] | rows], 1, look) ++
      if(starts == [], do: [], else: ["" | starts]) ++
      if(lines == [], do: [], else: ["", sgr("Lines, most often first", "1", look) | lines]) ++
      more(l["more"])
  end

  defp log_table(_, _look), do: []

  defp before("stop"), do: "after the hub was asked to stop"
  defp before("nothing"), do: "after a hub that ended without a word: a crash, a kill or a power loss"
  defp before(_), do: "with no upgrade before it (an older hub does not log why it stopped)"

  defp more(n) when is_integer(n) and n > 0, do: ["  #{n} more not listed"]
  defp more(_), do: []

  # folder names the hub forgot after so many days unseen
  defp pruned(n, days) when is_integer(n) and n > 0 do
    names = if n == 1, do: "1 folder name", else: "#{n} folder names"
    after_days = if is_integer(days), do: "after #{days} days unseen", else: "as long unseen"
    "; #{names} forgotten #{after_days}"
  end

  defp pruned(_n, _days), do: ""

  defp total(b), do: b |> Map.values() |> Enum.sum()

  # rounded first, so 3599.6 s reads "1 h 0 min", never "60 min 0 s"
  defp dur(s) when is_number(s) and s < 1, do: "under 1 s"
  defp dur(s) when is_number(s), do: whole(round(s))
  defp dur(_), do: "none"

  # a time that so many keep to: rounded up as far as it is printed, so that it is true of them
  defp within(s) when is_number(s) and s >= 3600, do: whole(ceil(s / 60) * 60)
  defp within(s) when is_number(s) and s >= 1, do: whole(ceil(s))
  defp within(s), do: dur(s)

  defp whole(s) when s < 60, do: "#{s} s"
  defp whole(s) when s < 3600, do: "#{div(s, 60)} min #{rem(s, 60)} s"
  defp whole(s), do: "#{div(s, 3600)} h #{div(rem(s, 3600), 60)} min"

  defp buckets(nil, _labels), do: "none"

  defp buckets(b, labels),
    do: Enum.map_join(labels, ", ", fn {k, label} -> "#{label} #{b[k] || 0}" end)

  defp calls(title, %{"calls" => calls} = list, look) when is_list(calls) do
    rows =
      for c <- calls do
        held = if c["held"] == true, do: ", held", else: ""
        progress = if Map.has_key?(c, "progress_age_s"), do: [asked(c["progress_age_s"])], else: []
        [to_string(c["call_id"]), name(c["from"]), name(c["to"]), "#{c["status"]}#{held}", num(c["attempts"]), asked(c["age_s"]) | progress]
      end

    # the open ones, of a hub that says it
    last = if Enum.any?(calls, &Map.has_key?(&1, "progress_age_s")), do: ["Progress"], else: []
    listed(title, rows, list["more"], ["Call", "From", "To", "State", "Attempts", "Asked" | last], 4, look)
  end

  defp calls(title, _, _look), do: ["#{title}: unknown"]

  defp asked(s) when is_integer(s), do: "#{ago(s)} ago"
  defp asked(_), do: "-"

  # the lines not shown, with why (an older hub lists none)
  defp unshown(%{"unshown" => %{"calls" => calls} = list, "after_minutes" => m}, look) when is_list(calls) do
    rows = for c <- calls, do: [to_string(c["call_id"]), name(c["from"]), name(c["to"]), asked(c["age_s"]), why_unshown(c["why"], "")]
    listed("Lines not shown after #{m} min or more", rows, list["more"], ["Line", "From", "To", "Said", "Why"], 3, look)
  end

  defp unshown(_, _look), do: []

  defp unheard(%{"names" => names} = list, look) when is_list(names) do
    rows = for n <- names, do: [name(n["name"]), num(n["waiting"])]
    listed("Names with mail and nothing listening", rows, list["more"], ["Name", "Waiting"], 1, look)
  end

  defp unheard(_, _look), do: []

  # folder names a new session took again and again in the last hour (an older hub: none)
  defp reclaimed(%{"names" => names} = r, look) when is_list(names) do
    rows = for n <- names, do: [name(n["name"]), harness(n["harness"] || "unknown"), num(n["last_hour"])]
    listed("Folder names taken by new sessions more than #{r["over_per_hour"] || 10} times in the last hour", rows, 0, ["Name", "Harness", "Times"], 2, look)
  end

  defp reclaimed(_, _look), do: []

  # how many, and a table of them when there are any
  defp listed(title, rows, more, head, left, look) do
    more = more || 0
    count = "#{title}: #{num(length(rows) + more)}" <> if(more > 0, do: " (#{num(more)} more not listed)", else: "")
    wrap(count, look.width) ++ if(rows == [], do: [], else: grid([head | rows], left, look))
  end

  defp ago(s) when s < 3600, do: "#{div(s, 60)} min"
  defp ago(s) when s < 86_400, do: "#{div(s, 3600)} h #{div(rem(s, 3600), 60)} min"
  defp ago(s), do: "#{div(s, 86_400)} d #{div(rem(s, 86_400), 3600)} h"

  defp name(n), do: n |> to_string() |> Tail.clean() |> String.replace("\n", " ")
end

defmodule HeldList do
  @moduledoc false
  # `held`: every call held now on this hub for a person's decision (a session's `hold`), for
  # the person: one line each, oldest hold first, with the session that holds it, so they know
  # which pane to go to. The answer goes there, typed in that session; nothing here answers or
  # lifts a hold. Read-only like `tail`: it takes no name (--as and HUB_NAME are not used),
  # sends no secret and changes nothing. --json prints the hub's list as one JSON object.

  def run(socket, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    :io.setopts(:standard_io, encoding: :unicode)

    with {:ok, %{"type" => "held_list", "calls" => calls} = list} when is_list(calls) <-
           HubCli.read_query(socket, %{"type" => "held"}) do
      Process.put({HubCli, :hub_build}, list["build"])
      Process.put({HubCli, :hub_upgrade}, list["upgrade"])
      HubCli.stale_warning()
      capped = List.wrap(list["wake_capped"])
      IO.puts(if opts[:json], do: Tail.json(Map.take(list, ["host", "now", "calls", "wake_capped"])),
                              else: text(calls, list["now"], capped))
      System.halt(0)
    else
      {:ok, %{"type" => "rejected", "reason" => "hello or attach first"}} ->
        HubCli.die("the hub at #{socket} runs a version without held; restart it on this version")

      {:ok, %{"type" => "rejected", "reason" => why}} ->
        HubCli.die("hub refused: #{why}")

      {:ok, other} ->
        HubCli.die("unexpected reply from the hub: #{inspect(other)}")

      {:error, reason} ->
        HubCli.die("connection lost (#{inspect(reason)})")
    end
  end

  @doc """
  The list for a person: one line per held call, or one line saying there is none; then, apart
  from them, the sessions whose wake cap keeps items queued now (an older hub sends none).
  """
  def text(calls, now, capped \\ [])

  def text([], _now, capped), do: Enum.join(["nothing is held for a person on this hub now" | capped(capped)], "\n")

  def text(calls, now, capped) do
    lines =
      for c <- calls do
        "call #{c["call_id"]}  held by #{name(c["holder"])} for #{name(c["caller"])}  " <>
          "since #{Tail.time(c["since"])}#{ago(c["since"], now)}  " <>
          inspect(Tail.clean(to_string(c["question"])) |> String.replace("\n", " "))
      end

    Enum.join(lines, "\n") <>
      "\nEach waits for a person in the session named after \"held by\": answer it there. " <>
      "Nothing sent through the hub is that answer." <>
      Enum.map_join(capped(capped), &("\n" <> &1))
  end

  # Not holds and nothing to answer: a queue the hub hands over as wakes come free.
  defp capped([]), do: []

  defp capped(list) do
    ["", "Queued by a session's wake cap (not holds; the hub hands them over as the hour moves, " <>
           "and `inbox` in that session lists them now):"] ++
      for c <- list do
        session = if c["session"], do: " session #{name(c["session"])}", else: ""
        "  #{name(c["name"])}#{session}: #{c["held"]} item(s); a wake frees at about #{Tail.time(c["until"])}"
      end
  end

  defp name(n), do: n |> to_string() |> Tail.clean() |> String.replace("\n", " ")

  defp ago(since, now) do
    with {:ok, a, _} <- DateTime.from_iso8601(to_string(since)),
         {:ok, b, _} <- DateTime.from_iso8601(to_string(now)) do
      s = max(DateTime.diff(b, a), 0)

      cond do
        s < 60 -> " (#{s} s)"
        s < 3600 -> " (#{div(s, 60)} min)"
        true -> " (#{div(s, 3600)} h #{div(rem(s, 3600), 60)} min)"
      end
    else
      _ -> ""
    end
  end
end

defmodule HubExport do
  @moduledoc false
  # `export DIR`: every conversation on this hub, for a person, as Markdown files in DIR that a
  # notes tool or a knowledge base can search. One file per thread (a call and every call below
  # it by parent: a delegation reads as one conversation), named by its first call's time and
  # id, and one per channel and day under channels/. Read-only like `held`: it takes no name,
  # sends no secret and changes nothing in the hub (`Hub.Export` pages the ledger: threads as
  # call ids, then the calls' events, so no reply grows with a thread).
  #
  # A file is a pure function of the ledger: no export time in it, and a thread or a day is
  # always written whole, whatever --since/--until took. So a second run over the same folder
  # rewrites only the files whose bytes changed and never deletes an exported file.
  # Bodies go in byte for byte, each in a fence longer than any run of backticks
  # in it, so nothing in a body can end it, make a heading or start frontmatter.
  #
  # Where it writes: only under DIR, a folder only this user can change (0700 when this creates
  # it, files 0600), never into the hub's data folder, and into a git work tree only with
  # --in-repo (the files hold everything agents said to each other). A file is written in
  # a fresh private folder under DIR (0700) and renamed into place.
  # A symlink at a destination is refused; the other files are written, and the exit status is 1.

  @staging ".hub-export-tmp"

  def run(socket, dir, opts) do
    if why = HubCli.socket_path_error(socket), do: HubCli.die(why)
    :io.setopts(:standard_io, encoding: :unicode)
    range = range(opts)
    dir = Path.expand(dir)

    # the first page before anything is written: it names the folders refused
    first = page(socket, "threads", 0, range)
    Process.put({HubCli, :hub_build}, first["build"])
    Process.put({HubCli, :hub_upgrade}, first["upgrade"])
    HubCli.stale_warning()
    data_dirs = Enum.uniq(List.wrap(first["data_dirs"]) ++ [Path.dirname(Path.expand(socket))])
    check_dir(dir, data_dirs, opts[:in_repo] == true)

    # judged before it is made, so a refusal leaves no new folder behind, and again after
    if why = before_error(dir), do: HubCli.die("not writing into #{dir}: #{why}")
    make_dir(dir)
    if why = HubCli.dir_error(dir), do: HubCli.die("not writing into #{dir}: #{why}")
    sweep_staging(dir)

    st = %{dir: dir, written: 0, same: 0, refused: 0, threads: 0, days: 0}
    st = threads(socket, first, 0, range, st)
    st = posts(socket, 0, whole_days(range), %{}) |> write_days(st)

    IO.puts(
      "#{HubCli.terminal(dir)}: #{st.threads} thread file(s), #{st.days} channel-day file(s); " <>
        "#{st.written} written, #{st.same} unchanged" <>
        if(st.refused > 0, do: ", #{st.refused} refused (said above)", else: "")
    )

    System.halt(if st.refused > 0, do: 1, else: 0)
  end

  # ---------------------------------------------------------------- the range

  # --since and --until: a date (UTC; --until takes that whole day) or an ISO 8601 time with an
  # offset. `since` is inclusive, `until` exclusive.
  defp range(opts) do
    %{since: when_(opts[:since], "--since", :start), until: when_(opts[:until], "--until", :end)}
  end

  defp when_(nil, _, _), do: nil

  defp when_(text, flag, edge) do
    case Date.from_iso8601(text) do
      {:ok, day} ->
        day = if edge == :end, do: Date.add(day, 1), else: day
        DateTime.new!(day, ~T[00:00:00], "Etc/UTC")

      _ ->
        case DateTime.from_iso8601(text) do
          {:ok, at, _} -> at
          _ -> usage("#{flag} takes a date (2026-11-24) or an ISO time with an offset (2026-11-24T18:00:00Z), not #{inspect(text)}")
        end
    end
  end

  # A channel's day is written whole: the range for posts is widened to whole UTC days.
  defp whole_days(%{since: since, until: until}) do
    %{
      since: since && DateTime.new!(DateTime.to_date(since), ~T[00:00:00], "Etc/UTC"),
      until:
        until &&
          if(Time.compare(DateTime.to_time(until), ~T[00:00:00]) == :eq,
            do: until,
            else: DateTime.new!(Date.add(DateTime.to_date(until), 1), ~T[00:00:00], "Etc/UTC")
          )
    }
  end

  defp usage(why) do
    HubCli.warn(why <> " (`hub --help` lists the commands)")
    System.halt(2)
  end

  # ---------------------------------------------------------------- pages

  # One page on its own connection, like `held`.
  defp page(socket, what, cursor, range, extra \\ %{}) do
    line =
      %{"type" => "export", "what" => what, "after" => cursor,
        "since" => range[:since] && DateTime.to_iso8601(range.since),
        "until" => range[:until] && DateTime.to_iso8601(range.until)}
      |> Map.merge(extra)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    case HubCli.read_query(socket, line) do
      {:ok, %{"type" => "export_page"} = page} ->
        page

      {:ok, %{"type" => "rejected", "reason" => "hello or attach first"}} ->
        HubCli.die("the hub at #{socket} runs a version without export; restart it on this version")

      {:ok, %{"type" => "rejected", "reason" => why}} ->
        HubCli.die("hub refused: #{why}")

      {:ok, other} ->
        HubCli.die("unexpected reply from the hub: #{inspect(other)}")

      {:error, reason} ->
        HubCli.die("connection lost (#{inspect(reason)})")
    end
  end

  # the cursor a page says comes next, which must move on while there is more
  defp next(page, cursor) do
    case page do
      %{"more" => true, "next_after" => next} when is_integer(next) and next > cursor -> {:more, next}
      %{"more" => true} -> HubCli.die("the hub's export did not move past #{cursor}; stopping")
      _ -> :done
    end
  end

  # A page of threads (ids), then their calls and events, then each thread's file.
  defp threads(socket, page, cursor, range, st) do
    threads = List.wrap(page["threads"])
    per = page["ids_per_page"]
    per = if is_integer(per) and per > 0, do: per, else: 100
    {calls, events} = calls(socket, Enum.flat_map(threads, &List.wrap(&1["calls"])), per)

    st =
      Enum.reduce(threads, st, fn thread, st ->
        listed =
          for id <- List.wrap(thread["calls"]), Map.has_key?(calls, id) do
            Map.put(calls[id], "events", Enum.reverse(Map.get(events, id, [])))
          end

        case listed do
          [] ->
            st

          [root | _] ->
            st = write(st, Path.join(st.dir, thread_name(root)), thread(%{"root" => root["call_id"], "calls" => listed}))
            %{st | threads: st.threads + 1}
        end
      end)

    case next(page, cursor) do
      {:more, after_id} -> threads(socket, page(socket, "threads", after_id, range), after_id, range, st)
      :done -> st
    end
  end

  # the calls of IDS by id, and each one's events (newest first), PER ids a page
  defp calls(socket, ids, per) do
    ids
    |> Enum.chunk_every(per)
    |> Enum.reduce({%{}, %{}}, fn chunk, acc -> calls_pages(socket, chunk, 0, acc) end)
  end

  defp calls_pages(socket, ids, cursor, {calls, events}) do
    page = page(socket, "calls", cursor, %{}, %{"ids" => ids})
    calls = Enum.reduce(List.wrap(page["calls"]), calls, &Map.put(&2, &1["call_id"], &1))

    events =
      Enum.reduce(List.wrap(page["events"]), events, fn e, acc ->
        Map.update(acc, e["call_id"], [e], &[e | &1])
      end)

    case next(page, cursor) do
      {:more, after_id} -> calls_pages(socket, ids, after_id, {calls, events})
      :done -> {calls, events}
    end
  end

  defp posts(socket, cursor, range, acc) do
    page = page(socket, "posts", cursor, range)

    acc =
      Enum.reduce(List.wrap(page["posts"]), acc, fn p, acc ->
        Map.update(acc, {p["channel"], String.slice(p["at"], 0, 10)}, [p], &[p | &1])
      end)

    case next(page, cursor) do
      {:more, after_id} -> posts(socket, after_id, range, acc)
      :done -> acc
    end
  end

  defp write_days(days, st) do
    days
    |> Enum.sort()
    |> Enum.reduce(st, fn {{channel, day}, posts}, st ->
      folder = Path.join([st.dir, "channels", safe(channel)])
      path = Path.join(folder, "#{safe(day)}.md")

      st =
        case make_sub(st.dir, ["channels", safe(channel)]) do
          :ok -> write(st, path, day(channel, day, Enum.reverse(posts)))
          {:error, why} -> refuse(st, path, why)
        end

      %{st | days: st.days + 1}
    end)
  end

  # ---------------------------------------------------------------- the files

  @doc "A thread's file name: its first call's time and id and the two names; sorts by time."
  def thread_name(c) do
    stamp =
      case DateTime.from_iso8601(to_string(c["opened_at"])) do
        {:ok, at, _} -> Calendar.strftime(at, "%Y-%m-%dT%H%M%SZ")
        _ -> "unknown-time"
      end

    "#{stamp}-call-#{safe(c["call_id"])}-#{safe(c["from"])}-to-#{safe(c["to"])}.md"
  end

  @doc "A thread as Markdown: frontmatter, then each call's events in order."
  def thread(%{"root" => root, "calls" => [first | _] = calls}) do
    front =
      [
        {"title", "call #{root}: #{first["from"]} to #{first["to"]}"},
        {"root_call", root},
        {"from", first["from"]},
        {"to", first["to"]},
        {"from_session", first["from_session"]},
        {"to_session", first["to_session"]},
        {"status", first["status"]},
        {"opened_at", first["opened_at"]},
        {"closed_at", first["closed_at"]}
      ]
      |> Enum.map(fn {k, v} -> "#{k}: #{yaml(v)}\n" end)

    listed =
      for c <- calls do
        keys = ~w(call_id parent_call_id hop from from_kind from_session to to_kind to_session status origin_host opened_at delivered_at closed_at deadline_at)

        ["  - ", Enum.map_intersperse(keys, "    ", fn k -> "#{k}: #{yaml(c[k])}\n" end)]
      end

    body =
      for c <- calls do
        under = if c["parent_call_id"] && c["call_id"] != root, do: ", under call #{one_line(c["parent_call_id"])}", else: ""

        ["\n## call #{one_line(c["call_id"])}: #{one_line(c["from"])} to #{one_line(c["to"])} (#{one_line(c["status"])}#{under})\n",
         Enum.map(List.wrap(c["events"]), &event/1)]
      end

    IO.iodata_to_binary([
      "---\n", front, "calls:\n", listed, "---\n\n",
      "# call #{one_line(root)}: #{one_line(first["from"])} to #{one_line(first["to"])}\n", body
    ])
  end

  # One event: a line saying when, what and who, then its text (if any) fenced.
  defp event(e) do
    who = if e["sender_kind"] == "hub", do: "hub", else: e["sender"]
    ["\n**#{stamp(e["at"])}** · #{one_line(e["kind"])} · #{one_line(who)}\n", fenced(e["text"])]
  end

  @doc "A channel's posts of one UTC day as Markdown."
  def day(channel, day, posts) do
    IO.iodata_to_binary([
      "---\n",
      "title: #{yaml("##{channel} #{day}")}\n",
      "channel: #{yaml(channel)}\n",
      "day: #{yaml(day)}\n",
      "posts: #{length(posts)}\n",
      "---\n\n",
      "# ##{one_line(channel)} #{one_line(day)}\n",
      for(p <- posts, do: ["\n**#{stamp(p["at"])}** · #{one_line(p["from"])} · post #{one_line(p["id"])}\n", fenced(p["text"])])
    ])
  end

  # A value outside a fence (a name, kind, status or channel): the hub allows no line break in
  # one, and this does not rest on that, so none can start a heading or a section here.
  defp one_line(value), do: value |> to_string() |> String.replace(~r/[\r\n]/, " ")

  @doc """
  TEXT in a fence one backtick longer than its longest run of backticks (at least three), with
  a line break after it: the text inside is exactly TEXT, and nothing in it ends the fence.
  """
  def fenced(text) when text in [nil, ""], do: ""

  def fenced(text) do
    longest = ~r/`+/ |> Regex.scan(text) |> Enum.map(&byte_size(hd(&1))) |> Enum.max(fn -> 0 end)
    fence = String.duplicate("`", max(3, longest + 1))
    ["\n", fence, "text\n", text, "\n", fence, "\n"]
  end

  @doc """
  A YAML scalar: null, a whole number, or a JSON string (valid YAML) with the characters YAML
  does not allow raw escaped too, so a value can never end the frontmatter.
  """
  def yaml(nil), do: "null"
  def yaml(n) when is_integer(n), do: Integer.to_string(n)

  def yaml(text) do
    text
    |> to_string()
    |> JSON.encode!()
    |> String.replace(~r/[\x{7F}-\x{9F}\x{2028}\x{2029}\x{FEFF}\x{FFFE}\x{FFFF}]/u, fn ch ->
      <<cp::utf8>> = ch
      "\\u" <> String.pad_leading(Integer.to_string(cp, 16), 4, "0")
    end)
  end

  defp stamp(at) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, at, _} -> Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")
      _ -> "?"
    end
  end

  @doc """
  What can stand in a file or folder name: letters, digits, dot, dash, underscore, at most 64,
  never starting with a dot (no `.`, `..` or hidden name), never empty.
  """
  def safe(text) do
    case text |> to_string() |> String.replace(~r/[^A-Za-z0-9._-]/, "_") |> String.slice(0, 64) do
      "" -> "_"
      "." <> _ = name -> "_" <> String.slice(name, 0, 63)
      name -> name
    end
  end

  # ---------------------------------------------------------------- writing

  # Unchanged files keep their timestamps; replace a changed file by renaming a private copy.
  defp write(st, path, content) do
    with {:ok, current} <- current(path),
         :changed <- if(current == content, do: :same, else: :changed),
         :ok <- staged_write(st.dir, path, content) do
      %{st | written: st.written + 1}
    else
      :same -> %{st | same: st.same + 1}
      {:error, why} -> refuse(st, path, why)
    end
  end

  defp current(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, bytes} -> {:ok, bytes}
          {:error, reason} -> {:error, "cannot read it (#{:file.format_error(reason)})"}
        end

      {:ok, %File.Stat{type: :symlink}} -> {:error, "it is a symlink; nothing is written through one"}
      {:ok, %File.Stat{type: type}} -> {:error, "it is a #{type}, not a file"}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, "cannot look at it (#{:file.format_error(reason)})"}
    end
  end

  # Only the exact layout staged_write creates. Don't recurse, follow links, or remove an
  # old directory's part if the file itself was written recently.
  defp sweep_staging(dir) do
    before = System.os_time(:second) - 86_400

    with uid when is_integer(uid) <- HubCli.my_uid(), {:ok, names} <- File.ls(dir) do
      for @staging <> "-" <> suffix = name <- names, suffix =~ ~r/\A[A-Za-z0-9_-]{16}\z/,
          stage = Path.join(dir, name), old_staging_entry?(stage, :directory, uid, before) do
        case File.ls(stage) do
          {:ok, []} -> File.rmdir(stage)
          {:ok, ["part"]} ->
            part = Path.join(stage, "part")
            with true <- old_staging_entry?(part, :regular, uid, before),
                 :ok <- File.rm(part), do: File.rmdir(stage)
          _ -> :ok
        end
      end
    end
  end

  defp old_staging_entry?(path, type, uid, before) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: ^type, uid: ^uid, mtime: t, mode: mode}} ->
        t < before and Bitwise.band(mode, 0o022) == 0
      _ -> false
    end
  end

  # Claim a fresh directory for this write, never one another exporter might still own.
  # Keep it only around the write and rename: losing the hub between pages leaves no temp.
  defp staged_write(dir, path, content) do
    stage = Path.join(dir, @staging <> "-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false))

    case File.mkdir(stage) do
      :ok ->
        tmp = Path.join(stage, "part")
        try do
          case File.chmod(stage, 0o700) do
            :ok -> with :ok <- write_new(tmp, content), do: rename(tmp, path)
            {:error, reason} -> {:error, "cannot make #{stage} private (#{:file.format_error(reason)})"}
          end
        after
          File.rmdir(stage)
        end

      {:error, reason} -> {:error, "cannot make #{stage} (#{:file.format_error(reason)})"}
    end
  end

  # created new (O_EXCL: never an existing file or a symlink), 0600 before a byte is written
  defp write_new(tmp, content) do
    case File.open(tmp, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        case chmod_then_write(tmp, io, content) do
          :ok ->
            :ok

          {:error, reason} ->
            _ = File.rm(tmp)
            {:error, "cannot write #{tmp} (#{:file.format_error(reason)})"}
        end

      {:error, reason} ->
        {:error, "cannot make #{tmp} (#{:file.format_error(reason)})"}
    end
  end

  defp chmod_then_write(tmp, io, content) do
    result =
      with :ok <- File.chmod(tmp, 0o600), do: IO.binwrite(io, content)

    with :ok <- File.close(io), do: result
  end

  defp rename(tmp, path) do
    case File.rename(tmp, path) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, "cannot rename into place (#{:file.format_error(reason)})"}
    end
  end

  defp refuse(st, path, why) do
    HubCli.warn("not written: #{path}: #{why}")
    %{st | refused: st.refused + 1}
  end

  # ---------------------------------------------------------------- the folder

  # Judged before anything is made, from DIR or the nearest folder above it that exists, and
  # each `..` above that as the kernel resolves it (device and inode): a link, a `link/..` in
  # a link's target or another letter case on the way cannot hide the data folder or a .git.
  defp check_dir(dir, data_dirs, in_repo?) do
    case File.stat(dir) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:error, :enoent} ->
        if match?({:ok, %File.Stat{type: :symlink}}, File.lstat(dir)),
          do: HubCli.die("#{dir} is a link to a folder that does not exist; make that folder first")

      {:ok, _} -> HubCli.die("#{dir} is not a folder")
      {:error, reason} -> HubCli.die("cannot look at #{dir} (#{:file.format_error(reason)})")
    end

    above = up(existing(dir))

    if data = data_dir(above, data_dirs) do
      HubCli.die("#{dir} is inside the hub's data folder (#{data}); export to a folder of your own")
    end

    if not in_repo? do
      if repo = git_root(above) do
        HubCli.die(
          "#{dir} is inside a git work tree (#{repo}). The files hold everything agents said to " <>
            "each other through this hub, and a commit or a push would carry it; add --in-repo " <>
            "to export there anyway"
        )
      end
    end

    :ok
  end

  # DIR as it is when it exists; when not, the folder it is to be made in
  defp before_error(dir) do
    case existing(dir) do
      ^dir -> HubCli.dir_error(dir)
      base -> HubCli.parent_error(base)
    end
  end

  # DIR, or the nearest folder above it that exists
  defp existing(dir), do: dir |> Stream.iterate(&Path.dirname/1) |> Enum.find(&File.exists?/1)

  # PATH, PATH/.., PATH/../.. and so on, each with its device and inode, up to the folder whose
  # `..` is itself ("/"). One that cannot be looked at stops the run: the checks would pass on
  # part of the way.
  defp up(path, below \\ nil, acc \\ []) do
    case file_id(path) do
      nil -> HubCli.die("cannot check the folders above the export folder: cannot look at #{path}")
      ^below -> Enum.reverse(acc)
      id -> up(Path.join(path, ".."), id, [{path, id} | acc])
    end
  end

  # the data folder that one of ABOVE is
  defp data_dir(above, data_dirs) do
    ids = for d <- data_dirs, id <- [file_id(d)], id != nil, into: %{}, do: {id, d}
    Enum.find_value(above, fn {_, id} -> ids[id] end)
  end

  defp file_id(path) do
    case File.stat(path) do
      {:ok, %File.Stat{major_device: major, minor_device: minor, inode: inode}} -> {major, minor, inode}
      _ -> nil
    end
  end

  # the first of ABOVE with a .git entry (a folder, or a file in a worktree)
  defp git_root(above) do
    Enum.find_value(above, fn {p, id} ->
      if match?({:ok, _}, File.lstat(Path.join(p, ".git"))), do: shown(p, id)
    end)
  end

  # P without its `..` when that names the same folder
  defp shown(p, id) do
    plain = Path.expand(p)
    if file_id(plain) == id, do: plain, else: p
  end

  # DIR and the folders above it that do not exist are made 0700.
  defp make_dir(dir) do
    missing = dir |> Stream.iterate(&Path.dirname/1) |> Enum.take_while(&(not File.exists?(&1)))

    with :ok <- File.mkdir_p(dir),
         [] <- Enum.reject(missing, &(File.chmod(&1, 0o700) == :ok)) do
      :ok
    else
      {:error, reason} -> HubCli.die("cannot make #{dir} (#{:file.format_error(reason)})")
      [_ | _] -> HubCli.die("cannot make #{dir} private (0700)")
    end
  end

  # a folder under DIR, made 0700 when missing; never a symlink, and one that is there must be
  # one only this user (or root) can change, the rule DIR is judged by
  defp make_sub(dir, parts) do
    Enum.reduce_while(parts, {:ok, dir}, fn part, {:ok, at} ->
      next = Path.join(at, part)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory, uid: uid, mode: mode}} ->
          cond do
            uid not in [HubCli.my_uid(), 0] -> {:halt, {:error, "#{next} is owned by another user"}}
            Bitwise.band(mode, 0o022) != 0 -> {:halt, {:error, "#{next} is writable by group or others"}}
            true -> {:cont, {:ok, next}}
          end

        {:ok, %File.Stat{type: :symlink}} ->
          {:halt, {:error, "#{next} is a symlink; nothing is written through one"}}

        {:ok, _} ->
          {:halt, {:error, "#{next} is not a folder"}}

        {:error, :enoent} ->
          case File.mkdir(next) do
            :ok ->
              case File.chmod(next, 0o700) do
                :ok -> {:cont, {:ok, next}}
                {:error, reason} -> {:halt, {:error, "cannot make #{next} private (#{:file.format_error(reason)})"}}
              end

            {:error, :eexist} ->
              # Another export may have just created it. Check its type, owner and mode.
              case make_sub(at, [part]) do
                :ok -> {:cont, {:ok, next}}
                error -> {:halt, error}
              end

            {:error, reason} ->
              {:halt, {:error, "cannot make #{next} (#{:file.format_error(reason)})"}}
          end

        {:error, reason} ->
          {:halt, {:error, "cannot look at #{next} (#{:file.format_error(reason)})"}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end
end

defmodule OwedList do
  @moduledoc false
  # `status` without a call id, for a person (stdout a terminal, no --json): what this name
  # owes (requests delivered to it, neither answered nor held), its calls that look stuck, and
  # its open calls, with the latest progress underneath. Piped or with --json, the JSON.

  @doc "Open questions, including ones no session has taken yet."
  def asked(json, command) do
    case JSON.decode(json) do
      {:ok, %{"asked" => []}} -> "No open questions. Held calls: hub held"
      {:ok, %{"asked" => calls} = view} when is_list(calls) ->
        head = ["ID", "From", "Asked", "Due in", "Status", "Question"]
        rows = Enum.flat_map(calls, fn c ->
          row = [cell(c["call_id"]), name(c["from"]), cell(c["age"]), cell(c["deadline_in"]), cell(c["status"]), quoted(c["request"])]
          case c["latest"] do
            %{"kind" => kind, "text" => text} -> [row, ["", "", "", "", cell(kind), quoted(text)]]
            _ -> [row]
          end
        end)
        lines = HubStats.grid([head | rows], length(head), %{HubStats.look() | color: false})
        Enum.join(lines ++ more(view["asked_more"]) ++ ["", "Read:    #{command} status ID", ~s(Answer:  #{command} answer ID "your answer")], "\n")

      _ -> json
    end
  end

  @doc "A registered person's terminal. Keep one-time mail visible, even from a different build."
  def mailbox(receipt, _name, command, "answer") do
    [first | rest] = String.split(Tail.clean(receipt), "\n", parts: 2)
    # Keep the hub's suffix for a late answer, --also or a note the answer crossed.
    first = Regex.replace(~r/^answer to call (\d+) recorded; the hub hands it back to /, first, "Answer \\1 recorded for ")
    Enum.join([String.trim_trailing(first, ".") <> ". Next: #{command} asked" | rest], "\n")
  end

  def mailbox(json, name, command, tool) do
    look = %{HubStats.look() | color: false}
    case JSON.decode(json) do
      {:ok, %{"requests" => _, "answers" => _} = box} when tool == "inbox" ->
        items = for key <- ~w(requests answers lines cancelled held undelivered not_running),
                    item <- List.wrap(box[key]), do: mail_item(key, item, name, command, look)
        notices = for key <- ~w(previous_session wake_cap), box[key], do: Tail.clean(box[key])
        more = if box["more"], do: ["More mail waits. Run #{command} inbox again."], else: []
        parts = items ++ notices ++ more
        title = HubStats.title("Inbox for #{name}", look) |> Enum.join("\n")
        Enum.join([title | if(parts == [], do: ["No mail."], else: parts)], "\n\n")

      {:ok, %{"call_id" => _} = c} when tool == "status" ->
        mail_item("status", c, name, command, look)

      _ -> json
    end
  rescue
    # Do not discard a delivery when a newer server changes a field's shape.
    _ -> json
  end

  defp mail_item(kind, %{"call_id" => id} = c, me, command, look) when is_integer(id) do
    line? = kind == "lines" or c["kind"] == "line"
    inbound? = c["to"] == me
    party = if inbound? or is_nil(c["to"]), do: "from #{name(c["from"])}", else: "to #{name(c["to"])}"
    label = case kind do
      "lines" -> "Message"
      "cancelled" -> "Withdrawn"
      "held" -> "On hold"
      "undelivered" -> "Not delivered"
      "not_running" -> if c["process_ended"], do: "Recorded process gone after restart", else: "Session not running"
      _ -> if line?, do: "Message", else: "Call"
    end
    state = if kind in ~w(status answers) and not line?, do: "  /  #{cell(c["status"])}", else: ""
    head = "#{label} #{id}  #{party}#{state}"
    title = if kind == "status", do: HubStats.title(head, look), else: HubStats.section(head, look, [])
    times = for {key, label} <- [{"asked_at", "Asked"}, {"said_at", "Sent"}, {"sent_at", "Sent"},
             {"deadline_at", "Deadline"}, {"expires_at", "Expires"}, {"held_at", "Held"},
             {"shown_at", "Read"}, {"offered_until", "Offered until"}, {"listed_until", "Listed until"}],
             c[key], do: "#{label}  #{Tail.time(c[key])}"
    info = for key <- ~w(waiting delivery not_running wake_cap reminded not_shown waits why hint),
               c[key], line <- HubStats.wrap(cell(c[key]), look.width), do: line
    notes = for n <- List.wrap(c["notes"]), do: body(if(n["new"], do: "New note", else: "Note"), n["text"], n["at"], look)
    progress = for p <- Enum.reverse(c["progress_history"] || List.wrap(c["progress"])),
                   do: body("Progress", p["text"], p["at"], look)
    rows = [
      Enum.join(title, "\n"),
      if(times != [], do: Enum.join(times, if(look.width < 58, do: "\n", else: "    "))),
      if(c["re"], do: "#{if c["replaces"], do: "Replaces", else: "About"} call #{cell(c["re"])}"),
      if(c["quiet"], do: "Quiet message"),
      if(c["timed_out"], do: "Wait timed out."),
      if(c["other_mail"], do: "Other mail waits: #{command} inbox"),
      if(c["notice"], do: "Notice: #{cell(c["notice"])}"),
      info,
      body(if(line?, do: "Message", else: "Question"), c["request"] || c["text"], nil, look),
      if(c["request_cut"], do: "Full question: #{command} status #{id}"),
      notes, progress,
      body("Hold", c["question"] || c["held"]["question"], c["held"]["since"], look),
      body("Reason", c["reason"], nil, look),
      body(if(c["status"] == "answered", do: "Answer", else: "Outcome"), c["answer"], nil, look),
      if(inbound? and c["status"] in ~w(pending delivered) and not line?,
        do: "\nAnswer: #{command} answer #{id} -")
    ]
    rows |> List.flatten() |> Enum.reject(&is_nil/1) |> Enum.join("\n")
  end

  defp body(_, nil, _, _), do: nil
  defp body(label, text, at, look) do
    heading = if at, do: "#{label}  #{Tail.time(at)}", else: label
    lines = text |> Tail.clean() |> String.split("\n") |> Enum.flat_map(&HubStats.wrap(&1, look.width - 2))
    "\n#{heading}\n" <> Enum.map_join(lines, "\n", &"  #{&1}")
  end

  @doc "The text for the `status` tool's JSON text, or nil when the text is not that view."
  def text(json, width \\ elem(Tail.terminal_width(), 0)) do
    case JSON.decode(json) do
      {:ok, %{"open_calls" => open} = v} when is_list(open) ->
        Enum.join(owe(v) ++ [""] ++ overdue(v) ++ [""] ++ open(v, width), "\n")

      {:ok, %{"call_id" => id, "progress_history" => [latest | older]} = v} when is_integer(id) ->
        call = JSON.encode!(Map.drop(v, ["progress", "progress_history"]))
        hint = if older == [], do: "", else: "\n#{length(older)} older in history: `hub status #{id} --json` shows all recorded here"
        call <> progress(Map.put(latest, "age", latest["at"]), nil) <> hint

      _ ->
        nil
    end
  rescue
    # a reply of another shape (an older or newer hub): the JSON as it came
    _ -> nil
  end

  defp owe(v) do
    list = List.wrap(v["owe"])
    held = if is_integer(v["held"]) and v["held"] > 0, do: ["  #{v["held"]} more held for your person's decision"], else: []

    case list do
      [] -> ["You owe nothing: no request delivered to you waits for an answer." | held] ++ waiting(v["inbox_waiting"])
      _ ->
        ["You owe (oldest first; answer each with `hub answer ID`):"] ++
          Enum.map(list, &"  call #{cell(&1["call_id"])}  from #{name(&1["from"])}  delivered #{cell(&1["delivered"])}  #{quoted(&1["request"])}") ++
          more(v["owe_more"]) ++ held ++ waiting(v["inbox_waiting"])
    end
  end

  # requests to this name no session of it has taken yet: not owed until one is delivered
  defp waiting(1), do: ["  1 request waits in your inbox, not taken yet: `hub inbox` hands it over"]
  defp waiting(n) when is_integer(n) and n > 1, do: ["  #{n} requests wait in your inbox, not taken yet: `hub inbox` hands them over"]
  defp waiting(_n), do: []

  defp overdue(v) do
    case List.wrap(v["overdue"]) do
      [] -> ["None of your calls looks stuck (#{cell(v["overdue_after"])})."]
      list ->
        ["Your calls that look stuck (#{cell(v["overdue_after"])}):"] ++
          Enum.map(list, &"  call #{cell(&1["call_id"])}  to #{name(&1["to"])}  #{why(&1)}  #{quoted(&1["request"])}") ++
          more(v["overdue_more"])
    end
  end

  defp open(v, width) do
    case List.wrap(v["open_calls"]) do
      [] -> ["You have no open call."]
      list ->
        ["Your open calls (newest first):"] ++
          Enum.map(list, fn c ->
            mark = if c["on_hold"], do: "  held: #{quoted(c["on_hold"])}", else: if(c["undelivered"], do: "  undelivered", else: "")
            "  call #{cell(c["call_id"])}  to #{name(c["to"])}  #{cell(c["status"])}  sent #{cell(c["sent"])}#{mark}  #{quoted(c["request"])}" <>
              progress(c["progress"], width)
          end) ++ more(v["open_more"])
    end
  end

  defp progress(%{"age" => age, "text" => text}, width) when is_binary(text) do
    head = "    progress #{cell(age)}  "
    text = cell(text)
    line = head <> JSON.encode!(text)

    # Keep both quotes, even when a wide character or an escaped quote takes two columns.
    cond do
      is_nil(width) or :shell.prompt_width(line, :unicode) <= width -> "\n" <> line
      width < String.length(head) + 3 -> "\n" <> String.slice(head, 0, width - 1) <> "…"
      true ->
        room = width - String.length(head) - 3
        {short, _} = Enum.reduce_while(String.graphemes(text), {"", room}, fn g, {acc, left} = state ->
          size = :shell.prompt_width(JSON.encode!(g), :unicode) - 2
          if size > left, do: {:halt, state}, else: {:cont, {acc <> g, left - size}}
        end)
        "\n" <> head <> JSON.encode!(short <> "…")
    end
  end

  defp progress(_, _), do: ""

  defp why(%{"why" => "undelivered"} = o), do: "not taken, asked #{cell(o["quiet_for"])}"
  defp why(%{"why" => "not_running", "process_ended" => true}), do: "recorded process gone after restart; session can resume"
  defp why(%{"why" => "not_running"} = o), do: "its session is not running (last sign #{cell(o["quiet_for"])})"
  defp why(o), do: "quiet, last sign #{cell(o["quiet_for"])}"

  defp more(n) when is_integer(n) and n > 0, do: ["  and #{n} more"]
  defp more(_n), do: []

  defp quoted(nil), do: ""
  defp quoted(text), do: inspect(cell(text))
  defp name(n), do: cell(n)
  defp cell(nil), do: "-"
  defp cell(text), do: text |> to_string() |> Tail.clean() |> String.replace(~r/\s+/, " ")
end
