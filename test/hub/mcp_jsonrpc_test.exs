defmodule Hub.McpJsonrpcTest do
  # The MCP server's side of JSON-RPC: `initialize` names the revision the client asked for
  # when it speaks it, else the newest it speaks, never one it does not
  # (`HubMcp.protocol_version/1`); a line that is no request it can read gets an error with
  # id null (`HubMcp.check/1`); one that fails in the server gets an internal error, and the
  # server goes on (`HubMcp.safely/3`). The Antigravity and OpenCode server, `HubMcpRouted`,
  # uses the same functions.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubMcp]}
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  @newest "2025-11-25"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup do
    on_exit(fn -> Hub.Test.Helpers.stop_connections() end)
    :ok
  end

  defp init(v), do: %{"method" => "initialize", "params" => %{"protocolVersion" => v}}

  test "a revision it speaks is named back" do
    for v <- ~w(2025-11-25 2025-06-18 2025-03-26 2024-11-05),
        do: assert(HubMcp.protocol_version(init(v)) == v)
  end

  test "any other request gets the newest it speaks" do
    # the session-free revision, one it never spoke, a future one, a draft, none, not a string
    for v <- ["2026-07-28", "2025-09-01", "2099-12-31", "draft", "", nil, 20_251_125, %{}],
        do: assert(HubMcp.protocol_version(init(v)) == @newest)

    # no version, no params, params that are no object
    for m <- [%{"params" => %{}}, %{}, %{"params" => []}, %{"params" => "2025-06-18"}],
        do: assert(HubMcp.protocol_version(m) == @newest)
  end

  test "the stdio server answers initialize with the negotiated revision" do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        args: [@client, "mcp", "--as", "pv", "--socket", Hub.Socket.socket_path()]
      ])

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)

    assert %{"result" => %{"protocolVersion" => @newest}} =
             rpc(port, 1, "initialize", %{"protocolVersion" => "2026-07-28"})

    # a second initialize on the same pipe is answered the same way (no session state)
    assert %{"result" => %{"protocolVersion" => "2025-06-18"}} =
             rpc(port, 2, "initialize", %{"protocolVersion" => "2025-06-18"})

    # params that are no object: the newest, and invalid params for a tool call, and it
    # still answers after both
    assert %{"result" => %{"protocolVersion" => @newest}} = rpc(port, 3, "initialize", [])

    for {id, params} <- [{4, []}, {5, "whoami"}, {6, nil}],
        do: assert(%{"error" => %{"code" => -32602}} = rpc(port, id, "tools/call", params))

    # and with no params at all
    Port.command(port, ~s({"jsonrpc":"2.0","id":8,"method":"tools/call"}) <> "\n")
    assert %{"id" => 8, "error" => %{"code" => -32602}} = next_frame(port)

    assert %{"result" => %{}} = rpc(port, 7, "ping", %{})
  end

  test "a bad UTF-8 line gets a parse error without corrupting later JSON on the pipe" do
    port = open("jr-utf8")
    Port.command(port, <<255, ?\n>>)
    assert %{"id" => nil, "error" => %{"code" => -32700}} = next_frame(port)
    Port.command(port, ~s({"jsonrpc":"2.0","id":1,"method":"tools/list"}\n))
    assert_receive {^port, {:data, {:eol, line}}}, child_wait_ms()
    refute line =~ "\\x{"
    assert %{"id" => 1, "result" => %{"tools" => tools}} = JSON.decode!(line)
    assert Enum.any?(tools, &(&1["name"] == "agents"))
    assert line =~ "block:…"

    # A byte inside a quoted string must not turn into a valid request. Send the next
    # frame in the same write so it can already be buffered when the first one fails.
    Port.command(port, [
      ~s({"jsonrpc":"2.0","id":"),
      <<0xC3>>,
      ~s(","method":"ping"}\n),
      ~s({"jsonrpc":"2.0","id":"č🙂","method":"ping"}\n)
    ])

    assert %{"id" => nil, "error" => %{"code" => -32700}} = next_frame(port)
    assert %{"id" => "č🙂", "result" => %{}} = next_frame(port)
  end

  test "a line that is no request it can read gets an error with id null, and the server goes on" do
    port = open("jr")

    for {line, code} <- [
          {"not json", -32700},
          # the decoder raises on this one (SystemLimitError) instead of returning an error
          {~s({"jsonrpc":"2.0","method":"ping","id":#{String.duplicate("9", 1_300_000)}}),
           -32700},
          {~s({"jsonrpc":"2.0","id":1,"method":"ping"), -32700},
          {~s([{"jsonrpc":"2.0","id":1,"method":"ping"}]), -32600},
          {"42", -32600},
          {~s({"jsonrpc":"2.0","id":null,"method":"ping"}), -32600},
          {~s({"jsonrpc":"2.0","id":1.5,"method":"ping"}), -32600},
          {~s({"jsonrpc":"2.0","id":{},"method":"ping"}), -32600}
        ] do
      Port.command(port, line <> "\n")

      assert %{"id" => nil, "error" => %{"code" => ^code}} = next_frame(port)
    end

    # a tool's name that is no string, in a message that reads well: an error, and still there
    Port.command(
      port,
      ~s({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":{"k":"v"}}}\n)
    )

    assert %{"id" => 3, "error" => %{"code" => code}} = next_frame(port)
    assert code in [-32602, -32603]

    # a notification and a response from the client are no requests: nothing is written, so the
    # next frame is the ping's
    Port.command(port, ~s({"jsonrpc":"2.0","method":"notifications/initialized"}) <> "\n")
    Port.command(port, ~s({"jsonrpc":"2.0","id":9,"result":{}}) <> "\n")
    Port.command(port, ~s({"jsonrpc":"2.0","id":2,"method":"ping"}) <> "\n")
    assert %{"id" => 2, "result" => %{}} = next_frame(port)
    assert %{"id" => "s", "result" => %{}} = rpc(port, "s", "ping", %{})
  end

  test "a call limit no timer takes does not fail a call that was already sent" do
    port = open("jr-limit", [{~c"HUB_CALL_MS", ~c"1" ++ List.duplicate(?0, 30)}])

    for id <- 1..2 do
      Port.command(
        port,
        ~s({"jsonrpc":"2.0","id":#{id},"method":"tools/call","params":{"name":"whoami","arguments":{}}}\n)
      )

      assert %{"id" => ^id, "result" => %{"content" => [%{"text" => text} | _]}} =
               next_frame(port)

      assert text =~ "jr-limit"
    end
  end

  test "a line that fails in the server gets an internal error for its id; the state stays" do
    boom = fn _line, _state -> raise "boom" end
    line = ~s({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{}})

    {out, err} =
      with_io(:stderr, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          assert HubMcp.safely(line, :before, boom) == :before
        end)
      end)

    assert %{"id" => 7, "error" => %{"code" => -32603}} = JSON.decode!(String.trim(out))
    # the kind and the place, not the message: it can quote what the client sent
    assert err =~ "(RuntimeError in "
    assert err =~ "HubMcp.safely/3"
    refute err =~ "boom"

    # a stack entry that is a fun, and one that holds the arguments: still answered, and the
    # arguments are not logged
    for {stack, place} <- [
          {[{fn -> :ok end, 0, []}], "ArgumentError in an unknown place"},
          {[{fn _ -> :ok end, ["private"], []}, {String, :trim, ["private"], [line: 5]}],
           "ArgumentError in String.trim/1:5"}
        ] do
      raising = fn _line, _state -> :erlang.raise(:error, :badarg, stack) end

      {out, err} =
        with_io(:stderr, fn ->
          ExUnit.CaptureIO.capture_io(fn ->
            assert HubMcp.safely(line, :before, raising) == :before
          end)
        end)

      assert %{"id" => 7, "error" => %{"code" => -32603}} = JSON.decode!(String.trim(out))
      assert err =~ place
      refute err =~ "private"
    end

    # a notification that fails gets no answer
    note = ~s({"jsonrpc":"2.0","method":"notifications/cancelled","params":{}})

    {out, _} =
      with_io(:stderr, fn ->
        ExUnit.CaptureIO.capture_io(fn -> HubMcp.safely(note, :s, boom) end)
      end)

    assert out == ""

    # nor does a line the decoder itself raises on, and the state still comes back
    huge = ~s({"jsonrpc":"2.0","method":"ping","id":#{String.duplicate("9", 1_300_000)}})

    {out, _} =
      with_io(:stderr, fn ->
        ExUnit.CaptureIO.capture_io(fn -> assert HubMcp.safely(huge, :s, boom) == :s end)
      end)

    assert out == ""
  end

  defp open(name, env \\ []) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        {:line, 1_000_000},
        env: env,
        args: [@client, "mcp", "--as", name, "--socket", Hub.Socket.socket_path()]
      ])

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    port
  end

  defp with_io(device, fun) do
    ref = make_ref()
    err = ExUnit.CaptureIO.capture_io(device, fn -> send(self(), {ref, fun.()}) end)
    receive do: ({^ref, out} -> {out, err})
  end

  defp rpc(port, id, method, params) do
    Port.command(
      port,
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
        "\n"
    )

    await_line(port, &(&1["id"] == id))
  end

  # the next line the server writes, whatever it is
  defp next_frame(port) do
    receive do
      {^port, {:data, {:eol, line}}} -> JSON.decode!(line)
    after
      child_wait_ms() -> flunk("no line from the MCP server")
    end
  end

  defp await_line(port, pred) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, msg} when is_map(msg) -> if pred.(msg), do: msg, else: await_line(port, pred)
          _ -> await_line(port, pred)
        end
    after
      child_wait_ms() -> flunk("no matching line from the MCP server")
    end
  end
end
