defmodule Hub.SeveralRestartTest do
  # One `ask` to several names when every connection to the hub ends between the ask and the
  # answers, as at a hub restart (`stop_connections/0`: each connection, its waits and what
  # they held end; the ledger stays). Neither client waits across it for several calls: the
  # MCP server and the CLI end the ask at once, naming the calls. What the test holds: each
  # call is answered from the callee's next connection (a request it took before stays its
  # own; one not taken is still offered), its answer is handed back once (the next `inbox`
  # lists it, the one after does not), and `status` of each reads answered, none left open.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.Call

  @compile {:no_warn_undefined, [HubMcp]}
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup do
    on_exit(&stop_connections/0)
    :ok
  end

  defp call_id(from, to), do: Hub.repo().get_by!(Call, from_name: from, to_name: to).id
  defp row(id), do: Hub.repo().get!(Call, id)
  defp unmarked?(id), do: is_nil(row(id).answer_delivered_at)

  defp waits(name) do
    for(
      {conn, _} <- Registry.lookup(Hub.Presence, name),
      do: map_size(:sys.get_state(conn).waits)
    )
    |> Enum.sum()
  end

  # each call answered and handed back: `status` (read by `status_of`) says so, nothing is open
  defp settled(status_of, ids) do
    for id <- ids do
      json = status_of.(id)
      assert JSON.decode!(json)["status"] == "answered", json
      refute unmarked?(id)
    end
  end

  defp sock_status(sock), do: fn id -> elem(call_tool(sock, "status", %{"call_id" => id}), 0) end

  # the CLI as `name`, with the secret it keeps next to the socket (a name it attached holds it)
  defp cli(name, args) do
    System.cmd("elixir", [@client, "--socket", Hub.Socket.socket_path(), "--as", name | args],
      stderr_to_stdout: true,
      env: [{"HUB_LISTEN", nil}]
    )
  end

  test "the socket's held ask: a request taken before is answered after, each answer once" do
    w = attach("sr-w")
    b = attach("sr-b")
    c = attach("sr-c")

    send_line(w, %{
      "type" => "tool",
      "ref" => "sr1",
      "name" => "ask",
      "args" => %{"to" => ["sr-b", "sr-c"], "request" => "q-sr", "wait_seconds" => 60},
      "ack" => true,
      "hold" => true
    })

    assert %{"type" => "accepted", "ref" => "sr1", "call_ids" => [bid, cid]} = recv(w)

    # both take their request; b answers, and the ask holds that answer unconfirmed
    for {sock, id} <- [{b, bid}, {c, cid}] do
      assert {_, false} = call_tool(sock, "inbox", %{})
      eventually(fn -> row(id).status == "delivered" end)
    end

    {_, false} = call_tool(b, "answer", %{"call_id" => bid, "text" => "ans-b"})
    assert %{"type" => "answer", "call_id" => ^bid, "held_answer" => true} = recv(w)

    stop_connections()

    # the held answer was never shown: it waits to be handed back; c's request stays c's
    assert unmarked?(bid)
    assert row(cid).status == "delivered"
    {_, false} = call_tool(attach("sr-c"), "answer", %{"call_id" => cid, "text" => "ans-c"})

    w2 = attach("sr-w")
    {listed, false} = call_tool(w2, "inbox", %{})
    assert listed =~ "ans-b" and listed =~ "ans-c"
    {again, false} = call_tool(w2, "inbox", %{})
    refute again =~ "ans-b" or again =~ "ans-c"
    settled(sock_status(w2), [bid, cid])
  end

  describe "the MCP server" do
    defp mcp(name) do
      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", name, "--socket", Hub.Socket.socket_path()]
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)
      rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})
      await_attach(fn -> Hub.Presence.online?(name) end)
      port
    end

    defp send_rpc(port, id, method, params),
      do:
        Port.command(
          port,
          JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}) <>
            "\n"
        )

    defp rpc(port, id, method, params) do
      send_rpc(port, id, method, params)
      await_line(port, &(&1["id"] == id))
    end

    defp tool_text(port, id, name, args) do
      rpc(port, id, "tools/call", %{"name" => name, "arguments" => args})["result"]["content"]
      |> hd()
      |> Map.fetch!("text")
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

    test "the ask ends at once, naming both calls; after, its inbox hands back each answer once" do
      b = attach("sr-mb")
      _c = attach("sr-mc")
      port = mcp("sr-mw")

      send_rpc(port, 2, "tools/call", %{
        "name" => "ask",
        "arguments" => %{"to" => ["sr-mb", "sr-mc"], "request" => "q-mcp", "wait_seconds" => 60}
      })

      await_child(fn -> waits("sr-mw") == 1 end)
      {bid, cid} = {call_id("sr-mw", "sr-mb"), call_id("sr-mw", "sr-mc")}
      {_, false} = call_tool(b, "answer", %{"call_id" => bid, "text" => "ans-b"})
      eventually(fn -> Registry.lookup(Hub.HeldAnswers, bid) != [] end)

      stop_connections()

      out = await_line(port, &(&1["id"] == 2))["result"]["content"] |> hd() |> Map.fetch!("text")
      assert out =~ "calls #{bid}, #{cid} were sent (do not ask again)"
      # held, never confirmed: let go, so it comes by `inbox` (shown here it would come twice)
      refute out =~ "ans-b"

      # c never took its request: offered after, as before
      await_attach(fn -> Hub.Presence.online?("sr-mw") end)
      c = attach("sr-mc")
      {listed, false} = call_tool(c, "inbox", %{})
      assert listed =~ "q-mcp"
      {_, false} = call_tool(c, "answer", %{"call_id" => cid, "text" => "ans-c"})

      listed = tool_text(port, 3, "inbox", %{})
      assert listed =~ "ans-b" and listed =~ "ans-c"
      again = tool_text(port, 4, "inbox", %{})
      refute again =~ "ans-b" or again =~ "ans-c"
      settled(&tool_text(port, 10 + &1, "status", %{"call_id" => &1}), [bid, cid])
    end
  end

  test "the CLI's ask --wait to several exits naming both calls; the answer it printed is not listed again" do
    b = attach("sr-cb")
    _c = attach("sr-cc")

    task = Task.async(fn -> cli("sr-cw", ["ask", "sr-cb,sr-cc", "q-cli", "--wait", "30"]) end)

    await_child(fn -> waits("sr-cw") == 1 end)
    {bid, cid} = {call_id("sr-cw", "sr-cb"), call_id("sr-cw", "sr-cc")}
    {_, false} = call_tool(b, "answer", %{"call_id" => bid, "text" => "ans-b"})
    # the CLI prints each answer as it comes: marked at the write
    eventually(fn -> not unmarked?(bid) end)

    stop_connections()

    assert {out, 1} = Task.await(task, child_wait_ms())
    assert out =~ "ans-b"
    assert out =~ "calls #{bid}, #{cid} were sent and stay open unless answered above"

    {_, false} = call_tool(attach("sr-cc"), "answer", %{"call_id" => cid, "text" => "ans-c"})
    assert {listed, 0} = cli("sr-cw", ["inbox"])
    assert listed =~ "ans-c"
    refute listed =~ "ans-b"
    settled(fn id -> elem(cli("sr-cw", ["status", "#{id}", "--json"]), 0) end, [bid, cid])
  end
end
