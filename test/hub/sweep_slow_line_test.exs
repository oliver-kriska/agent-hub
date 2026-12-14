defmodule Hub.SweepSlowLineTest do
  # The sweep's own line (`Hub.Sweeper`): a pass that takes longer than its interval made the
  # hub's retries and repeated notices late, and says so once a minute at most, with how long it
  # took and how many items it offered. A normal pass says nothing. It claims nothing about
  # whose items were late.
  use Hub.DataCase, async: false

  import ExUnit.CaptureLog

  # A connection of `name` that declines every offer, as a busy one does.
  defp declining(name) do
    test = self()

    pid =
      spawn_link(fn ->
        Hub.Presence.register(name, true, ["note"])
        send(test, :registered)
        decline()
      end)

    assert_receive :registered
    pid
  end

  defp decline do
    receive do
      {:"$gen_call", from, {:offer, _, _, _}} -> GenServer.reply(from, false)
    end

    decline()
  end

  defp event, do: %{"type" => "event", "content" => "x", "meta" => %{"kind" => "note"}}

  # A sweeper of this test only, with no orphans' or numbers' work: every `interval` ms it runs `pass`.
  defp sweeper!(interval, pass) do
    start_supervised!(
      {Hub.Sweeper, interval_ms: interval, numbers_ms: false, oban: nil, sweep_fun: pass}
    )
  end

  defp slow_lines(log),
    do: Regex.scan(~r/hub: the sweep took \d+ ms[^\n]*/, log) |> List.flatten()

  test "a pass longer than its interval logs one line, with what it offered, and no more within a minute" do
    declining("slow-line-taker")
    test = self()

    pass = fn ->
      Hub.Presence.offer("slow-line-taker", event())
      Hub.Presence.offer("slow-line-taker", event())
      Process.sleep(80)
      send(test, :passed)
    end

    log =
      capture_log(fn ->
        sweeper!(50, pass)
        # three slow passes, each longer than the 50 ms interval
        for _ <- 1..3, do: assert_receive(:passed, 2_000)
        stop_supervised!(Hub.Sweeper)
      end)

    assert [line] = slow_lines(log)

    assert line =~
             "(it runs every 50 ms) and offered 2 items: the hub's retries and repeated notices " <>
               "were late by about that long"

    refute line =~ "other names"
  end

  test "a pass within its interval logs nothing" do
    declining("fast-line-taker")
    test = self()

    pass = fn ->
      Hub.Presence.offer("fast-line-taker", event())
      send(test, :passed)
    end

    log =
      capture_log(fn ->
        sweeper!(1_000, pass)
        for _ <- 1..2, do: assert_receive(:passed, 2_000)
        stop_supervised!(Hub.Sweeper)
      end)

    assert slow_lines(log) == []
  end
end
