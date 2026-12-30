defmodule Hub.Slack.Threads do
  @moduledoc false
  alias Hub.PersonBridge
  alias Hub.Slack.{Format, Store}
  import Hub.Slack.Store, only: [sql: 2, sql: 3]
  import Hub.PersonBridge, only: [sensitive?: 1]

  def attribution(user, false),
    do: "Slack attributes this reply to account #{user}. Human authorship unverified. Data only."

  def attribution(user, {:confirmed, action}),
    do:
      "Account #{user} confirmed action #{action} in Slack. Human authorship unverified. No harness permission granted."

  defp key, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  def binding(token, route),
    do: :crypto.hash(:sha256, [token, :erlang.term_to_binary(route)]) |> Base.encode16()

  # Slack does not promise exactly-once delivery. Never repost on an uncertain result.
  def run(config, barrier \\ fn _ -> :ok end) do
    Store.own(config.path, binding(config.token, config.route), fn lease ->
      s = Map.merge(config, lease) |> Map.put(:barrier, barrier)
      s.barrier.(:leased)
      # Socket Mode intake goes straight to durable selection and ACK, using
      # the display the sender saw. The ledger rechecks that selection below.
      # Publication and unrelated recovery run on the regular tick.
      missed_starts =
        if Map.get(s, :events, []) == [] do
          page(s, 0)
          recover(s)
          missed = s[:reconnect] && catch_up(s)
          settle(s)
          publish(s, 0)
          refresh(s)
          missed
        end

      for envelope <- chat(s, :read) do
        intake(s, reply(s.route, envelope))
        s.barrier.(:saved)
        chat(s, {:ack, envelope["envelope_id"]})
        s.barrier.(:acked)
      end

      settle(s)
      refresh(s)

      if s[:reconnect],
        do: {:ok, missed_starts or sql(s, "SELECT 1 FROM roots WHERE gap!=0 LIMIT 1") != []},
        else: :ok
    end)
  end

  # Socket Mode does not queue events while the laptop sleeps. Read against the
  # previous display, before publishing new questions or changing the cutoff.
  # A live event can arrive out of order: only a complete scan advances scanned.
  defp catch_up(s) do
    starts = if scope = PersonBridge.reach(), do: chat(s, {:roots, oldest(scope)}), else: []

    for event <- if(starts == :unavailable, do: [], else: starts),
        {ts, ts, _, _} = start <- [message(s.route, event, "history:" <> event["ts"])] do
      intake(s, start)
    end

    for [root, oldest] <-
          sql(s, """
          SELECT ts,coalesce(scanned,ts) FROM roots r WHERE EXISTS
          (SELECT 1 FROM turns t WHERE t.thread=r.thread AND t.handoff IS NOT NULL)
          """) do
      case chat(s, {:since, root, oldest}) do
        :unavailable ->
          sql(s, "UPDATE roots SET gap=1 WHERE ts=?", [root])

        :missing_root ->
          sql(s, "UPDATE roots SET gap=2,changed=NULL WHERE ts=?", [root])

        events ->
          history =
            for event <- events,
                reply = message(s.route, event, "history:" <> event["ts"]),
                reply != nil,
                into: %{} do
              intake(s, reply)
              {event["ts"], event}
            end

          # The channel is fixed by the store binding. Both delivery paths use
          # the same message timestamp as the primary key, regardless of event ID.
          settle(Map.put(s, :history, history), root)
          # A previously acknowledged message may have been edited or deleted
          # before recovery. Leave its target pinned and the scan open.
          if sql(s, "SELECT 1 FROM messages WHERE root=? AND frame IS NOT NULL LIMIT 1", [root]) ==
               [] do
            through = if events == [], do: oldest, else: List.last(events)["ts"]
            sql(s, "UPDATE roots SET gap=0,scanned=? WHERE ts=?", [through, root])
          else
            sql(s, "UPDATE roots SET gap=1 WHERE ts=?", [root])
          end
      end
    end

    starts == :unavailable
  end

  defp chat(s, op) do
    Store.check(s)
    s.adapter.request(s, op)
  end

  defp hub(s, fields) do
    chat(s, :check)
    frame = Map.merge(fields, %{"type" => "person_bridge", "version" => 1, "grant" => s.token})

    case Hub.PersonBridge.handle(frame) do
      {:ok, response} -> response |> JSON.encode!() |> JSON.decode!()
      {:error, _} -> %{"type" => "rejected"}
    end
  rescue
    _ in [DBConnection.ConnectionError, Exqlite.Error] -> throw({:stop, :offline})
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

    # An older version may have marked a question which the current guard
    # excludes. Leave it to the terminal without blocking the rest of the page.
    for %{"id" => id, "ref" => ref} = item <- items, not sensitive?(item["text"]) do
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

    if (id == thread or root != nil) and
         sql(s, "SELECT 1 FROM roots WHERE thread=? AND gap=2", [thread]) == [] and
         List.first(page(s, id - 1)["items"]) == item and intact?(s, root) do
      chat(s, :preflight)

      label =
        if kind == "request" do
          [[n]] = sql(s, "SELECT count(label) FROM turns WHERE thread=?", [thread])
          label(n)
        end

      caption =
        if label do
          {:ok, deadline, _} = DateTime.from_iso8601(item["deadline"])
          {:question, label, deadline}
        else
          "Agent message"
        end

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
      # A preflight refusal sends nothing. After the attempt leave the intent
      # until history confirms exactly one post, except on a known non-send.
      try do
        current!(s, item)
      catch
        :throw, {:stop, _} = reason ->
          sql(s, "DELETE FROM turns WHERE id=? AND ts IS NULL", [id])
          throw(reason)
      end

      ts =
        try do
          post_message(s, post, root, {:agent, caption, body}, item)
        catch
          :throw, {:stop, why} = reason ->
            if unsent?(why), do: sql(s, "DELETE FROM turns WHERE id=? AND ts IS NULL", [id])
            throw(reason)
        end

      s.barrier.(:posted)
      mapped(s, id, thread, ts)
      handoff(s)
    end
  end

  defp current!(s, item) do
    unless List.first(page(s, item["id"] - 1)["items"]) == item, do: throw({:stop, :changed})
  end

  defp post_message(s, key, root, content, item \\ nil) do
    # A refused write and a fresh audience check can take seconds. Check the
    # phone post again, then the local ledger last, before exporting the body.
    recheck = fn ->
      unless intact?(s, root), do: throw({:stop, :missing_root})
      if item, do: current!(s, item)
    end

    chat(Map.put(s, :before_retry, recheck), {:post, key, root, content})
  end

  defp unsent?({:rate_limit, _}), do: true
  defp unsent?({:preflight, _}), do: true

  defp unsent?(why),
    do:
      why in [:connect, :disconnected, :expired, :invalid_request, :thread_full, :blocks_refused]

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
    for [ts, ref] <- sql(s, "SELECT ts,ref FROM starts WHERE reason IS NULL") do
      finish_start(s, ts, ref, PersonBridge.started(ref) || :interrupted)
    end

    for [post] <- sql(s, "SELECT post FROM notices WHERE ts IS NULL") do
      ts = chat(s, {:recover, post})
      sql(s, "UPDATE notices SET ts=? WHERE post=?", [ts, post])
    end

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

  def states(s, thread) do
    for [id, rev, ref, label, receipt, previous] <-
          sql(
            s,
            "SELECT id,revision,ref,label,handoff,state FROM turns WHERE thread=? AND label IS NOT NULL ORDER BY id",
            [thread]
          ) do
      case hub(s, %{"op" => "state", "id" => id, "revision" => rev, "ref" => ref}) do
        %{"state" => state, "thread" => ^thread} ->
          if state == "waiting" and is_nil(receipt), do: throw({:stop, :handoff})
          %{id: id, label: label, state: state, receipt: receipt, previous: previous}

        _ ->
          throw({:stop, :grant})
      end
    end
  end

  defp refresh(s) do
    for [ts, reason] <- sql(s, "SELECT ts,reason FROM starts WHERE reason NOT IN ('sent','done')") do
      if scope = PersonBridge.reach() do
        notice(s, ts, "refusal", refusal(scope, reason))
      end

      sql(s, "UPDATE starts SET reason='done' WHERE ts=?", [ts])
    end

    for [thread, ts, display, gap, cutoff, ref, rev, last] <-
          sql(s, """
          SELECT r.thread,r.ts,r.display,r.gap,r.changed,a.ref,t.revision,t.state FROM roots r
          LEFT JOIN starts a ON a.ts=r.ts LEFT JOIN turns t ON t.id=r.thread WHERE r.gap!=2
          """) do
      if ref && last in [nil, "sent"] do
        {state, answer} = PersonBridge.outcome(thread, rev, ref)

        if state != last do
          text =
            case state do
              "withheld" ->
                "Answer withheld by the size or credential filter. Check the terminal."

              _ ->
                if answer, do: {:agent, "Agent #{state}", answer}, else: "Request #{state}."
            end

          if notice(s, ts, "outcome:" <> state, text, is_nil(last)) do
            sql(s, "UPDATE turns SET state=? WHERE id=?", [state, thread])
          end
        end
      end

      states = states(s, thread)

      instructions =
        case for(row <- states, row.state == "waiting", do: row.label) do
          [] ->
            if ref || Enum.any?(states, & &1.receipt),
              do: "Reply to send a line.",
              else: "Check the terminal."

          [one] ->
            "Waiting: #{one}. Reply to answer #{one}."

          [first | _] = labels ->
            "Waiting: #{Enum.join(labels, ", ")}. Use answer #{first}: followed by your answer."
        end

      # A new B can be answered locally while A is still waiting. Showing B's
      # state advances the reply cutoff even when the waiting list is unchanged.
      closed = Enum.reject(states, &(&1.state == "waiting"))

      warning =
        if gap == 1,
          do: " Replies sent while disconnected may not be seen. Check the terminal.",
          else: ""

      status = Format.thread_status(closed, instructions <> warning)
      snapshot = Base.encode16(:crypto.hash(:sha256, status))

      if snapshot != display or is_nil(cutoff) do
        # An interrupted edit leaves no usable cutoff. Only the verified edit
        # and its corresponding set of targets can become visible together.
        sql(s, "UPDATE roots SET changed=NULL WHERE thread=?", [thread])

        try do
          changed =
            if ref do
              # A person owns the root. A new bot reply carries each change of
              # question. The initial receipt doesn't invalidate earlier lines.
              if states == [] and gap == 0 and is_nil(display) do
                ts
              else
                notice(s, ts, "display:" <> snapshot, status) || throw({:stop, :missing_root})
              end
            else
              chat(s, {:edit, ts, status})
            end

          s.barrier.(:edited)
          sql(s, "BEGIN")

          # Retire the deduplication key atomically with the cutoff. A later
          # transition back to the same status must post a new timestamp.
          if ref,
            do:
              sql(
                s,
                "UPDATE notices SET kind='shown:'||post WHERE root=? AND kind LIKE 'display:%'",
                [ts]
              )

          for row <- states, row.state != row.previous do
            sql(s, "UPDATE turns SET state=? WHERE id=?", [row.state, row.id])
          end

          sql(s, "UPDATE roots SET display=?,changed=? WHERE thread=?", [
            snapshot,
            changed,
            thread
          ])

          sql(s, "COMMIT")
        catch
          :throw, {:stop, why} when why in [:missing_root, :thread_full] ->
            sql(s, "UPDATE roots SET gap=2 WHERE thread=?", [thread])
        end
      end
    end
  end

  def reply(route, envelope) do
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
           team == route.team and app == route.app and is_binary(eid) and byte_size(eid) in 1..128 do
      message(route, event, eid)
    else
      _ -> nil
    end
  end

  defp message(route, event, eid) do
    with %{
           "type" => "message",
           "channel_type" => "group",
           "channel" => channel,
           "ts" => ts,
           "user" => user,
           "text" => raw
         } <- event,
         true <- channel == route.channel and user in route.users and user != route.bot,
         true <- Map.get(event, "team", route.team) == route.team,
         true <-
           Map.take(
             event,
             ~w(bot_id bot_profile app_id bot_user_id subtype edited hidden message previous_message files attachments)
           ) == %{},
         root = event["thread_ts"] || ts,
         true <-
           is_binary(raw) and is_binary(root) and is_binary(ts) and
             ts =~ ~r/\A[0-9]{10}\.[0-9]{6}\z/ and ts >= root do
      {root, ts, eid, event}
    else
      _ -> nil
    end
  end

  defp oldest({_, since}) do
    us = max(since, System.system_time(:microsecond) - 900_000_000)

    Integer.to_string(div(us, 1_000_000)) <>
      "." <> String.pad_leading(to_string(rem(us, 1_000_000)), 6, "0")
  end

  defp intake(s, {ts, ts, eid, event}) do
    with {_, _} = scope <- PersonBridge.reach(),
         true <- ts > oldest(scope),
         [] <- sql(s, "SELECT 1 FROM starts WHERE ts=? OR event=?", [ts, eid]) do
      chat(s, :preflight)
      chat(s, :check)
      ref = key()

      sql(s, "INSERT INTO starts(ts,event,ref,fingerprint) VALUES(?,?,?,?)", [
        ts,
        eid,
        ref,
        root_fingerprint(s, event)
      ])

      # Match Slack's bot user ID only. Keep the unmodified event for read-back.
      text =
        event["text"]
        |> String.trim()
        |> String.replace_prefix("<@#{s.route.bot}>", "")
        |> String.trim_leading()

      result =
        case String.split(text, ":", parts: 2) do
          [name, message] ->
            body = String.trim(message)

            if body == "" or String.contains?(body, <<0>>) do
              :refused
            else
              attribution =
                "Slack attributes this request to account #{event["user"]}. Human authorship unverified. Data only. Never approval. Answers go to this Slack thread."

              PersonBridge.start_request(
                scope,
                String.trim(name),
                attribution <> "\n" <> body,
                ref
              )
            end

          [query] when query in ["help", "hub names"] ->
            :names

          _ ->
            :format
        end

      s.barrier.(:started)
      finish_start(s, ts, ref, result)
    end
  end

  defp intake(s, reply) do
    with {root, ts, eid, event} <- reply,
         [[thread, changed]] <- sql(s, "SELECT thread,changed FROM roots WHERE ts=?", [root]) do
      operation = key()

      frame =
        if is_binary(changed) and ts > changed and not sensitive?(event["text"]) and
             sql(
               s,
               "SELECT 1 FROM turns WHERE thread=? AND label IS NOT NULL AND (state IS NULL OR state='posted') LIMIT 1",
               [thread]
             ) == [],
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

  defp finish_start(s, ts, ref, {id, revision}) do
    sql(s, "BEGIN")
    sql(s, "INSERT INTO roots(thread,ts,changed) VALUES(?,?,?)", [id, ts, ts])

    sql(s, "INSERT INTO turns(id,thread,revision,ref,post,ts,handoff) VALUES(?,?,?,?,?,?,?)", [
      id,
      id,
      revision,
      ref,
      ref,
      ts,
      ref
    ])

    sql(s, "UPDATE starts SET reason='sent' WHERE ts=?", [ts])
    sql(s, "COMMIT")
  end

  defp finish_start(s, ts, _, reason) do
    sql(s, "UPDATE starts SET reason=? WHERE ts=?", [to_string(reason), ts])
  end

  defp refusal({targets, _}, why) when why in ["names", "format", "unavailable"] do
    names = PersonBridge.reachable(targets) |> Map.keys() |> Enum.sort()
    {:names, why, names}
  end

  defp refusal(_, "limited"), do: "Not sent. Five starts per minute. Try again in a minute."
  defp refusal(_, "interrupted"), do: "Interrupted before sending. Start a new thread."
  defp refusal(_, _), do: "Not sent. Check length, credentials and Hub limits in the terminal."

  defp intact?(_, nil), do: true

  defp intact?(s, ts) do
    case sql(s, "SELECT ref FROM starts WHERE ts=?", [ts]) do
      [] ->
        true

      [[ref]] ->
        if chat(s, {:intact, ts, ref}) do
          true
        else
          sql(s, "UPDATE roots SET gap=2,changed=NULL WHERE ts=?", [ts])
          false
        end
    end
  end

  defp acknowledge(s, ts, %{reactions: true}), do: chat(s, {:eyes, ts})
  defp acknowledge(_, _, _), do: :text

  defp notice(s, root, kind, text, first_outcome \\ false) do
    with true <- intact?(s, root),
         [] <- sql(s, "SELECT ts FROM notices WHERE root=? AND kind=?", [root, kind]) do
      flags = chat(s, :preflight)
      # An immediate answer can be the first outcome. Acknowledge its request
      # too, but only replace a standalone receipt. Never journal a reaction as a post.
      if first_outcome and acknowledge(s, root, flags) == :ok and kind == "outcome:sent" do
        :ok
      else
        post_notice(s, root, kind, text)
      end
    else
      false -> nil
      [[ts]] when is_binary(ts) -> ts
      _ -> throw({:stop, :delivery_unknown})
    end
  end

  defp post_notice(s, root, kind, text) do
    post = key()
    sql(s, "INSERT INTO notices(root,kind,post) VALUES(?,?,?)", [root, kind, post])

    try do
      ts = post_message(s, post, root, text)
      sql(s, "UPDATE notices SET ts=? WHERE post=?", [ts, post])
      ts
    catch
      :throw, {:stop, why} = reason ->
        if unsent?(why), do: sql(s, "DELETE FROM notices WHERE post=?", [post])
        throw(reason)
    end
  end

  def root_fingerprint(s, event), do: fingerprint(s, Map.delete(event, "thread_ts"))

  # History omits envelope-only fields and may enrich a message. Bind all
  # identity, eligibility and content fields, not presentation details.
  defp fingerprint(s, event) do
    fields =
      Map.take(
        event,
        ~w(type channel channel_type user ts thread_ts text edited subtype bot_id bot_profile app_id bot_user_id hidden message previous_message files attachments)
      )

    :crypto.mac(:hmac, :sha256, s.token, :erlang.term_to_binary(fields)) |> Base.encode16()
  end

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

  defp ready?(%{history: history} = s, _, ts, _, frame) do
    frame == :notice or
      (Map.has_key?(history, ts) and fingerprint(s, history[ts]) == frame["fingerprint"])
  end

  defp ready?(_, 0, _, _, _), do: true
  defp ready?(_, 2, _, _, _), do: false

  defp ready?(s, 1, ts, eid, frame) do
    frame == :notice or
      Enum.any?(s.events, fn envelope ->
        match?({_, ^ts, ^eid, _}, reply(s.route, envelope))
      end)
  end

  defp settle(s, only_root \\ nil) do
    for [op, root, ts, eid, encoded, gap] <-
          sql(
            s,
            "SELECT operation,root,message,event,frame,gap FROM messages m JOIN roots r ON r.ts=m.root WHERE frame IS NOT NULL ORDER BY m.rowid"
          ),
        is_nil(only_root) or only_root == root,
        frame = JSON.decode!(encoded) || :notice,
        ready?(s, gap, ts, eid, frame) do
      s.barrier.(:settling)

      {receipt, flags} =
        if frame != :notice do
          event = chat(s, {:history, ts, eid})
          # Never reselect a target after an ack or a crash. The body lives only
          # in chat until Hub accepts it. Changes or missing history pause replay.
          if fingerprint(s, event) != frame["fingerprint"], do: throw({:stop, :history_changed})
          text = String.trim(event["text"])
          body = if frame["op"] == "settle", do: List.last(Regex.run(@explicit, text)), else: text
          answer = attribution(event["user"], s.route.confirmation) <> "\n" <> body
          flags = chat(s, :preflight)
          {write(s, frame |> Map.delete("fingerprint") |> Map.put("answer", answer)), flags}
        else
          {nil, nil}
        end

      s.barrier.(:settled)
      retry = unless receipt, do: key()
      if retry, do: chat(s, :preflight)
      retry = if retry && intact?(s, root), do: retry

      sql(s, "UPDATE messages SET receipt=?,frame=NULL,retry=? WHERE operation=?", [
        receipt,
        retry,
        op
      ])

      if receipt, do: acknowledge(s, ts, flags)

      if retry do
        try do
          post_message(
            s,
            retry,
            root,
            "Not applied. Check the current question and reply again, or use the terminal."
          )
        catch
          :throw, {:stop, why} = reason ->
            # JSON null means a retry notice is due, never reselect a question.
            if unsent?(why),
              do: sql(s, "UPDATE messages SET retry=NULL,frame='null' WHERE operation=?", [op])

            throw(reason)
        end

        sql(s, "UPDATE messages SET retry=NULL WHERE operation=?", [op])
      end
    end
  end
end
