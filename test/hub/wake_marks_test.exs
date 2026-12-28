defmodule Hub.WakeMarksTest do
  # What the hub last woke an Antigravity conversation for, kept in `hub_wake_marks` across a
  # restart: JSON of tagged ids, read back exactly; a record in any other shape (the Erlang
  # term format of 0.1.0-pre.29 to pre.32 among them) reads as no mark.
  use Hub.DataCase, async: false

  @number "antigravity:0f3c1b52-7a4e-4c1d-9b2a-5e6f7a8b9c0d"
  @held_at ~U[2026-12-08 10:00:00.123456Z]
  @ids [
    {:answer, 3},
    {:cancelled, 4},
    {:held, 7, @held_at},
    {:line, 9},
    {:not_running, 5},
    {:restart_notice, 12},
    {:unheld, 10},
    {:note, 11, 2},
    {:previous, 6},
    {:request, 1},
    {:undelivered, 8}
  ]

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(fn -> :ets.delete_all_objects(Hub.Numbers) end)
  end

  test "every kind of id reads back as it was written" do
    assert Hub.Numbers.stored_ids(Hub.Numbers.mark_json(@ids)) == @ids
    assert Hub.Numbers.stored_ids(Hub.Numbers.mark_json([])) == []

    # a hold at a whole second keeps its precision (`utc_datetime_usec`: six digits)
    whole = [{:held, 1, ~U[2026-12-08 10:00:00.000000Z]}]
    assert Hub.Numbers.stored_ids(Hub.Numbers.mark_json(whole)) == whole
  end

  test "after a restart the stored mark is read back from the database" do
    assert :ok = Hub.Numbers.woke(@number, @ids, nil)
    :ets.delete_all_objects(Hub.Numbers)

    assert Hub.Numbers.woke(@number) == @ids

    assert [stored] = Hub.Repo.query!("select ids from hub_wake_marks").rows
    assert {:ok, [["answer", 3] | _]} = Jason.decode(hd(stored))
  end

  test "a mark an earlier release wrote as an Erlang term is no mark" do
    Hub.Repo.insert_all("hub_wake_marks", [
      %{number: @number, ids: :erlang.term_to_binary(@ids), at: System.system_time(:millisecond)}
    ])

    assert Hub.Numbers.woke(@number) == []
  end

  test "a record in any other shape is no mark, and nothing in it becomes an atom" do
    for stored <- [
          "",
          "not json",
          ~s({"request": 1}),
          ~s([["request", "1"]]),
          ~s([["request"]]),
          ~s([["request", 1, 2]]),
          ~s([["note", 1]]),
          ~s([["held", 1, "yesterday"]]),
          ~s([["held", 1, "2026-12-08T10:00:00+01:00"]]),
          ~s([["request", 1], ["a_tag_no_release_wrote", 2]]),
          ~s([[1, 2]])
        ] do
      assert Hub.Numbers.stored_ids(stored) == [], stored
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom("a_tag_no_release_wrote") end
  end
end
