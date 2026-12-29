defmodule Hub.SlackTest do
  use Hub.DataCase, async: false
  alias Hub.Slack

  @secret String.duplicate("x", 43)
  @setup %{
    "person" => "reader",
    "bot_token" => "invented-bot",
    "app_token" => "invented-app",
    "channel" => "C01",
    "users" => ["U01"],
    "callers" => ["writer"],
    "days" => nil
  }

  # The boundary is a process, not a local web server. Even incorrect requests
  # cannot leave the VM. Preserve accepted posts when a response is lost.
  defmodule StandIn do
    use Agent

    def start_link(test) do
      Agent.start_link(
        fn ->
          %{
            test: test,
            flags: %{
              "id" => "C01",
              "is_private" => true,
              "is_shared" => false,
              "is_ext_shared" => false,
              "is_member" => true
            },
            users: ["U01"],
            app: "A01",
            messages: [],
            tick: 0,
            fault: nil
          }
        end,
        name: __MODULE__
      )
    end

    def start_link(owner, "invented-app") do
      %{test: test, app: app} = Agent.get(__MODULE__, & &1)

      pid =
        spawn_link(fn ->
          send(owner, {:slack, self(), {:hello, app}})
          send(test, {:connected, owner, self()})
          listen(owner, test)
        end)

      {:ok, pid}
    end

    defp listen(owner, test) do
      receive do
        :stop ->
          :ok

        :disconnect ->
          send(owner, {:slack, self(), {:error, :disconnected}})

        {:ack, id} ->
          send(test, {:ack, id})
          listen(owner, test)

        {:event, envelope} ->
          send(owner, {:slack, self(), {:event, envelope}})
          listen(owner, test)
      end
    end

    def api("invented-bot", method, params) do
      Agent.get_and_update(__MODULE__, fn s ->
        case handle(method, params, s) do
          {result, state} -> {result, state}
          map -> {{:ok, map}, s}
        end
      end)
    end

    defp handle("auth.test", _, _),
      do: %{"team_id" => "T01", "user_id" => "U02", "bot_id" => "B02", "app_id" => "A01"}

    defp handle("conversations.info", _, s), do: %{"channel" => s.flags}
    defp handle("conversations.members", %{"cursor" => "next"}, s), do: %{"members" => s.users}

    defp handle("conversations.members", _, _),
      do: %{"members" => ["U02"], "response_metadata" => %{"next_cursor" => "next"}}

    defp handle("conversations.history", _, %{fault: :interrupt} = s),
      do: {{:error, :timeout}, %{s | fault: :denied}}

    defp handle("conversations.history", _, %{fault: :removed} = s),
      do: {{:error, :timeout}, %{s | messages: tl(s.messages), fault: nil}}

    defp handle("conversations.history", %{"latest" => ts}, %{fault: {:throttle, ts}} = s) do
      send(s.test, {:limited, System.monotonic_time(:millisecond)})
      {{:error, {:rate_limit, 1}}, %{s | fault: nil}}
    end

    defp handle("conversations.history", params, s) do
      roots =
        Enum.filter(
          s.messages,
          &(is_nil(&1["thread_ts"]) and params["latest"] in [nil, &1["ts"]])
        )

      %{"messages" => Enum.map(roots, &Map.put(&1, "thread_ts", &1["ts"]))}
    end

    defp handle("conversations.replies", _, %{fault: :denied} = s),
      do: {{:error, :slack_error}, s}

    defp handle("conversations.replies", %{"cursor" => "more"}, %{fault: :slow} = s) do
      send(s.test, {:limited, System.monotonic_time(:millisecond)})
      {{:error, {:rate_limit, 2}}, %{s | fault: nil}}
    end

    defp handle("conversations.replies", %{"ts" => root} = params, s) do
      oldest = params["oldest"] || root
      if params["oldest"], do: send(s.test, {:since, oldest})

      messages =
        for m <- s.messages,
            m["thread_ts"] == root and m["ts"] > oldest,
            do: Map.drop(m, ~w(channel channel_type))

      if length(messages) > 1 and is_nil(params["cursor"]) do
        %{"messages" => [hd(messages)], "response_metadata" => %{"next_cursor" => "more"}}
      else
        %{"messages" => if(params["cursor"], do: tl(messages), else: messages)}
      end
    end

    defp handle("chat.postMessage", _, %{fault: :limited} = s),
      do: {{:error, {:rate_limit, 1}}, %{s | fault: nil}}

    defp handle("chat.postMessage", _, %{fault: :connect} = s),
      do: {{:error, :connect}, %{s | fault: nil}}

    defp handle("chat.postMessage", params, s) do
      ts = stamp(s.tick + 1)
      post = Map.merge(params, %{"bot_id" => "B02", "app_id" => "A01", "ts" => ts})
      send(s.test, {:post, post})
      result = if s.fault == :lost, do: {:error, :timeout}, else: {:ok, post}
      fault = unless s.fault == :lost, do: s.fault
      {result, %{s | messages: [post | s.messages], tick: s.tick + 1, fault: fault}}
    end

    defp handle("chat.update", params, %{fault: :edit} = s) do
      send(s.test, {:edit_failed, params["ts"]})
      {{:error, {:rate_limit, 1}}, %{s | fault: nil}}
    end

    defp handle("chat.update", params, s) do
      updated =
        Enum.map(s.messages, fn m ->
          if m["ts"] == params["ts"],
            do: Map.merge(m, Map.put(params, "edited", %{"ts" => stamp(s.tick + 1)})),
            else: m
        end)

      send(s.test, {:edited, params["ts"]})
      {{:ok, params}, %{s | messages: updated, tick: s.tick + 1}}
    end

    defp stamp(n), do: "1700000000." <> String.pad_leading(Integer.to_string(n), 6, "0")

    def reply(socket, root, text, extra \\ %{}) do
      m =
        Agent.get_and_update(__MODULE__, fn s ->
          m = %{
            "user" => "U01",
            "thread_ts" => root,
            "text" => text,
            "ts" => stamp(s.tick + 1),
            "type" => "message",
            "channel" => "C01",
            "channel_type" => "group"
          }

          m = Map.merge(m, extra)
          {m, %{s | messages: [m | s.messages], tick: s.tick + 1}}
        end)

      payload = %{
        "event" => m,
        "type" => "event_callback",
        "team_id" => "T01",
        "api_app_id" => "A01",
        "event_id" => "E" <> m["ts"]
      }

      envelope = %{"type" => "events_api", "envelope_id" => m["ts"], "payload" => payload}
      if socket, do: send(socket, {:event, envelope})
      envelope
    end
  end

  setup %{tmp_dir: dir} do
    :ok = Supervisor.terminate_child(Hub.Supervisor, Slack)
    on_exit(fn -> Supervisor.restart_child(Hub.Supervisor, Slack) end)
    start_supervised!({StandIn, self()})
    opts = [dir: Path.join(dir, "slack"), transport: StandIn]
    start_supervised!({Slack, opts})
    %{opts: opts, dir: opts[:dir]}
  end

  defp command(op, args \\ %{}) do
    frame =
      Map.merge(
        %{"type" => "person_slack", "op" => op, "terminal" => true, "harness" => "cli"},
        args
      )

    {:ok, socket} =
      :gen_tcp.connect(
        {:local, Hub.Socket.socket_path()},
        0,
        [:binary, active: false, packet: :line],
        5000
      )

    :ok = :gen_tcp.send(socket, [JSON.encode!(frame), "\n"])
    {:ok, line} = :gen_tcp.recv(socket, 0, 5000)
    :gen_tcp.close(socket)
    refute line =~ "invented-"

    case JSON.decode!(line) do
      %{"type" => "slack_ok", "result" => result} -> result
      %{"type" => "rejected", "reason" => why} -> {:error, why}
    end
  end

  defp enable do
    assert %{"binding" => binding, "members" => ["U01", "U02"]} = command("verify", @setup)

    assert :ok =
             Hub.Tools.add_person(%{
               "name" => "reader",
               "secret" => @secret,
               "terminal" => true,
               "harness" => "cli",
               "dry_run" => false
             })

    assert %{"status" => "enabled", "ticket" => ticket} =
             command("setup", Map.merge(@setup, %{"binding" => binding, "secret" => @secret}))

    assert_receive {:connected, _, _}
    assert_receive {:connected, _, _}
    assert_receive {:connected, worker, socket}, 2000
    assert %{"connected" => true, "membership" => true} = command("check")
    {worker, socket, ticket}
  end

  defp ask(worker, parent \\ nil) do
    from = %{name: "writer", kind: "session", session: "amp:trial"}

    unless parent,
      do: Hub.Test.Helpers.attach(from.name, session: from.session, session_from: "hook")

    {:ok, call} =
      Hub.call(%{from: from, to: "reader", body: "Which <@U01> build?", re_call_id: parent},
        dispatch: :none
      )

    send(worker, :tick)
    call.id
  end

  test "a session discovers people live and sees the route of its own question" do
    import Hub.Test.Helpers
    writer = attach("writer")
    other = attach("other")

    people = fn sock ->
      {text, false} = call_tool(sock, "whoami", %{})
      JSON.decode!(text)["people"]
    end

    assert people.(writer) == []
    {worker, _, _} = enable()
    assert people.(writer) == [%{"name" => "reader", "route" => "chat"}]
    assert people.(other) == [%{"name" => "reader", "route" => "mailbox"}]
    {text, false} = call_tool(writer, "agents", %{})
    assert [%{"name" => "reader", "person" => true} | _] = JSON.decode!(text)["endpoints"]

    for {sock, body} <- [{other, "Which day?"}, {writer, "Bearer example"}] do
      ref = tool(sock, "ask", %{"to" => "reader", "request" => body})
      assert %{"ref" => ^ref, "warning" => warning} = recv(sock)
      assert warning =~ "mailbox"
      refute warning =~ "chat thread"
    end

    ref = tool(writer, "ask", %{"to" => "reader", "request" => "Which day?"})
    assert %{"ref" => ^ref, "warning" => warning, "text" => sent} = recv(writer)
    assert warning =~ "chat thread"
    refute warning =~ "accepted by chat"
    [_, n] = Regex.run(~r/call (\d+)/, sent)
    send(worker, :tick)
    assert_receive {:post, _}, 2000
    assert %{"state" => "waiting"} = command("check", %{"call_id" => String.to_integer(n)})
    {status, false} = call_tool(writer, "status", %{"call_id" => String.to_integer(n)})
    assert JSON.decode!(status)["callee"]["sentence"] =~ "accepted by chat"
    Agent.update(StandIn, &%{&1 | users: ["U01", "U03"]})
    assert %{"membership" => false} = command("check")
    eventually(fn -> people.(writer) == [%{"name" => "reader", "route" => "chat_paused"}] end)
    assert people.(other) == [%{"name" => "reader", "route" => "mailbox"}]
    assert %{"status" => "off"} = command("off")
    assert people.(writer) == [%{"name" => "reader", "route" => "mailbox"}]
  end

  test "fail closed before registering or storing; verify the approved audience again", %{
    dir: dir
  } do
    assert {:error, "invalid_command"} = command("verify", Map.put(@setup, "session", "other"))
    assert {:error, "invalid_setup"} = command("verify", %{@setup | "users" => []})
    assert {:error, "membership"} = command("verify", %{@setup | "users" => ["U03"]})

    for {key, value} <- [
          {"is_private", false},
          {"is_member", false},
          {"is_ext_shared", true},
          {"is_shared", true}
        ] do
      old = Agent.get_and_update(StandIn, &{&1.flags, put_in(&1.flags[key], value)})
      assert {:error, "audience"} = command("verify", @setup)
      Agent.update(StandIn, &%{&1 | flags: old})
    end

    assert %{"binding" => b} = command("verify", @setup)
    Agent.update(StandIn, &%{&1 | users: ["U01", "U03"]})

    assert {:error, "changed"} =
             command("setup", Map.merge(@setup, %{"binding" => b, "secret" => @secret}))

    Agent.update(StandIn, &%{&1 | app: "A02"})
    assert {:error, "app_mismatch"} = command("verify", @setup)
    refute File.exists?(dir)
    refute Repo.get_by(Hub.Endpoint, name: "reader")
    refute_received {:post, _}
  end

  test "reach is opt-in, terminal-only and survives a restart without new tokens", %{opts: opts} do
    assert {:error, _} = command("reach", %{"targets" => "all"})
    enable()
    assert %{"reach" => false} = command("check")

    for bad <- [[], "writer", ["reader"], ["writer@other"], [nil]] do
      assert {:error, _} = command("reach", %{"targets" => bad})
    end

    assert {:error, _} = command("reach", %{"targets" => "all", "terminal" => false})
    assert %{"status" => "enabled"} = command("reach", %{"targets" => ["writer"]})
    stop_supervised!(Slack)
    start_supervised!({Slack, opts})
    assert %{"reach" => true} = command("check")
    assert %{"status" => "off"} = command("reach", %{"targets" => "off"})
    assert %{"reach" => false, "connected" => true} = command("check")
  end

  test "terminal setup restores, checks bot history, deduplicates after restart and revokes", %{
    dir: dir,
    opts: opts
  } do
    {worker, socket, _} = enable()

    for file <- ~w(tokens enrollment),
        do: assert(Bitwise.band(File.stat!(Path.join(dir, file)).mode, 0o777) == 0o600)

    refute inspect(:sys.get_status(Slack)) =~ "invented-"
    id = ask(worker)

    assert_receive {:post,
                    %{
                      "ts" => root,
                      "blocks" => [%{"text" => %{"type" => "plain_text", "text" => text}}]
                    }},
                   2000

    assert text =~ "Which <@U01> build?"
    assert_receive {:edited, ^root}, 2000
    event = StandIn.reply(socket, root, "Private test reply")
    assert_receive {:ack, _}, 2000
    assert_receive {:edited, ^root}, 2000

    assert %{
             "state" => "answered",
             "root" => true,
             "current" => true,
             "seen" => 1,
             "replies" => 1
           } = result = command("check", %{"call_id" => id})

    refute inspect(result) =~ "Private test reply"
    assert Repo.get!(Hub.Call, id).answer =~ "Private test reply"

    assert {:ok, %{"slack" => %{"connected" => true, "last_event" => time}}} =
             Hub.Doctor.query(Hub.Socket.socket_path(), 2000)

    assert is_integer(time)
    stop_supervised!(Slack)
    start_supervised!({Slack, opts})
    assert_receive {:connected, _, next}, 2000
    send(next, {:event, Map.put(event, "envelope_id", "retry")})
    assert_receive {:ack, "retry"}, 2000
    assert %{"seen" => 1, "possible_gap" => false} = command("check", %{"call_id" => id})
    refute Repo.exists?(from c in Hub.Call, where: c.status == "said")
    refute_received {:post, _}

    for path <- Path.wildcard(dir <> "/*/bridge.db*") do
      bytes = File.read!(path)
      refute bytes =~ "Private test reply"
      refute bytes =~ "Which <@U01> build?"
    end

    ref = Process.monitor(next)
    assert %{"status" => "off"} = command("off")
    assert_receive {:DOWN, ^ref, _, _, _}
    refute File.exists?(Path.join(dir, "tokens"))
    refute File.exists?(Path.join(dir, "enrollment"))
    assert :undefined == :ets.whereis(Hub.PersonBridge)
    assert Repo.get!(Hub.Call, id).answer =~ "Private test reply"
  end

  test "reconnect catches an offline answer, then a line, without replaying either", %{opts: opts} do
    {worker, socket, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    mon = Process.monitor(worker)
    send(socket, :disconnect)
    assert_receive {:DOWN, ^mon, _, _, _}, 2000

    for extra <- [
          %{"user" => "U03"},
          %{"bot_id" => "B01"},
          %{"app_id" => "A01"},
          %{"edited" => %{}},
          %{"subtype" => "message_changed"}
        ] do
      StandIn.reply(nil, root, "ignore", extra)
    end

    event = StandIn.reply(nil, root, "from phone")
    ts = event["payload"]["event"]["ts"]
    Agent.update(StandIn, &%{&1 | fault: :slow})
    assert_receive {:limited, time}, 4000
    assert_receive {:connected, _, next}, 2000
    assert_receive {:edited, ^root}, 4000
    assert System.monotonic_time(:millisecond) - time >= 1950
    refute_received {:connected, _, _}
    assert Repo.get!(Hub.Call, id).answer =~ "from phone"
    send(next, {:event, event})
    assert_receive {:ack, ^ts}, 2000
    assert %{"seen" => 1, "possible_gap" => false} = command("check", %{"call_id" => id})
    stop_supervised!(Slack)
    line = StandIn.reply(nil, root, "offline follow-up")
    start_supervised!({Slack, opts})
    assert_receive {:connected, _, last}, 2000
    assert_receive {:since, ^ts}, 2000
    send(last, {:event, line})
    assert_receive {:ack, _}, 2000
    assert %{"seen" => 2} = command("check", %{"call_id" => id})
    assert [body] = Repo.all(from c in Hub.Call, where: c.status == "said", select: c.body)
    assert body =~ "offline follow-up"
    refute_received {:post, _}
  end

  test "an earlier line cannot answer B if the root edit fails" do
    {worker, socket, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    StandIn.reply(socket, root, "for A")
    assert_receive {:edited, ^root}, 2000
    assert %{"state" => "answered"} = command("check", %{"call_id" => id})
    StandIn.reply(nil, root, "a line, not an answer")
    Agent.update(StandIn, &%{&1 | fault: :edit})
    second = ask(worker, id)
    assert_receive {:post, %{"thread_ts" => ^root}}, 2000
    assert_receive {:edit_failed, ^root}, 2000
    assert_receive {:connected, _, next}, 4000
    assert_receive {:edited, ^root}, 2000
    assert %{"state" => "waiting", "current" => true} = command("check", %{"call_id" => second})
    StandIn.reply(next, root, "for B")
    assert_receive {:edited, ^root}, 2000
    assert Repo.get!(Hub.Call, second).answer =~ "for B"
  end

  test "refused history leaves an acknowledged frame pinned but accepts live replies" do
    {worker, socket, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true} = command("check", %{"call_id" => id})
    Agent.update(StandIn, &%{&1 | fault: :interrupt})
    StandIn.reply(socket, root, "acknowledged before crash")
    assert_receive {:ack, _}, 2000
    assert_receive {:connected, _, next}, 4000
    assert_receive {:edited, ^root}, 2000
    assert Agent.get(StandIn, &inspect(&1.messages)) =~ "disconnected"

    assert %{"reason" => "replies_unavailable", "possible_gap" => true} =
             command("check", %{"call_id" => id})

    StandIn.reply(next, root, "live")
    assert_receive {:edited, ^root}, 2000
    assert Repo.get!(Hub.Call, id).answer =~ "live"
  end

  test "an acknowledged but deleted reply cannot stop a throttled second root" do
    {worker, socket, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    from = %{name: "writer", kind: "session", session: "amp:trial"}

    {:ok, second} =
      Hub.call(%{from: from, to: "reader", body: "Another question"}, dispatch: :none)

    send(worker, :tick)
    assert_receive {:post, %{"ts" => other}}, 2000
    assert_receive {:edited, ^other}, 2000
    assert %{"current" => true} = command("check", %{"call_id" => second.id})
    mon = Process.monitor(worker)
    Agent.update(StandIn, &%{&1 | fault: :removed})
    StandIn.reply(socket, root, "removed")
    assert_receive {:ack, _}, 2000
    assert_receive {:DOWN, ^mon, _, _, _}, 2000
    StandIn.reply(nil, other, "second reply")
    Agent.update(StandIn, &%{&1 | fault: {:throttle, other}})
    assert_receive {:connected, _, _}, 4000
    assert_receive {:limited, time}, 2000
    assert_receive {:edited, ^other}, 4000
    assert System.monotonic_time(:millisecond) - time >= 950
    refute_received {:connected, _, _}
    assert Repo.get!(Hub.Call, second.id).answer =~ "second reply"
    assert %{"state" => "waiting", "possible_gap" => true} = command("check", %{"call_id" => id})
  end

  test "a deleted root does not block another thread after restart", %{opts: opts} do
    {worker, _, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    stop_supervised!(Slack)
    Agent.update(StandIn, &%{&1 | messages: []})
    start_supervised!({Slack, opts})
    assert_receive {:connected, next, _}, 2000
    assert %{"root" => false, "possible_gap" => true} = command("check", %{"call_id" => id})
    from = %{name: "writer", kind: "session", session: "amp:trial"}
    {:ok, _} = Hub.call(%{from: from, to: "reader", body: "Another question"}, dispatch: :none)
    send(next, :tick)
    assert_receive {:post, %{"ts" => other}}, 2000
    assert other != root
    assert_receive {:edited, ^other}, 2000
  end

  test "a lost successful response reconciles a single post after reconnect" do
    {worker, _, _} = enable()
    Agent.update(StandIn, &%{&1 | fault: :lost})
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:connected, _, _}, 4000
    assert_receive {:edited, ^root}, 2000

    assert %{"root" => true, "current" => true, "state" => "waiting"} =
             command("check", %{"call_id" => id})

    refute_received {:post, _}
  end

  test "a refused connection and a rate-limited retry notice are known non-sends" do
    {worker, _, _} = enable()
    Agent.update(StandIn, &%{&1 | fault: :connect})
    id = ask(worker)
    assert_receive {:connected, _, socket}, 4000
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    Agent.update(StandIn, &%{&1 | fault: :limited})
    StandIn.reply(socket, root, "answer Z: wrong label")
    assert_receive {:ack, _}, 2000
    assert_receive {:connected, _, _}, 4000
    assert_receive {:post, %{"thread_ts" => ^root}}, 2000
    assert %{"state" => "waiting"} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "the synthetic exchange sends no agent mail and audience drift stops exports" do
    {worker, socket, ticket} = enable()
    assert {:error, _} = command("test")
    task = Task.async(fn -> command("test", %{"ticket" => ticket}) end)
    assert_receive {:post, %{"ts" => root}}, 2000
    StandIn.reply(socket, root, "test response")
    assert Task.await(task) == %{"status" => "reply_seen"}
    assert {:error, _} = command("test", %{"ticket" => ticket})
    refute Repo.exists?(Hub.Call)
    Agent.update(StandIn, &%{&1 | users: ["U01", "U03"]})
    assert %{"membership" => false} = command("check")
    mon = Process.monitor(worker)
    ask(worker)
    assert_receive {:DOWN, ^mon, _, _, _}, 2000
    refute_received {:post, _}
  end

  test "a substituted credential file cannot start a connection", %{dir: dir, opts: opts} do
    enable()
    stop_supervised!(Slack)
    File.write!(Path.join(dir, "tokens"), "invalid")
    start_supervised!({Slack, opts})
    assert %{"status" => "paused", "connected" => false} = command("check")
    refute_received {:connected, _, _}
    assert %{"status" => "off"} = command("off")
  end
end
