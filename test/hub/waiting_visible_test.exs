defmodule Hub.WaitingVisibleTest do
  # What waits for a name and is not shown to it yet, visible without changing delivery: the
  # incident of 2026-11-23, answers that sat for 70 minutes for a session online with nothing
  # listening, and neither side told. `agents` counts them (`waiting`), `ask` says when the
  # callee is offline or not listening, `status` says what has not reached its side since when.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp who(name), do: %{name: name, kind: "session"}

  defp ask(from, to) do
    {:ok, call} = Hub.call(%{from: who(from), to: to, body: "q"}, dispatch: :none)
    call
  end

  defp entry(name), do: Enum.find(Hub.directory(), &(&1.name == name))

  # what `inbox` would show `name`, taken as an `inbox` reply takes it
  defp look(name), do: name |> Hub.inbox() |> Hub.taken()

  defp status(sock, id) do
    {text, false} = call_tool(sock, "status", %{"call_id" => id})
    JSON.decode!(text)
  end

  test "waiting: requests not delivered, answers not handed back, notes and cancels not shown" do
    attach("wv-callee")
    attach("wv-caller")

    c1 = ask("wv-caller", "wv-callee")
    c2 = ask("wv-caller", "wv-callee")
    # a note on a request not delivered yet comes with it: not counted twice
    {:ok, _} = Hub.note(c1.id, who("wv-caller"), "before it is seen")
    assert Hub.waiting()["wv-callee"] == 2
    assert entry("wv-callee").waiting == 2
    assert entry("wv-callee").waiting_since == c1.inserted_at

    # shown: nothing waits, and the field is left out
    look("wv-callee")
    assert Hub.waiting()["wv-callee"] == nil
    refute Map.has_key?(entry("wv-callee"), :waiting)
    refute Map.has_key?(entry("wv-callee"), :waiting_since)

    # notes on a request it has: one each; an answer to the caller: one for the caller
    {:ok, first} = Hub.note(c1.id, who("wv-caller"), "also this")
    {:ok, _} = Hub.note(c1.id, who("wv-caller"), "and this")
    assert Hub.waiting()["wv-callee"] == 2
    assert entry("wv-callee").waiting_since == first.inserted_at

    # a hold tells the caller once (`held`), a notice about its own call: not counted
    {:ok, :held, _} = Hub.hold_call(c2.id, who("wv-callee"), "which branch?")
    assert Hub.waiting()["wv-caller"] == nil

    {:ok, answer} = Hub.answer(c2.id, "wv-callee", "done")
    assert Hub.waiting()["wv-caller"] == 1
    assert entry("wv-caller").waiting_since == answer.answered_at

    # withdrawn after delivery: the cancel counts once, the two notes on it no longer
    {:ok, cancel} = Hub.cancel(c1.id, "wv-caller")
    assert Hub.waiting()["wv-callee"] == 1
    assert entry("wv-callee").waiting_since == cancel.answered_at

    # a line owes nothing: not counted
    {:ok, _} = Hub.say(%{from: who("wv-caller"), body: "fyi"}, ["wv-callee"])
    assert Hub.waiting()["wv-callee"] == 1

    look("wv-callee")
    assert Hub.waiting()["wv-callee"] == nil
    # the caller withdrew c1 itself: that outcome is its own, and does not wait for it
    assert Hub.waiting()["wv-caller"] == 1
    look("wv-caller")
    assert Hub.waiting()["wv-caller"] == nil
  end

  test "only sessions carry it, and a peer gets no counts" do
    attach("wv-peer-seen")
    ask("wv-x", "wv-peer-seen")
    assert entry("wv-peer-seen").waiting == 1

    # a thread the hub runs turns for: its pending requests are the hub's queue, not unseen
    {:ok, _} =
      Hub.register(%{
        name: "wv-thread",
        kind: "amp_thread",
        address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f3",
        cwd: System.tmp_dir!()
      })

    ask("wv-x", "wv-thread")
    assert Hub.waiting()["wv-thread"] == 1
    refute Map.has_key?(entry("wv-thread"), :waiting)

    {uid, 0} = System.cmd("id", ["-u"])
    me = %{"principal" => %{"transport" => "unix", "uid" => String.to_integer(String.trim(uid))}}

    assert {:ok, %{"endpoints" => list}} =
             Hub.Peers.handle_action("agent_hub", %{"op" => "directory"}, me)

    e = Enum.find(list, &(&1.name == "wv-peer-seen"))
    assert e && not Map.has_key?(e, :waiting)
    refute Map.has_key?(e, :waiting_since)

    # what a peer is built from has none: the counts are not even taken for it
    e = Enum.find(Hub.directory(local_only: true), &(&1.name == "wv-peer-seen"))
    assert e && not Map.has_key?(e, :waiting)
  end

  test "ask says when the callee is offline, and when it is online with nothing listening" do
    asker = attach("wv-asker")
    {:ok, _} = Hub.register(%{name: "wv-away", kind: "session"})
    _deaf = attach("wv-deaf")
    _push = attach("wv-push", push: true)

    warning = fn to ->
      ref = tool(asker, "ask", %{"to" => to, "request" => "ping"})
      result = await_full(asker, ref)
      [_, id] = Regex.run(~r/call (\d+)/, result["text"])
      {id, result}
    end

    {_id, %{"warning" => w, "callee" => %{"state" => "offline"}}} = warning.("wv-away")

    assert w ==
             "wv-away has no connection to the hub now: this waits in its inbox until it connects and looks."

    {_id, %{"warning" => w, "callee" => %{"state" => "no_listener"}}} = warning.("wv-deaf")

    assert w =~
             ~r/\AThis hub has seen no listener of wv-deaf \(since it started at \d\d:\d\d UTC\): it sees this at its next `inbox` read, or at its turn's end if its hub hooks listen\.\z/

    {_, %{"warning" => w, "callee" => %{"state" => "push"}}} = warning.("wv-push")
    assert w == "wv-push takes requests by push: this goes to it now."
  end

  test "status says what has not reached its side, and since when" do
    callee = attach("wv-s-callee")
    caller = attach("wv-s-caller")
    c = ask("wv-s-caller", "wv-s-callee")

    s = status(caller, c.id)
    assert s["next_move"] == "hub to deliver the request"
    assert s["waiting"] =~ ~r/\Athe request is not delivered to wv-s-callee yet \(sent /
    assert {:ok, _, _} = DateTime.from_iso8601(s["waiting_since"])

    # delivered, not answered: nothing waits
    look("wv-s-callee")
    s = status(caller, c.id)
    assert s["next_move"] == "callee to answer the request"
    refute Map.has_key?(s, "waiting")

    {:ok, _} = Hub.answer(c.id, "wv-s-callee", "here")
    s = status(callee, c.id)
    assert s["next_move"] == "hub to hand the outcome to the caller"
    assert s["waiting"] =~ ~r/\Athe answer is not handed back to wv-s-caller yet \(since /

    look("wv-s-caller")
    s = status(caller, c.id)
    assert s["next_move"] == "no reply owed"
    refute Map.has_key?(s, "waiting")

    # an outcome other than an answer is named; the caller's own withdrawal never waits
    c2 = ask("wv-s-caller", "wv-s-callee")

    {:ok, _} =
      Hub.close_call(Hub.repo(), c2.id, %{
        text: "past its deadline",
        from: "hub",
        status: "expired"
      })

    assert status(caller, c2.id)["waiting"] =~
             "the outcome (expired) is not handed back to wv-s-caller"

    c3 = ask("wv-s-caller", "wv-s-callee")
    {:ok, _} = Hub.cancel(c3.id, "wv-s-caller")
    refute Map.has_key?(status(caller, c3.id), "waiting")

    # a request to a thread the hub runs is its queue, not one a session has not looked at
    {:ok, _} =
      Hub.register(%{
        name: "wv-s-thread",
        kind: "amp_thread",
        address: "T-01a1a1a1-0000-7000-8000-a1a1a1a1a1f4",
        cwd: System.tmp_dir!()
      })

    c4 = ask("wv-s-caller", "wv-s-thread")
    refute Map.has_key?(status(caller, c4.id), "waiting")
  end

  defp await_full(sock, ref) do
    case recv(sock) do
      %{"type" => "tool_result", "ref" => ^ref} = r -> r
      {:error, reason} -> flunk("no tool result for #{ref}: #{inspect(reason)}")
      _ -> await_full(sock, ref)
    end
  end
end
