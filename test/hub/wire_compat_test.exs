defmodule Hub.WireCompatTest do
  # Sessions keep an older `hub mcp` or `next` running across an upgrade, so this hub must
  # serve the client of earlier releases. These are the lines a pre.8 client
  # (v0.1.0-pre.8, priv/hub/hub.exs) writes, byte for byte as it builds them, and the fields
  # it reads back. A new hub may add fields and message types; it must never drop or rename
  # one of these, nor change what a value means. Hub.Socket's moduledoc says the same.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    on_exit(&stop_connections/0)
  end

  defp connect do
    {:ok, s} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false,
        buffer: 16_777_216
      ])

    s
  end

  # As pre.8's send_line: JSON.encode! of a map, then "\n".
  defp send!(s, map), do: :ok = :gen_tcp.send(s, [JSON.encode!(map), "\n"])

  defp recv!(s) do
    {:ok, line} = :gen_tcp.recv(s, 0, 5_000)
    JSON.decode!(line)
  end

  # Until a line of TYPE (others, such as offers, are skipped as the client skips them).
  defp recv_type!(s, type) do
    case recv!(s) do
      %{"type" => ^type} = m -> m
      _ -> recv_type!(s, type)
    end
  end

  # pre.8's attach line: nil fields left out, as `Map.reject(…, is_nil)`.
  defp attach!(name, extra \\ %{}) do
    s = connect()

    send!(
      s,
      Map.merge(
        %{
          "type" => "attach",
          "name" => name,
          "harness" => "cli",
          "push" => false,
          "register" => true,
          "takeover" => false
        },
        extra
      )
    )

    welcome = recv!(s)
    # what pre.8 reads from a welcome
    assert %{"type" => "welcome", "name" => ^name, "kind" => _, "host" => _, "build" => b} =
             welcome

    assert is_binary(b)
    assert is_binary(welcome["secret"])
    {s, welcome["secret"]}
  end

  defp tool!(s, ref, name, args) do
    send!(s, %{"type" => "tool", "ref" => ref, "name" => name, "args" => args})
  end

  test "attach, welcome with its secret, a second attach with it, and a refusal" do
    {first, secret} = attach!("compat-a")
    :gen_tcp.close(first)
    s = connect()

    send!(s, %{
      "type" => "attach",
      "name" => "compat-a",
      "harness" => "cli",
      "push" => false,
      "register" => false,
      "secret" => secret,
      "takeover" => false
    })

    assert %{"type" => "welcome", "name" => "compat-a"} = w = recv!(s)
    refute Map.has_key?(w, "secret")

    s = connect()
    send!(s, %{"type" => "attach", "name" => "no good", "harness" => "cli"})
    assert %{"type" => "rejected", "reason" => reason} = recv!(s)
    assert is_binary(reason)
  end

  test "tool calls: tool_result with ref, text and is_error" do
    {s, _} = attach!("compat-b")
    tool!(s, "1", "whoami", %{})

    assert %{"type" => "tool_result", "ref" => "1", "text" => text, "is_error" => false} =
             recv_type!(s, "tool_result")

    assert JSON.decode!(text)["name"] == "compat-b"

    tool!(s, "2", "inbox", %{
      "wait_seconds" => 1,
      "new_only" => true,
      "since" => "2026-01-01T00:00:00Z"
    })

    assert %{"type" => "tool_result", "ref" => "2", "is_error" => false} =
             recv_type!(s, "tool_result")
  end

  test "an older MCP client can send empty selectors to several names without a client upgrade" do
    attach!("compat-one")
    attach!("compat-two")
    {s, _} = attach!("compat-old", %{"role" => "mcp", "harness" => "codex"})

    tool!(s, "1", "ask", %{
      "to" => ["compat-one", "compat-two"],
      "request" => "ping",
      "session" => 0,
      "re" => "",
      "replaces" => "",
      "parent_call_id" => ""
    })

    assert %{"type" => "tool_result", "ref" => "1", "is_error" => false} =
             recv_type!(s, "tool_result")

    assert Enum.sort(Enum.map(Hub.repo().all(Hub.Call), & &1.to_name)) ==
             ["compat-one", "compat-two"]
  end

  test "ask with a wait: accepted with call_id, then the answer's tool_result with status; push events" do
    {callee, _} = attach!("compat-c", %{"push" => true, "harness" => "claude"})
    {caller, _} = attach!("compat-d")

    tool!(caller, "1", "ask", %{"to" => "compat-c", "request" => "ping", "wait_seconds" => 5})
    assert %{"type" => "accepted", "ref" => "1", "call_id" => id} = recv_type!(caller, "accepted")
    assert is_integer(id)

    # what a pre.8 MCP server forwards: content and meta (kind, call_id, from)
    event = recv_type!(callee, "event")
    assert %{"content" => content, "meta" => meta} = event
    assert is_binary(content)
    assert %{"kind" => "request", "call_id" => cid, "from" => "compat-d"} = meta
    assert cid == to_string(id)

    tool!(callee, "9", "answer", %{"call_id" => cid, "text" => "pong"})

    assert %{"type" => "tool_result", "ref" => "9", "is_error" => false} =
             recv_type!(callee, "tool_result")

    assert %{
             "type" => "tool_result",
             "ref" => "1",
             "text" => text,
             "is_error" => false,
             "status" => "answered"
           } =
             recv_type!(caller, "tool_result")

    assert text =~ "pong"
  end

  test "ask to several names: accepted with call_ids, one answer line each, then the summary" do
    {b, _} = attach!("compat-e", %{"push" => true})
    {c, _} = attach!("compat-f", %{"push" => true})
    {caller, _} = attach!("compat-g")

    tool!(caller, "1", "ask", %{
      "to" => ["compat-e", "compat-f"],
      "request" => "both?",
      "wait_seconds" => 5
    })

    assert %{"type" => "accepted", "ref" => "1", "call_ids" => [_, _] = ids} =
             recv_type!(caller, "accepted")

    for callee <- [b, c] do
      %{"meta" => %{"call_id" => cid}} = recv_type!(callee, "event")
      tool!(callee, "9", "answer", %{"call_id" => cid, "text" => "yes"})
    end

    for _ <- ids do
      assert %{
               "type" => "answer",
               "ref" => "1",
               "call_id" => cid,
               "status" => "answered",
               "text" => t
             } =
               recv_type!(caller, "answer")

      assert cid in ids and t =~ "yes"
    end

    # pre.8 exits 3 only for failed, cancelled or expired here
    assert %{"type" => "tool_result", "ref" => "1", "is_error" => false, "text" => summary} =
             last = recv_type!(caller, "tool_result")

    assert summary =~ "all 2 calls ended"
    refute last["status"] in ~w(failed cancelled expired)
  end

  test "an inbox listing keeps requests, answers and note, and a request its fields" do
    {callee, _} = attach!("compat-h")
    {caller, _} = attach!("compat-i")
    tool!(caller, "1", "ask", %{"to" => "compat-h", "request" => "listed"})
    assert %{"type" => "tool_result", "is_error" => false} = recv_type!(caller, "tool_result")

    tool!(callee, "2", "inbox", %{})
    %{"text" => text} = recv_type!(callee, "tool_result")
    assert %{"requests" => [req], "answers" => [], "note" => note} = JSON.decode!(text)
    assert is_binary(note)

    assert %{
             "call_id" => id,
             "from" => "compat-i",
             "request" => "listed",
             "status" => _,
             "hop" => _
           } =
             req

    assert is_integer(id)
  end

  # pre.8 passes these tool texts through as JSON; a new hub adds `listening`, `deadline_at`,
  # `deadline_in` and `undelivered_at` beside them and keeps every key it had
  test "agents and status keep their fields, with new ones only added" do
    {callee, _} = attach!("compat-j")
    {caller, _} = attach!("compat-k")

    tool!(caller, "1", "agents", %{})
    %{"text" => text, "is_error" => false} = recv_type!(caller, "tool_result")
    entry = Enum.find(JSON.decode!(text)["endpoints"], &(&1["name"] == "compat-j"))
    assert %{"name" => "compat-j", "kind" => "session", "online" => true} = entry
    assert entry["listening"] == "none"

    tool!(caller, "2", "ask", %{"to" => "compat-j", "request" => "seen?"})
    %{"text" => sent} = recv_type!(caller, "tool_result")
    [_, id] = Regex.run(~r/call (\d+)/, sent)

    tool!(caller, "3", "status", %{"call_id" => String.to_integer(id)})
    %{"text" => text, "is_error" => false} = recv_type!(caller, "tool_result")
    view = JSON.decode!(text)

    assert %{
             "call_id" => _,
             "from" => "compat-k",
             "from_kind" => "session",
             "to" => "compat-j",
             "status" => "pending",
             "hop" => _,
             "request" => "seen?"
           } = view

    assert %{"listening" => "none", "deadline_at" => _, "deadline_in" => _} = view
    :gen_tcp.close(callee)
  end
end
