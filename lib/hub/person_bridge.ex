defmodule Hub.PersonBridge do
  @moduledoc false
  # The supervised bridge owns the grant table. With no enrollment nothing is marked.
  import Ecto.Query
  alias Hub.{Call, Endpoint, Event}

  @max_bytes 4_096
  @refused {:error, "bridge read refused"}

  # Only whoami gets the caller's route. The public directory needs no name secret.
  # Never expose a grant, its audience or the verification details to the client.
  def people(%{kind: "session", name: caller}) do
    names =
      Hub.repo().all(
        from e in Endpoint,
          where: e.kind == "session" and e.harness == "person" and e.name != ^caller,
          order_by: e.name,
          select: e.name
      )

    for name <- names do
      route =
        with %{callers: callers} = grant <- lookup(name),
             true <- allowed?(callers, caller) and registered?(grant) do
          chat_route()
        else
          _ -> "mailbox"
        end

      %{name: name, route: route}
    end
  end

  def people(_), do: []

  # The actual question must have been marked in this enrollment, even if the
  # caller could start a new chat now. A handoff records acceptance, not a read.
  def question_route(%Call{} = c) do
    cond do
      c.status == "delivered" and
          Hub.repo().exists?(
            from e in Event,
              where: e.call_id == ^c.id and e.kind in ["delivered", "bridge_handoff"],
              where: e.sender_via == "person_bridge"
          ) ->
        "accepted"

      sensitive?(c.body) ->
        "mailbox"

      grant = lookup(c.to_name) ->
        marked =
          from q in eligible(grant),
            join: e in Event,
            on: e.call_id == q.id and e.kind == "request",
            where: q.id == ^c.id and q.body == e.body,
            where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^grant.generation

        if registered?(grant) and Hub.repo().exists?(marked), do: chat_route(), else: "mailbox"

      true ->
        "mailbox"
    end
  end

  defp chat_route do
    case Hub.Slack.snapshot() do
      %{connected: true, private: true, unshared: true, membership: true} -> "chat"
      _ -> "chat_paused"
    end
  end

  # Called inside the opening transaction, never by a subsequent delivery.
  def mark(meta, %{person: true}, %Call{} = call) do
    with %{} = grant <- lookup(call.to_name),
         true <- call.from_kind == "session" and is_nil(call.to_session),
         true <- is_nil(call.origin_host) and is_nil(call.origin_call_id),
         true <- byte_size(call.body) <= @max_bytes,
         true <- registered?(grant),
         {thread, started} <- thread(call, grant),
         true <- if(started, do: not sensitive?(call.body), else: permitted?(grant, call)) do
      ref = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      Map.put(meta, :bridge, %{generation: grant.generation, ref: ref, thread: thread})
    else
      _ -> meta
    end
  end

  def mark(meta, _, _), do: meta

  def sensitive?(text) do
    Regex.match?(
      ~r/(?:xox[a-z]-|xapp-|xwfp-|Bearer\s+|-----BEGIN [^\r\n]*(?:PRIVATE KEY|-----))/i,
      text
    ) or
      Regex.match?(~r/(?:gh[pousr]_|github_pat_|(?<![a-zA-Z0-9])sk-)[a-zA-Z0-9_-]{16,}/, text) or
      Regex.match?(~r/(?:AKIA|ASIA)[A-Z0-9]{16}/, text)
  end

  # A fresh enrollment never inherits permission to start conversations. Serialize
  # the change with starts on the same ledger, including during a disconnect.
  def reach do
    with %{callers: _} = g <- lookup(:grant),
         %Event{meta: %{"targets" => targets}} = event when targets != "off" <- reach_event(g) do
      {targets, DateTime.to_unix(event.inserted_at, :microsecond)}
    else
      _ -> nil
    end
  end

  defp reach_event(g) do
    Hub.repo().one(
      from e in Event,
        where: e.id > ^g.floor and e.kind == "bridge_reach",
        where: fragment("json_extract(?, '$.generation')", e.meta) == ^g.generation,
        order_by: [desc: e.id],
        limit: 1
    )
  end

  def set_reach(targets) do
    with %{callers: _} = g <- lookup(:grant),
         true <- registered?(g),
         true <-
           targets in ["off", "all"] or
             (is_list(targets) and targets != [] and
                Enum.all?(targets, fn name ->
                  is_binary(name) and name =~ Hub.name_format() and not sensitive?(name) and
                    name != g.person
                end)) do
      Hub.log(nil, "bridge_reach", %{kind: "hub", principal: "slack"}, nil, %{
        generation: g.generation,
        targets: targets
      })

      {:ok, %{status: if(targets == "off", do: "off", else: "enabled")}}
    else
      _ -> {:error, :invalid_reach}
    end
  end

  defp allowed?(callers, name), do: callers == "all" or name in callers

  def reachable(targets) do
    for name <- Hub.Presence.online_names(),
        allowed?(targets, name) and name =~ Hub.name_format() and
          not sensitive?(name),
        {:ok, %{kind: "session"} = target} <- [Hub.resolve(name)],
        !target[:person],
        [%{number: number}] <- [Hub.Presence.sessions(name).sessions],
        into: %{},
        do: {name, number}
  end

  # The sidecar reserves the Slack timestamp before this transaction. On a crash
  # it looks up the receipt rather than choosing a potentially different session.
  def start_request({targets, _} = scope, name, body, ref) do
    with %{callers: _} = g <- lookup(:grant),
         true <- byte_size(body) <= @max_bytes and not sensitive?(body),
         number when is_binary(number) <- reachable(targets)[name] || :unavailable,
         attrs = %{
           from: %{name: g.person, kind: "session", via: "person_bridge"},
           to: name,
           session: number,
           body: body,
           hop: 1
         },
         {:ok, %{call: call, receipt: event}} <-
           Ecto.Multi.new()
           |> Hub.open_call_multi(:call, attrs)
           |> Ecto.Multi.run(:receipt, fn repo, %{call: call} ->
             since = DateTime.add(g.clock.(), -60, :second)

             recent =
               from e in Event,
                 where: e.id > ^g.floor and e.kind == "bridge_start" and e.inserted_at > ^since,
                 where:
                   fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation

             cond do
               lookup(:grant) != g or not registered?(g) or reach() != scope ->
                 {:error, :disabled}

               call.to_session != number or reachable([name])[name] != number ->
                 {:error, :unavailable}

               repo.aggregate(recent, :count) >= 5 ->
                 {:error, :limited}

               true ->
                 marker = %{generation: g.generation, ref: ref, thread: call.id}

                 {:ok,
                  Hub.log(call.id, "bridge_start", %{kind: "hub", principal: "slack"}, nil, %{
                    bridge: marker
                  })}
             end
           end)
           |> Hub.repo().transaction(mode: :immediate) do
      Hub.dispatch_async(call)
      {call.id, event.id}
    else
      {:error, :receipt, reason, _} -> reason
      :unavailable -> :unavailable
      _ -> :refused
    end
  end

  def started(ref) do
    with %{callers: _} = g <- lookup(:grant), true <- registered?(g) do
      Hub.repo().one(
        from e in Event,
          where: e.id > ^g.floor and e.kind == "bridge_start",
          where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
          where: fragment("json_extract(?, '$.bridge.ref')", e.meta) == ^ref,
          select: {e.call_id, e.id}
      )
    end
  end

  def outcome(id, revision, ref) do
    with %{callers: _} = g <- lookup(:grant),
         true <- registered?(g),
         %Event{
           kind: "bridge_start",
           call_id: ^id,
           meta: %{"bridge" => %{"generation" => generation, "ref" => ^ref}}
         }
         when generation == g.generation <- Hub.repo().get(Event, revision),
         %Call{from_name: person, from_via: "person_bridge"} = c when person == g.person <-
           Hub.repo().get(Call, id) do
      cond do
        c.status in Call.open_statuses() ->
          {"sent", nil}

        c.status not in ["answered", "failed"] ->
          {c.status, nil}

        c.answer_from != c.to_name or not is_binary(c.answer) or byte_size(c.answer) > @max_bytes or
            sensitive?(c.answer) ->
          {"withheld", nil}

        true ->
          {c.status, c.answer}
      end
    else
      _ -> throw({:stop, :grant})
    end
  end

  defp permitted?(%{callers: callers}, c),
    do: allowed?(callers, c.from_name) and not sensitive?(c.body)

  # The source trial can also constrain the grant to one session and exact texts.
  defp permitted?(g, c),
    do:
      c.from_name == g.caller and c.from_session == g.session and
        :crypto.hash(:sha256, c.body) in g.questions

  # Copy the root from the immediately preceding enrolled event. Delegation
  # (parent_call_id) and historical or unshared chains never grant access.
  defp thread(%Call{re_call_id: nil, status: "said"}, _), do: nil
  defp thread(%Call{re_call_id: nil, id: id}, _), do: {id, false}

  defp thread(%Call{re_call_id: id, from_name: name, from_session: number}, g) do
    # A different session of an allowed name can start another thread but
    # cannot change the destination of a line in an existing conversation.
    case Hub.repo().one(
           from e in Event,
             join: root in Call,
             on: root.id == fragment("json_extract(?, '$.bridge.thread')", e.meta),
             where: e.call_id == ^id and e.kind in ["request", "line", "bridge_start"],
             where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
             select: {root.id, root.from_name, root.from_session, root.to_name, root.to_session}
         ) do
      {thread, ^name, ^number, _, _} -> {thread, false}
      {thread, person, _, ^name, ^number} when person == g.person -> {thread, true}
      _ -> nil
    end
  end

  def handle(%{"type" => "person_bridge", "version" => 1, "grant" => token} = frame)
      when is_binary(token) and byte_size(token) == 43 do
    with %{} = grant <- lookup(:grant),
         true <- :crypto.hash_equals(grant.digest, :crypto.hash(:sha256, token)) do
      perform(grant, Map.drop(frame, ["type", "version", "grant"]))
    else
      _ -> @refused
    end
  end

  def handle(_), do: @refused

  defp perform(
         grant,
         %{
           "op" => "list",
           "after" => cursor,
           "limit" => limit
         } = frame
       )
       when map_size(frame) == 3 and
              cursor in 0..9_223_372_036_854_775_807 and limit in 1..50 do
    with rows <- page(grant, cursor, limit + 1),
         true <- registered?(grant),
         ^grant <- lookup(:grant) do
      {items, rest} = Enum.split(rows, limit)
      next = if rest != [], do: List.last(items).id
      {:ok, %{type: "person_page", version: 1, items: items, next: next}}
    else
      _ -> @refused
    end
  end

  defp perform(g, %{"op" => "state", "id" => id, "revision" => revision, "ref" => ref} = f)
       when map_size(f) == 4 do
    with true <- Hub.call_id?(id) and Hub.call_id?(revision) and opaque?(ref),
         true <- registered?(g),
         {status, deadline, thread} <- turn(g, id, revision, ref),
         ^g <- lookup(:grant) do
      state =
        cond do
          status not in Call.open_statuses() -> status
          DateTime.compare(deadline, g.clock.()) != :gt -> "expired"
          Hub.repo().exists?(from c in eligible(g), where: c.id == ^id) -> "waiting"
          true -> "terminal"
        end

      {:ok, %{type: "person_state", version: 1, state: state, thread: thread}}
    else
      _ -> @refused
    end
  end

  defp perform(g, %{"id" => id, "revision" => revision, "ref" => ref, "post" => post} = frame) do
    with true <- Hub.call_id?(id) and Hub.call_id?(revision) and opaque?(ref) and opaque?(post),
         {operation, text, mode} <- operation(frame),
         {:ok, {receipt, dispatch}} <-
           Hub.repo().transaction(
             fn ->
               write(g, id, revision, ref, post, operation, text, mode)
             end,
             mode: :immediate
           ) do
      case dispatch do
        true -> Hub.dispatch_async(id)
        %Call{} = line -> Hub.show_lines([line])
        false -> :ok
      end

      {:ok, %{type: "person_receipt", version: 1, receipt: receipt}}
    else
      _ -> @refused
    end
  end

  defp perform(_, _), do: @refused

  defp opaque?(s), do: is_binary(s) and byte_size(s) == 32 and s =~ ~r/\A[A-Za-z0-9_-]+\z/

  # The stable post key is itself the handoff's operation ID. A reply must have its own.
  defp operation(%{"op" => "handoff", "post" => post} = f) when map_size(f) == 5,
    do: {post, nil, "handoff"}

  defp operation(%{"op" => mode, "operation" => op, "answer" => text} = f)
       when mode in ["settle", "sole", "line"] and map_size(f) == 7 and is_binary(text) and
              byte_size(text) <= @max_bytes do
    if opaque?(op) and String.trim(text) != "" and not String.contains?(text, <<0>>),
      do: {op, text, mode}
  end

  defp operation(_), do: nil

  # BEGIN IMMEDIATE precedes every decision, including retries. The offline trial
  # checks every target since enrollment for duplicate operation IDs.
  defp write(g, id, revision, ref, post, operation, text, mode) do
    repo = Hub.repo()
    unless lookup(:grant) == g and registered?(g), do: repo.rollback(:refused)

    key = %{
      "mode" => mode,
      "generation" => g.generation,
      "ref" => ref,
      "revision" => revision,
      "post" => post,
      "operation" => operation
    }

    previous =
      repo.one(
        from e in Event,
          where: e.id > ^g.floor,
          where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
          where: fragment("json_extract(?, '$.bridge.operation')", e.meta) == ^operation
      )

    result =
      case previous do
        %Event{call_id: ^id, body: ^text, meta: %{"bridge" => ^key, "receipt" => receipt}} ->
          {receipt, false}

        nil ->
          commit_new(g, id, key, text)

        _ ->
          repo.rollback(:refused)
      end

    # Recheck after the ledger read or write, including for exact retries.
    if lookup(:grant) != g, do: repo.rollback(:refused)
    result
  end

  defp turn(g, id, revision, ref) do
    Hub.repo().one(
      from c in Call,
        join: e in Event,
        on: e.call_id == c.id and e.kind == "request",
        where: c.id == ^id and e.id == ^revision and c.to_name == ^g.person and c.body == e.body,
        where: c.from_kind == "session" and is_nil(c.origin_host) and is_nil(c.origin_call_id),
        where: fragment("json_extract(?, '$.bridge.ref')", e.meta) == ^ref,
        where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
        select: {c.status, c.deadline_at, fragment("json_extract(?, '$.bridge.thread')", e.meta)}
    )
  end

  # The Slack snapshot is only a suggestion. A new question or a terminal
  # answer between intake and commit must never change the selected operation.
  defp check_waiting(g, thread, expected) do
    now = g.clock.()

    open =
      Hub.repo().all(
        from c in eligible(g),
          hints: ["INDEXED BY hub_calls_to_name_status_index"],
          join: e in Event,
          on: e.call_id == c.id and e.kind == "request",
          where: c.status in ^Call.open_statuses() and c.body == e.body and c.deadline_at > ^now,
          where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
          where: fragment("json_extract(?, '$.bridge.thread')", e.meta) == ^thread,
          select: c.id,
          limit: 2
      )

    if open != expected, do: Hub.repo().rollback(:refused)
  end

  defp commit_new(g, id, key, text) do
    repo = Hub.repo()
    binding = %{key | "operation" => key["post"], "mode" => "handoff"}

    handoff =
      repo.one(
        from e in Event,
          where: e.call_id == ^id and e.kind in ["delivered", "bridge_handoff"],
          where: fragment("json_extract(?, '$.bridge.post') IS NOT NULL", e.meta),
          select: e.meta
      )

    start? =
      key["mode"] == "line" and key["post"] == key["ref"] and
        started(key["ref"]) == {id, key["revision"]}

    unless start? do
      case {text, handoff} do
        {nil, nil} -> :ok
        {answer, %{"bridge" => ^binding}} when is_binary(answer) -> :ok
        _ -> repo.rollback(:refused)
      end
    end

    request =
      from e in Event,
        where: e.id == ^key["revision"] and e.call_id == ^id and e.kind == "request",
        where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
        where: fragment("json_extract(?, '$.bridge.ref')", e.meta) == ^key["ref"],
        select: e.body

    target =
      from c in eligible(g),
        where: c.id == ^id and c.status in ^Call.open_statuses() and c.body in subquery(request)

    receipt = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    meta = %{bridge: key, receipt: receipt, how: "bridge"}
    by = %{kind: "endpoint", principal: g.person, via: "person_bridge"}

    case key["mode"] do
      "line" ->
        thread = if start?, do: id, else: elem(turn(g, id, key["revision"], key["ref"]), 2)
        check_waiting(g, thread, [])
        origin = repo.get!(Call, thread)

        {name, session} =
          if origin.from_name == g.person,
            do: {origin.to_name, origin.to_session},
            else: {origin.from_name, origin.from_session}

        attrs = %{
          from: %{name: g.person, kind: "session", via: "person_bridge"},
          body: text,
          re_call_id: id,
          bridge_session: session,
          bridge_thread: %{generation: g.generation, thread: thread}
        }

        case Hub.say(attrs, [name]) do
          {:ok, [line]} ->
            Hub.log(id, "bridge_line", by, text, Map.put(meta, :line_id, line.id))
            {receipt, line}

          _ ->
            repo.rollback(:refused)
        end

      mode when mode in ["settle", "sole"] ->
        if mode == "sole" do
          {_, _, thread} = turn(g, id, key["revision"], key["ref"])
          check_waiting(g, thread, [id])
        end

        now = g.clock.()
        query = from c in target, where: c.deadline_at > ^now

        {count, _} =
          repo.update_all(query,
            set: [
              status: "answered",
              answer: text,
              answer_from: g.person,
              answer_via: by.via,
              answered_at: now,
              next_attempt_at: now,
              updated_at: now
            ]
          )

        if count != 1, do: repo.rollback(:refused)
        Hub.log(id, "answered", by, text, meta)
        {receipt, true}

      "handoff" ->
        status = repo.one(from c in target, select: c.status)
        now = g.clock.()
        query = from c in target, where: c.deadline_at > ^now

        case status do
          "pending" ->
            {count, _} =
              repo.update_all(query,
                set: [status: "delivered", delivered_at: now, updated_at: now]
              )

            if count != 1, do: repo.rollback(:refused)
            Hub.log(id, "delivered", by, nil, meta)

          "delivered" ->
            if not repo.exists?(query), do: repo.rollback(:refused)
            Hub.log(id, "bridge_handoff", by, nil, meta)

          _ ->
            repo.rollback(:refused)
        end

        {receipt, false}
    end
  end

  defp lookup(key) do
    with table when table != :undefined <- :ets.whereis(__MODULE__),
         [{_, grant}] <- :ets.lookup(table, key),
         true <- is_nil(grant.expires) or System.system_time(:millisecond) < grant.expires do
      grant
    else
      _ -> nil
    end
  rescue
    # The grant owner can stop between whereis and lookup.
    ArgumentError -> nil
  end

  @doc false
  def registered?(%{callers: _} = g) do
    Hub.repo().exists?(
      from r in Endpoint,
        where: r.id == ^g.reader_id and r.name == ^g.person and r.harness == "person",
        where: r.kind == "session" and r.secret_hash == ^g.reader_hash
    )
  end

  def registered?(g) do
    Hub.repo().exists?(
      from r in Endpoint,
        join: w in Endpoint,
        on: w.id == ^g.writer_id,
        where: r.id == ^g.reader_id and r.name == ^g.person and r.harness == "person",
        where: r.kind == "session" and r.secret_hash == ^g.reader_hash,
        where: w.name == ^g.caller and w.kind == "session" and w.secret_hash == ^g.writer_hash
    )
  end

  # Apply the same exclusions to the UPDATE as to the page, including old notes and holds.
  defp eligible(g) do
    from c in Call,
      as: :question,
      where: c.to_name == ^g.person and c.to_kind == "session" and is_nil(c.to_session),
      where: c.from_kind == "session",
      where: is_nil(c.origin_host) and is_nil(c.origin_call_id) and is_nil(c.held_at),
      where:
        not exists(
          from n in Event,
            where: n.call_id == parent_as(:question).id and n.kind in ["note", "held"],
            select: 1
        )
  end

  defp page(g, cursor, count) do
    Hub.repo().all(
      from c in eligible(g),
        # Otherwise SQLite walks every local call via the two NULL origin columns.
        hints: ["INDEXED BY hub_calls_to_name_status_index"],
        join: e in Event,
        on: e.call_id == c.id and e.kind in ["request", "line"],
        where: c.status in ^["said" | Call.open_statuses()],
        where: c.id > ^cursor and c.deadline_at > ^DateTime.utc_now(),
        where: fragment("json_extract(?, '$.bridge.generation')", e.meta) == ^g.generation,
        where: c.body == e.body,
        order_by: c.id,
        limit: ^count,
        select: %{
          kind: e.kind,
          thread: fragment("json_extract(?, '$.bridge.thread')", e.meta),
          ref: fragment("json_extract(?, '$.bridge.ref')", e.meta),
          id: c.id,
          revision: e.id,
          deadline: c.deadline_at,
          text: c.body
        }
    )
  end
end
