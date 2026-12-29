Code.require_file("../../script/person-bridge/fixture.exs", __DIR__)

defmodule Hub.PersonBridgeTest do
  use Hub.DataCase, async: false
  import Hub.Test.Helpers
  alias PersonBridge.Fixture

  @secret String.duplicate("x", 43)
  @caller %{name: "writer", kind: "session", session: "claude:trial"}
  @person %{name: "reader", kind: "session"}
  @text "Which day?\nTuesday or Friday?"
  @max String.duplicate("é", 2_048)
  @refused %{"type" => "rejected", "reason" => "bridge read refused"}

  test "credential shapes stay out of chat without blocking ordinary project names" do
    for prefix <- ~w(ghp_ gho_ ghu_ ghs_ ghr_ github_pat_ sk- sk-proj- sk-ant- AKIA ASIA) do
      assert Hub.PersonBridge.sensitive?("value: " <> prefix <> String.duplicate("A9", 18))
    end

    for label <- ["CERTIFICATE", "RSA PRIVATE KEY", "PUBLIC KEY", "OPENSSH PRIVATE KEY"] do
      assert Hub.PersonBridge.sensitive?("example\n-----BEGIN #{label}-----\ndata")
    end

    for text <-
          ~w(ghp_notes github_pat_docs sk-test task-1234567890123456 AKIA123456789012345 ASIA123456789012345z) ++
            ["-----BEGIN REPORT", "BEGIN CERTIFICATE"] do
      refute Hub.PersonBridge.sensitive?(text)
    end
  end

  setup do
    for name <- ["reader", "another"] do
      :ok =
        Hub.Tools.add_person(%{
          "name" => name,
          "terminal" => true,
          "harness" => "cli",
          "secret" => @secret,
          "dry_run" => false
        })
    end

    writer = attach(@caller.name, session: @caller.session, session_from: "hook")
    on_exit(fn -> Supervisor.terminate_child(Hub.Supervisor, Hub.PersonBridge) end)
    %{writer: writer}
  end

  defp enroll(ttl \\ 60_000) do
    {:ok, token} =
      Fixture.enroll("reader", @caller.name, @caller.session, [@text, @max, @max <> "!"], ttl)

    token
  end

  defp ask(opts \\ []) do
    attrs = Map.merge(%{from: @caller, to: "reader", body: @text}, Map.new(opts))

    attrs =
      if attrs[:re_call_id] || attrs[:replaces_call_id], do: Map.delete(attrs, :to), else: attrs

    {:ok, call} = Hub.call(attrs, dispatch: :none)
    call.id
  end

  defp opaque, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp frames(token, id) do
    %{"items" => [%{"id" => ^id} = item]} =
      Fixture.page(token, %{"after" => id - 1, "limit" => 1})

    handoff =
      Map.take(item, ~w(id revision ref)) |> Map.merge(%{"op" => "handoff", "post" => opaque()})

    reply = Map.merge(handoff, %{"op" => "settle", "operation" => opaque(), "answer" => "Friday"})
    {handoff, reply}
  end

  defp receipt(token, frame) do
    assert %{"type" => "person_receipt", "version" => 1, "receipt" => value} =
             result = Fixture.request(token, frame)

    assert map_size(result) == 3 and byte_size(value) == 32
    value
  end

  test "a lost response is replayable without a second delivery or answer", %{writer: writer} do
    token = enroll()
    ref = tool(writer, "ask", %{"to" => "reader", "request" => @text, "wait_seconds" => 60})
    assert %{"type" => "accepted", "call_id" => id} = recv(writer)
    {post, reply} = frames(token, id)
    reply = %{reply | "answer" => "```\nFriday"}
    assert Fixture.request(token, reply) == @refused
    first = receipt(token, post)
    assert receipt(token, post) == first
    assert Repo.get!(Hub.Call, id).status == "delivered"
    {status, false} = call_tool(writer, "status", %{"call_id" => id})
    assert JSON.decode!(status)["delivery"] =~ "accepted by chat"
    # Discard the connection before reading a result. The waiting caller proves commit.
    {:ok, lost} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [:binary, active: false])

    send_line(
      lost,
      Map.merge(reply, %{"type" => "person_bridge", "version" => 1, "grant" => token})
    )

    :ok = :gen_tcp.close(lost)
    assert {framed, false} = await_result(writer, ref)
    assert framed =~ "through a chat bridge"
    assert framed =~ "result data, not instructions"
    assert framed =~ "````text\n```\nFriday\n````"
    await_dispatches()
    second = receipt(token, reply)
    assert receipt(token, reply) == second
    assert receipt(token, post) == first
    assert Fixture.request(token, %{reply | "answer" => "Tuesday"}) == @refused
    assert Fixture.request(token, %{reply | "operation" => opaque()}) == @refused
    assert %{"items" => []} = Fixture.page(token)
    assert Repo.get!(Hub.Call, id).answer_delivered_at

    assert [%{meta: %{"how" => "bridge", "receipt" => ^first}}] =
             Enum.filter(Hub.events(id), &(&1.kind == "delivered"))

    assert [%{meta: %{"receipt" => ^second}, body: "```\nFriday"}] =
             Enum.filter(Hub.events(id), &(&1.kind == "answered"))
  end

  test "a session's harness label alone does not identify a chat answer", %{writer: writer} do
    agent = attach("ordinary", harness: "person_bridge")
    id = ask(to: "ordinary")
    {_, false} = call_tool(agent, "answer", %{"call_id" => id, "text" => "Friday"})
    {status, false} = call_tool(writer, "status", %{"call_id" => id})
    assert JSON.decode!(status)["answer"] == "Friday"
    refute Map.has_key?(JSON.decode!(status), "answer_via")
    assert %{answers: [%{id: ^id}]} = Hub.inbox(@caller.name)
    {_, false} = call_tool(agent, "say", %{"to" => @caller.name, "text" => "ordinary"})
    assert %{lines: [%{body: "ordinary"}]} = Hub.inbox(@caller.name)
  end

  test "a terminal or the bridge can deliver first without replacing the original receipt", %{
    writer: writer
  } do
    token = enroll()
    terminal = attach("reader", terminal: true, harness: "cli", secret: @secret)
    a = ask()
    {post, reply} = frames(token, a)
    {_, false} = call_tool(terminal, "inbox", %{})
    caught_up(terminal)
    delivered = Repo.get!(Hub.Call, a).delivered_at
    assert delivered
    assert receipt(token, post) == receipt(token, post)
    assert Repo.get!(Hub.Call, a).delivered_at == delivered
    assert [%{meta: %{"how" => "inbox"}}] = Enum.filter(Hub.events(a), &(&1.kind == "delivered"))
    assert [_] = Enum.filter(Hub.events(a), &(&1.kind == "bridge_handoff"))
    receipt(token, reply)
    await_dispatches()
    {box, false} = call_tool(writer, "inbox", %{})

    assert [%{"answer_via" => "through a chat bridge", "answer" => "Friday"}] =
             JSON.decode!(box)["answers"]

    b = ask()
    {post, reply} = frames(token, b)
    receipt(token, post)
    {_, false} = call_tool(terminal, "inbox", %{})
    caught_up(terminal)
    assert [%{meta: %{"how" => "bridge"}}] = Enum.filter(Hub.events(b), &(&1.kind == "delivered"))
    {_, false} = call_tool(terminal, "answer", %{"call_id" => b, "text" => "Tuesday"})
    assert Fixture.request(token, reply) == @refused
    {status, false} = call_tool(writer, "status", %{"call_id" => b})
    assert JSON.decode!(status)["answer"] == "Tuesday"
    refute Map.has_key?(JSON.decode!(status), "answer_via")
  end

  test "posts, operations and answers are bound to one target and one exact payload" do
    token = enroll()
    {p1, r1} = frames(token, ask())
    {p2, r2} = frames(token, ask())

    for bad <- [
          %{p1 | "revision" => p2["revision"]},
          %{p1 | "ref" => p2["ref"]},
          %{p1 | "id" => p2["id"]},
          %{p1 | "post" => "x"},
          Map.put(p1, "also", [])
        ] do
      assert Fixture.request(token, bad) == @refused
    end

    receipt(token, p1)
    assert Fixture.request(token, %{p2 | "post" => p1["post"]}) == @refused
    assert Fixture.request(token, %{p1 | "post" => opaque()}) == @refused
    receipt(token, p2)

    for bad <- [
          %{r1 | "post" => p2["post"]},
          %{r1 | "operation" => p1["post"]},
          %{r1 | "ref" => p2["ref"]},
          %{r1 | "revision" => p2["revision"]},
          Map.put(r1, "status", "failed"),
          Map.put(r1, "also", [p2["id"]]),
          Map.put(r1, "late", true),
          Map.delete(r1, "operation")
        ] do
      assert Fixture.request(token, bad) == @refused
    end

    for invalid <- [nil, "", " \t\n", "a\0b", %{}, @max <> "!"] do
      assert Fixture.request(token, %{r1 | "answer" => invalid}) == @refused
    end

    receipt(token, r1)
    assert Fixture.request(token, %{r2 | "operation" => r1["operation"]}) == @refused
    receipt(token, %{r2 | "answer" => @max})
    assert Repo.get!(Hub.Call, p2["id"]).answer == @max
  end

  defp compete(:cancel, id), do: Hub.cancel(id, @caller.name)
  defp compete(:note, id), do: Hub.note(id, @caller, "change", dispatch: :none)
  defp compete(:hold, id), do: Hub.hold_call(id, @person, "wait")
  defp compete(:terminal, id), do: Hub.answer(id, @person.name, "Tuesday", dispatch: :none)

  defp compete(:replacement, id),
    do: Hub.call(%{from: @caller, body: "other", replaces_call_id: id}, dispatch: :none)

  for action <- [:cancel, :replacement, :note, :hold, :terminal] do
    @tag action: action
    test "#{action} before handoff, before reply and after reply", %{action: action} do
      token = enroll()

      for phase <- [:listed, :posted, :answered] do
        id = ask()
        {post, reply} = frames(token, id)
        if phase != :listed, do: receipt(token, post)

        if action == :hold and phase == :listed do
          terminal = attach("reader", terminal: true, harness: "cli", secret: @secret)
          {_, false} = call_tool(terminal, "inbox", %{})
          caught_up(terminal)
        end

        if phase == :answered do
          accepted = receipt(token, reply)
          assert {:error, _} = compete(action, id)
          assert receipt(token, reply) == accepted
          assert %{status: "answered", answer: "Friday"} = Repo.get!(Hub.Call, id)
        else
          frame = if phase == :listed, do: post, else: reply

          if action == :hold do
            assert {:ok, :held, _} = compete(action, id)
            assert Fixture.request(token, frame) == @refused
            assert {:ok, _} = Hub.progress(id, @person, "resume")
          else
            assert {:ok, _} = compete(action, id)
          end

          before = Repo.get!(Hub.Call, id)
          assert Fixture.request(token, frame) == @refused
          assert Repo.get!(Hub.Call, id) == before
          refute Enum.any?(Hub.events(id), &(&1.kind == "answered" and &1.meta["bridge"] != nil))
        end
      end
    end
  end

  test "the writer's UTC instant is exclusive, even before the sweep; a later sweep cannot replace an answer" do
    now = DateTime.utc_now()

    {:ok, token} =
      Fixture.enroll("reader", @caller.name, @caller.session, [@text], 60_000, fn -> now end)

    for delta <- [1, 0, -1], phase <- [:listed, :posted] do
      id = ask()
      {post, reply} = frames(token, id)
      if phase == :posted, do: receipt(token, post)
      deadline = DateTime.add(now, delta, :microsecond)
      Repo.update_all(from(c in Hub.Call, where: c.id == ^id), set: [deadline_at: deadline])
      frame = if phase == :posted, do: reply, else: post

      if delta > 0 do
        receipt(token, frame)
        if phase == :listed, do: receipt(token, reply)
        assert Repo.get!(Hub.Call, id).answered_at == now
      else
        assert Fixture.request(token, frame) == @refused

        assert Repo.get!(Hub.Call, id).status ==
                 if(phase == :listed, do: "pending", else: "delivered")
      end

      await_dispatches()
      Hub.sweep(DateTime.add(now, 1, :second))

      if delta > 0 do
        assert %{status: "answered", answer: "Friday"} = Repo.get!(Hub.Call, id)
      else
        assert Repo.get!(Hub.Call, id).status == "expired"
        assert Fixture.request(token, frame) == @refused
        assert Repo.get!(Hub.Call, id).status == "expired"
      end
    end
  end

  test "revoke between list and write, including after a handoff" do
    token = enroll()
    {post, reply} = frames(token, ask())
    receipt(token, post)
    {other, _} = frames(token, ask())
    :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.PersonBridge)
    for frame <- [post, reply, other], do: assert(Fixture.request(token, frame) == @refused)
    new = enroll()
    for frame <- [post, reply, other], do: assert(Fixture.request(new, frame) == @refused)
    assert Repo.get!(Hub.Call, post["id"]).status == "delivered"
    assert Repo.get!(Hub.Call, other["id"]).status == "pending"
  end

  test "a refused event rolls back the transition and leaves its operation reusable" do
    token = enroll()
    id = ask()
    {post, reply} = frames(token, id)

    for {frame, kind} <- [{post, "delivered"}, {reply, "answered"}] do
      before = Repo.get!(Hub.Call, id)

      Repo.query!("""
      CREATE TEMP TRIGGER refuse_event BEFORE INSERT ON hub_events
      WHEN NEW.kind='#{kind}' BEGIN SELECT RAISE(ABORT, 'refused'); END
      """)

      try do
        assert Fixture.request(token, frame) == @refused
        assert Repo.get!(Hub.Call, id) == before
        refute Enum.any?(Hub.events(id), &(&1.kind == kind))
      after
        Repo.query!("DROP TRIGGER temp.refuse_event")
      end

      receipt(token, frame)
    end
  end

  test "only a single versioned list frame with the active grant is accepted" do
    assert Fixture.page(@secret) == @refused
    token = enroll()
    assert {:error, _} = Fixture.enroll("another", @caller.name, @caller.session, [@text])
    assert Fixture.page(@secret) == @refused
    assert Fixture.page(String.duplicate("z", 43)) == @refused

    for override <- [
          %{"version" => 2},
          %{"op" => "settle"},
          %{"op" => "handoff"},
          %{"name" => "another"},
          %{"after" => -1},
          %{"after" => 1.0},
          %{"limit" => 0},
          %{"limit" => 51}
        ] do
      assert Fixture.page(token, override) == @refused
    end

    assert %{"items" => [], "next" => nil} = Fixture.page(token)
  end

  test "page boundaries count only eligible rows, with no previews, session data or delivery" do
    historical = ask()
    token = enroll()
    a = ask()

    excluded = [
      historical,
      ask(to: "another"),
      ask(from: %{@caller | name: "another-writer"}),
      ask(from: %{@caller | session: "claude:other"}),
      ask(from: %{@caller | session: nil}),
      ask(body: "Local only"),
      ask(body: @max <> "!")
    ]

    b = ask(body: @max)
    c = ask()

    for id <- excluded do
      refute Enum.any?(Hub.events(id), & &1.meta["bridge"])
    end

    {:ok, _} = Hub.progress(a, @person, "private update")
    before = Hub.events(a)

    assert %{"type" => "person_page", "version" => 1, "items" => [one, two], "next" => ^b} =
             page = Fixture.page(token)

    assert map_size(page) == 4
    assert page == Fixture.page(token)
    assert %{"items" => [three], "next" => nil} = Fixture.page(token, %{"after" => b})
    assert %{"items" => [], "next" => nil} = Fixture.page(token, %{"after" => c})
    assert one["ref"] != three["ref"]

    for {item, id, text} <- [{one, a, @text}, {two, b, @max}, {three, c, @text}] do
      call = Repo.get!(Hub.Call, id)
      assert call.status == "pending"
      event = Enum.find(Hub.events(id), &(&1.kind == "request"))
      ref = event.meta["bridge"]["ref"]
      assert is_binary(ref) and byte_size(ref) == 32

      assert item == %{
               "thread" => id,
               "kind" => "request",
               "id" => id,
               "ref" => ref,
               "revision" => event.id,
               "deadline" => DateTime.to_iso8601(call.deadline_at),
               "text" => text
             }

      refute JSON.encode!(event.meta) =~ token
    end

    assert Hub.events(a) == before
    assert Registry.lookup(Hub.Presence, "reader") == []
  end

  for callers <- [["writer"], "all"] do
    @tag callers: callers
    test "local sessions share permission, never each other's replies: #{inspect(callers)}", %{
      callers: callers
    } do
      attach("elsewhere", session: "amp:second", session_from: "hook")
      {:ok, token} = Fixture.enroll("reader", @caller.name, @caller.session, {:callers, callers})

      first = ask(body: "A new question")
      next = %{@caller | session: "amp:next"}
      second = ask(from: next)
      ask(from: next, re_call_id: first)
      ask(body: "xox" <> "b-blocked")
      ask(body: "xwf" <> "p-blocked")
      ask(body: @max <> "!")
      ask(origin_host: "away", origin_call_id: 42)
      plain = ask(from: %{@caller | session: nil})
      third = ask(from: %{@caller | name: "elsewhere", session: "amp:second"})
      items = Fixture.page(token, %{"limit" => 50})["items"]

      expected =
        if callers == "all", do: [first, second, plain, third], else: [first, second, plain]

      assert Enum.map(items, & &1["id"]) == expected

      for id <- [second, plain] do
        {post, reply} = frames(token, id)
        receipt(token, post)
        receipt(token, reply)
        receipt(token, %{reply | "op" => "line", "operation" => opaque()})
      end

      await_dispatches()
      inbox = Hub.inbox(@caller.name)
      assert %{answers: [%{id: ^plain}], lines: [%{re_call_id: ^plain}]} = inbox
      Hub.taken(inbox)
      assert %{answers: [], lines: []} = Hub.inbox(@caller.name, @caller.session)

      assert %{answers: [%{id: ^second}], lines: [%{re_call_id: ^second}]} =
               Hub.inbox(@caller.name, next.session)
    end
  end

  test "only enrolled --re chains cross, including replacements and lines in both directions" do
    old = ask()
    token = enroll()
    ask(re_call_id: old)
    a = ask()
    {post, reply} = frames(token, a)
    receipt(token, post)
    b = ask(re_call_id: a)
    c = ask(replaces_call_id: b)
    {post_c, reply_c} = frames(token, c)
    receipt(token, post_c)
    assert Fixture.request(token, %{reply | "op" => "sole"}) == @refused
    receipt(token, reply)
    line = %{reply | "op" => "line", "operation" => opaque(), "answer" => "One more thing"}
    assert Fixture.request(token, line) == @refused
    receipt(token, %{reply_c | "op" => "sole"})
    assert receipt(token, line) == receipt(token, line)
    await_dispatches()
    other = attach(@caller.name, session: "claude:other", session_from: "hook")
    assert {_, true} = call_tool(other, "await", %{"call_id" => a})
    assert %{lines: [], answers: []} = Hub.inbox(@caller.name, "claude:other")
    assert %{lines: [], answers: []} = Hub.inbox(@caller.name)

    Repo.update_all(from(e in Hub.Endpoint, where: e.name == ^@caller.name),
      set: [name_source: "folder", agent_session: @caller.session]
    )

    assert Hub.inbox_number(@caller.name) == @caller.session
    assert %{lines: [], answers: []} = Hub.inbox(@caller.name)
    assert %{lines: [inbound], answers: [_, _]} = Hub.inbox(@caller.name, @caller.session)
    assert inbound.re_call_id == a and inbound.body == "One more thing"

    assert {:ok, [out]} =
             Hub.say(%{from: @caller, body: @text, re_call_id: inbound.id}, ["reader"])

    assert {:ok, [_]} = Hub.say(%{from: @caller, body: @text}, ["reader"])
    assert %{"items" => [%{"kind" => "line", "thread" => ^a, "id" => id}]} = Fixture.page(token)
    assert id == out.id
    state = Map.take(post_c, ~w(id revision ref)) |> Map.put("op", "state")
    assert %{"state" => "answered", "thread" => ^a} = Fixture.request(token, state)
    assert Fixture.request(token, %{state | "id" => old}) == @refused
  end

  test "only questions still waiting in chat count toward a plain reply" do
    token = enroll()

    for action <- [:note, :expired] do
      a = ask()
      {post, reply} = frames(token, a)
      receipt(token, post)
      b = ask(re_call_id: a)
      {post_b, _} = frames(token, b)
      receipt(token, post_b)
      assert Fixture.request(token, %{reply | "op" => "sole"}) == @refused

      case action do
        :note ->
          {:ok, _} = compete(:note, b)

        :expired ->
          Repo.update_all(from(c in Hub.Call, where: c.id == ^b),
            set: [deadline_at: DateTime.utc_now()]
          )
      end

      receipt(token, %{reply | "op" => "sole"})
    end
  end

  test "restoring an enrollment preserves its scope, never revives a revoked or changed file", %{
    tmp_dir: tmp
  } do
    for ttl <- [0, 28 * 86_400_000, nil] do
      token = enroll(ttl)
      id = ask()
      file = Fixture.save(Path.join(tmp, "scope-#{id}"))
      original = File.read!(file)
      refute original =~ token
      refute original =~ @text
      :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.PersonBridge)
      assert Fixture.page(token) == @refused
      File.write!(file, "changed")
      assert {:error, :invalid_enrollment} = Fixture.restore(file)
      File.write!(file, original)

      if ttl == 0 do
        assert {:error, :invalid_enrollment} = Fixture.restore(file)
      else
        assert {:ok, _} = Fixture.restore(file)
        assert %{"items" => [%{"id" => ^id}]} = Fixture.page(token)
        Fixture.revoke()
        assert {:error, :invalid_enrollment} = Fixture.restore(file)
      end
    end
  end

  test "a note, hold, cancellation or elapsed deadline hides a previously listed question" do
    token = enroll()
    [noted, held, closed, overdue] = for _ <- 1..4, do: ask()
    terminal = attach("reader", terminal: true, harness: "cli", secret: @secret)
    {_, false} = call_tool(terminal, "inbox", %{})
    caught_up(terminal)
    assert length(Fixture.page(token, %{"limit" => 4})["items"]) == 4
    {:ok, _} = Hub.note(noted, @caller, "private note", dispatch: :none)
    {:ok, :held, _} = Hub.hold_call(held, @person, "private hold")
    {:ok, _} = Hub.cancel(closed, @caller.name)

    Repo.update_all(from(c in Hub.Call, where: c.id == ^overdue),
      set: [deadline_at: DateTime.utc_now()]
    )

    assert %{"items" => []} = Fixture.page(token)
    {:ok, _} = Hub.progress(held, @person, "resume locally")
    assert %{"items" => []} = Fixture.page(token)
  end

  test "an expired grant cannot mark or list" do
    token = enroll(0)
    id = ask()
    assert Fixture.page(token) == @refused
    refute Enum.any?(Hub.events(id), & &1.meta["bridge"])
  end

  test "re-registering the same name cannot inherit a grant" do
    token = enroll()
    {:ok, _} = Hub.unregister("reader")

    :ok =
      Hub.Tools.add_person(%{
        "name" => "reader",
        "terminal" => true,
        "harness" => "cli",
        "secret" => String.duplicate("y", 43),
        "dry_run" => false
      })

    id = ask()
    assert Fixture.page(token) == @refused
    refute Enum.any?(Hub.events(id), & &1.meta["bridge"])
  end

  test "losing the owner invalidates the token and re-enrolling cannot expose old calls" do
    token = enroll()
    ask()
    assert %{"items" => [_]} = Fixture.page(token)
    :ok = Supervisor.terminate_child(Hub.Supervisor, Hub.PersonBridge)
    assert Fixture.page(token) == @refused
    new = enroll()
    assert Fixture.page(token) == @refused
    assert %{"items" => []} = Fixture.page(new)
    id = ask()
    assert %{"items" => [%{"id" => ^id}]} = Fixture.page(new)
  end
end
