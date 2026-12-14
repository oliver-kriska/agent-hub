defmodule Hub.HeldEndsWaitTest do
  # A caller learns of a hold while it waits in `ask`:
  # - an `ask` whose client asks `ends_on: ["held"]` (the MCP server) ends at the hold of its
  #   call, with the hold's frame and what to do with the still open call; told once, so a
  #   push listener of the same name beside it is not told too;
  # - the shell's `ask --wait` (`hears: ["held"]`) prints one line and waits on;
  # - a wait that ends empty on a held call says so.
  # not async: real processes, the hub's socket and Presence
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query
  alias Hub.{Call, Event}

  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  @question "approve the release of 1.4?"
  @kinds ~w(request answer cancelled note undelivered line held not_running)

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp events(id, kind),
    do: Hub.repo().all(from e in Event, where: e.call_id == ^id and e.kind == ^kind)

  # the hold's notice is offered off the callee's connection: wait for that offer to end
  defp settled, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  defp quiet(sock) do
    settled()
    assert {:error, :timeout} = recv(sock, 300)
  end

  # an `ask` as the MCP server sends it when it waits: `ack`, `hold`, and `ends_on` when given
  defp ask_waiting(sock, to, ref, extra) do
    send_line(
      sock,
      Map.merge(
        %{
          "type" => "tool",
          "ref" => ref,
          "name" => "ask",
          "args" => %{"to" => to, "request" => "release 1.4", "wait_seconds" => 30},
          "ack" => true,
          "hold" => true
        },
        extra
      )
    )

    %{"type" => "accepted", "ref" => ^ref, "call_id" => id} = recv(sock)
    id
  end

  # the callee takes the request from its inbox and holds it
  defp take_and_hold(bob, id) do
    {_, false} = call_tool(bob, "inbox", %{})
    eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)
    {_, false} = call_tool(bob, "hold", %{"call_id" => id, "text" => @question})
  end

  test "an ask that ends at a hold: the frame, the call still open, told once" do
    me = attach("e-me")
    push = attach("e-me", push: true, push_kinds: @kinds)
    bob = attach("e-bob")
    id = ask_waiting(me, "e-bob", "w1", %{"ends_on" => ["held"]})
    take_and_hold(bob, id)

    assert %{"type" => "tool_result", "ref" => "w1", "is_error" => false} = r = recv(me)
    assert r["status"] == "delivered"
    assert r["held"] == true
    text = r["text"]
    assert text =~ ~r/^Your call #{id} to e-bob is held for its user's decision\. Hub-stamped: /
    assert text =~ "```text\n#{@question}\n```\n"

    assert text =~
             "This wait ended at the hold; call #{id} is still open, and its answer can still " <>
               "come at any moment, as an event or in `inbox`. To wait on, call `inbox` with " <>
               "wait_seconds (it returns at the answer or at anything else new). Do not ask " <>
               "again: a new call goes to the same session, which waits for the same person."

    # not an error, nothing changed: the call is open and held
    assert %Call{status: "delivered", held_at: %DateTime{}} = Hub.repo().get!(Call, id)

    # taken at the client's ack, once; the push listener of the same name is not told
    send_line(me, %{"type" => "ack", "ref" => "w1"})
    eventually(fn -> length(events(id, "held_shown")) == 1 end)
    quiet(push)
    refute Map.has_key?(JSON.decode!(elem(call_tool(me, "inbox", %{}), 0)), "held")

    # the answer comes as usual: to the push listener now, the ask having ended
    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})
    assert %{"meta" => %{"kind" => "answer"}} = await_event(push)
    assert length(events(id, "held_shown")) == 1
  end

  test "waiting on after the hold: a second wait does not return for it, only at the answer" do
    me = attach("s-me")
    bob = attach("s-bob")
    id = ask_waiting(me, "s-bob", "w1", %{"ends_on" => ["held"]})
    take_and_hold(bob, id)
    assert %{"type" => "tool_result", "ref" => "w1", "held" => true} = recv(me)
    send_line(me, %{"type" => "ack", "ref" => "w1"})
    eventually(fn -> events(id, "held_shown") != [] end)

    ref = tool(me, "inbox", %{"wait_seconds" => 30})
    settled()
    assert {:error, :timeout} = recv(me, 500)

    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})
    {text, false} = await_result(me, ref)
    assert [%{"call_id" => ^id}] = JSON.decode!(text)["answers"]
    refute Map.has_key?(JSON.decode!(text), "held")
  end

  test "an ask without ends_on (an older client) waits on; the push listener is told" do
    me = attach("o-me")
    push = attach("o-me", push: true, push_kinds: @kinds)
    bob = attach("o-bob")
    id = ask_waiting(me, "o-bob", "w1", %{})
    take_and_hold(bob, id)

    assert %{"meta" => %{"kind" => "held"}} = await_event(push)
    settled()
    assert {:error, :timeout} = recv(me, 300)

    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})
    assert %{"type" => "tool_result", "ref" => "w1", "status" => "answered"} = recv(me)
  end

  test "an ask to several leaves ends_on unread: its wait goes on at a hold" do
    me = attach("m-me")
    bob = attach("m-bob")
    carl = attach("m-carl")

    send_line(me, %{
      "type" => "tool",
      "ref" => "w1",
      "name" => "ask",
      "args" => %{"to" => ["m-bob", "m-carl"], "request" => "q", "wait_seconds" => 30},
      "ack" => true,
      "hold" => true,
      "ends_on" => ["held"]
    })

    %{"type" => "accepted", "call_ids" => [id, _]} = recv(me)
    take_and_hold(bob, id)
    settled()
    assert {:error, :timeout} = recv(me, 300)
    _ = carl

    eventually(fn ->
      match?([%{"call_id" => ^id}], JSON.decode!(elem(call_tool(me, "inbox", %{}), 0))["held"])
    end)
  end

  test "a wait that ends empty on a held call says it is held" do
    me = attach("t-me")
    bob = attach("t-bob")

    send_line(me, %{
      "type" => "tool",
      "ref" => "w1",
      "name" => "ask",
      "args" => %{"to" => "t-bob", "request" => "q", "wait_seconds" => 6}
    })

    %{"type" => "accepted", "call_id" => id} = recv(me)
    take_and_hold(bob, id)
    {text, false} = await_result(me, "w1", 15_000)

    assert text =~
             "no answer to call #{id} yet (status delivered, listed in an inbox; held by its " <>
               "callee for its user's decision, `status #{id}` shows the question). It is still open"

    refute text =~ @question
  end

  test "the client: `ask --wait` prints the hold once on stderr, waits on, exits as before" do
    bob = attach("c-bob")

    err =
      Path.join(
        System.tmp_dir!(),
        "held-ends-wait-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm(err) end)

    args =
      [@client, "--socket", Hub.Socket.socket_path(), "--as", "c-asker"] ++
        ["ask", "c-bob", "release 1.4", "--wait", "60"]

    task =
      Task.async(fn ->
        System.cmd("sh", ["-c", ~s(exec elixir "$@" 2>"$ERR"), "sh" | args],
          env: [{"ERR", err}, {"HUB_LISTEN", nil}, {"HUB_NAME", nil}]
        )
      end)

    await_child(fn -> Hub.repo().exists?(from c in Call, where: c.from_name == "c-asker") end)
    id = Hub.repo().one!(from c in Call, where: c.from_name == "c-asker", select: c.id)
    take_and_hold(bob, id)
    eventually(fn -> events(id, "held_shown") != [] end, 300)
    {_, false} = call_tool(bob, "answer", %{"call_id" => id, "text" => "done"})

    assert {out, 0} = Task.await(task, child_wait_ms())
    assert out =~ "done"
    refute out =~ "is held"

    line =
      "hub: call #{id} to c-bob is held for its user's decision; still waiting for its answer " <>
        "(`hub --as c-asker status #{id}` shows the question)"

    stderr = File.read!(err)
    assert length(String.split(stderr, line)) == 2
    refute stderr =~ @question

    # the command the line names works for the name that asked (a plain `hub status` would run
    # as whatever name this shell has, and say "no call N of yours")
    {status, 0} =
      System.cmd(
        "elixir",
        [@client, "--socket", Hub.Socket.socket_path(), "--as", "c-asker", "status", "#{id}"],
        env: [{"HUB_LISTEN", nil}, {"HUB_NAME", nil}],
        stderr_to_stdout: true
      )

    assert status =~ ~s("call_id":#{id})
  end

  # `Hub.Presence.offer/3` counts what took an event. An `ask` to several that confirms holds
  # an answer unmarked until its result is shown (`takers/4` gives `:held`): taken, so counted,
  # never an ArgumentError that a caller's rescue would turn into a take-back at every sweep.
  test "offer/3 counts an event a waiting ask to several holds as taken" do
    me = attach("p-me")
    bob = attach("p-bob")
    _carl = attach("p-carl")

    send_line(me, %{
      "type" => "tool",
      "ref" => "w1",
      "name" => "ask",
      "args" => %{"to" => ["p-bob", "p-carl"], "request" => "q", "wait_seconds" => 30},
      "ack" => true,
      "hold" => true
    })

    %{"type" => "accepted", "call_ids" => [id, _]} = recv(me)
    {_, false} = call_tool(bob, "inbox", %{})
    eventually(fn -> Hub.repo().get!(Call, id).status == "delivered" end)

    # answered in the row only: no event, no mark, no offer of its own (the sweep is off in tests)
    {1, _} =
      Hub.repo().update_all(from(c in Call, where: c.id == ^id),
        set: [status: "answered", answer: "done", answered_at: DateTime.utc_now()]
      )

    event = Hub.Adapter.Session.answer_event(Hub.repo().get!(Call, id))
    assert Hub.Presence.offer("p-me", event) == 1
    assert %{"type" => "answer", "ref" => "w1", "call_id" => ^id} = recv(me)
    # taken the `:held` way: the wait holds it unmarked until its result's ack
    assert [{_, nil}] = Registry.lookup(Hub.HeldAnswers, id)

    assert Hub.Presence.taken([]) == 0
    assert Hub.Presence.taken([%{}, %{}]) == 2
    assert Hub.Presence.taken(:held) == 1
    assert Hub.Presence.taken(:handed_back) == 0
  end
end
