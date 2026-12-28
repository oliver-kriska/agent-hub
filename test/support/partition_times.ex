defmodule Hub.Test.PartitionTimes do
  @moduledoc "An opt-in ExUnit formatter for refreshing script/test-partitions.times without trace."
  use GenServer

  @impl true
  def init(_), do: {:ok, %{starts: %{}, files: %{}}}

  @impl true
  def handle_cast({:module_started, m}, state) do
    {:noreply, put_in(state.starts[{m.name, m.parameters}], System.monotonic_time(:microsecond))}
  end

  def handle_cast({:module_finished, m}, state) do
    {start, starts} = Map.pop!(state.starts, {m.name, m.parameters})
    elapsed = System.monotonic_time(:microsecond) - start
    key = {Path.relative_to_cwd(m.file), Enum.any?(m.tests, & &1.tags[:async])}
    {:noreply, %{starts: starts, files: Map.update(state.files, key, elapsed, &(&1 + elapsed))}}
  end

  def handle_cast({:suite_finished, times}, state) do
    # Concurrent modules overlap. Divide the actual async phase among them by elapsed time.
    total = Enum.sum(for {{_, true}, us} <- state.files, do: us)
    share = (times.async || 0) / max(total, 1)

    files =
      Enum.reduce(state.files, %{}, fn {{file, async?}, us}, acc ->
        cost = if async?, do: share * us, else: us
        Map.update(acc, file, cost, &(&1 + cost))
      end)

    partition = System.fetch_env!("MIX_TEST_PARTITION")
    rows = for {file, us} <- files, do: "#{round(us / 1_000_000)} #{file}\n"
    File.write!("tmp/test-partitions/weights-#{partition}.txt", rows)
    {:noreply, state}
  end

  def handle_cast(_, state), do: {:noreply, state}
end
