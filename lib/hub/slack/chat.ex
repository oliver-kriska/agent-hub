defmodule Hub.Slack.Chat do
  @moduledoc false
  alias Hub.Slack.{Format, Store, Threads}

  def verify(m, transport) do
    names = if m["callers"] == "all", do: [], else: m["callers"]
    users = m["users"]

    require!(
      is_list(names) and (names != [] or m["callers"] == "all") and
        Enum.all?(
          [m["person"] | names],
          &(is_binary(&1) and &1 =~ Hub.name_format() and not Hub.PersonBridge.sensitive?(&1))
        ) and
        is_list(users) and users != [] and Enum.all?(users, &user?/1) and
        is_binary(m["channel"]) and m["channel"] =~ ~r/\A[CG][A-Z0-9]+\z/ and
        (is_nil(m["days"]) or (is_integer(m["days"]) and m["days"] > 0)) and
        Enum.all?(
          [m["bot_token"], m["app_token"]],
          &(is_binary(&1) and byte_size(&1) in 1..4096 and not String.contains?(&1, ["\n", "\r"]))
        ),
      :invalid_setup
    )

    s = %{transport: transport, bot_token: m["bot_token"], app_token: m["app_token"]}
    auth = api(s, "auth.test", %{})
    bot = auth["user_id"]
    team = auth["team_id"]

    require!(
      user?(bot) and bot not in users and is_binary(team) and team =~ ~r/\AT[A-Z0-9]+\z/ and
        is_binary(auth["bot_id"]) and auth["bot_id"] =~ ~r/\AB[A-Z0-9]+\z/,
      :identity
    )

    {pid, app} = connect(s)
    send(pid, :stop)
    require!(app =~ ~r/\AA[A-Z0-9]+\z/ and Map.get(auth, "app_id", app) == app, :app_mismatch)

    route = %{
      team: team,
      bot: bot,
      bot_id: auth["bot_id"],
      app: app,
      channel: m["channel"],
      users: users,
      confirmation: false
    }

    route = Map.put(route, :members, members(Map.put(s, :route, route)))
    require!(Enum.all?([bot | users], &(&1 in route.members)), :membership)
    audience!(Map.put(s, :route, route))
    # The second verification must match what the operator actually saw.
    binding =
      Threads.binding(m["bot_token"], {route, Map.take(m, ~w(person app_token callers days))})

    {route, binding}
  end

  def connect(s) do
    {:ok, pid} = s.transport.start_link(self(), s.app_token)

    receive do
      {:slack, ^pid, {:hello, app}} -> {pid, app}
      {:slack, ^pid, {:error, why}} -> throw({:stop, why})
    after
      30_000 ->
        send(pid, :stop)
        throw({:stop, :hello_timeout})
    end
  end

  defp user?(id), do: is_binary(id) and id =~ ~r/\A[UW][A-Z0-9]+\z/

  defp api(s, method, params, retry? \\ true) do
    case s.transport.api(s.bot_token, method, params) do
      {:ok, map} ->
        map

      # Restarting at page one can starve later pages and roots. Retry the
      # exact read once during reconnect. Off can still interrupt this worker.
      {:error, {:rate_limit, seconds} = why}
      when retry? and seconds <= 60 and is_map_key(s, :reconnect) and
             method in ["conversations.history", "conversations.replies"] ->
        socket = s.socket

        receive do
          {:slack, ^socket, {:error, _}} -> throw({:stop, why})
        after
          seconds * 1000 -> request(s, :check)
        end

        api(s, method, params, false)

      {:error, reason} ->
        throw({:stop, reason})
    end
  end

  defp require!(true, _), do: :ok
  defp require!(_, reason), do: throw({:stop, reason})

  defp members(s) do
    ids = pages(s, "conversations.members", "members", %{}) |> Enum.uniq() |> Enum.sort()
    require!(Enum.all?(ids, &user?/1), :membership)
    ids
  end

  def audience(s) do
    r = s.route
    info = api(s, "conversations.info", %{"channel" => r.channel})
    c = info["channel"]

    require!(
      is_map(c) and c["id"] == r.channel and Map.get(c, "context_team_id", r.team) == r.team and
        c["is_archived"] != true and c["is_im"] != true and c["is_mpim"] != true,
      :channel
    )

    %{
      reactions: info[:reactions] == true,
      private: c["is_private"] == true,
      unshared:
        c["is_shared"] == false and c["is_ext_shared"] == false and
          c["is_org_shared"] != true and c["is_pending_ext_shared"] != true and
          c["pending_shared"] in [nil, []],
      membership: c["is_member"] == true and members(s) == r.members
    }
  end

  def audience!(s) do
    flags = audience(s)
    require!(flags.private and flags.unshared and flags.membership, :audience)
    flags
  end

  defp pages(s, method, key, params, left \\ 10) do
    require!(left > 0, :history_gap)
    args = Map.merge(params, %{"channel" => s.route.channel, "limit" => 100})
    response = api(s, method, args)
    values = response[key]
    require!(is_list(values), :history_gap)
    metadata = response["response_metadata"]
    require!(is_nil(metadata) or is_map(metadata), :invalid_response)

    case metadata["next_cursor"] do
      empty when empty in [nil, ""] ->
        require!(response["has_more"] != true, :history_gap)
        values

      cursor when is_binary(cursor) ->
        values ++ pages(s, method, key, Map.put(params, "cursor", cursor), left - 1)

      _ ->
        throw({:stop, :invalid_response})
    end
  end

  def request(s, :read), do: s.events
  def request(s, {:ack, id}), do: send(s.socket, {:ack, id})

  def request(s, :check) do
    require!(Process.alive?(s.socket), :disconnected)
    require!(is_nil(s.expires) or System.system_time(:millisecond) < s.expires, :expired)
  end

  def request(s, :preflight), do: audience!(s)

  # Best effort only. Keep Retry-After local to this worker and this method:
  # neither sleep nor reconnect the whole bridge for a missed acknowledgment.
  def request(s, {:eyes, ts}) do
    request(s, :check)
    now = System.monotonic_time(:millisecond)

    if Process.get({__MODULE__, :eyes_after}, now) <= now do
      params = %{"channel" => s.route.channel, "timestamp" => ts, "name" => "eyes"}

      case s.transport.api(s.bot_token, "reactions.add", params) do
        {:error, :missing_scope} ->
          :text

        {:error, {:rate_limit, seconds}} ->
          Process.put(
            {__MODULE__, :eyes_after},
            System.monotonic_time(:millisecond) + seconds * 1000
          )

          :ok

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  def request(s, {:intact, ts, ref}), do: root(s, ts, ref) != nil

  def request(s, {:post, key, root, content}) do
    reply =
      write(s, "chat.postMessage", fn mode ->
        {preview, blocks} = Format.post(key, content, mode)
        params = payload(s, preview, blocks)
        if root, do: Map.put(params, "thread_ts", root), else: params
      end)

    require!(reply["channel"] == s.route.channel and stamp?(reply["ts"]), :delivery_unknown)
    reply["ts"]
  end

  def request(s, {:edit, ts, status}) do
    [[key]] = Store.sql(s, "SELECT post FROM turns WHERE ts=?", [ts])
    original = root(s, ts, key) || throw({:stop, :missing_root})

    if display(original) != digest(status) do
      # Keep the opening Slack accepted, even when the new status is refused.
      # Replacing a rich opening with plain sections can cause block_mismatch.
      blocks = Enum.reject(original["blocks"], &status?/1)
      audience!(s)

      write(s, "chat.update", fn mode ->
        {preview, updates} = Format.status(status, digest(status), mode)
        Map.put(payload(s, preview, blocks ++ updates), "ts", ts)
      end)
    end

    updated = root(s, ts, key) || throw({:stop, :missing_root})
    changed = get_in(updated, ["edited", "ts"])

    require!(
      display(updated) == digest(status) and stamp?(changed) and changed > ts,
      :edit_failed
    )

    changed
  end

  def request(s, {:recover, key}) do
    [[parent]] =
      Store.sql(
        s,
        """
        SELECT r.ts FROM turns t LEFT JOIN roots r ON r.thread=t.thread WHERE t.post=?
        UNION ALL SELECT root FROM messages WHERE retry=?
        UNION ALL SELECT root FROM notices WHERE post=?
        """,
        [key, key, key]
      )

    messages =
      if parent, do: replies(s, parent), else: pages(s, "conversations.history", "messages", %{})

    case for(m <- messages, own?(s, m, key) and parent?(m, parent), do: m["ts"]) do
      [ts] -> ts
      _ -> throw({:stop, :delivery_unknown})
    end
  end

  def request(s, {:history, ts, eid}) do
    [[parent]] = Store.sql(s, "SELECT root FROM messages WHERE message=? AND event=?", [ts, eid])
    {_, post, _} = mapping(s, parent)
    require!(root(s, parent, post) != nil, :missing_root)

    event =
      Enum.find_value(s.events, fn envelope ->
        payload = envelope["payload"]
        if payload["event_id"] == eid and payload["event"]["ts"] == ts, do: payload["event"]
      end)

    event || get_in(s, [:history, ts]) ||
      case Enum.find(replies(s, parent), &(&1["ts"] == ts)) do
        nil -> throw({:stop, :history_gap})
        m -> normalize(s, m)
      end
  end

  def request(s, {:roots, oldest}) do
    request(s, :check)

    pages(s, "conversations.history", "messages", %{"oldest" => oldest})
    |> Enum.filter(&(parent?(&1, nil) and stamp?(&1["ts"]) and &1["ts"] > oldest))
    |> Enum.sort_by(& &1["ts"])
    |> Enum.map(&normalize(s, &1))
  catch
    :throw, {:stop, why} when why in [:slack_error, :history_gap] -> :unavailable
  end

  def request(s, {:since, root, oldest}) do
    request(s, :check)
    {_, post, _} = mapping(s, root)
    require!(root(s, root, post) != nil, :missing_root)

    pages(s, "conversations.replies", "messages", %{"ts" => root, "oldest" => oldest})
    |> Enum.filter(&(parent?(&1, root) and stamp?(&1["ts"]) and &1["ts"] > oldest))
    |> Enum.sort_by(& &1["ts"])
    |> Enum.map(&normalize(s, &1))
  catch
    :throw, {:stop, :missing_root} -> :missing_root
    :throw, {:stop, why} when why in [:slack_error, :history_gap] -> :unavailable
  end

  defp normalize(s, m) do
    m |> Map.put_new("channel", s.route.channel) |> Map.put_new("channel_type", "group")
  end

  defp parent?(m, nil), do: m["thread_ts"] in [nil, m["ts"]]
  defp parent?(m, ts), do: m["thread_ts"] == ts and m["ts"] != ts

  # One serial worker per connection. A fresh worker tries formatting again.
  def formatting, do: Process.get({__MODULE__, :formatting}, "enabled")

  defp write(s, method, render) do
    mode = formatting()
    params = render.(mode)
    request(s, :check)

    try do
      api(s, method, params)
    catch
      :throw, {:stop, :blocks_refused} when mode == "enabled" ->
        Process.put({__MODULE__, :formatting}, "refused")
        send(s.owner_pid, {:health, self(), %{formatting: "refused"}})

        # Nothing was sent yet. Only a failure of the second write itself
        # can be ambiguous and require recovery from Slack history.
        plain = render.("refused")

        try do
          audience!(s)
          if recheck = s[:before_retry], do: recheck.()
        catch
          :throw, {:stop, why} -> throw({:stop, {:preflight, why}})
        end

        request(s, :check)
        api(s, method, plain)
    end
  end

  defp payload(s, preview, blocks),
    do: %{
      "channel" => s.route.channel,
      "blocks" => blocks,
      "text" => preview,
      "parse" => "none",
      "mrkdwn" => false,
      "unfurl_links" => false,
      "unfurl_media" => false
    }

  defp stamp?(ts), do: is_binary(ts) and ts =~ ~r/\A[0-9]{10}\.[0-9]{6}\z/
  defp status?(m), do: String.starts_with?(m["block_id"] || "", "status:")
  defp digest(text), do: Base.encode16(:crypto.hash(:sha256, text))

  defp display(m) do
    blocks = Enum.filter(m["blocks"], &status?/1)
    parts = Enum.map(blocks, &Format.read_status/1)

    if parts != [] and Enum.all?(parts, &is_binary/1) do
      hash = digest(Enum.join(parts))

      if Enum.all?(Enum.with_index(blocks), fn {block, i} ->
           block["block_id"] == Format.status_id(hash, i)
         end),
         do: hash
    end
  end

  defp own?(s, m, key) do
    r = s.route

    stamp?(m["ts"]) and m["bot_id"] == r.bot_id and
      (m["app_id"] || m["bot_profile"]["app_id"]) == r.app and
      match?([_ | _], m["blocks"]) and hd(m["blocks"])["block_id"] == "hub:#{key}:0"
  end

  defp root(s, ts, key) do
    res =
      api(s, "conversations.history", %{
        "channel" => s.route.channel,
        "latest" => ts,
        "inclusive" => true,
        "limit" => 1
      })

    require!(
      is_list(res["messages"]) and Enum.all?(res["messages"], &is_map/1),
      :invalid_response
    )

    case Store.sql(s, "SELECT fingerprint FROM starts WHERE ts=? AND ref=?", [ts, key]) do
      [] ->
        Enum.find(res["messages"], &(&1["ts"] == ts and own?(s, &1, key)))

      [[hash]] ->
        Enum.find(res["messages"], fn m ->
          m["ts"] == ts and parent?(m, nil) and Map.get(m, "team", s.route.team) == s.route.team and
            Threads.root_fingerprint(s, normalize(s, m)) == hash
        end)
    end
  end

  defp replies(s, ts), do: pages(s, "conversations.replies", "messages", %{"ts" => ts})

  defp mapping(s, ts) do
    [[thread, post, display]] =
      Store.sql(
        s,
        "SELECT r.thread,t.post,r.display FROM roots r JOIN turns t ON t.ts=r.ts WHERE r.ts=?",
        [ts]
      )

    {thread, post, display}
  end

  def check(s, id) do
    Store.own(s.path, Threads.binding(s.token, s.route), fn lease ->
      case Store.sql(
             lease,
             "SELECT r.ts,t.state FROM turns t JOIN roots r ON t.thread=r.thread WHERE t.id=?",
             [id]
           ) do
        [] ->
          %{call_id: id, root: false, state: "unknown"}

        [[ts, state]] ->
          {thread, post, expected} = mapping(lease, ts)
          s = Map.merge(s, lease)
          message = root(s, ts, post)

          outcome =
            case Store.sql(lease, "SELECT revision,state FROM turns WHERE id=? AND post=ref", [
                   thread
                 ]) do
              [[revision, previous]] ->
                {latest, _} = Hub.PersonBridge.outcome(thread, revision, post)
                {latest, latest == previous}

              [] ->
                nil
            end

          seen =
            Store.sql(lease, "SELECT message FROM messages WHERE root=?", [ts]) |> List.flatten()

          expected_replies =
            for [reply] <-
                  Store.sql(lease, "SELECT ts FROM turns WHERE thread=? AND ts!=?", [thread, ts]),
                do: reply

          notices = Store.sql(lease, "SELECT ts,post FROM notices WHERE root=?", [ts])
          states = Threads.states(s, thread)
          turn = Enum.find(states, &(&1.id == id))

          current =
            message != nil and expected != nil and
              if(outcome, do: elem(outcome, 1), else: display(message) == expected) and
              Enum.all?(states, &(&1.previous == &1.state))

          result = %{
            call_id: id,
            state:
              cond do
                turn -> turn.state
                outcome && thread == id -> elem(outcome, 0)
                true -> state || "pending"
              end,
            root: message != nil,
            current: current,
            seen: length(seen)
          }

          if message do
            try do
              messages = replies(s, ts) |> Enum.filter(&parent?(&1, ts))
              remote = Enum.map(messages, & &1["ts"])

              confirmed =
                Enum.all?(notices, fn [stamp, key] ->
                  Enum.any?(messages, &(&1["ts"] == stamp and own?(s, &1, key)))
                end)

              Map.merge(result, %{
                replies: length(remote),
                current: current and confirmed and expected_replies -- remote == [],
                seen: length(Enum.filter(seen, &(&1 in remote)))
              })
            catch
              :throw, {:stop, why} when why in [:slack_error, :history_gap] ->
                Map.merge(result, %{
                  reason: "replies_unavailable",
                  possible_gap: true,
                  current: false
                })
            end
          else
            result
          end
      end
    end)
  end
end
