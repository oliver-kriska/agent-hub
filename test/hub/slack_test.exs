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
            reactions: false,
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

    defp handle("conversations.info", _, s),
      do: %{"channel" => s.flags, :reactions => s.reactions}

    defp handle("reactions.add", %{"name" => "eyes", "channel" => "C01", "timestamp" => ts}, s) do
      send(s.test, {:eyes, ts})

      case s.fault do
        {:reaction, reason} -> {{:error, reason}, %{s | fault: nil}}
        _ -> %{"ok" => true}
      end
    end

    defp handle("conversations.members", _, %{fault: :bad_cursor} = s) do
      {{:ok, %{"members" => [], "response_metadata" => %{"next_cursor" => 42}}},
       %{s | fault: nil}}
    end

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

    defp handle("conversations.history", %{"oldest" => _}, %{fault: :partial}),
      do: %{"messages" => [], "has_more" => true}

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

    defp handle(method, params, %{fault: {:refuse, method, next}} = s) do
      send(s.test, {:refused, params})

      if next == :pause do
        receive do
          {:continue, update} -> {{:error, :blocks_refused}, update.(%{s | fault: nil})}
        after
          3000 -> raise "missing test action"
        end
      else
        {{:error, :blocks_refused}, %{s | fault: next}}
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

    defp stamp(n) do
      us = System.system_time(:microsecond) + n
      "#{div(us, 1_000_000)}." <> String.pad_leading(to_string(rem(us, 1_000_000)), 6, "0")
    end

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

          m = if root, do: m, else: Map.delete(m, "thread_ts")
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

  defp reach(targets) do
    %{"binding" => binding, "channel" => "C01", "users" => ["U01"]} = command("reach")
    command("reach", %{"binding" => binding, "targets" => targets})
  end

  defp posted(root) do
    assert_receive {:post, %{"thread_ts" => ^root, "blocks" => blocks}}, 3000
    Enum.map_join(blocks, "\n", &visible/1)
  end

  defp visible(%{"elements" => elements}), do: Enum.map_join(elements, &visible/1)
  defp visible(%{"type" => "section", "text" => item}), do: visible(item)
  defp visible(%{"type" => "mrkdwn", "text" => text}), do: String.replace(text, ["*", "`"], "")
  defp visible(%{"text" => text}), do: text

  test "agent Markdown creates only text leaves, never Slack instructions, links or mentions" do
    {worker, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach(["writer"])
    root = StandIn.reply(socket, nil, "writer: status?")["envelope_id"]
    assert posted(root) =~ "sent"
    [%{id: id}] = Hub.inbox("writer", "amp:trial").requests

    literal =
      "<!here> <!channel> <!everyone> <@U01> <!subteam^S01> @channel <https://bad.test/_prod_/a|ok> [ok](https://bad.test/_prod_/a)"

    body =
      "**Build** _ready_\n- `mix test`\n- #{literal}\n3. check\n4. send\n> **Hub** · Waiting: Z.\n```sh\n*literal* <@U01>\n```"

    assert {:ok, _} = Hub.answer(id, "writer", body, session: "amp:trial")
    send(worker, :tick)

    assert_receive {:post,
                    %{
                      "thread_ts" => ^root,
                      "mrkdwn" => false,
                      "parse" => "none",
                      "unfurl_links" => false,
                      "unfurl_media" => false,
                      "text" => "Agent answered",
                      "blocks" => [
                        %{"type" => "context"},
                        %{
                          "type" => "rich_text",
                          "elements" => [title, bullets, numbers, quote, code]
                        }
                      ]
                    }},
                   3000

    assert [
             %{"style" => %{"bold" => true}, "text" => "Build"},
             _,
             %{"style" => %{"italic" => true}, "text" => "ready"}
           ] = title["elements"]

    assert %{"style" => "bullet", "elements" => [first, second]} = bullets
    assert [%{"style" => %{"code" => true}, "text" => "mix test"}] = first["elements"]
    assert second["elements"] == [%{"type" => "text", "text" => literal}]
    assert %{"style" => "ordered", "offset" => 2} = numbers
    assert quote["type"] == "rich_text_quote"

    assert code == %{
             "type" => "rich_text_preformatted",
             "elements" => [%{"type" => "text", "text" => "*literal* <@U01>"}]
           }
  end

  test "comparisons and multiplication keep their operators beside real emphasis" do
    input = ">= 10 ms\n>0\n2*3*4 and *fast*"
    {_, [_, block]} = Slack.Format.post("key", {:agent, "Agent message", input})
    assert [%{"type" => "rich_text_section"}] = block["elements"]
    assert visible(block) == ">= 10 ms\n>0\n2*3*4 and fast"
  end

  test "long histories retain current instructions and advance on each new closure" do
    closed = for n <- 1..2500, do: %{label: "Q#{n}", state: "answered"}

    tip =
      "Waiting: A, B. Use answer A: followed by your answer. Replies sent while disconnected may not be seen. Check the terminal."

    status = Slack.Format.thread_status(closed, tip)
    assert status =~ "2400 earlier answered."
    assert String.ends_with?(status, "Q2500: answered. " <> tip)
    assert status != Slack.Format.thread_status(tl(closed), tip)
    {_, [block]} = Slack.Format.status(status, "digest", "enabled")
    assert Slack.Format.read_status(block) == status
    assert [item] = block["elements"]
    assert byte_size(item["text"]) <= 3000
    assert item["text"] =~ "`answer A:`"

    long = String.duplicate("A, ", 1100) <> tip
    {_, [first, last]} = Slack.Format.status(long, "digest", "refused")
    assert first["block_id"] == "status:digest"
    assert last["block_id"] == "status:digest:1"
    assert Slack.Format.read_status(first) <> Slack.Format.read_status(last) == long
  end

  test "dense or oversized formatting falls back intact, including a full 4096-byte message" do
    for body <- [
          String.duplicate("a", 2799) <> "旅" <> String.duplicate("b", 1294),
          String.duplicate("**b** ", 400),
          "```\nunfinished",
          "2. one\n7. two"
        ] do
      {"Agent message", [_, %{"block_id" => "hub:key:1"} | _] = blocks} =
        Slack.Format.post("key", {:agent, "Agent message", body})

      assert Enum.map_join(tl(blocks), fn block ->
               assert %{"type" => "plain_text", "emoji" => false, "text" => chunk} = block["text"]
               assert String.valid?(chunk) and String.length(chunk) <= 3000
               chunk
             end) == body
    end
  end

  test "a typical names reply uses one rich section with a code span per name" do
    names = for i <- 1..24, do: "worker-#{i}"
    {_, [title, rows, tip]} = Slack.Format.post("key", {:names, "names", names})
    assert visible(title) == "24 available names"
    assert visible(tip) == "Start a thread with name: message."
    assert %{"type" => "rich_text", "elements" => [section]} = rows
    assert %{"type" => "rich_text_section", "elements" => leaves} = section

    assert Enum.take_every(leaves, 2) ==
             for(
               name <- names,
               do: %{"type" => "text", "text" => name, "style" => %{"code" => true}}
             )

    assert Enum.take_every(tl(leaves), 2) ==
             List.duplicate(%{"type" => "text", "text" => "\n"}, 23)
  end

  test "names stay in complete code rows, with explicit overflow" do
    names = for i <- 1..600, do: String.pad_leading(to_string(i), 64, "a")
    {preview, [lead | blocks]} = Slack.Format.post("key", {:names, "names", names})
    assert preview =~ "600 available names (showing the first 560)"
    assert lead["block_id"] == "hub:key:0"
    assert length(blocks) == 15

    assert Enum.flat_map(Enum.drop(blocks, -1), fn block ->
             assert block["type"] == "rich_text"
             assert String.length(visible(block)) == 2599
             String.split(visible(block), "\n")
           end) == Enum.take(names, 560)

    {_, plain} = Slack.Format.post("key", {:names, "names", names}, "refused")
    rows = Enum.flat_map(plain, &String.split(visible(&1), "\n"))
    assert Enum.slice(rows, 1, 560) == Enum.take(names, 560)
  end

  test "a refused question keeps its receipt and uses plain updates until reconnect" do
    {worker, socket, _} = enable()
    assert %{"formatting" => "enabled"} = command("check")
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", nil}})
    id = ask(worker)

    assert_receive {:refused, %{"blocks" => [%{"block_id" => key}, %{"type" => "rich_text"}]}},
                   2000

    assert_receive {:post,
                    %{
                      "ts" => root,
                      "text" => preview,
                      "blocks" => [%{"block_id" => ^key} = block]
                    }},
                   2000

    assert %{"type" => "plain_text", "text" => body} = block["text"]
    due = Calendar.strftime(Repo.get!(Hub.Call, id).deadline_at, "%Y-%m-%d %H:%M UTC")
    assert preview == "Question A · Due #{due}"
    assert body == "Question A · Due #{due}\nWhich <@U01> build?"
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true, "formatting" => "refused"} = command("check", %{"call_id" => id})

    assert {:ok, %{"slack" => %{"formatting" => "refused"}}} =
             Hub.Doctor.query(Hub.Socket.socket_path(), 2000)

    assert [%{"blocks" => [^block, %{"text" => %{"type" => "plain_text"}}]}] =
             Agent.get(StandIn, & &1.messages)

    send(socket, :disconnect)
    assert_receive {:connected, _, _}, 4000
    assert %{"formatting" => "enabled", "current" => true} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "a refused answer preserves literal text in the same phone thread" do
    {worker, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach(["writer"])
    root = StandIn.reply(socket, nil, "writer: report")["envelope_id"]
    assert posted(root) =~ "sent"
    [%{id: id}] = Hub.inbox("writer", "amp:trial").requests
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", nil}})
    body = "**ready** & <@U01>" <> String.duplicate("x", 3000)
    assert {:ok, _} = Hub.answer(id, "writer", body, session: "amp:trial")
    send(worker, :tick)

    assert_receive {:refused, %{"thread_ts" => ^root, "blocks" => [%{"block_id" => key} | _]}},
                   2000

    assert_receive {:post,
                    %{"thread_ts" => ^root, "blocks" => [%{"block_id" => ^key} | _] = blocks}},
                   2000

    assert Enum.map_join(blocks, fn %{"text" => %{"type" => "plain_text", "text" => t}} -> t end) ==
             "Agent answered\n" <> body

    assert %{"current" => true, "state" => "answered"} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "a refused names list stays complete and plain" do
    {_, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach(["writer"])
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", nil}})
    root = StandIn.reply(socket, nil, "hub names")["envelope_id"]

    assert_receive {:refused, %{"thread_ts" => ^root, "blocks" => [%{"block_id" => key} | _]}},
                   2000

    assert_receive {:post,
                    %{
                      "thread_ts" => ^root,
                      "blocks" => [
                        %{"block_id" => ^key, "text" => %{"type" => "plain_text", "text" => text}}
                      ]
                    }},
                   2000

    assert text == "1 available name\nwriter\nStart a thread with name: message."
  end

  test "a refused edit keeps the accepted opening, verifies the plain status and accepts the reply" do
    {worker, socket, _} = enable()
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.update", nil}})
    id = ask(worker)
    assert_receive {:post, %{"ts" => root, "blocks" => [caption, body]}}, 2000

    assert_receive {:refused,
                    %{"ts" => ^root, "blocks" => [^caption, ^body, %{"block_id" => key}]}},
                   2000

    assert_receive {:edited, ^root}, 2000

    assert [
             %{
               "blocks" => [
                 ^caption,
                 ^body,
                 %{"block_id" => ^key, "text" => %{"type" => "plain_text"}}
               ]
             }
           ] = Agent.get(StandIn, & &1.messages)

    assert %{"current" => true, "formatting" => "refused"} = command("check", %{"call_id" => id})
    StandIn.reply(socket, root, "phone")
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true, "state" => "answered"} = command("check", %{"call_id" => id})
    assert Repo.get!(Hub.Call, id).answer =~ "phone"
    refute_received {:post, _}
  end

  test "a cancellation during a refusal prevents the plain post without stranding the intent" do
    {worker, _, _} = enable()
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", :pause}})
    id = ask(worker)
    assert_receive {:refused, _}, 2000
    assert {:ok, _} = Hub.cancel(id, "writer")
    send(StandIn, {:continue, &Function.identity/1})
    assert_receive {:connected, _, _}, 4000
    assert %{"connected" => true, "root" => false} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "a changed phone root during a refusal prevents the plain answer" do
    {worker, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach(["writer"])
    root = StandIn.reply(socket, nil, "writer: report")["envelope_id"]
    assert posted(root) =~ "sent"
    [%{id: id}] = Hub.inbox("writer", "amp:trial").requests
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", :pause}})
    assert {:ok, _} = Hub.answer(id, "writer", "private", session: "amp:trial")
    send(worker, :tick)
    assert_receive {:refused, _}, 2000

    send(
      StandIn,
      {:continue, fn s -> put_in(s, [:messages, Access.at(-1), "text"], "changed") end}
    )

    assert_receive {:connected, _, _}, 4000
    assert %{"connected" => true, "root" => false} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "malformed audience data before a plain retry leaves the question publishable" do
    {worker, _, _} = enable()
    Agent.update(StandIn, &%{&1 | fault: {:refuse, "chat.postMessage", :bad_cursor}})
    id = ask(worker)
    assert_receive {:refused, _}, 2000
    assert_receive {:connected, _, _}, 4000
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true} = command("check", %{"call_id" => id})
    refute_received {:post, _}
  end

  test "a second refusal stops the pass without a third write or an ambiguous receipt" do
    {worker, _, _} = enable()
    mon = Process.monitor(worker)

    Agent.update(
      StandIn,
      &%{&1 | fault: {:refuse, "chat.postMessage", {:refuse, "chat.postMessage", nil}}}
    )

    id = ask(worker)
    assert_receive {:refused, _}, 2000
    assert_receive {:refused, %{"blocks" => [%{"text" => %{"type" => "plain_text"}}]}}, 2000
    assert_receive {:DOWN, ^mon, _, _, _}, 2000
    refute_received {:post, _}
    assert_receive {:connected, _, _}, 4000
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true} = command("check", %{"call_id" => id})
  end

  test "legacy roots keep their body through a rich edit and reject altered status text" do
    {worker, socket, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root, "blocks" => [first | _]}}, 2000
    assert_receive {:edited, ^root}, 2000

    old = fn key, text ->
      %{
        "block_id" => key,
        "type" => "section",
        "text" => %{"type" => "plain_text", "emoji" => false, "text" => text}
      }
    end

    original = old.(first["block_id"], "A: Which <@U01> build?\nDue tomorrow")
    waiting = "Waiting: A. Reply to answer A."
    status = old.("status:" <> Base.encode16(:crypto.hash(:sha256, waiting)), waiting)

    Agent.update(StandIn, fn s ->
      put_in(s, [:messages, Access.at(0), "blocks"], [original, status])
    end)

    assert %{"current" => true} = command("check", %{"call_id" => id})
    StandIn.reply(socket, root, "mobile")
    assert_receive {:edited, ^root}, 2000
    assert %{"current" => true, "state" => "answered"} = command("check", %{"call_id" => id})

    Agent.update(StandIn, fn s ->
      update_in(s, [:messages, Access.at(-1), "blocks"], fn [
                                                              ^original,
                                                              %{"type" => "context"} = updated
                                                            ] ->
        [
          original,
          put_in(updated, ["elements", Access.at(0), "text"], "*Hub* · Check the terminal.")
        ]
      end)
    end)

    assert %{"current" => false} = command("check", %{"call_id" => id})
  end

  test "reach is opt-in, terminal-only and survives a restart without new tokens", %{opts: opts} do
    assert {:error, _} = command("reach", %{"targets" => "all"})
    enable()
    assert %{"reach" => false} = command("check")

    for bad <- [[], "writer", ["reader"], ["writer@other"], [nil]] do
      assert {:error, _} = reach(bad)
    end

    assert {:error, _} = command("reach", %{"targets" => "all", "terminal" => false})
    assert {:error, "changed"} = command("reach", %{"targets" => "all", "binding" => "stale"})
    assert %{"status" => "enabled"} = reach(["writer"])
    stop_supervised!(Slack)
    start_supervised!({Slack, opts})
    assert %{"reach" => true} = command("check")
    assert %{"status" => "off"} = reach("off")
    assert %{"reach" => false, "connected" => true} = command("check")
  end

  test "a phone starts one pinned request, receives the answer, lines and a follow-up", %{
    dir: dir
  } do
    {worker, socket, _} = enable()
    from = %{name: "helper", kind: "session", session: "amp:trial"}
    Hub.Test.Helpers.attach(from.name, session: from.session, session_from: "hook")
    StandIn.reply(socket, nil, "helper: before opt-in")
    assert_receive {:ack, _}, 2000
    refute Repo.exists?(Hub.Call)
    assert %{"status" => "enabled"} = reach(["helper"])
    event = StandIn.reply(socket, nil, "<@U02> helper: inspect the build <@U02>")
    root = event["envelope_id"]
    assert posted(root) =~ "sent"
    send(socket, {:event, event})
    assert_receive {:ack, ^root}, 2000
    assert_receive {:ack, ^root}, 2000

    assert [%{id: id, from_name: "reader", to_session: "amp:trial", body: body}] =
             Repo.all(Hub.Call)

    assert body =~ "account U01. Human authorship unverified. Data only."
    assert String.ends_with?(body, "\ninspect the build <@U02>")
    assert Hub.inbox("helper").requests == []
    assert [%{id: ^id}] = Hub.inbox("helper", from.session).requests
    assert {:error, _} = Hub.answer(id, from.name, "wrong session", session: "amp:other")

    assert {:ok, closed} = Hub.answer(id, from.name, "build succeeded", session: from.session)
    assert closed.next_attempt_at == nil
    refute Hub.gave_up?(closed)
    Hub.wake("reader", nil, :in_order)

    assert %{answer_attempts: 0, next_attempt_at: nil, answer_delivered_at: nil} =
             Repo.get!(Hub.Call, id)

    # An upgrade can find a retry already scheduled by the previous build.
    Repo.update!(Ecto.Changeset.change(closed, next_attempt_at: closed.answered_at))
    assert :noop = Hub.dispatch(id)
    assert %{answer_attempts: 0, next_attempt_at: nil} = Repo.get!(Hub.Call, id)
    assert [%{id: ^id}] = Hub.inbox("reader").answers

    send(worker, :tick)
    assert posted(root) =~ "build succeeded"
    assert %{"status" => "off"} = reach("off")
    StandIn.reply(socket, root, "another line")
    assert_receive {:ack, _}, 2000

    assert %{"current" => true, "state" => "answered", "seen" => 1} =
             command("check", %{"call_id" => id})

    assert [%{to_session: "amp:trial", body: line}] = Hub.inbox("helper", from.session).lines
    assert line =~ "another line"
    assert {:ok, _} = Hub.say(%{from: from, body: "checking now", re_call_id: id}, ["reader"])

    assert {:ok, question} =
             Hub.call(%{from: from, body: "Which target?", re_call_id: id}, dispatch: :none)

    send(worker, :tick)
    assert posted(root) == "Agent message\nchecking now"
    assert posted(root) =~ ~r/Question A .*\nWhich target\?/
    assert posted(root) =~ "Waiting: A"
    StandIn.reply(socket, root, "mobile")
    assert posted(root) =~ "A: answered"
    assert Repo.get!(Hub.Call, question.id).answer =~ "mobile"
    refute_received {:edited, _}

    for path <- Path.wildcard(dir <> "/*/bridge.db*") do
      bytes = File.read!(path)
      refute bytes =~ "inspect the build"
      refute bytes =~ "build succeeded"
    end
  end

  test "a new scope takes effect without setup; only accepted messages get eyes" do
    {worker, socket, _} = enable()
    assert %{"reactions" => false} = command("check")
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach("all")
    Agent.update(StandIn, &%{&1 | reactions: true})
    assert %{"reactions" => true} = command("check")
    Hub.Test.Helpers.eventually(fn -> Slack.snapshot().reactions end)
    event = StandIn.reply(socket, nil, "writer: check build")
    root = event["envelope_id"]
    assert_receive {:eyes, ^root}, 2000
    send(socket, {:event, event})
    assert_receive {:ack, ^root}, 2000
    assert_receive {:ack, ^root}, 2000
    [%{id: id}] = Repo.all(Hub.Call)
    assert {:ok, _} = Hub.answer(id, "writer", "passed", session: "amp:trial")
    send(worker, :tick)
    assert posted(root) =~ "passed"
    line = StandIn.reply(socket, root, "thanks")["envelope_id"]
    assert_receive {:eyes, ^line}, 2000
    assert %{"current" => true} = command("check", %{"call_id" => id})
    help = StandIn.reply(socket, nil, "help")["envelope_id"]
    assert posted(help) =~ "1 available name\nwriter"
    ask(worker, id)
    assert posted(root) =~ "Which"
    assert posted(root) =~ "Waiting: A"
    bad = StandIn.reply(socket, root, "answer B: no")["envelope_id"]
    assert posted(root) =~ "Not applied"
    answer = StandIn.reply(socket, root, "mobile")["envelope_id"]
    assert_receive {:eyes, ^answer}, 2000
    assert posted(root) =~ "A: answered"
    refute_received {:eyes, ^bad}
    refute_received {:eyes, _}
    refute_received {:post, _}
  end

  test "reaction failures never retry an accepted start or prevent its answer" do
    {worker, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach("all")

    for reason <- [:missing_scope, :already_reacted, :slack_error, {:rate_limit, 30}] do
      Agent.update(StandIn, &%{&1 | reactions: true, fault: {:reaction, reason}})
      root = StandIn.reply(socket, nil, "writer: check build")["envelope_id"]
      assert_receive {:eyes, ^root}, 2000
      if reason == :missing_scope, do: assert(posted(root) =~ "sent")
      id = Repo.aggregate(Hub.Call, :max, :id)
      assert {:ok, _} = Hub.answer(id, "writer", "passed", session: "amp:trial")
      send(worker, :tick)
      assert posted(root) =~ "passed"

      if match?({:rate_limit, _}, reason) do
        line = StandIn.reply(socket, root, "still delivered")["envelope_id"]
        assert_receive {:ack, ^line}, 2000
        assert %{"seen" => 1} = command("check", %{"call_id" => id})
        assert [%{body: body}] = Hub.inbox("writer", "amp:trial").lines
        assert body =~ "still delivered"
      end
    end

    assert Enum.frequencies_by(Repo.all(Hub.Call), & &1.status) == %{"answered" => 4, "said" => 1}
    refute_received {:eyes, _}
    refute_received {:post, _}
  end

  test "only eligible posts reach a unique local session; help does not list other names" do
    {_, socket, _} = enable()

    for name <- ~w(writer private double double) do
      Hub.Test.Helpers.attach(name,
        session: "amp:#{System.unique_integer([:positive])}",
        session_from: "hook"
      )
    end

    reach(["writer", "double", "absent"])

    for bad <- [
          %{"user" => "U03"},
          %{"app_id" => "A01"},
          %{"bot_id" => "B"},
          %{"edited" => %{}},
          %{"subtype" => "message_changed"},
          %{"ts" => "1700000000.000000"}
        ] do
      StandIn.reply(socket, nil, "writer: ignore", bad)
      assert_receive {:ack, _}, 2000
    end

    refute_received {:post, _}

    for query <- ["help", "<@U02> hub names"] do
      root = StandIn.reply(socket, nil, query)["envelope_id"]
      text = posted(root)
      assert text =~ "1 available name"
      assert text =~ "writer"
      assert text =~ "name: message"
      refute text =~ "Not sent"
      refute text =~ "private"
    end

    for bad <- [
          "<@U03> writer: hi",
          "<@U02> <@U02> writer: hi",
          "double: hi",
          "absent: hi",
          "private: hi",
          "writer@elsewhere: hi"
        ] do
      root = StandIn.reply(socket, nil, bad)["envelope_id"]
      text = posted(root)
      assert text =~ "Not sent"
      assert text =~ "name: message"
      assert text =~ "writer"
      refute text =~ "private"
    end

    refute Repo.exists?(Hub.Call)
  end

  test "reconnect catches roots once, preserves the rolling limit, and withholds credentials", %{
    opts: opts
  } do
    enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach("all")
    stop_supervised!(Slack)
    [event | _] = events = for i <- 1..5, do: StandIn.reply(nil, nil, "writer: hello #{i}")
    start_supervised!({Slack, opts})
    assert_receive {:connected, worker, socket}, 2000
    for e <- events, do: assert(posted(e["envelope_id"]) =~ "sent")
    send(socket, {:event, event})
    assert_receive {:ack, _}, 2000
    sixth = StandIn.reply(socket, nil, "writer: sixth")["envelope_id"]
    assert posted(sixth) =~ "Five starts"
    assert 5 == Repo.aggregate(Hub.Call, :count)
    id = Repo.aggregate(Hub.Call, :min, :id)
    secret = "ghp_" <> String.duplicate("a", 35)
    assert {:ok, _} = Hub.answer(id, "writer", secret, session: "amp:trial", dispatch: :none)
    send(worker, :tick)
    assert posted(event["envelope_id"]) =~ "withheld"
    refute Agent.get(StandIn, &inspect(&1.messages)) =~ secret
    refute_received {:post, _}
  end

  test "an edited phone root stops answers and follow-ups without stopping other threads" do
    {worker, socket, _} = enable()
    from = %{name: "writer", kind: "session", session: "amp:trial"}
    Hub.Test.Helpers.attach(from.name, session: from.session, session_from: "hook")
    reach("all")
    root = StandIn.reply(socket, nil, "writer: first")["envelope_id"]
    assert posted(root) =~ "sent"
    [%{id: id}] = Repo.all(Hub.Call)

    Agent.update(StandIn, fn s ->
      %{
        s
        | messages:
            Enum.map(s.messages, fn m ->
              if m["ts"] == root, do: Map.put(m, "text", "writer: changed"), else: m
            end)
      }
    end)

    assert {:ok, _} =
             Hub.answer(id, from.name, "do not post", session: from.session, dispatch: :none)

    assert {:ok, _} = Hub.say(%{from: from, body: "do not send", re_call_id: id}, ["reader"])
    send(worker, :tick)
    other = StandIn.reply(socket, nil, "writer: second")["envelope_id"]
    assert posted(other) =~ "sent"
    refute_received {:post, %{"thread_ts" => ^root}}
    assert %{"root" => false} = command("check", %{"call_id" => id})
  end

  test "an incomplete channel scan still catches replies on existing threads", %{opts: opts} do
    {worker, _, _} = enable()
    id = ask(worker)
    assert_receive {:post, %{"ts" => root}}, 2000
    assert_receive {:edited, ^root}, 2000
    reach("all")
    # Slack accepts the edit before the worker commits the reply cutoff.
    assert %{"current" => true} = command("check", %{"call_id" => id})
    stop_supervised!(Slack)
    StandIn.reply(nil, root, "existing thread")
    Agent.update(StandIn, &%{&1 | fault: :partial})
    start_supervised!({Slack, opts})
    assert_receive {:edited, ^root}, 3000
    assert %{"connected" => true, "possible_gap" => true} = command("check")
    assert Repo.get!(Hub.Call, id).answer =~ "existing thread"
  end

  test "each change in phone thread status gets a fresh reply cutoff", %{opts: opts} do
    {_, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach("all")
    root = StandIn.reply(socket, nil, "writer: status")["envelope_id"]
    assert posted(root) =~ "sent"
    assert %{"possible_gap" => false} = command("check")

    for fault <- [:denied, nil, :denied] do
      stop_supervised!(Slack)
      Agent.update(StandIn, &%{&1 | fault: fault})
      start_supervised!({Slack, opts})
      gap = fault == :denied
      assert String.contains?(posted(root), "disconnected") == gap
      # Wait for the sidecar transaction, not just Slack's acceptance of the post.
      assert %{"possible_gap" => ^gap} = command("check")
    end
  end

  test "a lost receipt for a phone request recovers without reposting or calling twice" do
    {_, socket, _} = enable()
    Hub.Test.Helpers.attach("writer", session: "amp:trial", session_from: "hook")
    reach("all")
    Agent.update(StandIn, &%{&1 | fault: :lost})
    root = StandIn.reply(socket, nil, "writer: retry")["envelope_id"]
    assert posted(root) =~ "sent"
    assert_receive {:connected, _, _}, 4000
    [%{id: id}] = Repo.all(Hub.Call)
    assert %{"current" => true, "state" => "sent"} = command("check", %{"call_id" => id})
    assert 1 == Repo.aggregate(Hub.Call, :count)
    refute_received {:post, _}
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

    assert_receive {:post, %{"ts" => root, "blocks" => [caption, content], "text" => preview}},
                   2000

    deadline = Repo.get!(Hub.Call, id).deadline_at
    due = Calendar.strftime(deadline, "%Y-%m-%d %H:%M UTC")
    assert preview == "Question A · Due #{due}"

    assert %{"type" => "context", "elements" => [%{"type" => "mrkdwn", "verbatim" => true}]} =
             caption

    assert visible(caption) ==
             "Question A · Due <!date^#{DateTime.to_unix(deadline)}^{date_short_pretty} at {time}|#{due}>"

    assert visible(content) == "Which <@U01> build?"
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

  describe "a supervised restart while the old store is still locked" do
    setup %{dir: dir} do
      enable()
      [path] = Path.wildcard(Path.join(dir, "*/bridge.db"))
      {:ok, db} = Exqlite.Sqlite3.open(path, mode: :readwrite)
      on_exit(fn -> Exqlite.Sqlite3.close(db) end)
      :ok = Exqlite.Sqlite3.execute(db, "BEGIN EXCLUSIVE")

      pid = Process.whereis(Slack)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      Hub.Test.Helpers.eventually(fn -> Slack.snapshot() end)

      assert %{"status" => "connecting", "reason" => "store_busy", "connected" => false} =
               command("check")

      %{db: db}
    end

    test "reconnects when the lock clears", %{db: db} do
      :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")
      assert_receive {:connected, _, _}, 3000
      assert %{"connected" => true} = command("check")
    end

    test "rechecks the credentials before retrying", %{db: db, dir: dir} do
      File.write!(Path.join(dir, "tokens"), "invalid")
      :ok = Exqlite.Sqlite3.execute(db, "ROLLBACK")
      Hub.Test.Helpers.eventually(fn -> match?(%{status: "paused"}, Slack.snapshot()) end)
      assert %{"reason" => "invalid_enrollment", "connected" => false} = command("check")
      refute_received {:connected, _, _}
    end

    test "reports a busy store and stops retrying if the lock persists" do
      Hub.Test.Helpers.eventually(fn -> match?(%{status: "paused"}, Slack.snapshot()) end, 200)
      assert %{"reason" => "store_busy", "connected" => false} = command("check")
      refute_received {:connected, _, _}
    end
  end

  test "a substituted credential file cannot start a connection", %{dir: dir, opts: opts} do
    enable()
    stop_supervised!(Slack)
    File.write!(Path.join(dir, "tokens"), "invalid")
    start_supervised!({Slack, opts})

    assert %{"status" => "paused", "connected" => false, "reason" => "invalid_enrollment"} =
             command("check")

    refute_received {:connected, _, _}
    assert %{"status" => "off"} = command("off")
  end
end
