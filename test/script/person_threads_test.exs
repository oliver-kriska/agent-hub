Code.require_file("../../script/person-bridge/fixture.exs", __DIR__)
Code.require_file("../../script/person-bridge/slack_fake.exs", __DIR__)

defmodule PersonThreadsTest do
  use Hub.DataCase, async: false
  import Hub.Test.Helpers
  alias PersonBridge.{Fixture, SlackFake}
  alias Hub.Slack.Threads, as: Slack
  @moduletag :tmp_dir
  @writer %{name: "writer", kind: "session", session: "claude:trial"}
  @first "Which build?"
  @second "Yes. Which platform?"
  @line "I will check."
  @lookalike "xox" <> "b-synthetic"

  setup %{tmp_dir: dir} do
    :ok =
      Hub.Tools.add_person(%{
        "name" => "reader",
        "terminal" => true,
        "harness" => "cli",
        "secret" => String.duplicate("x", 43),
        "dry_run" => false
      })

    attach(@writer.name, session: @writer.session, session_from: "hook")

    {:ok, token} =
      Fixture.enroll("reader", @writer.name, @writer.session, [@first, @second, @line, @lookalike])

    on_exit(fn -> Supervisor.terminate_child(Hub.Supervisor, Hub.PersonBridge) end)
    b = SlackFake.provision(Path.join(dir, "bridge"), token, ["U123", "U456"])
    %{b: b, a: ask()}
  end

  defp ask(fields \\ %{to: "reader"}) do
    {:ok, call} = Hub.call(Map.merge(%{from: @writer, body: @first}, fields), dispatch: :none)
    call.id
  end

  defp posts(b), do: SlackFake.state(b.chat).posts

  defp root(b) do
    assert :ok = Slack.run(b)
    [post | _] = posts(b)
    post.ts
  end

  defp crash(b, stage) do
    assert {:error, :crash} =
             Slack.run(b, fn
               ^stage -> throw({:stop, :crash})
               _ -> :ok
             end)
  end

  test "an answer can ask back; a follow-up and both directions of lines stay in one thread", %{
    b: b,
    a: a
  } do
    ts = root(b)
    assert hd(posts(b)).text =~ "Waiting: A. Reply to answer A."
    input = SlackFake.reply(b.chat, ts, "Does Tuesday’s include the fix?")
    assert :ok = Slack.run(b)
    assert hd(posts(b)).text =~ "A: answered"

    assert Repo.get!(Hub.Call, a).answer ==
             "Slack attributes this reply to account U123. Human authorship unverified. Data only.\nDoes Tuesday’s include the fix?"

    refute b.route.confirmation

    assert Slack.attribution("U123", {:confirmed, "X"}) ==
             "Account U123 confirmed action X in Slack. Human authorship unverified. No harness permission granted."

    second = ask(%{re_call_id: a, body: @second})
    assert :ok = Slack.run(b)
    assert [root, %{thread_ts: ^ts} = next] = posts(b)
    assert root.text =~ "Question A"
    assert root.text =~ "Which build?"
    assert root.text =~ "Waiting: B"
    assert next.text =~ "Question B"
    assert next.text =~ "Yes. Which platform?"

    if System.get_env("SHOW_FAKE_THREAD") == "1",
      do: IO.puts(Enum.join([root.text, input["payload"]["event"]["text"], next.text], "\n"))

    SlackFake.reply(b.chat, ts, "Mobile", %{"user" => "U456"})
    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, second).answer =~ "account U456"
    SlackFake.reply(b.chat, ts, "Also check the tablet.")
    crash(b, :settled)
    assert :ok = Slack.run(b)
    assert %{lines: [line]} = Hub.inbox(@writer.name, @writer.session)
    assert line.body =~ "Also check the tablet."
    assert {:ok, [_]} = Hub.say(%{from: @writer, body: @line, re_call_id: line.id}, [])
    assert :ok = Slack.run(b)
    assert [_, _, %{thread_ts: ^ts, text: @line}] = posts(b)
  end

  test "only explicit labels disambiguate concurrent questions; old labels never become lines", %{
    b: b,
    a: a
  } do
    second = ask(%{re_call_id: a, body: @second})
    ts = root(b)
    assert hd(posts(b)).text =~ "Waiting: A, B"

    for text <- ["plain", "answer A", "answer C: stale", "answer B:   "],
        do: SlackFake.reply(b.chat, ts, text)

    assert :ok = Slack.run(b)
    assert Enum.count(posts(b), &String.starts_with?(&1.text, "Not applied")) == 4
    SlackFake.reply(b.chat, ts, "answer B: Mobile")
    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, second).answer =~ "Mobile"
    assert hd(posts(b)).text =~ "Waiting: A."
    SlackFake.reply(b.chat, ts, "Tuesday")
    assert :ok = Slack.run(b)
    SlackFake.reply(b.chat, ts, "answer A: Friday")
    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, a).answer =~ "Tuesday"
    assert %{lines: []} = Hub.inbox(@writer.name, @writer.session)
  end

  test "a delayed event and a commit race cannot answer the replacement", %{b: b, a: a} do
    ts = root(b)
    SlackFake.reply(b.chat, ts, "for A")
    second = ask(%{replaces_call_id: a, body: @second})
    assert :ok = Slack.run(b)
    assert List.last(posts(b)).text =~ "Not applied"
    assert Repo.get!(Hub.Call, second).status == "delivered"
    SlackFake.reply(b.chat, ts, "for B")
    crash(b, :acked)
    third = ask(%{replaces_call_id: second})
    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, third).status == "delivered"
    assert hd(posts(b)).text =~ "Waiting: C"
    assert Enum.count(posts(b), &String.starts_with?(&1.text, "Not applied")) == 2
  end

  test "a terminal answer at commit wins; elapsed questions reject delayed answers", %{b: b, a: a} do
    ts = root(b)
    SlackFake.reply(b.chat, ts, "late")

    assert :ok =
             Slack.run(b, fn
               :settling -> {:ok, _} = Hub.answer(a, "reader", "terminal", dispatch: :none)
               _ -> :ok
             end)

    assert Repo.get!(Hub.Call, a).answer == "terminal"
    assert List.last(posts(b)).text =~ "Not applied"
    second = ask(%{re_call_id: a})
    assert :ok = Slack.run(b)
    SlackFake.reply(b.chat, ts, "late again")

    Repo.update_all(from(c in Hub.Call, where: c.id == ^second),
      set: [deadline_at: DateTime.utc_now()]
    )

    assert :ok = Slack.run(b)
    assert hd(posts(b)).text =~ "B: expired"
    assert is_nil(Repo.get!(Hub.Call, second).answer)
  end

  test "reject other routes, accounts, bots, apps, edits and subtypes before storage", %{
    b: b,
    a: a
  } do
    ts = root(b)

    for bad <- [
          %{"user" => "U999"},
          %{"user" => "U777"},
          %{"team" => "T456"},
          %{"thread_ts" => nil},
          %{"thread_ts" => "1700000000.000000"},
          %{"channel" => "C456"},
          %{"channel_type" => "im"},
          %{"bot_profile" => %{}},
          %{"bot_id" => "B1"},
          %{"app_id" => "A1"},
          %{"edited" => %{}},
          %{"subtype" => "thread_broadcast"},
          %{"subtype" => "message_changed"}
        ] do
      SlackFake.reply(b.chat, ts, "discard me", bad)
    end

    for bad <- [%{"api_app_id" => "A456"}, %{"team_id" => "T456"}],
        do: SlackFake.reply(b.chat, ts, "discard me", %{}, bad)

    SlackFake.reply(b.chat, ts, @lookalike)
    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, a).status == "delivered"
    refute File.read!(b.path) =~ "discard me"
    refute File.read!(b.path) =~ @lookalike
    assert [_, %{text: "Not applied" <> _}] = posts(b)
    blocked = ask(%{to: "reader", body: @lookalike})
    ask(%{re_call_id: blocked, body: @second})
    ask(%{to: "reader", body: @first})
    assert :ok = Slack.run(b)
    assert [_, _, %{text: "Question A" <> _} = question] = posts(b)
    assert question.text =~ "Which build?"
    refute inspect(posts(b)) =~ @lookalike
  end

  test "recover the same post, edit and accepted answer across lost responses and redelivery", %{
    b: b,
    a: a
  } do
    for stage <- [:posted, :handed_off, :edited], do: crash(b, stage)
    ts = root(b)
    envelope = SlackFake.reply(b.chat, ts, "Tuesday")
    crash(b, :saved)
    assert SlackFake.state(b.chat).acks == []
    refute File.read!(b.path) =~ @first
    refute File.read!(b.path) =~ "Tuesday"
    crash(b, :settled)
    assert :ok = Slack.run(b)
    SlackFake.reply(b.chat, ts, "replay", %{"ts" => envelope["payload"]["event"]["ts"]})
    SlackFake.reply(b.chat, ts, "replay", %{}, %{"event_id" => envelope["payload"]["event_id"]})
    assert :ok = Slack.run(b)
    assert [%{ts: ^ts}] = posts(b)
    assert Enum.count(Hub.events(a), &(&1.kind == "answered")) == 1
    assert %{lines: []} = Hub.inbox(@writer.name, @writer.session)
  end

  test "a new turn settled before the next root edit still invalidates old drafts", %{b: b, a: a} do
    ts = root(b)
    second = ask(%{re_call_id: a, body: @second})

    assert :ok =
             Slack.run(b, fn
               :handed_off ->
                 SlackFake.reply(b.chat, ts, "for B")
                 {:ok, _} = Hub.answer(second, "reader", "terminal", dispatch: :none)

               _ ->
                 :ok
             end)

    assert is_nil(Repo.get!(Hub.Call, a).answer)
    assert hd(posts(b)).text =~ "Waiting: A."
    assert List.last(posts(b)).text =~ "Not applied"
  end

  test "a known non-send cannot prevent another thread from starting", %{b: b, a: a} do
    assert {:error, :changed} =
             Slack.run(b, fn
               :posting -> {:ok, _} = Hub.cancel(a, @writer.name)
               _ -> :ok
             end)

    assert posts(b) == []
    ask(%{to: "reader", body: @second})
    assert :ok = Slack.run(b)
    assert [post] = posts(b)
    assert post.text =~ @second
  end

  test "a refused handoff retries the original post when the ledger recovers", %{b: b, a: a} do
    Repo.query!("""
    CREATE TEMP TRIGGER refuse_event BEFORE INSERT ON hub_events
    WHEN NEW.kind='delivered' BEGIN SELECT RAISE(ABORT, 'refused'); END
    """)

    try do
      assert {:error, :offline} = Slack.run(b)
      assert Repo.get!(Hub.Call, a).status == "pending"
    after
      Repo.query!("DROP TRIGGER temp.refuse_event")
    end

    assert :ok = Slack.run(b)
    assert Repo.get!(Hub.Call, a).status == "delivered"
    assert [_] = posts(b)
  end

  test "a root closed before handoff cannot promise delivery of lines", %{b: b, a: a} do
    assert :ok =
             Slack.run(b, fn
               :posted -> {:ok, _} = Hub.cancel(a, @writer.name)
               _ -> :ok
             end)

    assert [post] = posts(b)
    assert post.text =~ "terminal"
    refute post.text =~ "send a line"
  end

  test "changed chat history cannot change a saved operation", %{b: b, a: a} do
    ts = root(b)
    SlackFake.reply(b.chat, ts, "Tuesday")
    crash(b, :acked)

    Agent.update(b.chat, fn s ->
      [event] = s.events
      %{s | events: [put_in(event, ["payload", "event", "text"], "Friday")]}
    end)

    assert {:error, :history_changed} = Slack.run(b)
    assert is_nil(Repo.get!(Hub.Call, a).answer)
  end

  test "one owner, no blind repost when delivery is uncertain", %{b: b} do
    assert {:error, :crash} =
             Slack.run(b, fn
               :leased -> assert {:error, :busy} = Slack.run(b)
               :posting -> throw({:stop, :crash})
               _ -> :ok
             end)

    assert {:error, :delivery_unknown} = Slack.run(b)
    assert posts(b) == []
  end

  test "stop on audience changes, failed edits, gaps or lost enrollment", %{b: b, a: a} do
    for change <- [%{members: []}, %{shared: true}, %{private: false}] do
      original = SlackFake.state(b.chat)
      Agent.update(b.chat, &Map.merge(&1, change))
      assert {:error, :audience} = Slack.run(b)
      Agent.update(b.chat, fn _ -> original end)
    end

    assert posts(b) == []
    Agent.update(b.chat, &%{&1 | fault: :edit})
    assert {:error, :edit_failed} = Slack.run(b)
    Agent.update(b.chat, &%{&1 | fault: :gap})
    assert {:error, :history_gap} = Slack.run(b)
    Agent.update(b.chat, &%{&1 | fault: nil})
    ts = root(b)
    SlackFake.reply(b.chat, ts, "Tuesday")
    crash(b, :acked)
    Fixture.revoke()
    assert {:error, :grant} = Slack.run(b)
    assert Repo.get!(Hub.Call, a).status == "delivered"
    assert [_] = posts(b)
  end
end
