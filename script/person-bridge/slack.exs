Code.require_file("fixture.exs", __DIR__)
Code.require_file("store.exs", __DIR__)
Code.require_file("slack_fake.exs", __DIR__)

defmodule PersonBridge.Slack do
  @moduledoc false
  alias PersonBridge.{Fixture, SlackFake, Store}
  import PersonBridge.Store, only: [sql: 2, sql: 3]

  def provision(dir, token, users \\ ["U123"]) do
    route = %{
      installation: key(),
      app: "A123",
      team: "T123",
      channel: "C123",
      bot: "U999",
      members: ["U999" | users],
      users: users,
      confirmation: false
    }

    {:ok, chat} = SlackFake.start_link(route)
    path = Store.create(dir, binding(token, route))
    %{chat: chat, route: route, token: token, path: path}
  end

  def attribution(user, false),
    do: "Slack attributes this reply to account #{user}. Human authorship unverified. Data only."

  def attribution(user, {:confirmed, action}),
    do:
      "Account #{user} confirmed action #{action} in Slack. Human authorship unverified. No harness permission granted."

  defp key, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp binding(token, route),
    do: :crypto.hash(:sha256, [token, :erlang.term_to_binary(route)]) |> Base.encode16()

  # One offline pass. Only the fake models a recoverable post key; Slack does
  # not promise exactly-once delivery. Never repost on an uncertain result.
  def run(config, barrier \\ fn _ -> :ok end) do
    Store.own(config.path, binding(config.token, config.route), fn lease ->
      s = Map.merge(config, lease) |> Map.put(:barrier, barrier)
      s.barrier.(:leased)
      page(s, 0)
      recover(s)
      settle(s)
      publish(s, 0)
      refresh(s)

      for envelope <- chat(s, :read) do
        intake(s, envelope)
        s.barrier.(:saved)
        chat(s, {:ack, envelope["envelope_id"]})
        s.barrier.(:acked)
      end

      settle(s)
      refresh(s)
      :ok
    end)
  end

  defp chat(s, op) do
    Store.check(s)
    SlackFake.request(s, op)
  end

  defp hub(s, fields) do
    chat(s, :check)
    Fixture.request(s.token, fields)
  rescue
    MatchError -> throw({:stop, :offline})
  end

  defp page(s, cursor) do
    case hub(s, %{"op" => "list", "after" => cursor, "limit" => 50}) do
      %{"type" => "person_page", "version" => 1} = page -> page
      _ -> throw({:stop, :grant})
    end
  end

  defp write(s, frame) do
    case hub(s, frame) do
      %{"type" => "person_receipt", "receipt" => receipt} ->
        receipt

      %{"type" => "rejected"} ->
        # Grant loss must leave the operation pending, not classify it as stale.
        page(s, 0)
        nil

      _ ->
        throw({:stop, :offline})
    end
  end

  defp publish(s, cursor) do
    %{"items" => items, "next" => next} = page(s, cursor)

    for %{"id" => id, "ref" => ref} = item <- items do
      case sql(s, "SELECT ref FROM turns WHERE id=?", [id]) do
        [[^ref]] -> :ok
        [] -> post(s, item)
        _ -> throw({:stop, :reused_id})
      end
    end

    if next, do: publish(s, next)
  end

  defp post(s, %{"id" => id, "thread" => thread, "kind" => kind, "text" => body} = item) do
    root = root(s, thread)
    s.barrier.(:listed)

    if (kind == "request" or root != nil) and List.first(page(s, id - 1)["items"]) == item do
      if sensitive?(body), do: throw({:stop, :sensitive})

      label =
        if kind == "request" do
          [[n]] = sql(s, "SELECT count(label) FROM turns WHERE thread=?", [thread])
          label(n)
        end

      text = if label, do: "#{label}: #{body}\nDue #{item["deadline"]}", else: body
      post = key()

      sql(s, "INSERT INTO turns(id,thread,revision,ref,post,label) VALUES(?,?,?,?,?,?)", [
        id,
        thread,
        item["revision"],
        item["ref"],
        post,
        label
      ])

      s.barrier.(:posting)
      # Only preflight can prove that no post was attempted. After that point
      # leave the intent in place until history confirms exactly one post.
      try do
        unless List.first(page(s, id - 1)["items"]) == item, do: throw({:stop, :changed})
      catch
        :throw, {:stop, _} = reason ->
          sql(s, "DELETE FROM turns WHERE id=? AND ts IS NULL", [id])
          throw(reason)
      end

      ts = chat(s, {:post, post, root, text})
      s.barrier.(:posted)
      mapped(s, id, thread, ts)
      handoff(s)
    end
  end

  defp label(n) when n < 26, do: <<?A + n>>
  defp label(n), do: label(div(n, 26) - 1) <> label(rem(n, 26))

  defp root(s, thread) do
    case sql(s, "SELECT ts FROM roots WHERE thread=?", [thread]) do
      [[ts]] -> ts
      [] -> nil
    end
  end

  defp mapped(s, id, thread, ts) do
    sql(s, "BEGIN")

    sql(s, "INSERT INTO roots(thread,ts) VALUES(?,?) ON CONFLICT(thread) DO NOTHING", [thread, ts])

    sql(s, "UPDATE turns SET ts=? WHERE id=?", [ts, id])
    sql(s, "COMMIT")
  end

  defp recover(s) do
    for [id, thread, post] <- sql(s, "SELECT id,thread,post FROM turns WHERE ts IS NULL") do
      ts = chat(s, {:recover, post})
      mapped(s, id, thread, ts)
    end

    handoff(s)

    for [op, retry] <- sql(s, "SELECT operation,retry FROM messages WHERE retry IS NOT NULL") do
      chat(s, {:recover, retry})
      sql(s, "UPDATE messages SET retry=NULL WHERE operation=?", [op])
    end
  end

  defp handoff(s) do
    for [id, rev, ref, post] <-
          sql(
            s,
            "SELECT id,revision,ref,post FROM turns WHERE label IS NOT NULL AND state IS NULL"
          ) do
      receipt =
        write(s, %{"op" => "handoff", "id" => id, "revision" => rev, "ref" => ref, "post" => post})

      s.barrier.(:handed_off)
      # Leave a refusal pending until refresh confirms a terminal outcome.
      if receipt,
        do: sql(s, "UPDATE turns SET handoff=?,state='posted' WHERE id=?", [receipt, id])
    end
  end

  defp refresh(s) do
    for [thread, ts, display] <- sql(s, "SELECT thread,ts,display FROM roots") do
      states =
        for [id, rev, ref, label, receipt] <-
              sql(
                s,
                "SELECT id,revision,ref,label,handoff FROM turns WHERE thread=? AND label IS NOT NULL ORDER BY id",
                [thread]
              ) do
          case hub(s, %{"op" => "state", "id" => id, "revision" => rev, "ref" => ref}) do
            %{"state" => state, "thread" => ^thread} ->
              if state == "waiting" and is_nil(receipt), do: throw({:stop, :handoff})
              sql(s, "UPDATE turns SET state=? WHERE id=?", [state, id])
              {label, state, receipt}

            _ ->
              throw({:stop, :grant})
          end
        end

      instructions =
        case for({label, "waiting", _} <- states, do: label) do
          [] ->
            if Enum.any?(states, &elem(&1, 2)),
              do: "Reply to send a line.",
              else: "Check the terminal."

          [one] ->
            "Waiting: #{one}. Reply to answer #{one}."

          [first | _] = labels ->
            "Waiting: #{Enum.join(labels, ", ")}. Use answer #{first}: followed by your answer."
        end

      # A new B can be answered locally while A is still waiting. Showing B's
      # state advances the reply cutoff even when the waiting list is unchanged.
      closed = for {label, state, _} <- states, state != "waiting", do: "#{label}: #{state}."
      status = Enum.join(closed ++ [instructions], " ")
      snapshot = Base.encode16(:crypto.hash(:sha256, status))

      if snapshot != display do
        changed = chat(s, {:edit, ts, status})
        s.barrier.(:edited)
        sql(s, "UPDATE roots SET display=?,changed=? WHERE thread=?", [snapshot, changed, thread])
      end
    end
  end

  defp sensitive?(text),
    do: Regex.match?(~r/(?:xox[a-z]-|xapp-|Bearer\s+|-----BEGIN .*PRIVATE KEY)/i, text)

  defp intake(s, envelope) do
    route = s.route

    with %{
           "type" => "events_api",
           "payload" => %{
             "type" => "event_callback",
             "team_id" => team,
             "api_app_id" => app,
             "event_id" => eid,
             "event" => event
           }
         } <- envelope,
         true <-
           team == route.team and app == route.app and is_binary(eid) and byte_size(eid) in 1..128,
         %{
           "type" => "message",
           "channel_type" => "group",
           "channel" => channel,
           "thread_ts" => root,
           "ts" => ts,
           "user" => user,
           "text" => raw
         } <- event,
         true <- channel == route.channel and user in route.users and user != route.bot,
         true <- Map.get(event, "team", team) == team,
         true <-
           Map.take(
             event,
             ~w(bot_id bot_profile app_id bot_user_id subtype edited hidden message previous_message files attachments)
           ) == %{},
         true <-
           is_binary(raw) and is_binary(root) and is_binary(ts) and
             ts =~ ~r/\A[0-9]{10}\.[0-9]{6}\z/ and ts > root,
         [[thread, changed]] <- sql(s, "SELECT thread,changed FROM roots WHERE ts=?", [root]) do
      operation = key()

      frame =
        if ts > changed and not sensitive?(raw),
          do: select_turn(s, thread, event, operation)

      sql(
        s,
        "INSERT INTO messages(message,event,root,operation,frame) VALUES(?,?,?,?,?) ON CONFLICT DO NOTHING",
        [ts, eid, root, operation, JSON.encode!(frame)]
      )
    else
      _ -> :discard
    end
  end

  defp fingerprint(s, event),
    do: :crypto.mac(:hmac, :sha256, s.token, :erlang.term_to_binary(event)) |> Base.encode16()

  @explicit ~r/\Aanswer ([A-Z]+):\s*(.+)\z/s
  defp select_turn(s, thread, event, op) do
    text = String.trim(event["text"])

    rows =
      sql(
        s,
        "SELECT id,revision,ref,post,label,state FROM turns WHERE thread=? AND handoff IS NOT NULL ORDER BY id",
        [thread]
      )

    waiting = Enum.filter(rows, &(List.last(&1) == "waiting"))

    choice =
      case Regex.run(@explicit, text) do
        [_, label, body] ->
          {Enum.find(waiting, &(Enum.at(&1, 4) == label)), "settle", body}

        nil ->
          cond do
            text =~ ~r/\Aanswer\b/i -> nil
            waiting == [] -> {List.last(rows), "line", text}
            length(waiting) == 1 -> {hd(waiting), "sole", text}
            true -> nil
          end
      end

    with {[id, rev, ref, post, _, _], mode, body} <- choice,
         true <- String.trim(body) != "" and not String.contains?(body, <<0>>),
         answer = attribution(event["user"], s.route.confirmation) <> "\n" <> body,
         true <- byte_size(answer) <= 4096 do
      %{
        "op" => mode,
        "id" => id,
        "revision" => rev,
        "ref" => ref,
        "post" => post,
        "operation" => op,
        "fingerprint" => fingerprint(s, event)
      }
    else
      _ -> nil
    end
  end

  defp settle(s) do
    for [op, root, ts, eid, encoded] <-
          sql(
            s,
            "SELECT operation,root,message,event,frame FROM messages WHERE frame IS NOT NULL ORDER BY rowid"
          ) do
      frame = JSON.decode!(encoded)
      s.barrier.(:settling)

      receipt =
        if frame do
          event = chat(s, {:history, ts, eid})
          # Never reselect a target after an ack or a crash. The body lives only
          # in chat until Hub accepts it. Changes or missing history pause replay.
          if fingerprint(s, event) != frame["fingerprint"], do: throw({:stop, :history_changed})
          text = String.trim(event["text"])
          body = if frame["op"] == "settle", do: List.last(Regex.run(@explicit, text)), else: text
          answer = attribution(event["user"], s.route.confirmation) <> "\n" <> body
          write(s, frame |> Map.delete("fingerprint") |> Map.put("answer", answer))
        end

      s.barrier.(:settled)
      retry = unless receipt, do: key()

      sql(s, "UPDATE messages SET receipt=?,frame=NULL,retry=? WHERE operation=?", [
        receipt,
        retry,
        op
      ])

      if retry do
        chat(
          s,
          {:post, retry, root,
           "Not applied. Check the current question and reply again, or use the terminal."}
        )

        sql(s, "UPDATE messages SET retry=NULL WHERE operation=?", [op])
      end
    end
  end
end
