defmodule Hub.ExportTest do
  # `hub export DIR`: the ledger as Markdown files for a person. The hub's side pages threads
  # as ids, calls with their events, and posts, and changes nothing; the client writes files
  # that are a function of the ledger alone, only under DIR, never through a symlink.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers, only: [stop_connections: 0]
  import Ecto.Query
  alias Hub.{Call, Event}

  # the client a test starts: the script's modules, compiled once per run (`HubHelpers.client/0`)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 6 * Hub.Test.Helpers.child_wait_ms()

  setup do
    on_exit(&stop_connections/0)

    # not under the project: the worktree is a git work tree, which export refuses
    dir =
      Path.join(
        System.tmp_dir!(),
        "hub-export-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp sender(name), do: %{name: name, kind: "session"}

  defp open_call(from, to, body, attrs \\ %{}) do
    {:ok, call} =
      Hub.call(Map.merge(%{from: sender(from), to: to, body: body}, attrs), dispatch: :none)

    call.id
  end

  # a post to CHANNEL, and its event's id
  defp post(from, body, channel) do
    {:ok, _} = Hub.post(%{from: sender(from), body: body}, channel)

    Hub.repo().one!(
      from e in Event, where: e.kind == "posted", order_by: [desc: e.id], limit: 1, select: e.id
    )
  end

  defp sessions(names), do: Enum.each(names, &Hub.register_session/1)

  defp opened_at(id, at),
    do: Hub.repo().update_all(from(c in Call, where: c.id == ^id), set: [inserted_at: at])

  # hub_events is append-only: a post on another day is a copy of a real one, inserted
  defp post_on(from, body, channel, at) do
    e = Hub.repo().get!(Event, post(from, body, channel))
    Hub.repo().insert!(Ecto.put_meta(%{e | id: nil, inserted_at: at}, state: :built))
  end

  defp ago(s), do: DateTime.add(DateTime.utc_now(), -s, :second)

  defp noon(days_ago),
    do: DateTime.new!(Date.add(Date.utc_today(), -days_ago), ~T[12:00:00.000000], "Etc/UTC")

  defp page(opts \\ []),
    do: Hub.Export.threads_page(Map.merge(%{after: 0, since: nil, until: nil}, Map.new(opts)))

  defp calls_page(ids, after_id \\ 0),
    do: Hub.Export.calls_page(%{ids: ids, after: after_id, since: nil, until: nil})

  # every event of IDS, page after page
  defp all_events(ids, after_id \\ 0, acc \\ []) do
    page = calls_page(ids, after_id)
    acc = acc ++ page["events"]

    if page["more"],
      do: all_events(ids, page["next_after"], acc),
      else: acc
  end

  defp roots(page), do: Enum.map(page["threads"], & &1["root"])

  defp hub_config(extra) do
    old = Application.get_env(:hub, :hub, [])
    Application.put_env(:hub, :hub, Keyword.merge(old, extra))
    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
  end

  defp hub(args), do: hub_at(Hub.Socket.socket_path(), args)

  defp hub_at(socket, args),
    do: System.cmd("elixir", [@client, "--socket", socket | args], stderr_to_stdout: true)

  defp thread_file(id, from, to) do
    c = Hub.repo().get!(Call, id)
    "#{Calendar.strftime(c.inserted_at, "%Y-%m-%dT%H%M%SZ")}-call-#{id}-#{from}-to-#{to}.md"
  end

  defp files(dir) do
    Path.wildcard(Path.join(dir, "**/*"), match_dot: true)
    |> Enum.reject(&File.dir?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.sort()
  end

  defp contents(dir), do: Map.new(files(dir), &{&1, File.read!(Path.join(dir, &1))})

  defp mode(path), do: File.stat!(path).mode |> Bitwise.band(0o777)

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # the lines outside fenced blocks that are headings: a fence opens with three or more
  # backticks and closes on a line of at least as many backticks and nothing else
  defp headings(text) do
    [_, _, body] = String.split(text, "---\n", parts: 3)

    {lines, _} =
      body
      |> String.split("\n")
      |> Enum.reduce({[], nil}, fn line, {acc, open} ->
        run =
          ~r/\A(`{3,})/ |> Regex.run(line, capture: :all_but_first) |> List.wrap() |> List.first()

        cond do
          open == nil and run != nil ->
            {acc, byte_size(run)}

          open != nil and run != nil and byte_size(run) >= open and String.trim(line) == run ->
            {acc, nil}

          open != nil ->
            {acc, open}

          String.starts_with?(line, "#") ->
            {[line | acc], nil}

          true ->
            {acc, nil}
        end
      end)

    Enum.reverse(lines)
  end

  defp frontmatter(text) do
    ["", yaml, _rest] = String.split(text, "---\n", parts: 3)
    YamlElixir.read_from_string!(yaml)
  end

  # a hub on SOCKET that answers one connection per reply in REPLIES, in order, one line each
  defp fake_hub(socket, replies) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, packet: :line, active: false])

    on_exit(fn -> :gen_tcp.close(listen) end)

    Task.async(fn ->
      for reply <- replies do
        {:ok, sock} = :gen_tcp.accept(listen, Hub.Test.Helpers.child_wait_ms())
        {:ok, _line} = :gen_tcp.recv(sock, 0, 10_000)
        reply = if is_function(reply, 0), do: reply.(), else: reply
        :ok = :gen_tcp.send(sock, JSON.encode!(Map.put(reply, "type", "export_page")) <> "\n")
        :gen_tcp.close(sock)
      end
    end)
  end

  # a line to the hub's socket and its one reply, as `hub export` sends it
  defp socket_request(msg) do
    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false,
        buffer: 1_000_000
      ])

    :ok = :gen_tcp.send(sock, JSON.encode!(msg) <> "\n")
    {:ok, line} = :gen_tcp.recv(sock, 0, 10_000)
    :gen_tcp.close(sock)
    JSON.decode!(line)
  end

  describe "the hub's pages" do
    test "a thread is a call and every call below it, whole, in root order" do
      sessions(~w(ex-a ex-b ex-c))
      one = open_call("ex-a", "ex-b", "plan the release")
      # ex-b asks on behalf of the call it serves: the delegation is part of the thread
      two = open_call("ex-b", "ex-c", "check the notes", %{parent_call_id: one})
      three = open_call("ex-c", "ex-a", "unrelated")
      {:ok, _} = Hub.answer(two, "ex-c", "notes are fine")

      assert %{"threads" => [t1, t3], "more" => false, "next_after" => ^three} = page()
      assert t1 == %{"root" => one, "calls" => [one, two]}
      assert t3 == %{"root" => three, "calls" => [three]}

      # the cursor is the last root sent
      assert roots(page(after: one)) == [three]
      assert roots(page(after: three)) == []

      assert %{"calls" => [c1, c2], "events" => events, "more" => false} = calls_page([one, two])
      assert c1["call_id"] == one and c1["parent_call_id"] == nil
      assert c2["parent_call_id"] == one and c2["status"] == "answered"

      assert Enum.map(events, &{&1["call_id"], &1["kind"], &1["text"], &1["sender"]}) == [
               {one, "request", "plan the release", "ex-a"},
               {two, "request", "check the notes", "ex-b"},
               {two, "answered", "notes are fine", "ex-c"}
             ]
    end

    test "the range takes a thread with any call opened in it, and the thread comes whole" do
      sessions(~w(ex-r1 ex-r2 ex-r3))
      old = open_call("ex-r1", "ex-r2", "old root")
      child = open_call("ex-r2", "ex-r3", "new child", %{parent_call_id: old})
      other = open_call("ex-r3", "ex-r1", "old, alone")
      opened_at(old, ago(7200))
      opened_at(other, ago(7200))

      assert [%{"root" => ^old, "calls" => [^old, ^child]}] = page(since: ago(3600))["threads"]
      assert roots(page(until: ago(3600))) == [old, other]
      assert roots(page(since: ago(10_000), until: ago(5000))) == [old, other]
      # a bound exactly on a call's time: since takes it, until does not
      at = Hub.repo().get!(Call, other).inserted_at
      assert other in roots(page(since: at))
      refute other in roots(page(until: at))
    end

    test "a range skips intervening roots without ending pagination early" do
      hub_config(export_page_calls: 1)
      sessions(~w(ex-sparse-a ex-sparse-b))
      [first | rest] = for n <- 1..7, do: open_call("ex-sparse-a", "ex-sparse-b", "root #{n}")
      {misses, [last]} = Enum.split(rest, -1)
      Enum.each(misses, &opened_at(&1, noon(2)))

      assert %{"threads" => [%{"root" => ^first}], "next_after" => ^first, "more" => true} =
               page(since: noon(1))

      assert %{"threads" => [%{"root" => ^last}], "next_after" => ^last, "more" => false} =
               page(since: noon(1), after: first)
    end

    test "a parent with a later id (as a peer may state it) starts no thread above the call" do
      sessions(~w(ex-p1 ex-p2))
      a = open_call("ex-p1", "ex-p2", "first")
      b = open_call("ex-p2", "ex-p1", "second")

      # a peer's stated parent is not checked against this hub's order of calls
      Hub.repo().update_all(from(c in Call, where: c.id == ^a), set: [parent_call_id: b])

      assert roots(page()) == [a, b]
    end

    test "a missing earlier parent leaves a root and its children in the export" do
      sessions(~w(ex-orphan-a ex-orphan-b ex-orphan-c))
      root = open_call("ex-orphan-a", "ex-orphan-b", "root")
      child = open_call("ex-orphan-b", "ex-orphan-c", "child", %{parent_call_id: root})

      # Model a ledger written without FK checks, in the rolled-back sandbox transaction.
      Repo.query!("PRAGMA defer_foreign_keys = ON")
      Repo.update_all(from(c in Call, where: c.id == ^root), set: [parent_call_id: 0])

      assert %{"threads" => [%{"root" => ^root, "calls" => [^root, ^child]}], "more" => false} =
               page()
    end

    test "a threads page holds whole threads up to its calls; a larger one comes alone" do
      sessions(~w(ex-s1 ex-s2))
      a = open_call("ex-s1", "ex-s2", "root a")
      b = open_call("ex-s1", "ex-s2", "root b")
      # a's child has an id above b's root: the page that takes a takes it, the next one not
      a2 = open_call("ex-s2", "ex-s1", "under a", %{parent_call_id: a})
      c = open_call("ex-s1", "ex-s2", "root c")

      hub_config(export_page_calls: 2)

      assert %{"threads" => [%{"calls" => [^a, ^a2]}], "next_after" => ^a, "more" => true} =
               page()

      assert %{"threads" => [%{"root" => ^b}, %{"root" => ^c}], "more" => false} =
               page(after: a)

      hub_config(export_page_calls: 1)
      assert %{"threads" => [%{"calls" => [^a, ^a2]}], "more" => true} = page()
      assert roots(page(after: a)) == [b]
    end

    test "a calls page stops at its events and its bytes; one larger event comes alone" do
      sessions(~w(ex-e1 ex-e2))
      big = String.duplicate("x", 3_000)
      a = open_call("ex-e1", "ex-e2", big)
      {:ok, _} = Hub.answer(a, "ex-e2", big)
      b = open_call("ex-e1", "ex-e2", "small")
      {:ok, _} = Hub.answer(b, "ex-e2", "ok")

      full = calls_page([a, b])
      assert %{"more" => false, "events" => [e1, e2, e3, e4]} = full
      size = &(byte_size(JSON.encode!(&1)) + 1)
      calls = byte_size(JSON.encode!(full["calls"]))

      hub_config(export_page_bytes: calls + size.(e1) + size.(e2))
      assert %{"events" => [^e1, ^e2], "more" => true, "next_after" => n} = calls_page([a, b])
      assert n == e2["id"]
      assert %{"events" => [^e3, ^e4], "more" => false} = calls_page([a, b], n)

      hub_config(export_page_bytes: calls + size.(e1) + size.(e2) - 1)
      assert %{"events" => [^e1], "more" => true} = calls_page([a, b])

      # smaller than any one event: each still comes, alone, and none twice
      hub_config(export_page_bytes: 1)
      assert %{"events" => [^e1], "more" => true} = calls_page([a, b])
      assert all_events([a, b]) == [e1, e2, e3, e4]

      hub_config(export_page_bytes: 1_000_000, export_page_events: 3)
      assert %{"events" => [^e1, ^e2, ^e3], "more" => true} = calls_page([a, b])

      # an id that is not a call here is left out
      assert %{"calls" => [%{"call_id" => ^a}]} = calls_page([a, 999_999])
    end

    test "posts in id order, by range, paged" do
      for {body, ch} <- [{"one", "#ops"}, {"two", "#dev"}, {"three", "#ops"}],
          do: post("ex-poster", body, ch)

      opts = %{after: 0, since: nil, until: nil}
      assert %{"posts" => posts, "more" => false} = Hub.Export.posts_page(opts)

      assert Enum.map(posts, &{&1["channel"], &1["text"]}) == [
               {"ops", "one"},
               {"dev", "two"},
               {"ops", "three"}
             ]

      hub_config(export_page_posts: 2)

      assert %{"posts" => [_, second], "more" => true, "next_after" => n} =
               Hub.Export.posts_page(opts)

      assert n == second["id"]
      assert %{"posts" => [%{"text" => "three"}]} = Hub.Export.posts_page(%{opts | after: n})
      assert %{"posts" => []} = Hub.Export.posts_page(%{opts | since: DateTime.utc_now()})
    end

    test "options: a cursor, two ISO times and call ids; anything else refused with a reason" do
      assert {:ok, %{after: 0, since: nil, until: nil, ids: []}} = Hub.Export.options(%{})

      assert {:ok, %{after: 5, since: %DateTime{}, ids: [1, 2]}} =
               Hub.Export.options(%{
                 "after" => 5,
                 "since" => "2026-11-24T00:00:00Z",
                 "ids" => [1, 2, 1]
               })

      assert {:error, "after must be an id (0 or more)"} = Hub.Export.options(%{"after" => -1})
      assert {:error, "since must be an ISO 8601" <> _} = Hub.Export.options(%{"since" => "x"})
      assert {:error, "until must be an ISO 8601" <> _} = Hub.Export.options(%{"until" => 5})
      assert {:error, "ids must be call ids"} = Hub.Export.options(%{"ids" => ["1"]})
      assert {:error, "ids must be a list" <> _} = Hub.Export.options(%{"ids" => 1})

      hub_config(export_page_ids: 2)
      assert {:error, "ids takes at most 2 call ids"} = Hub.Export.options(%{"ids" => [1, 2, 3]})

      # above a 64-bit integer: refused with the reason, not a database error
      huge = 9_223_372_036_854_775_808

      assert {:ok, %{after: 9_223_372_036_854_775_807}} =
               Hub.Export.options(%{"after" => huge - 1})

      assert {:error, "after must be an id (0 or more)"} = Hub.Export.options(%{"after" => huge})
      assert {:error, "ids must be call ids"} = Hub.Export.options(%{"ids" => [huge]})

      assert %{"type" => "rejected", "reason" => "after must be an id (0 or more)"} =
               socket_request(%{"type" => "export", "after" => huge})

      assert %{"type" => "rejected", "reason" => "ids must be call ids"} =
               socket_request(%{"type" => "export", "what" => "calls", "ids" => [huge]})
    end

    test "on the socket: one reply naming the data folders, then the connection closes" do
      sessions(~w(ex-k1 ex-k2))
      id = open_call("ex-k1", "ex-k2", "over the socket")

      reply = socket_request(%{"type" => "export"})
      assert %{"type" => "export_page", "threads" => [%{"root" => ^id}]} = reply
      db = Path.dirname(Path.expand(Hub.repo().config()[:database]))
      assert db in reply["data_dirs"]
      assert Path.dirname(Hub.Socket.socket_path()) in reply["data_dirs"]

      assert %{"type" => "export_page", "events" => [%{"text" => "over the socket"}]} =
               socket_request(%{"type" => "export", "what" => "calls", "ids" => [id]})

      assert %{"type" => "export_page", "posts" => []} =
               socket_request(%{"type" => "export", "what" => "posts"})

      assert %{"type" => "rejected", "reason" => "what must be threads, calls or posts"} =
               socket_request(%{"type" => "export", "what" => "everything"})
    end
  end

  describe "hub export" do
    test "files per thread and per channel day, 0600 in a 0700 folder; read-only on the hub", %{
      dir: dir
    } do
      sessions(~w(ex-x ex-y))
      # a body that looks like frontmatter, a heading and a fence
      body = "---\ntitle: nope\n---\n# not a heading\n```\nfenced ```` too\n"
      id = open_call("ex-x", "ex-y", body)
      {:ok, _} = Hub.answer(id, "ex-y", "done\r\nžltý\n")
      post_id = post("ex-x", "--- a post ---", "#ops")

      for kind <- ~w(offered acknowledged unconfirmed retry),
          do: Hub.log(id, kind, %{kind: "hub", principal: "dispatch"}, nil)

      Hub.Test.Helpers.await_dispatches()

      calls = Hub.repo().all(from c in Call, order_by: c.id)
      events = Hub.repo().all(from e in Event, order_by: e.id)
      endpoints = Hub.repo().all(from e in Hub.Endpoint, order_by: e.id)

      {out, 0} = hub(["export", dir])
      assert out =~ "1 thread file(s), 1 channel-day file(s); 2 written, 0 unchanged"

      day = Hub.repo().get!(Event, post_id).inserted_at |> DateTime.to_date() |> Date.to_iso8601()
      thread = thread_file(id, "ex-x", "ex-y")
      # nothing else, and no staging folder left behind
      assert files(dir) == [thread, "channels/ops/#{day}.md"]
      assert Path.wildcard(Path.join(dir, ".hub-export-tmp*")) == []

      text = File.read!(Path.join(dir, thread))
      front = frontmatter(text)

      assert %{"root_call" => ^id, "from" => "ex-x", "to" => "ex-y", "status" => "answered"} =
               front

      assert [%{"call_id" => ^id, "parent_call_id" => nil, "hop" => 1}] = front["calls"]
      # the bodies whole inside a fence longer than their longest run of backticks
      assert text =~ "\n`````text\n" <> body <> "\n`````\n"
      assert text =~ "\n```text\ndone\r\nžltý\n\n```\n"
      assert text =~ "· request · ex-x\n" and text =~ "· answered · ex-y\n"
      for kind <- ~w(offered acknowledged unconfirmed retry), do: refute(text =~ "· #{kind} ·")
      # read as CommonMark reads fences: outside them, only the file's own headings and lines
      assert headings(text) == [
               "# call #{id}: ex-x to ex-y",
               "## call #{id}: ex-x to ex-y (answered)"
             ]

      posts = File.read!(Path.join(dir, "channels/ops/#{day}.md"))
      assert %{"channel" => "ops", "day" => ^day, "posts" => 1} = frontmatter(posts)
      assert posts =~ "```text\n--- a post ---\n```"

      assert mode(dir) == 0o700
      assert mode(Path.join(dir, "channels/ops")) == 0o700
      assert mode(Path.join(dir, thread)) == 0o600
      assert mode(Path.join(dir, "channels/ops/#{day}.md")) == 0o600

      # nothing changed in the hub
      assert Hub.repo().all(from c in Call, order_by: c.id) == calls
      assert Hub.repo().all(from e in Event, order_by: e.id) == events
      assert Hub.repo().all(from e in Hub.Endpoint, order_by: e.id) == endpoints
    end

    test "pages of one call, one event, one post: the same files", %{dir: dir} do
      sessions(~w(ex-q1 ex-q2 ex-q3))
      a = open_call("ex-q1", "ex-q2", "root a")
      b = open_call("ex-q2", "ex-q3", "root b")
      # under a, with an id above b's root, and two events
      a2 = open_call("ex-q2", "ex-q3", "under a", %{parent_call_id: a})
      {:ok, _} = Hub.answer(a2, "ex-q3", "answer under a")
      {:ok, _} = Hub.answer(a, "ex-q2", "answer a")
      {:ok, _} = Hub.answer(b, "ex-q3", "answer b")
      post("ex-q1", "today in ops", "#ops")
      post("ex-q1", "today in dev", "#dev")
      post_on("ex-q1", "yesterday in ops", "#ops", noon(1))

      whole = Path.join(dir, "whole")
      {out, 0} = hub(["export", whole])
      assert out =~ "2 thread file(s), 3 channel-day file(s); 5 written"

      hub_config(
        export_page_calls: 1,
        export_page_ids: 1,
        export_page_events: 1,
        export_page_bytes: 1,
        export_page_posts: 1
      )

      paged = Path.join(dir, "paged")
      {out, 0} = hub(["export", paged])
      assert out =~ "2 thread file(s), 3 channel-day file(s); 5 written"
      assert contents(paged) == contents(whole)

      a_file = File.read!(Path.join(whole, thread_file(a, "ex-q1", "ex-q2")))
      assert a_file =~ "## call #{a2}: ex-q2 to ex-q3 (answered, under call #{a})"
      assert a_file =~ "answer under a"
      refute a_file =~ "root b"
    end

    test "a second run rewrites only what changed and deletes nothing", %{dir: dir} do
      sessions(~w(ex-m ex-n))
      open = open_call("ex-m", "ex-n", "still open")
      done = open_call("ex-n", "ex-m", "answered at once")
      {:ok, _} = Hub.answer(done, "ex-m", "yes")

      {_, 0} = hub(["export", dir])
      [open_file, done_file] = files(dir)
      assert open_file =~ "-call-#{open}-" and done_file =~ "-call-#{done}-"
      before = File.read!(Path.join(dir, done_file))
      File.write!(Path.join(dir, "notes-of-my-own.md"), "mine")

      {out, 0} = hub(["export", dir])
      assert out =~ "0 written, 2 unchanged"

      {:ok, _} = Hub.answer(open, "ex-n", "now answered")
      {out, 0} = hub(["export", dir])
      assert out =~ "1 written, 1 unchanged"
      assert File.read!(Path.join(dir, open_file)) =~ "now answered"
      assert File.read!(Path.join(dir, done_file)) == before

      # --since takes only the thread opened in it: the other file stays as it was
      opened_at(done, ago(7200))
      {out, 0} = hub(["export", dir, "--since", DateTime.to_iso8601(ago(3600))])
      assert out =~ "1 thread file(s)"
      assert File.read!(Path.join(dir, "notes-of-my-own.md")) == "mine"
      assert length(files(dir)) == 3
    end

    test "--since and --until take dates (whole UTC days) or times", %{dir: dir} do
      sessions(~w(ex-d1 ex-d2))
      older = open_call("ex-d1", "ex-d2", "three days ago")
      newer = open_call("ex-d1", "ex-d2", "yesterday")
      opened_at(older, noon(3))
      opened_at(newer, noon(1))

      day = fn days_ago -> Date.to_iso8601(Date.add(Date.utc_today(), -days_ago)) end

      {out, 0} = hub(["export", Path.join(dir, "until"), "--until", day.(2)])
      assert out =~ "1 thread file(s)"
      assert files(Path.join(dir, "until")) == [thread_file(older, "ex-d1", "ex-d2")]

      {out, 0} = hub(["export", Path.join(dir, "since"), "--since", day.(1)])
      assert out =~ "1 thread file(s)"
      assert files(Path.join(dir, "since")) == [thread_file(newer, "ex-d1", "ex-d2")]

      # --until a date takes that whole day
      {out, 0} = hub(["export", Path.join(dir, "day"), "--since", day.(3), "--until", day.(3)])
      assert out =~ "1 thread file(s)"

      {out, 0} =
        hub(["export", Path.join(dir, "time"), "--until", DateTime.to_iso8601(noon(3))])

      assert out =~ "0 thread file(s)"
    end

    test "a channel's day is written whole whatever --since and --until cut", %{dir: dir} do
      day = Date.add(Date.utc_today(), -1)
      at = fn time -> DateTime.new!(day, time, "Etc/UTC") end
      post_on("ex-p1", "at ten", "#ops", at.(~T[10:00:00.000000]))
      post_on("ex-p1", "at twenty", "#ops", at.(~T[20:00:00.000000]))
      file = Path.join([dir, "channels", "ops", "#{day}.md"])

      {out, 0} = hub(["export", dir])
      assert out =~ "channel-day file(s)"
      whole = File.read!(file)
      assert whole =~ "at ten" and whole =~ "at twenty"

      # each range takes one of the two posts, and the day comes whole all the same
      for range <- [["--since", "#{day}T18:00:00Z"], ["--until", "#{day}T12:00:00Z"]] do
        {out, 0} = hub(["export", dir | range])
        assert out =~ ~r/channel-day file\(s\); 0 written/
        assert File.read!(file) == whole
      end
    end

    test "never through a symlink: that file is refused, the rest written, exit 1", %{dir: dir} do
      sessions(~w(ex-l1 ex-l2))
      a = open_call("ex-l1", "ex-l2", "first")
      b = open_call("ex-l1", "ex-l2", "second")
      c = open_call("ex-l1", "ex-l2", "third")
      post("ex-l1", "a post", "#ops")
      staging = Path.join(dir, ".hub-export-tmp")
      File.mkdir_p!(staging)
      target = Path.join(dir, "elsewhere.txt")
      File.write!(target, "untouched")
      other = Path.join(dir, "other-folder")
      File.mkdir_p!(other)

      # the file's own name, an older export's temporary name, and the folder of a channel
      File.ln_s!(target, Path.join(dir, thread_file(a, "ex-l1", "ex-l2")))
      File.ln_s!(target, Path.join(staging, thread_file(b, "ex-l1", "ex-l2")))
      File.ln_s!(other, Path.join(dir, "channels"))
      # Could belong to an older export still running.
      File.write!(Path.join(staging, thread_file(c, "ex-l1", "ex-l2")), "half")

      {out, 1} = hub(["export", dir])

      assert out =~
               "not written: #{Path.join(dir, thread_file(a, "ex-l1", "ex-l2"))}: it is a symlink"

      assert out =~ "#{Path.join(dir, "channels")} is a symlink; nothing is written through one"
      assert out =~ "2 written, 0 unchanged, 2 refused"

      assert File.read!(Path.join(dir, thread_file(b, "ex-l1", "ex-l2"))) =~ "second"
      assert File.read!(Path.join(dir, thread_file(c, "ex-l1", "ex-l2"))) =~ "third"
      assert File.read!(Path.join(staging, thread_file(c, "ex-l1", "ex-l2"))) == "half"
      assert File.read!(target) == "untouched"
      assert File.ls!(other) == []
      assert symlink?(Path.join(dir, thread_file(a, "ex-l1", "ex-l2")))
      assert symlink?(Path.join(staging, thread_file(b, "ex-l1", "ex-l2")))
      assert symlink?(Path.join(dir, "channels"))
    end

    test "refused: the hub's data folder always, a git work tree without --in-repo", %{dir: dir} do
      sessions(~w(ex-g1 ex-g2))
      open_call("ex-g1", "ex-g2", "hello")

      inside = Path.join(Path.dirname(Hub.Socket.socket_path()), "export")
      {out, 1} = hub(["export", inside])
      assert out =~ "is inside the hub's data folder"
      refute File.exists?(inside)

      # through a symlink to it, it is the same folder
      File.mkdir_p!(dir)
      dir_mode = mode(dir)
      File.ln_s!(Path.dirname(Hub.repo().config()[:database]), Path.join(dir, "link"))
      {out, 1} = hub(["export", Path.join(dir, "link/export")])
      assert out =~ "is inside the hub's data folder"

      File.mkdir_p!(Path.join(dir, ".git"))
      repo = Path.join(dir, "kb/hub")
      {out, 1} = hub(["export", repo])
      assert out =~ "is inside a git work tree"
      assert out =~ "a commit or a push would carry it; add --in-repo"
      refute File.exists?(repo)

      {out, 0} = hub(["export", repo, "--in-repo"])
      assert out =~ "1 written"
      # the folders it made are 0700, the one that was there is as it was
      assert mode(Path.join(dir, "kb")) == 0o700
      assert mode(repo) == 0o700
      assert mode(dir) == dir_mode
    end

    test "the data folder as the hub names it, apart from the socket's folder", %{dir: dir} do
      # a hub whose data folder is not its socket's: only the data_dirs it names can refuse
      data = dir <> "-data"
      File.mkdir_p!(Path.join(data, "sub"))
      on_exit(fn -> File.rm_rf(data) end)
      File.mkdir_p!(Path.join(dir, "sock"))
      File.chmod!(dir, 0o700)
      File.chmod!(Path.join(dir, "sock"), 0o700)
      socket = Path.join([dir, "sock", "hub.sock"])
      page = %{"threads" => [], "more" => false, "next_after" => 0, "data_dirs" => [data]}
      hub = fake_hub(socket, [page, page])

      inside = Path.join(data, "export")
      {out, 1} = hub_at(socket, ["export", inside])
      assert out =~ "is inside the hub's data folder (#{data})"
      refute File.exists?(inside)

      # a link whose target has `x/..` where x is a link too: the kernel takes x's target's
      # parent (the data folder), where the text would take the link's own folder
      File.mkdir_p!(Path.join(dir, "links"))
      File.ln_s!(Path.join(data, "sub"), Path.join([dir, "links", "x"]))
      File.ln_s!("x/..", Path.join([dir, "links", "y"]))
      {out, 1} = hub_at(socket, ["export", Path.join([dir, "links", "y", "export"])])
      assert out =~ "is inside the hub's data folder (#{data})"
      refute File.exists?(Path.join(data, "export"))
      Task.await(hub)
    end

    test "a call id from the hub cannot add path components to a thread file", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "sock"))
      File.chmod!(dir, 0o700)
      File.chmod!(Path.join(dir, "sock"), 0o700)
      socket = Path.join([dir, "sock", "hub.sock"])
      out_dir = Path.join(dir, "out")
      call = %{"call_id" => "../x", "from" => "a", "to" => "b"}

      hub =
        fake_hub(socket, [
          %{"threads" => [%{"root" => "../x", "calls" => ["../x"]}]},
          %{"calls" => [call]},
          %{"posts" => []}
        ])

      assert {_, 0} = hub_at(socket, ["export", out_dir])
      Task.await(hub)
      assert files(out_dir) == ["unknown-time-call-_.._x-a-to-b.md"]
    end

    test "a line break in a name, kind, status or channel makes no heading", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "sock"))
      File.chmod!(dir, 0o700)
      File.chmod!(Path.join(dir, "sock"), 0o700)
      socket = Path.join([dir, "sock", "hub.sock"])
      bad = "x\n# forged\r\n---"
      out_dir = Path.join(dir, "out")

      call = %{
        "call_id" => 7,
        "from" => "a" <> bad,
        "to" => "b" <> bad,
        "status" => "answered" <> bad,
        "opened_at" => "2026-11-24T10:00:00Z"
      }

      event = %{
        "id" => 1,
        "call_id" => 7,
        "at" => "2026-11-24T10:00:00Z",
        "kind" => "request" <> bad,
        "sender" => "a" <> bad,
        "sender_kind" => "session",
        "text" => "hi"
      }

      post = %{
        "id" => 2,
        "at" => "2026-11-24T11:00:00Z",
        "channel" => "ops",
        "from" => "a" <> bad,
        "text" => "a post"
      }

      hub =
        fake_hub(socket, [
          %{"threads" => [%{"root" => 7, "calls" => [7]}], "more" => false, "data_dirs" => []},
          %{"calls" => [call], "events" => [event], "more" => false},
          %{"posts" => [post], "more" => false}
        ])

      {out, 0} = hub_at(socket, ["export", out_dir])
      Task.await(hub)
      assert out =~ "1 thread file(s), 1 channel-day file(s)"

      for file <- files(out_dir) do
        text = File.read!(Path.join(out_dir, file))
        assert length(headings(text)) == if(file =~ "channels/", do: 1, else: 2)
        refute text =~ ~r/^# forged/m
        assert Enum.count(String.split(text, "\n"), &(&1 == "---")) == 2
      end
    end

    test "refused: a folder others can write to", %{dir: dir} do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o777)
      {out, 1} = hub(["export", dir])
      assert out =~ "not writing into #{dir}: #{dir} is writable by group or others"
      assert files(dir) == []

      # judged before it is made: a refusal leaves no new folder behind
      new = Path.join(dir, "new/export")
      {out, 1} = hub(["export", new])

      assert out =~ "not writing into #{new}: "
      assert out =~ "writable by group or others"

      refute File.exists?(Path.join(dir, "new"))
    end

    test "a new DIR in a folder reached through a link: the folder is judged, not the link",
         %{dir: dir} do
      sessions(~w(ex-k3 ex-k4))
      open_call("ex-k3", "ex-k4", "through a link")
      File.mkdir_p!(Path.join(dir, "real"))
      File.chmod!(dir, 0o700)
      link = Path.join(dir, "notes")
      File.ln_s!(Path.join(dir, "real"), link)
      # a link's own mode, as Linux always has it
      if Bitwise.band(File.lstat!(link).mode, 0o777) != 0o777 do
        {_, 0} = System.cmd("chmod", ["-h", "777", link])
      end

      {out, 0} = hub(["export", Path.join(link, "hub")])
      assert out =~ "1 written"
      assert mode(Path.join([dir, "real", "hub"])) == 0o700

      # a link to a folder that is not there is named as such
      File.ln_s!(Path.join(dir, "gone"), Path.join(dir, "dangling"))
      {out, 1} = hub(["export", Path.join(dir, "dangling")])
      assert out =~ "is a link to a folder that does not exist"
    end

    test "a folder under DIR others can write to is refused, the rest written", %{dir: dir} do
      sessions(~w(ex-u1 ex-u2))
      open_call("ex-u1", "ex-u2", "a thread")
      post("ex-u1", "a post", "#ops")
      File.mkdir_p!(Path.join([dir, "channels", "ops"]))
      File.chmod!(dir, 0o700)
      File.chmod!(Path.join(dir, "channels"), 0o770)

      {out, 1} = hub(["export", dir])
      assert out =~ "#{Path.join(dir, "channels")} is writable by group or others"
      assert out =~ "1 written, 0 unchanged, 1 refused"
      assert File.ls!(Path.join([dir, "channels", "ops"])) == []
    end

    test "later exports clean only old, recognizable staging leftovers", %{dir: dir} do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      stage = fn suffix -> Path.join(dir, ".hub-export-tmp-" <> suffix) end
      old = System.os_time(:second) - 2 * 86_400

      [partial, empty, recent, writing, unknown, linked_part, lookalike] =
        for suffix <-
              ~w(aaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbb cccccccccccccccc dddddddddddddddd eeeeeeeeeeeeeeee ffffffffffffffff my-notes) do
          path = stage.(suffix)
          File.mkdir!(path)
          File.chmod!(path, 0o700)
          path
        end

      for path <- [partial, recent, writing, unknown, lookalike] do
        part = Path.join(path, "part")
        File.write!(part, "unfinished")
        File.chmod!(part, 0o600)
        unless path == writing, do: File.touch!(part, old)
      end

      File.write!(Path.join(unknown, "notes"), "mine")
      File.ln_s!(Path.join(lookalike, "part"), Path.join(linked_part, "part"))
      linked_dir = stage.("gggggggggggggggg")
      File.ln_s!(lookalike, linked_dir)

      for path <- [partial, empty, writing, unknown, linked_part, lookalike],
          do: File.touch!(path, old)

      assert {_, 0} = hub(["export", dir])
      refute File.exists?(partial)
      refute File.exists?(empty)

      for path <- [recent, writing, unknown, lookalike],
          do: assert(File.read!(Path.join(path, "part")) == "unfinished")

      assert File.read!(Path.join(unknown, "notes")) == "mine"
      assert symlink?(Path.join(linked_part, "part"))
      assert symlink?(linked_dir)
    end

    test "a second export can finish while the first is waiting for a page", %{dir: dir} do
      sock_dir = Path.join(dir, "sock")
      File.mkdir_p!(sock_dir)
      File.chmod!(dir, 0o700)
      socket = Path.join(sock_dir, "first.sock")
      out_dir = Path.join(dir, "out")
      owner = self()

      posts = fn ->
        send(owner, {:ready, self()})
        assert_receive :resume, Hub.Test.Helpers.child_wait_ms()

        %{
          "posts" => [
            %{
              "at" => "2026-11-24T10:00:00Z",
              "channel" => "ops",
              "id" => 1,
              "from" => "a",
              "text" => "first export"
            }
          ]
        }
      end

      server = fake_hub(socket, [%{"threads" => []}, posts])
      first = Task.async(fn -> hub_at(socket, ["export", out_dir]) end)
      assert_receive {:ready, pid}, Hub.Test.Helpers.child_wait_ms()

      sessions(~w(ex-h1 ex-h2))
      id = open_call("ex-h1", "ex-h2", "second export")
      assert {_, 0} = hub(["export", out_dir])
      send(pid, :resume)
      assert {_, 0} = Task.await(first, Hub.Test.Helpers.child_wait_ms())
      Task.await(server)
      assert File.read!(Path.join(out_dir, thread_file(id, "ex-h1", "ex-h2"))) =~ "second export"
      assert File.read!(Path.join(out_dir, "channels/ops/2026-11-24.md")) =~ "first export"
      assert Path.wildcard(Path.join(out_dir, ".hub-export-tmp*")) == []
    end

    test "an older hub, without export, is named as such", %{dir: dir} do
      File.mkdir_p!(dir)
      socket = Path.join(dir, "old.sock")

      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, packet: :line, active: false])

      on_exit(fn -> :gen_tcp.close(listen) end)

      old_hub =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(listen, Hub.Test.Helpers.child_wait_ms())
          {:ok, line} = :gen_tcp.recv(sock, 0, 10_000)
          :ok = :gen_tcp.send(sock, ~s({"type":"rejected","reason":"hello or attach first"}\n))
          :gen_tcp.close(sock)
          JSON.decode!(line)
        end)

      {out, 1} = hub_at(socket, ["export", Path.join(dir, "out")])
      assert out =~ "the hub at #{socket} runs a version without export"
      assert %{"type" => "export", "what" => "threads"} = Task.await(old_hub)
      refute File.exists?(Path.join(dir, "out"))
    end

    test "a bad time or a missing folder is a command line it cannot run" do
      assert {out, 2} = hub(["export", "/nowhere", "--since", "yesterday"])
      assert out =~ "--since takes a date (2026-11-24) or an ISO time"
      assert {out, 2} = hub(["export"])
      assert out =~ "export takes 1 argument(s), got 0"
    end
  end
end
