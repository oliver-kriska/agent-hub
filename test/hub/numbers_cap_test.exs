defmodule Hub.NumbersCapTest do
  # What stated Antigravity numbers and keys leave in `Hub.Numbers` is capped: a client can
  # state any conversation, thread and process.
  use Hub.DataCase, async: false

  import ExUnit.CaptureLog

  # a key past the cap logs a line
  @moduletag :capture_log

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(fn -> :ets.delete_all_objects(Hub.Numbers) end)
  end

  defp agy, do: "antigravity:" <> Ecto.UUID.generate()

  defp fresh(key, number, child \\ false),
    do: Hub.Numbers.report(%{key: key, number: number, from: "call", child: child})

  defp count(head), do: :ets.select_count(Hub.Numbers, [{{head, :_, :_, :_}, [], [true]}])

  # the first one older than the rest, so it is the one the cap drops
  defp first_then(fun, n) do
    first = fun.(0)
    Process.sleep(2)
    Enum.each(1..n, fun)
    first
  end

  test "at most 1000 agent keys hold Antigravity numbers; past them a new one is reached by its name" do
    [first | _] = numbers = for _ <- 1..1000, do: agy()
    for {n, i} <- Enum.with_index(numbers), do: :ok = fresh("100@1#t#{i}", n)

    extra = agy()

    log =
      capture_log(fn -> assert :ok = fresh("100@1#t-extra", extra) end)

    assert log =~
             "1000 Antigravity conversations are held already; #{extra} is reached by its name"

    refute Hub.Numbers.current?(extra)
    assert Hub.Numbers.current?(first)

    # a key already there moves as before; another harness's number is not counted
    moved = agy()
    assert {:moved, ^first} = fresh("100@1#t0", moved)
    assert Hub.Numbers.current?(moved)
    assert :ok = fresh("200@1", "claude:" <> Ecto.UUID.generate())
    assert Hub.Numbers.any?()

    # a start-up claim past the cap is not taken either
    start = agy()
    assert :ok = Hub.Numbers.report(%{key: "300@1#s", start: start})
    refute Hub.Numbers.current?(start)
  end

  test "the names, child marks and ends of Antigravity numbers: at most 1000 each, the oldest go" do
    first =
      first_then(
        fn _ ->
          n = agy()
          :ok = Hub.Numbers.named(n, "agy-x")
          n
        end,
        1000
      )

    assert count({:name, :_}) == 1000
    assert Hub.Numbers.name_of(first) == nil

    first =
      first_then(
        fn i ->
          n = agy()
          fresh("400@1#c#{i}", n, true)
          n
        end,
        1000
      )

    assert count({:child, :_}) == 1000
    refute Hub.Numbers.child?(first)

    first =
      first_then(
        fn _ ->
          n = agy()
          :ok = Hub.Numbers.ended(n, :gone)
          n
        end,
        1000
      )

    refute Hub.Numbers.ended?(first)

    agy_ends =
      :ets.select(Hub.Numbers, [{{{:ended, :"$1"}, :_, :_, :_}, [], [:"$1"]}])
      |> Enum.count(&String.starts_with?(&1, "antigravity:"))

    assert agy_ends == 1000

    # another harness's ends are the hub's own: not capped here
    claude = for _ <- 1..1001, do: "claude:" <> Ecto.UUID.generate()
    Enum.each(claude, &Hub.Numbers.ended(&1, :moved))
    assert Enum.all?(claude, &Hub.Numbers.ended?/1)

    first =
      first_then(
        fn i ->
          :ok = Hub.Numbers.listen_called("500@#{i}")
          "500@#{i}"
        end,
        1000
      )

    assert count({:listen_called, :_}) == 1000
    refute Hub.Numbers.listen_called?(first)
  end
end
