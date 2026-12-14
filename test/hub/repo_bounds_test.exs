defmodule Hub.RepoBoundsTest do
  # Changes Hub.Repo's app env for one test: not async.
  use ExUnit.Case, async: false

  test "one Repo call is bounded by the query timeout or the pool's queue drop, whichever is later" do
    assert Hub.Repo.max_call_ms(timeout: 30_000, queue_interval: 10_000) == 30_000
    assert Hub.Repo.max_call_ms(timeout: 30_000, queue_interval: 20_000) == 60_000
    assert Hub.Repo.max_call_ms(timeout: 5_000, queue_interval: 1_000) == 5_000
    # DBConnection's defaults when a setting is absent.
    assert Hub.Repo.max_call_ms([]) == 15_000
    assert Hub.Repo.max_call_ms(queue_interval: 10_000) == 30_000
    assert Hub.Repo.max_call_ms(timeout: 1_000) == 6_000
    # An interval below 2 x target: the drop needs 2 x target plus up to two intervals (the
    # poll after a drop skips its check). Call 40's settings with a short timeout: 15 s.
    assert Hub.Repo.max_call_ms(timeout: 1_000, queue_target: 5_000, queue_interval: 2_500) ==
             15_000

    assert Hub.Repo.max_call_ms(timeout: 1_000, queue_target: 20_000, queue_interval: 10_000) ==
             60_000

    assert Hub.Repo.max_call_ms(timeout: :infinity) == :infinity
  end
end
