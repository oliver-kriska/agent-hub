defmodule Hub.AnswerEchoTest do
  # An answer comes back with its request's first line, not the whole request: the asker wrote
  # it, and `status` shows it whole.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    stop_connections()
    on_exit(&stop_connections/0)
    :ok
  end

  defp answered(asker, callee, request) do
    {text, false} = call_tool(asker, "ask", %{"to" => "bob", "request" => request})
    [id] = Regex.run(~r/call (\d+)/, text, capture: :all_but_first)
    {_, false} = call_tool(callee, "inbox", %{})
    {_, false} = call_tool(callee, "answer", %{"call_id" => id, "text" => "done"})
    String.to_integer(id)
  end

  test "an answer's request is its first line, cut at 200 characters, with its whole size" do
    me = attach("me")
    bob = attach("bob")
    long = String.duplicate("é", 300) <> "\n" <> String.duplicate("second line ", 400)
    id = answered(me, bob, long)

    {text, false} = call_tool(me, "inbox", %{})
    [answer] = Jason.decode!(text)["answers"]
    assert answer["call_id"] == id
    assert answer["answer"] == "done"
    assert answer["request"] == String.duplicate("é", 200) <> "…"
    assert answer["request_bytes"] == byte_size(long)
    assert answer["request_cut"] == true

    # the whole text, where it is asked for by id
    {status, false} = call_tool(me, "status", %{"call_id" => id})
    assert Jason.decode!(status)["request"] == long
  end

  test "a short one-line request comes back whole, with no cut mark" do
    me = attach("me")
    bob = attach("bob")

    for request <- ["what is 6 x 7?", "what is 6 x 7?\n"] do
      answered(me, bob, request)
      {text, false} = call_tool(me, "inbox", %{})
      [answer] = Jason.decode!(text)["answers"]
      assert answer["request"] == "what is 6 x 7?"
      assert answer["request_bytes"] == byte_size(request)
      refute Map.has_key?(answer, "request_cut")
    end
  end

  test "a request that starts with blank lines: its first line with text" do
    me = attach("me")
    bob = attach("bob")
    answered(me, bob, "\n\r\n  the question\r\nmore")

    {text, false} = call_tool(me, "inbox", %{})
    [answer] = Jason.decode!(text)["answers"]
    assert answer["request"] == "the question"
    assert answer["request_cut"] == true
  end

  test "control characters in the first line become spaces; a line of them alone is skipped" do
    me = attach("me")
    bob = attach("bob")
    answered(me, bob, "\e\u202E\u0007\nwhat\ris\e]0;x\u0007 this\u2028now\nmore")

    {text, false} = call_tool(me, "inbox", %{})
    [answer] = Jason.decode!(text)["answers"]
    assert answer["request"] == "what is ]0;x  this now"
    assert answer["request_cut"] == true
  end

  test "a line of 200 characters of 7 bytes each: cut at 800 bytes too" do
    me = attach("me")
    bob = attach("bob")
    answered(me, bob, String.duplicate("e\u0301\u0301\u0301", 200))

    {text, false} = call_tool(me, "inbox", %{})
    [answer] = Jason.decode!(text)["answers"]
    assert byte_size(answer["request"]) <= 800 + byte_size("…")
    assert answer["request_cut"] == true
  end

  test "a request of several short lines: the first line, marked as cut" do
    me = attach("me")
    bob = attach("bob")
    answered(me, bob, "first\nsecond")

    {text, false} = call_tool(me, "inbox", %{})
    [answer] = Jason.decode!(text)["answers"]
    assert answer["request"] == "first"
    assert answer["request_cut"] == true
  end
end
