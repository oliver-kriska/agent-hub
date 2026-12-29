defmodule Script.LoadTrialTest do
  # The checks of script/load-trial.exs on made-up facts: what holds, each broken invariant, and
  # why something came twice; and the command lines script/load-trial.sh refuses. A trial itself
  # is not run here: it starts the checkout's hub in the dev environment and takes half a
  # minute at the least, so a person or a worker runs it by hand (docs/developing.md).
  use ExUnit.Case, async: true

  @script Path.expand("../../script/load-trial.exs", __DIR__)
  @sh Path.expand("../../script/load-trial.sh", __DIR__)
  @main "LoadTrial.main(System.argv())\n"

  setup_all do
    source = File.read!(@script)
    # the last line runs it; without it the file only defines the modules
    assert String.ends_with?(source, "\n" <> @main)
    modules = source |> String.replace_suffix(@main, "") |> Code.compile_string(@script)

    on_exit(fn ->
      for {module, _} <- modules, do: :code.purge(module) && :code.delete(module)
    end)

    {:ok, check: LoadTrial.Check, numbers: LoadTrial.Numbers, wire: LoadTrial.Wire}
  end

  # one answered request from a (id 1) and one line from b (id 2), to a name with two sessions
  defp facts do
    %{
      sessions: [
        %{id: "a", name: "a", number: "claude:a", kind: "push"},
        %{id: "b1", name: "b", number: "claude:b1", kind: "two"},
        %{id: "b2", name: "b", number: "claude:b2", kind: "two"}
      ],
      sent: [
        %{
          at: 100,
          wanted: 100,
          n: 1,
          type: :ask,
          session: "a",
          to: "b",
          state: :ok,
          call_id: 1,
          plan: "answer"
        },
        %{
          at: 200,
          wanted: 200,
          n: 2,
          type: :line,
          session: "b1",
          to: "a",
          state: :ok,
          call_id: 2,
          plan: nil
        }
      ],
      answers: [
        %{at: 300, session: "b1", call_id: 1, text: "LT-1 answered", state: :ok, tries: 1}
      ],
      shown: [
        shown(110, "b1", "hook", "request", 1),
        shown(210, "a", "push", "line", 2),
        shown(320, "a", "push", "answer", 1)
      ],
      calls: [
        call(1, "a", "b", "answered", %{"answer" => "LT-1 answered", "delivered_at" => 111}),
        call(2, "b", "a", "said", %{"from_session" => "claude:b1"})
      ],
      events: [%{"call_id" => 1, "kind" => "request", "at" => 105, "meta" => nil}],
      rejected: [],
      errors: [],
      attached: [],
      zero: 0,
      stop: 1_000,
      down: nil,
      up: nil,
      back: nil,
      stats: %{
        "requests" => 1,
        "answered" => 1,
        "answers" => 1,
        "expired" => 0,
        "cancelled" => 0,
        "lines" => 1,
        "notes" => 0
      }
    }
  end

  defp shown(at, session, via, item, id),
    do: %{
      at: at,
      session: session,
      via: via,
      item: item,
      call_id: id,
      text: nil,
      relisted: false,
      status: nil
    }

  defp call(id, from, to, status, more),
    do:
      Map.merge(
        %{
          "id" => id,
          "from_name" => from,
          "to_name" => to,
          "from_session" => "claude:#{from}",
          "status" => status,
          "body" => "LT-#{id} text",
          "delivered_at" => nil,
          "answered_at" => 310,
          "answer" => nil
        },
        more
      )

  defp more(facts, item), do: Map.update!(facts, :shown, &(&1 ++ List.wrap(item)))
  defp broken(c, facts), do: for(%{ok: false, name: name} <- c.run(facts), do: name)
  defp text(c, facts, name), do: Enum.find(c.run(facts), &(&1.name == name)).text

  test "what holds is ok, with its counts", %{check: c} do
    assert broken(c, facts()) == []
    assert text(c, facts(), "ended") =~ "1 answered"
    assert text(c, facts(), "line.twice") =~ "none"
  end

  test "a message lost, doubled in the ledger or sent by nobody", %{check: c} do
    f = facts()
    assert "recorded" in broken(c, %{f | calls: tl(f.calls)})

    assert "recorded" in broken(c, %{
             f
             | calls: f.calls ++ [call(3, "a", "b", "said", %{"body" => "LT-2 text"})]
           })

    assert "recorded" in broken(c, %{f | sent: tl(f.sent)})

    # cut off by the restart: there or not, both hold
    [ask | rest] = f.sent
    cut = %{f | sent: [%{ask | state: :unknown} | rest]}
    refute "recorded" in broken(c, cut)
    refute "recorded" in broken(c, %{cut | calls: tl(f.calls)})
  end

  test "a request still open, and an asker never told", %{check: c} do
    f = facts()
    assert "ended" in broken(c, put_in(f, [:calls, Access.at(0), "status"], "delivered"))
    untold = %{f | shown: Enum.reject(f.shown, &(&1.item == "answer"))}
    assert broken(c, untold) == ["told"]

    # its case tells what is known of the call in order of time
    [[headline | story]] = Enum.find(c.run(untold), &(&1.name == "told")).cases
    assert headline == "call 1 (a -> b) answered, and its asker was never told"
    assert Enum.map(story, &String.trim/1) |> hd() == "0.100 s  a sent the ask (ok)"
    assert story == Enum.sort(story)
  end

  test "an answer twice: broken, but for the known foreground wait and hook", %{check: c} do
    assert "answer.once" in broken(c, more(facts(), shown(330, "a", "push", "answer", 1)))

    known = %{
      facts()
      | shown: [shown(110, "b1", "hook", "request", 1), shown(210, "a", "push", "line", 2)]
    }

    known =
      more(known, [shown(320, "a", "front", "answer", 1), shown(321, "a", "hook", "answer", 1)])

    assert broken(c, known) == []
    assert text(c, known, "answer.once") =~ "known, counted apart: 1 foreground wait and hook"

    at_once = more(facts(), [shown(400, "a", "front", "answer", 1)])
    at_once = put_in(at_once, [:shown, Access.at(2), :via], "front")
    assert text(c, at_once, "answer.once") =~ "1 answers came twice"

    assert hd(hd(Enum.find(c.run(at_once), &(&1.name == "answer.once")).cases)) =~
             "before the hub had marked it"
  end

  test "a request two sessions took; one listed again is no second taking", %{check: c} do
    assert broken(c, more(facts(), shown(112, "b2", "hook", "request", 1))) == ["one.taker"]
    again = %{shown(500, "b1", "hook", "request", 1) | relisted: true}
    assert broken(c, more(facts(), again)) == []
  end

  test "a delivery to the wrong name, or an answer to the wrong session", %{check: c} do
    assert "addressee" in broken(c, more(facts(), shown(212, "b1", "hook", "line", 2)))
    f = put_in(facts(), [:calls, Access.at(0), "from_session"], "claude:other")
    assert "addressee" in broken(c, f)
  end

  test "a note its receiver never got: the asker is told with the answer, or it is broken", %{
    check: c
  } do
    f = facts()

    note = %{
      at: 150,
      wanted: 150,
      n: 3,
      type: :note,
      session: "a",
      to: "b",
      state: :ok,
      call_id: 1,
      plan: nil
    }

    f = %{f | sent: f.sent ++ [note], stats: %{f.stats | "notes" => 1}}
    assert broken(c, f) == ["notes"]

    word =
      "LT-1 answered\n\n[hub: 1 of your notes on this call had not been shown to the other side " <>
        "before this answer: \"LT-3 a note on LT-1\"]"

    told = put_in(f, [:shown, Access.at(2), :text], word)
    told = put_in(told, [:calls, Access.at(0), "answer"], word)
    assert broken(c, told) == []
    assert text(c, told, "notes") =~ "1 not shown and the asker told so"

    withdrawn = put_in(f, [:calls, Access.at(0), "status"], "cancelled")
    refute "notes" in broken(c, withdrawn)
  end

  test "a line never shown, and lines shown twice by their cause", %{check: c} do
    f = facts()
    assert broken(c, %{f | shown: Enum.reject(f.shown, &(&1.item == "line"))}) == ["lines"]

    # on both sides of the restart: counted, not broken
    restart = more(%{f | down: 215, up: 230, back: 240}, shown(235, "a", "push", "line", 2))
    assert broken(c, restart) == []
    assert text(c, restart, "line.twice") =~ "1 before and after the restart"

    # pushed twice to one session: a finding, named by its cause when it is at once
    at_once = more(f, shown(213, "a", "push", "line", 2))
    assert broken(c, at_once) == ["line.twice"]
    assert text(c, at_once, "line.twice") =~ "pushed twice to one session within a second"
    later = more(f, shown(1_900, "a", "push", "line", 2))
    assert broken(c, later) == ["line.twice"]
    assert text(c, later, "line.twice") =~ "no known cause"

    # to a name with two sessions waiting in the foreground: the second one's hook got it too
    line = call(3, "a", "b", "said", %{})

    sent = %{
      at: 400,
      wanted: 400,
      n: 3,
      type: :line,
      session: "a",
      to: "b",
      state: :ok,
      call_id: 3,
      plan: nil
    }

    two = %{
      f
      | calls: f.calls ++ [line],
        sent: f.sent ++ [sent],
        stats: %{f.stats | "lines" => 2}
    }

    two =
      more(
        two,
        for(
          {at, s, via} <- [{410, "b1", "front"}, {411, "b2", "front"}, {412, "b2", "hook"}],
          do: shown(at, s, via, "line", 3)
        )
      )

    assert broken(c, two) == ["line.twice"]
    assert text(c, two, "line.twice") =~ "1 two sessions of the name"
  end

  test "an answer the ledger does not have, a refused name, a count that differs", %{check: c} do
    f = facts()
    assert "answers" in broken(c, put_in(f, [:calls, Access.at(0), "answer"], "another"))
    assert broken(c, %{f | rejected: [%{session: "a", via: "mcp", why: "owned"}]}) == ["attach"]
    assert broken(c, put_in(f, [:stats, "lines"], 2)) == ["stats"]
    assert broken(c, %{f | stats: nil}) == ["stats"]
  end

  test "times by phase: what was wanted before all were back and came later is \"during\"", %{
    numbers: n
  } do
    f = %{facts() | down: 150, up: 250, back: 305}

    assert for(d <- n.deliveries(f), do: {d.item, d.ms, n.phase(d, f)}) == [
             {"request", 10, "before"},
             {"line", 10, "during"},
             {"answer", 20, "during"}
           ]

    assert n.spread(Enum.to_list(1..100)) == %{n: 100, median: 50, p95: 95, max: 100}
    assert n.spread([]) == nil
  end

  test "an inbox text as items", %{wire: w} do
    text =
      JSON.encode!(%{
        requests: [
          %{
            call_id: 1,
            status: "pending",
            request: "new",
            notes: [%{text: "n1", new: true}, %{text: "n0"}]
          },
          %{call_id: 2, status: "delivered", request: "old", delivered_before: true}
        ],
        answers: [%{call_id: 3, status: "answered", answer: "yes"}],
        lines: [%{call_id: 4, text: "hi"}]
      })

    assert for(i <- w.items(text, "hook"), do: {i.item, i.call_id, i.text, i.relisted}) == [
             {"request", 1, "new", false},
             {"note", 1, "n1", false},
             {"request", 2, "old", true},
             {"answer", 3, "yes", false},
             {"line", 4, "hi", false}
           ]

    assert w.items("nothing new", "hook") == []

    # taken before, and here again beside a new note: no second showing
    noted =
      JSON.encode!(%{
        requests: [
          %{call_id: 1, status: "delivered", request: "r", notes: [%{text: "n", new: true}]}
        ]
      })

    assert for(i <- w.items(noted, "hook"), do: {i.item, i.relisted}) == [
             {"request", true},
             {"note", false}
           ]

    plain = JSON.encode!(%{requests: [%{call_id: 1, status: "delivered", request: "r"}]})
    assert [%{relisted: false}] = w.items(plain, "hook")
    assert [%{relisted: true}] = w.items(plain, "front")
  end

  test "the script refuses a command line it cannot run, before it starts anything" do
    for args <- [
          ["--sessions", "3"],
          ["--rate", "0"],
          ["--rate", "fast"],
          ["--time"],
          ["--files", "many"],
          ["--what"],
          ["a", "b"]
        ] do
      assert {"usage: script/load-trial.sh" <> _, 2} =
               System.cmd("sh", [@sh | args], stderr_to_stdout: true)
    end

    assert {out, 2} = System.cmd("sh", [@sh, "/nonexistent/hub.tar.gz"], stderr_to_stdout: true)
    assert out =~ "not started"
  end
end
