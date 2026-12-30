defmodule PersonBridge.SlackFake do
  @moduledoc false
  def provision(dir, token, users) do
    route = %{
      installation: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
      app: "A123",
      team: "T123",
      channel: "C123",
      bot: "U999",
      members: ["U999" | users],
      users: users,
      confirmation: false
    }

    {:ok, chat} = start_link(route)
    path = Hub.Slack.Store.create(dir, Hub.Slack.Threads.binding(token, route))
    %{chat: chat, adapter: __MODULE__, route: route, token: token, path: path}
  end

  # Independent of the bridge: even two posts with the same key make two messages.
  def start_link(route) do
    Agent.start_link(fn ->
      %{
        route: route,
        private: true,
        shared: false,
        members: route.members,
        posts: [],
        events: [],
        acks: [],
        tick: 0,
        fault: nil
      }
    end)
  end

  def state(pid), do: Agent.get(pid, & &1)

  defp stamp(n), do: "1700000000." <> String.pad_leading(to_string(n), 6, "0")

  def reply(pid, root, text, message \\ %{}, payload \\ %{}) do
    Agent.get_and_update(pid, fn s ->
      ts = stamp(s.tick + 1)

      event =
        Map.merge(
          %{
            "type" => "message",
            "channel_type" => "group",
            "user" => hd(s.route.users),
            "channel" => s.route.channel,
            "thread_ts" => root,
            "ts" => ts,
            "text" => text
          },
          message
        )

      body =
        Map.merge(
          %{
            "type" => "event_callback",
            "api_app_id" => s.route.app,
            "team_id" => s.route.team,
            "event_id" => "E" <> ts,
            "event" => event
          },
          payload
        )

      envelope = %{"type" => "events_api", "envelope_id" => ts, "payload" => body}
      {envelope, %{s | tick: s.tick + 1, events: s.events ++ [envelope]}}
    end)
  end

  def request(%{route: route, chat: pid}, op) do
    result =
      Agent.get_and_update(pid, fn s ->
        cond do
          s.route != route or not s.private or s.shared or s.members != route.members ->
            {{:stop, :audience}, s}

          s.fault == :rate_limit ->
            {{:stop, :rate_limit}, s}

          true ->
            handle(op, s)
        end
      end)

    case result do
      {:stop, reason} -> throw({:stop, reason})
      other -> other
    end
  end

  defp handle(:check, s), do: {:ok, s}
  defp handle(:preflight, s), do: {:ok, s}
  defp handle(:read, %{fault: :gap} = s), do: {{:stop, :history_gap}, s}
  defp handle(:read, s), do: {Enum.reject(s.events, &(&1["envelope_id"] in s.acks)), s}
  defp handle({:ack, id}, s), do: {:ok, %{s | acks: [id | s.acks]}}

  defp handle({:history, ts, eid}, s) do
    case Enum.find(
           s.events,
           &(&1["payload"]["event_id"] == eid and &1["payload"]["event"]["ts"] == ts)
         ) do
      nil -> {{:stop, :history_gap}, s}
      _ when s.fault == :gap -> {{:stop, :history_gap}, s}
      envelope -> {envelope["payload"]["event"], s}
    end
  end

  defp handle({:recover, key}, s) do
    case for(%{key: ^key, ts: ts} <- s.posts, do: ts) do
      [found] when s.fault != :gap -> {found, s}
      _ -> {{:stop, :delivery_unknown}, s}
    end
  end

  defp handle({:post, key, root, {:agent, caption, body}}, s) do
    text =
      if caption == "Agent message",
        do: body,
        else: Hub.Slack.Format.plain_caption(caption) <> "\n" <> body

    handle({:post, key, root, text}, s)
  end

  defp handle({:post, key, root, text}, s) do
    ts = stamp(s.tick + 1)
    post = %{key: key, ts: ts, thread_ts: root, original: text, text: text, changed: ts}
    {ts, %{s | posts: s.posts ++ [post], tick: s.tick + 1}}
  end

  defp handle({:edit, _, _}, %{fault: :edit} = s), do: {{:stop, :edit_failed}, s}

  defp handle({:edit, root, status}, s) do
    case Enum.find_index(s.posts, &(&1.ts == root and is_nil(&1.thread_ts))) do
      nil ->
        {{:stop, :missing_root}, s}

      index ->
        old = Enum.at(s.posts, index)
        text = old.original <> "\n" <> status

        if old.text == text do
          {old.changed, s}
        else
          ts = stamp(s.tick + 1)

          {ts,
           %{
             s
             | tick: s.tick + 1,
               posts: List.replace_at(s.posts, index, %{old | text: text, changed: ts})
           }}
        end
    end
  end
end
