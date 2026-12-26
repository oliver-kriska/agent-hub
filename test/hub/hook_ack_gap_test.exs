defmodule Hub.HookAckGapTest do
  # A listener that confirms what it showed (`"ack": true` on its wait, then an `ack` line
  # with the reply's ref, as `hub wait-hook` does): what the hub wrote to it is marked only at
  # the ack. One that dies before printing (its connection closes) took nothing, and the next
  # listener of the name gets it. A wait without `ack` is as before: taken at the write.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  import Ecto.Query

  setup do
    on_exit(&stop_connections/0)
    # the listener's name exists before it is asked
    :gen_tcp.close(attach("ack-w"))
    :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  # what `hub wait-hook` sends: a wait from now, something new only, confirming
  defp wait(sock, s, ack \\ true) do
    ref = "w#{System.unique_integer([:positive])}"
    args = %{"wait_seconds" => s, "since" => now(), "new_only" => true}

    msg = %{"type" => "tool", "ref" => ref, "name" => "inbox", "args" => args, "ack" => ack}
    send_line(sock, Map.reject(msg, fn {_, v} -> is_nil(v) end))

    {text, false} = await_result(sock, ref, 15_000)
    {text, ref}
  end

  # a listener that took a batch and died before printing: its connection closes
  defp take_and_die(sock) do
    {text, _ref} = wait(sock, 5)
    :gen_tcp.close(sock)
    text
  end

  defp next_wait(name), do: name |> attach() |> wait(2) |> elem(0)

  # how many of the name's connections hold a wait; and that a closed one is gone
  defp waits(name) do
    Registry.lookup(Hub.Presence, name)
    |> Enum.count(fn {conn, _} ->
      try do
        map_size(:sys.get_state(conn).waits) == 1
      catch
        :exit, _ -> false
      end
    end)
  end

  defp gone(name), do: eventually(fn -> Registry.lookup(Hub.Presence, name) == [] end)

  defp id(sent),
    do: sent |> then(&Regex.run(~r/call (\d+)/, &1)) |> List.last() |> String.to_integer()

  defp status(id), do: Hub.repo().get!(Hub.Call, id).status

  # every offer the hub started in a task has run
  defp settled!, do: eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)

  describe "taken at the wait's start (what arrived while the session was busy)" do
    test "a request reaches the next listener" do
      boss = attach("ack-boss")
      {_, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R1 job"})
      assert take_and_die(attach("ack-w")) =~ "R1 job"
      assert next_wait("ack-w") =~ "R1 job"
    end

    test "an answer is handed back again" do
      boss = attach("ack-boss")
      w = attach("ack-w")
      {sent, false} = call_tool(w, "ask", %{"to" => "ack-boss", "request" => "Q"})
      {_, false} = call_tool(boss, "answer", %{"call_id" => id(sent), "text" => "A result"})
      assert take_and_die(w) =~ "A result"
      assert next_wait("ack-w") =~ "A result"
    end

    # every notice (withdrawn, undelivered, not_running, lines, held) is marked by `Hub.taken/2`
    # the same way; a withdrawn request is the one simplest to make here
    test "a notice is listed again" do
      boss = attach("ack-boss")
      {sent, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R job"})
      {_, false} = call_tool(attach("ack-w"), "inbox", %{})
      {_, false} = call_tool(boss, "cancel", %{"call_id" => id(sent)})
      assert take_and_die(attach("ack-w")) =~ "withdrawn by the caller"
      assert next_wait("ack-w") =~ "withdrawn by the caller"
    end
  end

  describe "offered while it waits" do
    test "a request stays pending and reaches the next listener" do
      w = attach("ack-w")
      task = Task.async(fn -> wait(w, 10) end)
      eventually(fn -> waits("ack-w") == 1 end)

      {sent, false} =
        call_tool(attach("ack-boss"), "ask", %{"to" => "ack-w", "request" => "live job"})

      assert {text, _ref} = Task.await(task, 15_000)
      assert text =~ "live job"
      :gen_tcp.close(w)
      gone("ack-w")

      assert status(id(sent)) == "pending"
      assert next_wait("ack-w") =~ "live job"
    end

    test "confirmed, it is taken: the next listener has nothing new" do
      w = attach("ack-w")
      task = Task.async(fn -> wait(w, 10) end)
      eventually(fn -> waits("ack-w") == 1 end)

      {sent, false} =
        call_tool(attach("ack-boss"), "ask", %{"to" => "ack-w", "request" => "shown job"})

      {_text, ref} = Task.await(task, 15_000)
      send_line(w, %{"type" => "ack", "ref" => ref})

      eventually(fn -> status(id(sent)) == "delivered" end)
      :gen_tcp.close(w)
      gone("ack-w")
      assert next_wait("ack-w") == "nothing new"
    end
  end

  test "a batch confirmed is taken: the next listener has nothing new" do
    {_, false} = call_tool(attach("ack-boss"), "ask", %{"to" => "ack-w", "request" => "R job"})
    w = attach("ack-w")
    {text, ref} = wait(w, 5)
    assert text =~ "R job"
    # a second ack for the same ref, and one for a ref never sent, change nothing
    for r <- [ref, ref, "never-sent"], do: send_line(w, %{"type" => "ack", "ref" => r})
    {_, false} = call_tool(w, "whoami", %{})
    :gen_tcp.close(w)
    assert next_wait("ack-w") == "nothing new"
  end

  # a partial ack names the calls the listener printed or kept: only those are marked
  test "a partial ack marks only the calls it names; the rest comes with the next wait" do
    boss = attach("ack-boss")
    {s1, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R1 job"})
    {s2, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R2 job"})
    w = attach("ack-w")
    {text, ref} = wait(w, 5)
    assert text =~ "R1 job" and text =~ "R2 job"
    send_line(w, %{"type" => "ack", "ref" => ref, "shown" => [id(s1)]})
    {_, false} = call_tool(w, "whoami", %{})
    :gen_tcp.close(w)

    assert {status(id(s1)), status(id(s2))} == {"delivered", "pending"}
    assert next_wait("ack-w") =~ "R2 job"
  end

  # each list the partial ack filters, and the notes: what it does not name stays as it was
  test "a partial ack: answers, withdrawals, lines and notes it does not name come again" do
    boss = attach("ack-boss")
    w = attach("ack-w")
    {s3, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R3 job"})
    {_, false} = call_tool(w, "inbox", %{})
    {_, false} = call_tool(boss, "cancel", %{"call_id" => id(s3)})
    {s1, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R1 job"})
    {s2, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R2 job"})
    {_, false} = call_tool(boss, "note", %{"call_id" => id(s1), "text" => "N1 note"})
    {_, false} = call_tool(boss, "note", %{"call_id" => id(s2), "text" => "N2 note"})
    {_, false} = call_tool(boss, "say", %{"to" => "ack-w", "text" => "L1 line"})
    {q, false} = call_tool(w, "ask", %{"to" => "ack-boss", "request" => "Q"})
    {_, false} = call_tool(boss, "answer", %{"call_id" => id(q), "text" => "A1 result"})
    all = ["R2 job", "N2 note", "L1 line", "A1 result", "withdrawn by the caller"]

    {text, ref} = wait(w, 5)
    for s <- ["R1 job", "N1 note" | all], do: assert(text =~ s, s)
    send_line(w, %{"type" => "ack", "ref" => ref, "shown" => [id(s1)]})
    {_, false} = call_tool(w, "whoami", %{})
    :gen_tcp.close(w)

    assert {status(id(s1)), status(id(s2))} == {"delivered", "pending"}
    again = next_wait("ack-w")
    for s <- all, do: assert(again =~ s, s)

    # R1 rides along (delivered before, still open); its note was shown, so it is not new
    r1 = Enum.find(JSON.decode!(again)["requests"], &(&1["call_id"] == id(s1)))
    assert [%{"text" => "N1 note"} = n1] = r1["notes"]
    refute Map.has_key?(n1, "new")
  end

  # "taken": false is a word for a pushed event only: on a batch the session was given, or a
  # wait's offer, it is no ack at all; the entry stays for the real one
  test "refused on a batch or a wait's offer: ignored, the real ack still takes it" do
    boss = attach("ack-boss")
    {s1, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R1 job"})
    w = attach("ack-w")
    {_text, ref} = wait(w, 5)
    [{conn, _}] = Registry.lookup(Hub.Presence, "ack-w")
    send_line(w, %{"type" => "ack", "ref" => ref, "taken" => false})
    {_, false} = call_tool(w, "whoami", %{})
    assert Map.has_key?(:sys.get_state(conn).acks, ref)
    send_line(w, %{"type" => "ack", "ref" => ref})
    eventually(fn -> status(id(s1)) == "delivered" end)

    task = Task.async(fn -> wait(w, 10) end)
    eventually(fn -> waits("ack-w") == 1 end)
    {s2, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R2 live"})
    {_text, ref2} = Task.await(task, 15_000)
    send_line(w, %{"type" => "ack", "ref" => ref2, "taken" => false})
    {_, false} = call_tool(w, "whoami", %{})
    assert Map.has_key?(:sys.get_state(conn).acks, ref2)
    send_line(w, %{"type" => "ack", "ref" => ref2})
    eventually(fn -> status(id(s2)) == "delivered" end)
  end

  # an old client sends no `ack` key (`hub next` and `hub wait-hook` send `"ack": true`)
  test "a wait without ack is as before: taken at the write" do
    {_, false} = call_tool(attach("ack-boss"), "ask", %{"to" => "ack-w", "request" => "R job"})
    w = attach("ack-w")
    {text, _ref} = wait(w, 5, nil)
    assert text =~ "R job"
    # marked right after the write, before the hub takes the next line
    caught_up(w)
    :gen_tcp.close(w)
    assert next_wait("ack-w") == "nothing new"
  end

  # the reply was written, then the caller withdrew the request before the ack: the late
  # mark leaves it withdrawn, and the withdrawal is what the name is told
  test "a request withdrawn between the write and the ack: the ack does not reopen it" do
    boss = attach("ack-boss")
    {sent, false} = call_tool(boss, "ask", %{"to" => "ack-w", "request" => "R job"})
    w = attach("ack-w")
    {_text, ref} = wait(w, 5)
    {_, false} = call_tool(boss, "cancel", %{"call_id" => id(sent)})
    send_line(w, %{"type" => "ack", "ref" => ref})
    {_, false} = call_tool(w, "whoami", %{})
    :gen_tcp.close(w)

    assert status(id(sent)) == "cancelled"
    assert next_wait("ack-w") =~ "withdrawn by the caller"
  end

  # A push connection that confirms (`"ack": true` at attach, as `hub mcp --push` does): an
  # event carries a ref and is taken at the `ack` line for it. One that dies before passing the
  # event on took nothing. A push connection without `ack` (the Codex push path, an older
  # client) takes an event when the hub's write succeeds, as before.
  describe "pushed" do
    defp push_listener(ack), do: attach("ack-p", push: true, push_kinds: ~w(request), ack: ack)

    defp push_ask do
      {sent, false} =
        call_tool(attach("ack-boss"), "ask", %{"to" => "ack-p", "request" => "pushed job"})

      id(sent)
    end

    test "an event the listener does not confirm stays pending and reaches the next listener" do
      p = push_listener(true)
      task = Task.async(&push_ask/0)
      assert %{"type" => "event", "ref" => "p" <> _} = recv(p)
      :gen_tcp.close(p)
      id = Task.await(task, 15_000)

      assert status(id) == "pending"
      assert next_wait("ack-p") =~ "pushed job"
    end

    # the plugin knows an event by its database too (call ids repeat across databases), and a
    # ref names this VM's boot (a late word from before a restart names none of these)
    test "confirmed, it is taken" do
      p = push_listener(true)
      task = Task.async(&push_ask/0)
      assert %{"type" => "event", "ref" => "p" <> ref_rest = ref, "db" => db} = recv(p)
      assert {:ok, _, _} = DateTime.from_iso8601(db)
      assert ref_rest =~ ~r/\A[A-Za-z0-9_-]{8}-\d+\z/
      send_line(p, %{"type" => "ack", "ref" => ref})
      id = Task.await(task, 15_000)

      eventually(fn -> status(id) == "delivered" end)
      :gen_tcp.close(p)
      assert next_wait("ack-p") == "nothing new"
    end

    # the Amp plugin's word for an event it may have shown already (an append Amp did not confirm)
    test "refused (taken: false): not taken, at once, without the offerer's wait" do
      # the offerer waits 30 s (and the send timeout) for the ack: "at once" is well under that
      old = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(old, :offer_timeout_ms, 30_000))
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)

      p = push_listener(true)
      id = push_ask()
      assert %{"ref" => ref} = recv(p)
      at = System.monotonic_time(:millisecond)
      send_line(p, %{"type" => "ack", "ref" => ref, "taken" => false})

      eventually(fn -> Hub.repo().get!(Hub.Call, id).last_error end, 750)
      assert System.monotonic_time(:millisecond) - at < 15_000
      assert status(id) == "pending"
    end

    # Call 476: an answer the plugin refuses (tried, not confirmed shown). That connection is
    # told once that its `inbox` takes it; the answer stays owed and is offered again.
    test "an answer refused: the refusing connection is told once, and it comes again" do
      boss = attach("ack-boss")
      p = attach("ack-p", push: true, push_kinds: ~w(request answer undelivered), ack: true)
      # a listener of the same name that is never offered the answer: never told either
      other = attach("ack-p", push: true, push_kinds: ~w(undelivered), ack: true)
      asker = attach("ack-p")
      {sent, false} = call_tool(asker, "ask", %{"to" => "ack-boss", "request" => "Q"})
      :gen_tcp.close(asker)
      q = id(sent)
      args = %{"call_id" => q, "text" => "A result"}
      task = Task.async(fn -> call_tool(boss, "answer", args) end)
      assert %{"ref" => ref, "meta" => %{"kind" => "answer"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => ref, "taken" => false})
      Task.await(task, 15_000)

      assert %{"ref" => told, "content" => text, "meta" => meta} = recv(p)

      assert meta == %{
               "kind" => "undelivered",
               "call_id" => "#{q}",
               "answer" => "refused",
               "from" => "hub"
             }

      assert text =~ "`inbox` here takes it, `status #{q}` shows it."
      send_line(p, %{"type" => "ack", "ref" => told})
      assert recv(other, 500) == {:error, :timeout}
      assert Hub.repo().get!(Hub.Call, q).answer_delivered_at == nil

      # its next attempt, refused again: no second notice (a sweep two hours on, past the
      # retry's backoff, runs what is due: here only this answer)
      again = fn -> Task.async(fn -> Hub.sweep(DateTime.add(DateTime.utc_now(), 7_200)) end) end
      sweep = again.()
      assert %{"ref" => ref2, "meta" => %{"kind" => "answer"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => ref2, "taken" => false})
      Task.await(sweep, 15_000)
      assert recv(p, 1_000) == {:error, :timeout}
      refused = from(e in Hub.Event, where: e.call_id == ^q and e.kind == "answer_refused")
      assert Hub.repo().aggregate(refused, :count) == 1

      # and the one after, confirmed: taken
      sweep = again.()
      assert %{"ref" => ref3, "meta" => %{"kind" => "answer"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => ref3})
      Task.await(sweep, 15_000)
      eventually(fn -> Hub.repo().get!(Hub.Call, q).answer_delivered_at end)
    end

    # the notice refused as well (or not taken): nothing is logged, and the next refusal of the
    # answer tells again
    test "a notice not taken: the next refusal tells again" do
      boss = attach("ack-boss")
      p = attach("ack-p", push: true, push_kinds: ~w(request answer undelivered), ack: true)
      {sent, false} = call_tool(attach("ack-p"), "ask", %{"to" => "ack-boss", "request" => "Q"})
      q = id(sent)
      refused = from(e in Hub.Event, where: e.call_id == ^q and e.kind == "answer_refused")
      task = Task.async(fn -> call_tool(boss, "answer", %{"call_id" => q, "text" => "A"}) end)
      assert %{"ref" => ref, "meta" => %{"kind" => "answer"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => ref, "taken" => false})
      Task.await(task, 15_000)
      assert %{"ref" => told, "meta" => %{"answer" => "refused"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => told, "taken" => false})
      {_, false} = call_tool(boss, "whoami", %{})
      settled!()
      assert Hub.repo().aggregate(refused, :count) == 0

      sweep = Task.async(fn -> Hub.sweep(DateTime.add(DateTime.utc_now(), 7_200)) end)
      assert %{"ref" => ref2, "meta" => %{"kind" => "answer"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => ref2, "taken" => false})
      Task.await(sweep, 15_000)
      assert %{"ref" => told2, "meta" => %{"answer" => "refused"}} = recv(p)
      send_line(p, %{"type" => "ack", "ref" => told2})
      eventually(fn -> Hub.repo().aggregate(refused, :count) == 1 end)
    end

    test "never confirmed: let go once its offerer stops waiting, nothing left held" do
      old = Application.get_env(:hub, :hub)
      Application.put_env(:hub, :hub, Keyword.put(old, :offer_timeout_ms, 200))
      on_exit(fn -> Application.put_env(:hub, :hub, old) end)
      p = push_listener(true)
      id = push_ask()
      assert %{"ref" => _} = recv(p)
      [{conn, _}] = Registry.lookup(Hub.Presence, "ack-p")
      assert map_size(:sys.get_state(conn).acks) == 1

      # the offer's 200 ms, the send timeout's 5 s and 1 s; the hub's log says so (the line that
      # would show a stall in the field)
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          eventually(fn -> map_size(:sys.get_state(conn).acks) == 0 end, 400)
        end)

      assert log =~ "a push offer to ack-p (request #{id}) waited its full time"
      assert status(id) == "pending"
    end

    test "without ack at attach, as before: taken at the write" do
      p = push_listener(nil)
      task = Task.async(&push_ask/0)
      event = recv(p)
      refute Map.has_key?(event, "ref")
      :gen_tcp.close(p)
      id = Task.await(task, 15_000)

      eventually(fn -> status(id) == "delivered" end)
      assert next_wait("ack-p") == "nothing new"
    end
  end
end
