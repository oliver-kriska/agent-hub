defmodule Hub.McpAskedNoteTest do
  # The MCP server's waited `ask`: the `accepted` warning's sentence about where the callee
  # stood is dropped once the call was answered, and said with its time when the wait ended
  # without an answer; other warnings keep their place (`HubMcp.asked_note/2`).
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @compile {:no_warn_undefined, [HubMcp]}
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  @client Hub.Test.Helpers.client()
  @moduletag timeout: 3 * Hub.Test.Helpers.child_wait_ms()

  @marked ~r/When asked \(\d\d:\d\d UTC\): This hub has seen no listener of /

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  setup do
    on_exit(fn -> Hub.Test.Helpers.stop_connections() end)
    :ok
  end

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

  defp mcp_ask(port, id, args),
    do: send_rpc(port, id, "tools/call", %{"name" => "ask", "arguments" => args})

  defp text(r), do: r["result"]["content"] |> hd() |> Map.get("text")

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

  defp open_call(from, to) do
    eventually(fn ->
      Hub.Call
      |> Hub.repo().all()
      |> Enum.find(&(&1.from_name == from and &1.to_name == to and &1.status == "pending"))
    end)
  end

  test "plain MCP accepts empty selectors but rejects a session on a real follow-up" do
    attach("an-deaf")
    port = mcp("an-asker")

    args = %{
      "to" => "an-deaf",
      "request" => "ping",
      "session" => "",
      "re" => 0,
      "replaces" => 0,
      "parent_call_id" => 0,
      "deadline_s" => 86_400,
      "wait_seconds" => 0
    }

    mcp_ask(port, 2, args)
    assert %{"result" => %{"isError" => false}} = await_line(port, &(&1["id"] == 2))

    assert [%{id: id, parent_call_id: nil, re_call_id: nil, to_session: nil}] =
             Hub.repo().all(Hub.Call)

    mcp_ask(port, 3, %{args | "re" => id, "session" => "1234"})
    reply = await_line(port, &(&1["id"] == 3))
    assert reply["result"]["isError"]
    assert text(reply) =~ "--session is not for a follow-up"
    assert Hub.repo().aggregate(Hub.Call, :count) == 1

    mcp_ask(port, 4, %{args | "re" => id, "replaces" => ""})
    assert text(await_line(port, &(&1["id"] == 4))) =~ "follows call #{id}"
  end

  test "answered: the callee's sentence is gone; where the call goes stays" do
    deaf = attach("an-deaf")
    port = mcp("an-asker")

    # the first ask, answered by nobody: the second follows it (`re`)
    mcp_ask(port, 2, %{"to" => "an-deaf", "request" => "first"})
    assert text(await_line(port, &(&1["id"] == 2))) =~ "This hub has seen no listener of an-deaf"
    first = open_call("an-asker", "an-deaf")

    mcp_ask(port, 3, %{
      "to" => "an-deaf",
      "request" => "second",
      "re" => first.id,
      "wait_seconds" => 30
    })

    second =
      eventually(fn ->
        Hub.Call
        |> Hub.repo().all()
        |> Enum.find(&(&1.from_name == "an-asker" and &1.re_call_id == first.id))
      end)

    # the callee takes its inbox, then answers
    assert {_, false} = call_tool(deaf, "inbox", %{})

    assert {"answer to call " <> _, false} =
             call_tool(deaf, "answer", %{"call_id" => second.id, "text" => "done"})

    out = text(await_line(port, &(&1["id"] == 3)))
    assert out =~ "done"
    assert [_, note] = String.split(out, "\n\nNote: ", parts: 2)
    assert note =~ "Call #{second.id} follows call #{first.id}"
    refute note =~ "listener"
    refute note =~ "When asked"
  end

  test "answered with nothing else to say: no note at all" do
    deaf = attach("ao-deaf")
    port = mcp("ao-asker")
    mcp_ask(port, 2, %{"to" => "ao-deaf", "request" => "q", "wait_seconds" => 30})
    call = open_call("ao-asker", "ao-deaf")
    assert {_, false} = call_tool(deaf, "inbox", %{})
    assert {_, false} = call_tool(deaf, "answer", %{"call_id" => call.id, "text" => "done"})

    out = text(await_line(port, &(&1["id"] == 2)))
    assert out =~ "done"
    refute out =~ "Note:"
  end

  test "no answer within the wait: the sentence stays, with when it was said; to several, each" do
    attach("nt-deaf")
    attach("nt-deaf2")
    port = mcp("nt-asker")

    mcp_ask(port, 2, %{"to" => "nt-deaf", "request" => "q", "wait_seconds" => 1})
    out = text(await_line(port, &(&1["id"] == 2)))
    assert out =~ "no answer to call"

    assert out =~
             ~r/\n\nNote: When asked \(\d\d:\d\d UTC\): This hub has seen no listener of nt-deaf \(/

    mcp_ask(port, 3, %{"to" => ["nt-deaf", "nt-deaf2"], "request" => "q", "wait_seconds" => 1})
    out = text(await_line(port, &(&1["id"] == 3)))
    assert length(Regex.scan(@marked, out)) == 2
    assert out =~ "listener of nt-deaf ("
    assert out =~ "listener of nt-deaf2 ("
  end

  describe "an ask kept across a lost connection" do
    defp waits(name) do
      case Registry.lookup(Hub.Presence, name) do
        [{conn, _}] -> map_size(:sys.get_state(conn).waits)
        _ -> 0
      end
    end

    # The ask waits and the server has read its `accepted` (a later call's result comes after it
    # on the same connection); then every hub connection drops. The server attaches again by
    # itself and waits on the same call (`await`), its kept warning with it.
    defp ask_then_drop(port, asker, to, wait_s) do
      mcp_ask(port, 2, %{"to" => to, "request" => "q", "wait_seconds" => wait_s})
      await_child(fn -> waits(asker) == 1 end)
      call = open_call(asker, to)
      assert rpc(port, 3, "tools/call", %{"name" => "whoami", "arguments" => %{}})["result"]
      stop_connections()
      eventually(fn -> not Hub.Presence.online?(asker) end, 300)
      await_attach(fn -> waits(asker) == 1 end)
      call
    end

    test "answered after the reconnect: no note" do
      attach("rc-deaf")
      port = mcp("rc-asker")
      call = ask_then_drop(port, "rc-asker", "rc-deaf", 60)

      deaf = attach("rc-deaf")
      assert {_, false} = call_tool(deaf, "inbox", %{})
      assert {_, false} = call_tool(deaf, "answer", %{"call_id" => call.id, "text" => "done"})

      out = text(await_line(port, &(&1["id"] == 2)))
      assert out =~ "done"
      refute out =~ "Note:"
    end

    test "still open when the wait after the reconnect ends: marked, and the server goes on" do
      attach("ro-deaf")
      port = mcp("ro-asker")
      ask_then_drop(port, "ro-asker", "ro-deaf", 12)

      out = text(await_line(port, &(&1["id"] == 2)))
      assert out =~ "no answer to call"

      assert out =~
               ~r/\n\nNote: When asked \(\d\d:\d\d UTC\): This hub has seen no listener of ro-deaf \(/

      assert %{"isError" => false} =
               rpc(port, 4, "tools/call", %{"name" => "whoami", "arguments" => %{}})["result"]
    end
  end

  test "the warning's other sentences keep their place and wording" do
    said = "This hub has seen no listener of x (since 09:00)."
    w = "Call 2 follows call 1 (pending). " <> said <> " x has a new session since your call 1."
    asked = {:asked, w, [said], "10:42", true}

    assert HubMcp.asked_note(asked, %{"status" => "answered"}) ==
             "Call 2 follows call 1 (pending). x has a new session since your call 1."

    assert HubMcp.asked_note(asked, %{}) ==
             "Call 2 follows call 1 (pending). When asked (10:42 UTC): " <>
               said <> " x has a new session since your call 1."

    assert HubMcp.asked_note(asked, %{"status" => "expired"}) == HubMcp.asked_note(asked, %{})
    # the sentence alone: nothing left once answered
    assert HubMcp.asked_note({:asked, said, [said], "10:42", true}, %{"status" => "answered"}) ==
             nil

    # an ask to several says nothing per call: marked, not cut, even when answered
    assert HubMcp.asked_note({:asked, said, [said], "10:42", false}, %{"status" => nil}) ==
             "When asked (10:42 UTC): " <> said

    # a hold or a failure is no answer: marked
    for status <- ["failed", "delivered"],
        do: assert(HubMcp.asked_note(asked, %{"status" => status}) =~ "When asked (10:42 UTC): ")

    # a callee that listened: its sentence is not in the warning, which stays as it came
    other = {:asked, "Call 2 follows call 1 (pending).", [said], "10:42", true}

    for status <- ["answered", nil],
        do:
          assert(
            HubMcp.asked_note(other, %{"status" => status}) == "Call 2 follows call 1 (pending)."
          )

    # a warning with no callee sentence (an older hub), as it came
    assert HubMcp.asked_note("plain", %{"status" => "answered"}) == "plain"
    assert HubMcp.asked_note(nil, %{}) == nil
  end
end
