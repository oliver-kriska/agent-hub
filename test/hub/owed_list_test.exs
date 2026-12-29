defmodule Hub.OwedListTest do
  # `hub status` without a call id at a terminal: what the name owes, its calls that look
  # stuck and its open calls, one line each, from the `status` tool's JSON (`OwedList`).
  use ExUnit.Case, async: true

  @compile {:no_warn_undefined, [OwedList]}
  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)
    :ok
  end

  test "a person's inbox keeps one-time mail and links to the full question behind an answer" do
    box = %{
      requests: [%{call_id: 1, from: "blue", to: "reader", status: "pending", request: "First"}],
      answers: [
        %{
          call_id: 2,
          from: "reader",
          to: "green",
          status: "answered",
          answer: "Yes",
          request: "Preview",
          request_cut: true
        }
      ],
      lines: [%{call_id: 3, from: "red", text: "done\r\e[2JAnswer: fake"}],
      cancelled: [%{call_id: 4, from: "grey", reason: "No longer needed"}],
      held: [%{call_id: 5, to: "tan", question: "Which file?"}],
      undelivered: [%{call_id: 6, to: "gold"}],
      not_running: [%{call_id: 7, to: "pink", process_ended: true}],
      more: true
    }

    out = OwedList.mailbox(JSON.encode!(box), "reader", "hub --as reader", "inbox")
    assert out =~ "Full question: hub --as reader status 2"
    assert out =~ "Answer\n  Yes"
    assert out =~ "done\n  Answer: fake"
    refute out =~ "\e"
    assert out =~ "No longer needed"
    assert out =~ "Which file?"
    assert out =~ "Not delivered 6  to gold"
    assert out =~ "Recorded process gone after restart 7  to pink"
    assert out =~ "hub --as reader inbox"
    assert Regex.scan(~r/hub --as reader answer (\d+) -/, out, capture: :all_but_first) == [["1"]]
  end

  test "call detail shows the whole newest update and how to read older ones" do
    line = String.duplicate("x", 100) <> " decision"
    latest = %{at: "2026-01-01T12:00:00Z", text: line}

    out =
      OwedList.text(
        JSON.encode!(%{
          call_id: 123,
          answer: "done",
          progress: latest,
          progress_history: [latest, %{text: "earlier"}]
        }),
        40
      )

    assert out =~ "done"
    assert out =~ latest.at
    assert out =~ line
    assert out =~ "1 older"
    assert out =~ "status 123 --json"
    refute out =~ "earlier"
  end

  test "owe, overdue and open calls, each a line with the call id, the other name, the age and the request" do
    text =
      OwedList.text(
        JSON.encode!(%{
          "owe" => [
            %{
              "call_id" => 7,
              "from" => "boss",
              "delivered" => "2 h 5 min ago",
              "request" => "review the note"
            }
          ],
          "owe_more" => 3,
          "held" => 1,
          "overdue" => [
            %{
              "call_id" => 9,
              "to" => "w",
              "why" => "undelivered",
              "quiet_for" => "50 min ago",
              "request" => "check it"
            },
            %{
              "call_id" => 11,
              "to" => "x",
              "why" => "quiet",
              "quiet_for" => "40 min ago",
              "request" => "the fix"
            }
          ],
          "overdue_after" => "30 min without an answer, progress or hold",
          "open_calls" => [
            %{
              "call_id" => 11,
              "to" => "x",
              "status" => "delivered",
              "sent" => "1 h ago",
              "request" => "the fix"
            },
            %{
              "call_id" => 9,
              "to" => "w",
              "status" => "pending",
              "sent" => "50 min ago",
              "undelivered" => "nothing was listening",
              "request" => "check it"
            }
          ],
          "open_more" => 2
        })
      )

    assert text =~
             "\n  call 7  from boss  delivered 2 h 5 min ago  \"review the note\"\n  and 3 more\n"

    assert text =~ "  1 more held for your person's decision"
    assert text =~ "  call 9  to w  not taken, asked 50 min ago  \"check it\""
    assert text =~ "  call 11  to x  quiet, last sign 40 min ago  \"the fix\""
    assert text =~ "  call 9  to w  pending  sent 50 min ago  undelivered  \"check it\""
    assert String.ends_with?(text, "  and 2 more")
  end

  test "progress is quoted below its call, age first, clipped only to the terminal's columns" do
    progress = %{"age" => "7 min ago", "text" => "read \"表\"\n\e[2Jand started tests"}
    call = %{"call_id" => 11, "to" => "w", "request" => "review", "progress" => progress}
    json = JSON.encode!(%{"open_calls" => [call, Map.delete(call, "progress")]})
    head = "    progress 7 min ago  "
    full = head <> ~S("read \"表\" and started tests")
    assert OwedList.text(json, nil) =~ "\"review\"\n#{full}\n  call"
    assert OwedList.text(json, :shell.prompt_width(full, :unicode)) == OwedList.text(json, nil)

    short = head <> ~S("read \"表\"…")
    narrow = OwedList.text(json, :shell.prompt_width(short, :unicode))
    assert narrow =~ "\n#{short}\n  call"
    assert length(String.split(narrow, "\n    progress ")) == 2
    assert OwedList.text(json, 16) =~ "\n    progress 7 …\n"
  end

  test "nothing owed, nothing stuck, no open call: one line each" do
    text =
      OwedList.text(
        JSON.encode!(%{
          "owe" => [],
          "overdue" => [],
          "open_calls" => [],
          "overdue_after" => "30 min"
        })
      )

    assert text ==
             "You owe nothing: no request delivered to you waits for an answer.\n\n" <>
               "None of your calls looks stuck (30 min).\n\nYou have no open call."
  end

  test "requests not taken yet: a line under what is owed, whether anything is or not" do
    base = %{"overdue" => [], "open_calls" => [], "overdue_after" => "30 min"}

    one = OwedList.text(JSON.encode!(Map.merge(base, %{"owe" => [], "inbox_waiting" => 1})))

    assert one =~
             "You owe nothing: no request delivered to you waits for an answer.\n" <>
               "  1 request waits in your inbox, not taken yet: `hub inbox` hands it over\n\n"

    owed = %{"call_id" => 4, "from" => "boss", "delivered" => "2 min ago", "request" => "x"}

    three =
      OwedList.text(
        JSON.encode!(Map.merge(base, %{"owe" => [owed], "held" => 1, "inbox_waiting" => 3}))
      )

    assert three =~
             "  1 more held for your person's decision\n" <>
               "  3 requests wait in your inbox, not taken yet: `hub inbox` hands them over\n\n"

    for bad <- [0, -1, "2", nil] do
      refute OwedList.text(JSON.encode!(Map.merge(base, %{"owe" => [], "inbox_waiting" => bad}))) =~
               "inbox"
    end
  end

  test "another hub's text, or one call's status, is left as it is" do
    assert OwedList.text("not json") == nil
    assert OwedList.text(JSON.encode!(%{"call_id" => 3, "status" => "pending"})) == nil
  end

  test "a terminal acts on no control character from another agent's text" do
    text =
      OwedList.text(
        JSON.encode!(%{
          "owe" => [
            %{"call_id" => 1, "from" => "b\e]0;x\a", "delivered" => "now", "request" => "a\e[2Jb"}
          ],
          "overdue" => [
            %{
              "call_id" => "2\e[1m",
              "to" => "w\e[31m",
              "why" => "quiet",
              "quiet_for" => "1\a min",
              "request" => "r"
            }
          ],
          "overdue_after" => "30\e[5m min",
          "open_calls" => [
            %{
              "call_id" => 3,
              "to" => "x",
              "status" => "pend\eing",
              "sent" => "now\a",
              "on_hold" => "ask\e[2J",
              "request" => "q"
            }
          ]
        })
      )

    refute text =~ "\e"
    refute text =~ "\a"
  end

  test "a reply of another shape is printed as it came" do
    assert OwedList.text(JSON.encode!(%{"open_calls" => [1, 2], "owe" => %{"x" => 1}})) == nil
  end
end
