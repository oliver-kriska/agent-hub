defmodule Hub.McpEventsTest do
  use ExUnit.Case, async: false

  import Hub.Test.Helpers

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  @version "io.modelcontextprotocol/protocolVersion"
  @caps "io.modelcontextprotocol/clientCapabilities"
  @info "io.modelcontextprotocol/serverInfo"
  @subscription "io.modelcontextprotocol/subscriptionId"
  @meta %{@version => "2026-07-28", @caps => %{}}

  setup_all do
    compile_client!(@script)
    :ok
  end

  setup do
    home =
      Path.join(
        Application.fetch_env!(:hub, :test_root),
        "events-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(home)
    path = Path.join(home, "hub.sock")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, ifaddr: {:local, path}, active: false])

    %{listener: listener, path: path, home: String.to_charlist(home)}
  end

  test "off keeps channel push and classic responses, even for a discovery probe", ctx do
    port = start(ctx, ~w(--push --harness claude))
    welcome(ctx, true)
    assert %{"capabilities" => %{"experimental" => %{"claude/channel" => %{}}}} = classic(port)

    for method <- ~w(server/discover events/list events/stream) do
      assert %{"error" => %{"code" => -32601}} = rpc(port, method)
    end

    assert %{"result" => result} = rpc(port, "tools/list")
    assert Map.keys(result) == ["tools"]
  end

  test "routed conversations don't advertise or accept streams", ctx do
    port = start(ctx, ~w(--events --harness opencode))
    assert %{"error" => %{"code" => -32601}} = rpc(port, "server/discover")
    assert %{"error" => %{"code" => -32601}} = rpc(port, "events/stream", %{name: "hub.mail"})
  end

  test "discovery and tools use per-request metadata without changing classic replies", ctx do
    port = start(ctx, ~w(--events --push --harness claude))
    sock = welcome(ctx)
    assert %{"result" => discovery} = rpc(port, "server/discover")
    assert discovery["resultType"] == "complete"
    assert discovery["supportedVersions"] == ["2026-07-28"]

    assert discovery["capabilities"] == %{
             "tools" => %{},
             "extensions" => %{"io.modelcontextprotocol/events" => %{}}
           }

    assert discovery["ttlMs"] == 0 and discovery["cacheScope"] == "private"
    init = classic(port)
    assert init["capabilities"] == %{"tools" => %{}}
    assert init["instructions"] == discovery["instructions"]
    assert init["serverInfo"] == discovery["_meta"][@info]

    assert %{
             "result" => %{
               "resultType" => "complete",
               "tools" => tools,
               "ttlMs" => 0,
               "cacheScope" => "private"
             }
           } = rpc(port, "tools/list")

    refute Enum.any?(tools, &(&1["name"] == "listen"))
    assert Enum.any?(tools, &(&1["name"] == "inbox"))
    request(port, "new", "tools/call", %{name: "inbox", arguments: %{}, _meta: @meta})
    request(port, 2, "tools/call", %{name: "inbox"})
    assert %{"name" => "inbox", "ref" => modern, "args" => args} = recv(sock)
    assert args == %{}
    assert %{"name" => "inbox", "ref" => old} = recv(sock)
    send_line(sock, %{type: "tool_result", ref: old, text: "classic"})
    send_line(sock, %{type: "tool_result", ref: modern, text: "modern"})
    assert %{"id" => 2, "result" => legacy} = frame(port)
    refute Map.has_key?(legacy, "resultType")

    assert %{
             "id" => "new",
             "result" => %{
               "resultType" => "complete",
               "isError" => false,
               "content" => [%{"type" => "text", "text" => "modern"}],
               "_meta" => %{@info => %{"name" => "hub"}}
             }
           } = frame(port)

    request(port, "wait", "tools/call", %{
      name: "inbox",
      arguments: %{wait_seconds: 60},
      _meta: @meta
    })

    assert %{"name" => "inbox", "ref" => waiting} = recv(sock)
    cancel(port, "wait")
    assert %{"type" => "unwait", "ref" => ^waiting} = recv(sock)
  end

  test "environment opt-in lists only the unfiltered push event and describes the mail headers",
       ctx do
    port = start(ctx, [], ~c"1")
    welcome(ctx)

    assert %{"result" => %{"resultType" => "complete", "events" => [event]}} =
             rpc(port, "events/list")

    assert event["name"] == "hub.mail" and event["delivery"] == ["push"]

    assert event["inputSchema"] == %{
             "type" => "object",
             "properties" => %{},
             "additionalProperties" => false
           }

    schema = event["payloadSchema"]
    assert Enum.sort(schema["required"]) == ~w(items more text)
    assert schema["properties"]["more"]["type"] == "integer"
    assert schema["properties"]["text"]["type"] == "string"
    assert %{"type" => "array", "items" => item} = schema["properties"]["items"]
    assert Enum.sort(item["required"]) == ~w(call_id from kind)
    assert item["properties"]["kind"] == %{"type" => "string"}
    assert item["properties"]["thread"]["type"] == "integer"
    assert item["properties"]["call_id"]["type"] == "integer"
  end

  test "bad requests never start a listen or replace the open stream", ctx do
    port = start(ctx, ~w(--events))
    sock = welcome(ctx)
    request(port, 1, "server/discover", %{_meta: %{@version => "future"}})

    assert %{
             "error" => %{
               "code" => -32022,
               "data" => %{"supported" => ["2026-07-28"], "requested" => "future"}
             }
           } = frame(port)

    request(port, 2, "events/list", %{_meta: Map.delete(@meta, @caps)})
    assert %{"error" => %{"code" => -32602}} = frame(port)
    assert %{"error" => %{"code" => -32023}} = rpc(port, "events/stream", %{name: "unknown"})

    assert %{
             "error" => %{
               "code" => -32026,
               "data" => %{"feature" => "deliveryMode", "value" => "poll"}
             }
           } = rpc(port, "events/poll", %{name: "hub.mail"})

    for bad <- [
          %{arguments: %{filter: true}},
          %{arguments: nil},
          %{heartbeatMs: 0},
          %{cursor: 7},
          %{maxAgeMs: -1}
        ] do
      assert %{"error" => %{"code" => -32602}} =
               rpc(port, "events/stream", Map.put(bad, :name, "hub.mail"))
    end

    assert %{"error" => %{"code" => -32602}} = rpc(port, "tools/call", %{name: "listen"})
    assert %{"heartbeatMs" => 30_000} = stream(port, 17)
    first = listen(sock)

    assert %{"error" => %{"code" => -32025, "data" => %{"limit" => "subscriptions", "max" => 1}}} =
             rpc(port, "events/stream", %{name: "hub.mail"})

    cancel(port, 17)
    assert %{"type" => "unwait", "ref" => ^first} = recv(sock)
  end

  test "a wake carries no mail, re-arms without ack, and stops on cancellation", ctx do
    port = start(ctx, ~w(--events))
    sock = welcome(ctx)

    assert %{"heartbeatMs" => 1_000, "cursor" => nil, "truncated" => false} =
             stream(port, "a", %{heartbeatMs: 1, cursor: nil, arguments: %{}})

    first = listen(sock)
    assert %{"cursor" => nil} = notification(port, "a", "heartbeat")
    item = %{"kind" => "future", "call_id" => 19, "from" => "sender", "thread" => 7}

    send_line(sock, %{
      type: "tool_result",
      ref: first,
      woke: true,
      items: [Map.put(item, "body", "private")],
      more: 4,
      text: "Read inbox"
    })

    assert %{
             "name" => "hub.mail",
             "data" => data,
             "eventId" => event_id,
             "timestamp" => at,
             "cursor" => nil
           } = notification(port, "a", "event")

    assert data == %{"items" => [item], "more" => 4, "text" => "Read inbox"}
    assert is_binary(event_id) and event_id != ""
    assert {:ok, _, 0} = DateTime.from_iso8601(at)
    second = listen(sock)
    refute second == first

    send_line(sock, %{type: "tool_result", ref: second, woke: true, items: [], text: "Read inbox"})

    assert %{"data" => %{"items" => [], "more" => 0}, "eventId" => other} =
             notification(port, "a", "event")

    refute other == event_id
    third = listen(sock)
    cancel(port, "a")
    assert %{"type" => "unwait", "ref" => ^third} = recv(sock)
    send_line(sock, %{type: "tool_result", ref: third, woke: true, items: [], text: "late"})
    stream(port, "b", %{heartbeatMs: 1_000})
    listen(sock)
    assert %{"cursor" => nil} = notification(port, "b", "heartbeat")
  end

  test "the stream survives a hub restart and terminates once on refusal", ctx do
    port = start(ctx, ~w(--events))
    sock = welcome(ctx)
    stream(port, 42, %{heartbeatMs: 1_000})
    listen(sock)
    :gen_tcp.close(sock)
    notification(port, 42, "heartbeat")
    assert {:ok, again} = :gen_tcp.accept(ctx.listener, attach_wait_ms())
    assert %{"type" => "attach", "push" => false} = recv(again, child_wait_ms())

    # A busy hub may take a minute to welcome a new connection. The stream is still live.
    for _ <- 1..2 do
      assert_receive {^port, {:data, {:eol, line}}}, 5_000

      assert %{
               "method" => "notifications/events/heartbeat",
               "params" => %{"_meta" => %{@subscription => 42}}
             } = JSON.decode!(line)
    end

    send_line(again, %{type: "welcome", name: "reader"})
    ref = listen(again)

    send_line(again, %{
      type: "tool_result",
      ref: ref,
      is_error: true,
      text: "events need a session number"
    })

    assert %{"error" => %{"code" => code, "message" => "events need a session number"}} =
             notification(port, 42, "terminated")

    assert is_integer(code)
    request(port, 9, "tools/call", %{name: "inbox", _meta: @meta})
    assert %{"name" => "inbox"} = recv(again)
    refute_receive {^port, {:data, _}}, 1_100
  end

  defp start(ctx, flags, events \\ false) do
    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      :exit_status,
      {:line, 1_000_000},
      env: [
        {~c"HOME", ctx.home},
        {~c"HUB_HOME", ctx.home},
        {~c"HUB_MCP_EVENTS", events},
        {~c"HUB_NAME", false}
      ],
      args: [@client, "mcp", "--as", "reader", "--socket", ctx.path] ++ flags
    ])
  end

  defp welcome(ctx, push \\ false) do
    assert {:ok, sock} = :gen_tcp.accept(ctx.listener, attach_wait_ms())
    assert %{"type" => "attach", "push" => ^push} = recv(sock, child_wait_ms())
    send_line(sock, %{type: "welcome", name: "reader"})
    sock
  end

  defp classic(port) do
    request(port, 10, "initialize", %{protocolVersion: "2025-11-25"})
    assert %{"id" => 10, "result" => %{"protocolVersion" => "2025-11-25"} = init} = frame(port)
    refute Map.has_key?(init, "resultType")
    init
  end

  defp stream(port, id, opts \\ %{}) do
    request(port, id, "events/stream", Map.merge(%{name: "hub.mail", _meta: @meta}, opts))
    notification(port, id, "active")
  end

  defp listen(sock) do
    assert %{"type" => "tool", "name" => "listen", "args" => args, "ref" => ref} =
             recv(sock, child_wait_ms())

    assert args == %{"events" => true}
    ref
  end

  defp cancel(port, id) do
    Port.command(port, [
      JSON.encode!(%{
        jsonrpc: "2.0",
        method: "notifications/cancelled",
        params: %{requestId: id}
      }),
      "\n"
    ])
  end

  defp notification(port, id, kind) do
    method = "notifications/events/" <> kind

    assert %{
             "jsonrpc" => "2.0",
             "method" => got,
             "params" => %{"_meta" => %{@subscription => ^id}} = params
           } = frame(port)

    # An idle heartbeat can already be on stdout when the fake hub sends a result.
    if got == "notifications/events/heartbeat" and kind in ["event", "terminated"] do
      notification(port, id, kind)
    else
      assert got == method
      params
    end
  end

  defp rpc(port, method, params \\ %{}) do
    id = System.unique_integer([:positive])
    request(port, id, method, Map.put(params, :_meta, @meta))
    assert %{"id" => ^id} = reply = frame(port)
    reply
  end

  defp request(port, id, method, params) do
    Port.command(port, [
      JSON.encode!(%{jsonrpc: "2.0", method: method, id: id, params: params}),
      "\n"
    ])
  end

  defp frame(port) do
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    JSON.decode!(line)
  end
end
