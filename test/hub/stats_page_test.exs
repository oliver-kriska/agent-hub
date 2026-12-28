defmodule Hub.StatsPageTest do
  # The pages of `hub stats` for a person (`HubStats.text/3`, `table_of/3`), drawn from a
  # summary made here: no hub and no ledger.
  use ExUnit.Case, async: true

  @compile {:no_warn_undefined, HubStats}

  setup_all do
    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    :ok
  end

  @look %{width: 80, cut: nil, utf8: true, color: false}
  @long String.duplicate("very-long-name-", 8) <> "end"

  # A summary where every number is another one, so that a page's text shows which are there.
  # Seconds are below 60: they are printed as they are.
  defp summary do
    %{
      "host" => "HOST",
      "since" => "2026-01-02T03:04:05Z",
      "days" => 3,
      "older_minutes" => 6101,
      "attempts" => 6102,
      "requests" => numbers(~w(total answered open pending expired cancelled failed), 1001),
      "lines" => numbers(~w(total shown not_shown), 1011),
      "used" => numbers(~w(names sessions answers notes posts), 1021),
      "delivery" => %{"claude" => numbers(~w(under_10s 10s_to_5min over_5min never), 1031)},
      "answers_by_harness" => %{
        "claude" => numbers(~w(taken answered unanswered), 1041) |> Map.put("median_answer_s", 11)
      },
      "between_harnesses" => %{
        "messages" => 1261,
        "across" => 1262,
        "unknown" => 1263,
        "pairs" => [pair("claude", "amp", 1264), pair("claude", "claude", 1269)]
      },
      "answer" => numbers(~w(under_1min 1_to_10min 10_to_60min over_1h never), 1051),
      "answer_back" => numbers(~w(under_10s 10s_to_1min over_1min not_yet), 1061),
      "line_shown" => numbers(~w(under_10s later never), 1071),
      "line_delay" => %{
        "quiet" => %{"shown" => 1081, "not_shown" => 0, "median_s" => 12, "worst_s" => 13},
        "if_idle" => %{"shown" => 1083, "not_shown" => 0, "median_s" => 19, "worst_s" => 21},
        "waking" => %{"shown" => 1082, "not_shown" => 0, "median_s" => 14, "worst_s" => 15}
      },
      "taken" =>
        numbers(~w(taken late late_active), 1091)
        |> Map.merge(%{
          "median_s" => 16,
          "p90_s" => 17,
          "late_after_s" => 420,
          "by_kind" => %{
            "codex_push" =>
              numbers(~w(taken late late_active), 1101)
              |> Map.merge(%{"median_s" => 18, "p90_s" => 19.4})
          }
        }),
      "open_old" => %{"calls" => [call(7001, "boss", "w")], "more" => 1111},
      "retried" => %{"calls" => [call(7002, "boss", "w")], "more" => 1121},
      "unheard" => %{"names" => [%{"name" => "deaf", "waiting" => 1131}], "more" => 1132},
      "reclaimed_often" => %{
        "over_per_hour" => 1141,
        "names" => [%{"name" => "again", "harness" => "amp", "last_hour" => 1142}]
      },
      "reminders" => numbers(~w(sent answered sign open closed), 1151),
      "ignored" => %{
        "after_minutes" => 1161,
        "silent" =>
          numbers(~w(total later closed still still_not_old), 1162)
          |> Map.merge(%{"calls" => [], "more" => 0}),
        "expired" => numbers(~w(total never_taken), 1171),
        "cancelled" => numbers(~w(total never_taken), 1173),
        "answers" =>
          numbers(~w(given_up given_up_not_taken late), 1175) |> Map.put("late_after_s", 480),
        "lines_not_shown" => 1181,
        "no_answer_needed" => 1182
      },
      "trouble" => %{
        "failed" => %{"total" => 1191, "by_reason" => %{}},
        "delivery_problems" => [%{"reason" => "a reason", "calls" => 1201, "not_over" => 1202}],
        "refused" => %{"total" => 1211, "by_reason" => %{}},
        "log" =>
          numbers(~w(starts upgrades sudden crashes errors warnings), 1221)
          |> Map.put("known", true)
      },
      "directory" =>
        numbers(~w(known connected not_connected unseen_7_days pruned pruned_after_days), 1231),
      "all_time" =>
        numbers(~w(days active_days messages requests answers lines notes posts sessions), 1241)
        |> Map.merge(%{
          "since" => "2025-01-01",
          "answered" => 1200,
          "per_active_day" => 1251,
          "busiest" => %{"day" => "2025-02-02", "messages" => 1252},
          "sessions_since" => "2025-03-03",
          "ledger_bytes" => 48_783_360,
          "between_harnesses" => %{"messages" => 1281, "across" => 1282, "unknown" => 1283},
          "recent" => for(n <- 0..13, do: %{"day" => "d", "messages" => n * 10})
        })
    }
  end

  defp pair(from, to, first) do
    ~w(requests answers lines notes messages)
    |> numbers(first)
    |> Map.merge(%{"from" => from, "to" => to})
  end

  defp numbers(keys, from), do: keys |> Enum.with_index(from) |> Map.new()

  defp call(id, from, to) do
    %{"call_id" => id, "from" => from, "to" => to, "status" => "pending", "attempts" => id + 100}
    |> Map.put("age_s", 240)
  end

  # one with nothing to say: a quiet day
  defp quiet do
    %{
      summary()
      | "open_old" => %{"calls" => [], "more" => 0},
        "unheard" => %{"names" => [], "more" => 0},
        "reclaimed_often" => %{"names" => []},
        "requests" => numbers(~w(total answered), 5) |> Map.put("failed", 0),
        "ignored" =>
          Map.merge(summary()["ignored"], %{
            "silent" => %{"calls" => [], "still" => 0, "still_not_old" => 0},
            "lines_not_shown" => 0
          }),
        "trouble" => %{
          "failed" => %{"total" => 0},
          # a problem that is over is none
          "delivery_problems" => [%{"reason" => "a reason", "calls" => 9, "not_over" => 0}],
          "refused" => %{"total" => 0},
          "log" => %{"known" => true, "warnings" => 4}
        }
    }
  end

  defp leaves(%{} = map), do: map |> Map.values() |> Enum.flat_map(&leaves/1)
  defp leaves(list) when is_list(list), do: Enum.flat_map(list, &leaves/1)
  defp leaves(n) when is_integer(n) and n > 1000, do: [n]
  defp leaves(_), do: []

  defp part(text, title) do
    [_, rest] = String.split(text, "\n" <> title <> "\n", parts: 2)
    rest |> String.split("\n\n") |> hd() |> String.split("\n") |> tl()
  end

  test "the full page has every number of the summary" do
    text = HubStats.text(summary(), [full: true], @look)
    printed = Regex.scan(~r/\d+/, String.replace(text, ",", "")) |> List.flatten() |> MapSet.new()

    # a list's count stands for its rows and those not listed; the ledger's size is in MB
    s = summary()
    sums = [s["open_old"], s["retried"], s["unheard"]] |> Enum.map(& &1["more"])
    expected = leaves(s) -- [48_783_360 | sums]

    assert length(expected) > 90
    assert Enum.reject(expected, &(to_string(&1) in printed)) == []
    for n <- sums, do: assert(to_string(n + 1) in printed)
    for n <- 11..18, do: assert(text =~ "#{n} s")
    assert text =~ "Ledger:          46.5 MB"

    # what the short page leaves to this one
    short = HubStats.text(summary(), [], @look)
    assert short =~ "\nPer active day: "

    for row <- [
          "Sessions: ",
          "Ledger: ",
          "Late: taken 5 min or more after the ask.",
          "Messages: each request, answer, line, note"
        ],
        do: assert(text =~ "\n" <> row and not (short =~ "\n" <> row))

    # and beside its own label: rows whole, the head's words in the same order
    rows = text |> String.split("\n") |> Enum.map(&String.replace(&1, ~r/ +/, " "))

    for {head, row} <- [
          {"Harness Requests Under 10 s Late Answered Median answer",
           "Claude Code 4,130 1,031 (25%) 1,033 1,042 11 s"},
          {"Harness Under 10 s 10 s to 5 min 5 min or more Not yet",
           "Claude Code 1,031 1,032 1,033 1,034"},
          {"Harness Taken Answered Unanswered Median", "Claude Code 1,041 1,042 1,043 11 s"},
          {"Session Taken Late Busy Median 90% within", "Codex push 1,101 1,102 1,103 18 s 20 s"},
          {"From To Requests Answers Lines Notes Messages",
           "Claude Code Amp 1,264 1,265 1,266 1,267 1,268"},
          {"Until shown Shown Median Worst", "quiet 1,081 12 s 13 s"}
        ] do
      assert [_, _rule, ^row | _] = Enum.drop_while(rows, &(&1 != head))
    end

    assert ["if idle 1,083 19 s 21 s", "waking 1,082 14 s 15 s" | _] =
             Enum.drop_while(rows, &(not String.starts_with?(&1, "if idle")))

    assert text =~ "\nAnswers Taken Back (until the asker had it; shares of all 4,250 answers)\n"
    assert text =~ ~r/\n1 min or more +\S+ +1,063 / and text =~ ~r/\n10 s or more +\S+ +1,072 /

    assert text =~ ~r/taken more\s+than 8 min late/ and text =~ "taken more than 7 min after"
  end

  test "every line keeps to 80 columns; rows, bars and what goes on below to a narrower terminal's" do
    pages = fn look ->
      s =
        put_in(summary()["ignored"]["silent"]["calls"], [
          Map.put(call(7003, "boss", "w"), "kind", "still")
        ])

      [
        HubStats.text(s, [], look),
        HubStats.text(s, [full: true], look),
        HubStats.table_of("problem", s, look)
      ]
      |> Enum.flat_map(&String.split(&1, "\n"))
    end

    assert Enum.filter(pages.(%{@look | cut: 80}), &(String.length(&1) > 80)) == []

    # but the tables, which are as wide as their numbers
    lines =
      Enum.filter(
        pages.(%{@look | width: 45, cut: 45}),
        &(&1 =~ ~r/^[A-Z][^:]*: |[█░]|^ {9}|^!|^[═─]/u)
      )

    assert length(lines) > 90
    assert Enum.filter(lines, &(String.length(&1) > 45)) == []

    titles =
      for [title, rule] <- Enum.chunk_every(pages.(%{@look | width: 45, cut: 45}), 2, 1, :discard),
          rule == String.duplicate("─", 45),
          # not a table's head
          not String.contains?(title, "  "),
          do: title

    assert length(titles) > 15 and Enum.filter(titles, &(String.length(&1) > 45)) == []
  end

  # so many messages from one harness to another, every one a line
  defp wrote(from, to, n) do
    %{"requests" => 0, "answers" => 0, "lines" => n, "notes" => 0, "messages" => n}
    |> Map.merge(%{"from" => from, "to" => to})
  end

  # the counts as `Hub.Stats` makes them: an end that is unknown or the command line is no harness
  defp between(pairs) do
    sum = fn pairs -> pairs |> Enum.map(& &1["messages"]) |> Enum.sum() end
    none = ["unknown", "cli"]
    {unknown, known} = Enum.split_with(pairs, &(&1["from"] in none or &1["to"] in none))

    Map.put(quiet(), "between_harnesses", %{
      "pairs" => pairs,
      "messages" => sum.(pairs),
      "across" => known |> Enum.filter(&(&1["from"] != &1["to"])) |> sum.(),
      "unknown" => sum.(unknown)
    })
  end

  test "between harnesses: the busiest pairs of two, then one row each for the others and the same" do
    two = [
      wrote("claude", "amp", 60),
      wrote("amp", "claude", 50),
      wrote("codex", "claude", 40),
      wrote("claude", "codex", 30),
      wrote("amp", "codex", 20),
      wrote("codex", "amp", 10)
    ]

    own = [wrote("claude", "claude", 700), wrote("amp", "amp", 90)]
    title = "Between Harnesses (who wrote to whom)"
    rows = fn lines -> Enum.map(lines, &String.replace(&1, ~r/ +/, " ")) end
    s = between(own ++ two)

    assert s |> HubStats.text([], @look) |> part(title) |> rows.() |> Enum.drop(2) == [
             "Claude Code Amp 0 0 60 0 60",
             "Amp Claude Code 0 0 50 0 50",
             "Codex Claude Code 0 0 40 0 40",
             "Claude Code Codex 0 0 30 0 30",
             "2 other pairs 0 0 30 0 30",
             "same harness 0 0 790 0 790",
             "Across harnesses: 210 of 1,000 messages (21.0%)"
           ]

    # as long as this part gets by default, on a day with nothing else to say
    assert length(String.split(HubStats.text(s, [], @look), "\n")) < 49

    # one row for one pair would hide it and save nothing
    few = between(Enum.take(own, 1) ++ Enum.take(two, 5))
    lines = few |> HubStats.text([], @look) |> part(title) |> rows.()
    assert "Amp Codex 0 0 20 0 20" in lines and "Claude Code Claude Code 0 0 700 0 700" in lines
    refute Enum.any?(lines, &(&1 =~ "other pairs" or &1 =~ "same harness"))

    # all of them with --full, and alone with --by harness
    full = s |> HubStats.text([full: true], @look) |> part(title) |> rows.()
    alone = "harness" |> HubStats.table_of(s, @look) |> String.split("\n") |> rows.()
    assert ["Hub Stats By Harness (HOST)" | _] = alone

    for page <- [full, alone] do
      from = Enum.find_index(page, &(&1 == "Claude Code Amp 0 0 60 0 60"))

      assert [
               "Codex Amp 0 0 10 0 10",
               "Claude Code Claude Code" <> _,
               "Amp Amp" <> _,
               "Across" <> _
             ] =
               Enum.slice(page, from + 5, 4)

      assert Enum.any?(page, &(&1 =~ "Channel posts go to no one harness"))
    end
  end

  test "between harnesses: said what is not known; nothing sent is no table, and so is an older hub" do
    s = between([wrote("claude", "amp", 6), wrote("unknown", "claude", 4)])

    assert HubStats.text(s, [], @look) =~
             "\nAcross harnesses: 6 of 10 messages (60.0%), harness unknown for 4\n"

    # two ends that are not known are no harness that wrote to its own
    s =
      between([
        wrote("claude", "amp", 6),
        wrote("unknown", "claude", 3),
        wrote("unknown", "unknown", 1),
        # the command line is no harness: a person, a script, a session that did not say
        wrote("cli", "claude", 2)
      ])

    lines = s |> HubStats.text([], @look) |> part("Between Harnesses (who wrote to whom)")
    # by default the line below the rows says how many; every pair of them is in the full page
    assert [_, _, "Claude Code" <> _, "Across harnesses: 6 of 12 messages (50.0%), " <> rest] =
             lines

    assert rest == "harness unknown for 6"
    full = HubStats.text(s, [full: true], @look)
    assert full =~ ~r/\nunknown +unknown .*\ncommand line +Claude Code +0 +0 +2 +0 +2\nAcross /

    # nothing else: no head without rows
    lines = [wrote("cli", "claude", 2)] |> between() |> HubStats.text([], @look)

    assert part(lines, "Between Harnesses (who wrote to whom)") == [
             "Across harnesses: 0 of 2 messages (0%), harness unknown for 2"
           ]

    none = between([])
    refute HubStats.text(none, [], @look) =~ "Between Harnesses"
    assert HubStats.table_of("harness", none, @look) =~ "\nAcross harnesses: 0 of 0 messages\n"

    older = Map.delete(s, "between_harnesses")
    older = update_in(older["all_time"], &Map.delete(&1, "between_harnesses"))
    older = update_in(older["line_delay"], &Map.delete(&1, "if_idle"))
    text = HubStats.text(older, [full: true], @look)
    assert text =~ ~r/\nUntil shown .*\n─+\nquiet +1,081 .*\nwaking +1,082 /u
    refute text =~ "Between Harnesses" or text =~ "Cross-harness"
    assert HubStats.table_of("harness", older, @look) == nil
  end

  test "answer times add up, and a share is 100% only when it is all" do
    line = fn answer ->
      text = HubStats.text(%{summary() | "answer" => Map.put(answer, "never", 7)}, [], @look)
      Regex.run(~r/\nAnswer time: +(.*)\n/, text) |> Enum.at(1)
    end

    # a limit and its share are not parted; "under" is said each time only where that fits
    s = %{summary() | "answer" => numbers(~w(under_1min 1_to_10min 10_to_60min over_1h), 1001)}

    assert HubStats.text(s, [], %{@look | width: 60}) =~
             "\nAnswer time:     4,010 answered: under 1 min 25%,\n                 10 min 50%, 1 h 75%\n"

    assert line.(numbers(~w(under_1min 1_to_10min 10_to_60min over_1h), 1)) ==
             "10 answered: under 1 min 10%, under 10 min 30%, under 1 h 60%"

    assert line.(%{"under_1min" => 0, "1_to_10min" => 1, "10_to_60min" => 998, "over_1h" => 1}) ==
             "1,000 answered: under 1 min 0%, 10 min <1%, 1 h >99%"
  end

  test "an older hub's page: no false 0, and no block for what it does not send" do
    s =
      Map.drop(
        quiet(),
        ~w(answers_by_harness taken used ignored trouble reminders all_time reclaimed_often)
      )

    text = HubStats.text(s, [], @look)
    assert text =~ ~r/\nClaude Code +4,130 +1,031 \(25%\) +1,033 +- +-\n/

    refute text =~ "Messages:" or text =~ "Active:" or text =~ "Pickup time:" or
             text =~ "All Time"

    assert HubStats.text(s, [full: true], @look) =~
             "\nLines (they need no answer; shares of all 1,011)\n"
  end

  test "a number of any size keeps a space on both sides" do
    s =
      summary()
      |> Map.merge(%{
        "requests" => %{"total" => 100_000, "answered" => 1, "failed" => 100_000},
        "lines" => %{"total" => 1_234_567, "shown" => 1, "not_shown" => 0},
        "answer" => %{"under_1min" => 100_000, "over_1h" => 12_345_678}
      })
      |> put_in(["all_time", "messages"], 100_000)
      |> put_in(["open_old", "more"], 99_999)
      |> put_in(["trouble", "delivery_problems"], [
        %{"reason" => "a reason of some words", "calls" => 100_000, "not_over" => 100_000}
      ])

    text = HubStats.text(s, [full: true], @look)
    assert text =~ "\nMessages:        100,000  1,244 requests, "
    assert text =~ "\nRequests:        100,000  1 answered, "
    assert text =~ "\nSaid:            1,234,567  1 shown, "
    assert text =~ "\n! 100,000  requests open for "
    assert text =~ "\n  100,000  requests failed "
    assert text =~ ~r/\nunder 1 min +█░{24} 100,000    0.8%\n/u
    assert text =~ ~r/\n1 h or more +█{24}░ 12,345,678   99.2%\n/u
    assert text |> String.split("\n") |> Enum.all?(&(String.length(&1) <= 80))
  end

  test "a share that rounds to none or to all says that it is neither" do
    page = fn part, whole ->
      s = put_in(quiet()["requests"], %{"total" => whole, "answered" => part})
      s = put_in(s["delivery"], %{"claude" => %{"under_10s" => part, "never" => whole - part}})
      text = HubStats.text(s, [], @look)
      [_, answered] = Regex.run(~r/\nAnswered: +\S+  (\S+)\n/, text)
      [_, fast] = Regex.run(~r/\nClaude Code +\S+ +\S+ \((\S+)\)/, text)
      {answered, fast}
    end

    assert page.(0, 100_000) == {"0%", "0%"}
    assert page.(1, 100_000) == {"<0.1%", "<1%"}
    assert page.(60, 100_000) == {"0.1%", "<1%"}
    assert page.(600, 100_000) == {"0.6%", "1%"}
    assert page.(99_900, 100_000) == {"99.9%", ">99%"}
    assert page.(99_999, 100_000) == {">99.9%", ">99%"}
    assert page.(100_000, 100_000) == {"100%", "100%"}
  end

  test "a time that 90% keep to is rounded up, one of under a second is no 0" do
    line = fn median, p90 ->
      s = put_in(summary()["taken"], %{"taken" => 9, "median_s" => median, "p90_s" => p90})
      [_, row] = Regex.run(~r/\nPickup time: +(.*)\n/, HubStats.text(s, [], @look))
      row
    end

    assert line.(0.0, 0.2) == "median under 1 s, 90% under 1 s"
    assert line.(1.4, 1.4) == "median 1 s, 90% within 2 s"
    assert line.(59.7, 3600) == "median 1 min 0 s, 90% within 1 h 0 min"
    assert line.(3601.4, 3601.4) == "median 1 h 0 min, 90% within 1 h 1 min"
  end

  test "nothing to report is one line; a delivery problem that is over is no trouble" do
    text = HubStats.text(quiet(), [], @look)

    assert part(text, "Needs Attention") ==
             ["Nothing: no request is stuck, no mail waits unheard, nothing failed."]

    assert length(String.split(text, "\n")) < 45
  end

  test "what needs attention: the stuck first, three of a list, and how many more" do
    calls = for i <- 1..5, do: call(i, "boss", "w")
    s = put_in(quiet()["open_old"], %{"calls" => calls, "more" => 2})
    s = put_in(s["requests"]["failed"], 1)

    assert [
             "!     7  requests open for more than 6101 min:",
             "         1  boss -> w  not taken yet, asked 4 min ago",
             "         2 " <> _,
             "         3 " <> _,
             "         and 4 more (--full lists 2 of them)",
             "      1  request failed (--by problem says why)"
           ] = s |> HubStats.text([], @look) |> part("Needs Attention")

    # one that has room for it stands on the line of its count
    s = put_in(s["open_old"], %{"calls" => [], "more" => 0})
    s = put_in(s["unheard"], %{"names" => [%{"name" => "deaf", "waiting" => 5}], "more" => 0})

    assert [
             "!     1  name with mail and nothing listening: deaf  5 waiting"
             | _
           ] = s |> HubStats.text([], @look) |> part("Needs Attention")
  end

  test "every kind of attention, with its mark" do
    open = [
      Map.put(call(1, "boss", "w"), "held", true),
      call(2, "boss", "w"),
      %{call(3, "boss", "w") | "status" => "delivered"}
    ]

    silent =
      for {id, kind} <- [{3, "still"}, {4, "still"}, {5, "later"}],
          do: %{
            "call_id" => id,
            "from" => "boss",
            "to" => "w",
            "kind" => kind,
            "silent_s" => 1900
          }

    s =
      summary()
      |> Map.merge(%{
        "open_old" => %{"calls" => open, "more" => 0},
        "unheard" => %{"names" => [], "more" => 0},
        "reclaimed_often" => %{
          "over_per_hour" => 10,
          "names" => [%{"name" => "a", "last_hour" => 12}, %{"name" => "b", "last_hour" => 11}]
        },
        "requests" => %{"total" => 9, "failed" => 2, "expired" => 1}
      })
      # 60 of them, one of which is among the open ones: an older hub does not say how many are
      |> put_in(["ignored", "silent"], %{"calls" => silent, "still" => 60, "more" => 58})
      |> put_in(["ignored", "expired", "never_taken"], 0)
      |> put_in(["ignored", "lines_not_shown"], 1)
      |> put_in(["trouble", "log"], %{
        "known" => true,
        "sudden" => 1,
        "crashes" => 2,
        "errors" => 3
      })
      |> put_in(["trouble", "delivery_problems"], [
        %{"reason" => "one", "calls" => 9, "not_over" => 1},
        %{"reason" => "two", "calls" => 9, "not_over" => 4}
      ])
      |> put_in(["trouble", "refused"], %{"total" => 5, "by_reason" => %{"open_limit" => 5}})

    assert s |> HubStats.text([], @look) |> part("Needs Attention") == [
             "!     3  requests open for more than 6101 min:",
             "         2  boss -> w  not taken yet, asked 4 min ago",
             "         3  boss -> w  taken, not answered, asked 4 min ago",
             "         1  boss -> w  held for a person, asked 4 min ago",
             "!    60  requests taken, no recorded progress for 1161 min or more (some may be",
             "         counted as open for long too):",
             "         4  boss -> w  silent for 31 min 40 s",
             "         and 59 more",
             "!     2  folder names, each taken by more than 10 sessions in an hour:",
             "         a  12 sessions",
             "         b  11 sessions",
             "!     6  in the hub's log: 1 sudden end, 2 crashes, 3 errors (--by problem shows",
             "         them)",
             "      5  requests still undelivered, there or back: one (1); two (4)",
             "      2  requests failed (--by problem says why)",
             "      1  request expired without an answer",
             "      5  asks refused at a limit: too many open calls (5)",
             "      1  line not shown after 1161 min or more"
           ]

    # the full page has the lists itself
    s = put_in(s["open_old"]["calls"], for(i <- 1..7, do: call(i, "boss", "w")))
    assert HubStats.text(s, [], @look) =~ "\n         and 4 more (--full lists them)\n"
    assert HubStats.text(s, [full: true], @look) =~ "\n         and 4 more (listed below)\n"
  end

  test "open for long: the silent ones marked, apart from those in work or held" do
    taken = &Map.merge(call(&1, "boss", "w"), Map.merge(%{"status" => "delivered"}, &2))
    works = taken.(1, %{"silent" => false, "progress_age_s" => 180})
    held = taken.(2, %{"silent" => false, "progress_age_s" => nil, "held" => true})
    mute = taken.(3, %{"silent" => true, "progress_age_s" => nil})
    stopped = taken.(4, %{"silent" => true, "progress_age_s" => 7200})

    rows = fn calls, more, silent ->
      quiet()
      |> Map.put("open_old", %{"calls" => calls, "more" => more, "silent" => silent})
      |> HubStats.text([], @look)
      |> part("Needs Attention")
    end

    assert rows.([works, mute, stopped], 0, 2) == [
             "!     2  requests open for more than 6101 min, no progress in that time:",
             "         3  boss -> w  taken, not answered, asked 4 min ago",
             "         4  boss -> w  last progress 2 h 0 min ago, asked 4 min ago",
             "      1  request open for more than 6101 min, in work:",
             "         1  boss -> w  progress 3 min ago, asked 4 min ago"
           ]

    assert ["      2  requests open for more than 6101 min, in work or held:", _, held_row] =
             rows.([works, held], 0, 0)

    assert held_row == "         2  boss -> w  held for a person, asked 4 min ago"
    assert ["      1  request open for more than 6101 min:" <> _ | _] = rows.([held], 0, 0)

    # of the ones the hub does not list it counts the silent ones
    assert rows.([works], 5, 4) == [
             "!     4  requests open for more than 6101 min, no progress in that time",
             "      2  requests open for more than 6101 min, in work or held:",
             "         1  boss -> w  progress 3 min ago, asked 4 min ago",
             "         and 1 more"
           ]

    full =
      quiet()
      |> Map.put("open_old", %{"calls" => [works, mute], "more" => 0, "silent" => 1})
      |> HubStats.text([full: true], @look)

    assert full =~ ~r/\nCall +From +To +State +Attempts +Asked +Progress\n/
    assert full =~ ~r/\n1 +boss +w +delivered +101 +4 min ago +3 min ago\n/
    assert full =~ ~r/\n3 +boss +w +delivered +103 +4 min ago +-\n/
  end

  test "lines not shown: which, and why where the hub knows it" do
    whys =
      ~w(antigravity listening offline quiet if_idle wake_cap listener_ended not_listening over new)

    calls =
      for {why, i} <- Enum.with_index(whys, 1), do: Map.put(call(i, "boss", "w"), "why", why)

    page = fn n, opts ->
      s = put_in(quiet()["ignored"]["lines_not_shown"], n)
      s = put_in(s["ignored"]["unshown"], %{"calls" => calls, "more" => n - length(calls)})
      HubStats.text(s, opts, @look)
    end

    assert part(page.(60, []), "Needs Attention") == [
             "     60  lines not shown after 1161 min or more:",
             "         1  boss -> w  said 4 min ago; not woken, shown at its next turn",
             "         2  boss -> w  said 4 min ago; listens, and has not taken it",
             "         3  boss -> w  said 4 min ago; not connected now",
             "         and 57 more (--full lists 7 of them)"
           ]

    text = page.(10, full: true)
    assert text =~ "\nLines not shown after 1161 min or more: 10\n"
    assert text =~ ~r/\nLine +From +To +Said +Why\n/
    assert text =~ ~r/\n9 +boss +w +4 min ago +no longer offered\n/
    # one that only a newer hub knows
    assert text =~ ~r/\n10 +boss +w +4 min ago\n/
  end

  test "folder names taken again are marked only when something was closed, or that is not known" do
    page = fn closed ->
      names =
        for {n, i} <- Enum.with_index(closed),
            do: %{"name" => "n#{i}", "harness" => "amp", "last_hour" => 20 + i, "closed" => n}

      quiet() |> Map.put("reclaimed_often", %{"over_per_hour" => 10, "names" => names})
    end

    rows = &(&1 |> page.() |> HubStats.text([], @look) |> part("Needs Attention"))
    assert rows.([0, 0]) == rows.([])
    assert rows.([0, 3]) == ["!    21  sessions took one folder name in an hour: n1"]

    assert rows.([1, 0, nil]) == [
             "!     2  folder names, each taken by more than 10 sessions in an hour:",
             "         n0  20 sessions",
             "         n2  22 sessions"
           ]

    # the full view's table has them all
    full = HubStats.text(page.([0, 3]), [full: true], @look)
    assert full =~ ~r/\nn0 +Amp +20\nn1 +Amp +21\n|\nn1 +Amp +21\nn0 +Amp +20\n/
  end

  test "requests that wait for a person are listed without a mark, after what is stuck" do
    held = for i <- 1..2, do: Map.put(call(i, "boss", "w"), "held", true)

    rows = fn calls, more ->
      quiet()
      |> Map.put("open_old", %{"calls" => calls, "more" => more})
      |> Map.put("unheard", %{"names" => [%{"name" => "deaf", "waiting" => 5}], "more" => 0})
      |> HubStats.text([], @look)
      |> part("Needs Attention")
    end

    assert [
             "!     1  name with mail " <> _,
             "      2  requests open for more than 6101 min:",
             "         1  boss -> w  held for a person, " <> _,
             "         2 " <> _
           ] = rows.(held, 0)

    # one that is not held, or that the hub does not list
    assert ["!     3  requests open " <> _, "         3  boss -> w  not taken yet, " <> _ | _] =
             rows.(held ++ [call(3, "boss", "w")], 0)

    assert ["!     3  requests open " <> _ | _] = rows.(held, 1)
  end

  test "an older hub's silent requests: said that some may be in the row above, where a list of it is cut" do
    row = fn old, more, silent, still ->
      calls =
        for i <- silent,
            do: Map.merge(call(i, "boss", "w"), %{"kind" => "still", "silent_s" => 1900})

      quiet()
      |> Map.put("open_old", %{"calls" => for(i <- old, do: call(i, "boss", "w")), "more" => more})
      |> put_in(["ignored", "silent"], %{
        "calls" => calls,
        "still" => still,
        "more" => still - length(calls)
      })
      |> HubStats.text([], @look)
      |> part("Needs Attention")
      |> Enum.join(" ")
      |> then(&Regex.run(~r/!( +\d+  requests? taken, no recorded progress.*)/, &1))
      |> then(&(&1 && &1 |> Enum.at(1) |> String.replace(~r/ +/, " ")))
    end

    note = "(some may be counted as open for long too)"

    # 100 open for long, the last 50 of them silent: the hub lists the first 50 and the last 50
    assert row.(1..50, 50, 51..100, 50) =~
             ~r/^ 50 requests taken, .* or more #{Regex.escape(note)}: 51 /

    # the silent list is the one that is cut
    assert row.(1..50, 0, 51..100, 60) =~
             ~r/^ 60 requests taken, .* or more #{Regex.escape(note)}: 51 /

    # both whole: each counted once, and nothing to say
    assert row.(1..3, 0, 3..5, 3) =~
             ~r/^ 2 requests taken, no recorded progress for \d+ min or more: 4 /

    assert row.(1..3, 0, 1..3, 3) == nil
    # none is open for long
    assert row.([], 0, 1..50, 60) =~
             ~r/^ 60 requests taken, no recorded progress for \d+ min or more: 1 /
  end

  # the hub sends 50 of a kind at most, and says how many there are
  test "beyond what the hub lists: how many more, and no word of a list that has not got them" do
    page = fn open_old, silent, opts ->
      quiet()
      |> Map.put("open_old", open_old)
      |> put_in(["ignored", "silent"], silent)
      |> HubStats.text(opts, @look)
      |> part("Needs Attention")
    end

    quiet_call = fn id, old? ->
      Map.merge(call(id, "boss", "w"), %{
        "kind" => "still",
        "silent_s" => 1900,
        "open_old" => old?
      })
    end

    # 52 calls, each open for long and silent: they are named once
    old = %{"calls" => for(i <- 1..50, do: call(i, "boss", "w")), "more" => 2}

    all_old = %{
      "calls" => for(i <- 3..52, do: quiet_call.(i, true)),
      "still" => 52,
      "still_not_old" => 0,
      "more" => 2
    }

    assert ["!    52  requests open for " <> _, _, _, _, more] = page.(old, all_old, [])
    assert more == "         and 49 more (--full lists 47 of them)"

    assert page.(old, all_old, full: true) |> List.last() =~
             " and 49 more (47 of them listed below)"

    # 5 silent ones that are not old, of which the list has one
    some = %{
      all_old
      | "calls" => [quiet_call.(60, false) | tl(all_old["calls"])],
        "still_not_old" => 5
    }

    assert ["!     5  requests taken, " <> _, "         60  boss -> w  silent for " <> _, more] =
             old |> page.(some, []) |> Enum.drop(5)

    assert more == "         and 4 more"

    # and none of them: only how many there are
    none = %{all_old | "still_not_old" => 5}
    assert ["!     5  requests taken, " <> text] = old |> page.(none, []) |> Enum.drop(5)
    refute text =~ ":"

    listed = %{
      all_old
      | "calls" => for(i <- 1..50, do: quiet_call.(i, false)),
        "still_not_old" => 52
    }

    more = %{"calls" => [], "more" => 0} |> page.(listed, []) |> List.last()
    assert more == "         and 49 more (--by problem lists 47 of them)"

    unheard = fn listed, more ->
      names = for i <- 1..listed, do: %{"name" => "n#{i}", "waiting" => 1}

      %{quiet() | "unheard" => %{"names" => names, "more" => more}}
      |> HubStats.text([], @look)
      |> part("Needs Attention")
      |> List.last()
    end

    assert unheard.(50, 9) == "         and 56 more (--full lists 47 of them)"
    assert unheard.(1, 9) == "         and 9 more"
  end

  test "a long name is cut to the terminal's columns, never in a file or a pipe" do
    s = put_in(summary()["open_old"]["calls"], [call(1, @long, "w")])

    names = [
      %{"name" => @long, "harness" => "claude", "sent" => 1},
      %{"name" => "b", "harness" => "amp", "sent" => 2}
    ]

    s = put_in(s["used"]["by_name"], %{"names" => names, "more" => 0})
    tty = %{@look | cut: 120}

    assert HubStats.text(s, [], @look) =~ @long
    cut = HubStats.text(s, [], tty)
    refute cut =~ @long
    # what is said of it is not cut away with it
    assert cut =~ ~r/\n         1  very-long-name-\S*… -> w\n +not taken yet, asked 4 min ago\n/
    assert cut |> String.split("\n") |> Enum.all?(&(String.length(&1) <= 120))

    assert HubStats.table_of("name", s, @look) =~ @long
    table = HubStats.table_of("name", s, tty)
    assert table =~ ~r/\nvery-long-name-\S*…  Claude Code +1 /
    assert table =~ ~r/\nb +Amp +2 /
    assert table |> String.split("\n") |> Enum.all?(&(String.length(&1) <= 120))

    assert HubStats.table_of("name", s, %{tty | utf8: false}) =~
             ~r/\nvery-long-name-\S*\.\.\.  Claude/
  end

  test "two long names leave the state and the age to a second line" do
    {from, to} = {String.duplicate("a", 60), String.duplicate("b", 60)}
    s = put_in(summary()["open_old"]["calls"], [call(123_456, from, to)])

    page = fn look ->
      s |> HubStats.text([], look) |> part("Needs Attention") |> Enum.slice(1, 2)
    end

    said = "           not taken yet, asked 4 min ago"

    assert page.(%{@look | cut: 80}) ==
             [
               "         123456  #{String.duplicate("a", 28)}… -> #{String.duplicate("b", 29)}…",
               said
             ]

    assert page.(@look) == ["         123456  #{from} -> #{to}", said]

    # 40 columns, the narrowest: the list's own title takes two lines there
    text = HubStats.text(s, [], %{@look | width: 40, cut: 40, utf8: false})

    assert [_, _, line, "           not taken yet, asked 4 min" | _] =
             part(text, "Needs Attention")

    assert line =~ ~r/^ {9}123456  a+\.\.\. -> b+\.\.\.$/ and String.length(line) == 40
  end

  test "a name's escape sequences and line breaks do not reach the page" do
    s = put_in(summary()["open_old"]["calls"], [call(1, "\e[31mred\nline", "w")])
    text = HubStats.text(s, [], @look)
    refute text =~ "\e"
    assert text =~ "1  red line -> w"
  end

  test "bars: full only for all of it, empty only for none; ASCII where asked" do
    shares = fn answer ->
      if Enum.sum(Map.values(answer)) == 1000, do: "1,000 requests", else: "2 requests"
    end

    bars = fn answer, look ->
      %{quiet() | "answer" => answer}
      |> HubStats.text([full: true], look)
      |> part("Time To Answer (from pickup; shares of all #{shares.(answer)})")
    end

    none =
      numbers(~w(under_1min 1_to_10min 10_to_60min over_1h never), 0)
      |> Map.new(fn {k, _} -> {k, 0} end)

    rows = bars.(%{none | "under_1min" => 999, "over_1h" => 1}, @look)

    assert Enum.at(rows, 0) ==
             "under 1 min      " <> String.duplicate("█", 24) <> "░     999   99.9%"

    assert Enum.at(rows, 3) ==
             "1 h or more      █" <> String.duplicate("░", 24) <> "       1    0.1%"

    assert Enum.at(rows, 4) ==
             "not answered     " <> String.duplicate("░", 25) <> "       0      0%"

    assert [all | _] = bars.(%{none | "under_1min" => 2}, %{@look | utf8: false})
    assert all == "under 1 min      " <> String.duplicate("#", 25) <> "       2    100%"
  end

  test "the last days as a row of bars: a day with none is no bar" do
    recent = for n <- [0, 1, 50, 100], do: %{"day" => "d", "messages" => n}
    s = put_in(summary()["all_time"]["recent"], recent)

    assert HubStats.text(s, [], @look) =~
             "Last 4 days:     ·▁▄█  messages a day: most 100, today so far 100"

    assert HubStats.text(s, [], %{@look | utf8: false}) =~ "Last 4 days:     _.=@  messages a day"
  end

  test "colours leave the page as it is" do
    for opts <- [[], [full: true]] do
      plain = HubStats.text(summary(), opts, @look)
      coloured = HubStats.text(summary(), opts, %{@look | color: true})
      assert coloured =~ "\e[31m!\e[0m "
      assert Regex.replace(~r/\e\[\d+m/, coloured, "") == plain
    end
  end
end
