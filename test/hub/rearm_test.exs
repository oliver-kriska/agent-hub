defmodule Hub.RearmTest do
  # `HubRearm`: the mark a Claude Code session's hook listener leaves after a delivery, so that
  # the session's hook after its next tool call (`wait-hook --rearm`) arms again inside the turn.
  # The marks alone here; the listeners that leave and take them are in wait_hook_test.exs, the
  # launcher's look at them in hub_client_build_test.exs.
  use ExUnit.Case, async: true

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubRearm, HubListen]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup %{tmp_dir: dir} do
    pid = String.to_integer(System.pid())
    %{sock: Path.join(dir, "hub.sock"), me: %{pid: pid, started: HubListen.started(pid)}}
  end

  test "a mark is one whole file named by the session's pid, in a private folder; it is taken once",
       %{sock: sock, me: me} do
    assert HubRearm.mark(sock, me) == :ok
    mark = HubRearm.path(sock, me.pid)
    assert mark == Path.join([Path.dirname(sock), "hub", "rearm", "#{me.pid}"])

    assert JSON.decode!(File.read!(mark)) == %{
             "pid" => me.pid,
             "started" => me.started,
             "count" => 0
           }

    # nothing left beside it from the write
    assert File.ls!(HubRearm.dir(sock)) == ["#{me.pid}"]
    assert Bitwise.band(File.stat!(HubRearm.dir(sock)).mode, 0o777) == 0o700

    assert HubRearm.claim(sock, me.pid) == {:ok, 0, false, nil}
    assert HubRearm.claim(sock, me.pid) == :none
    assert File.ls!(HubRearm.dir(sock)) == []
    assert HubRearm.claim(sock, nil) == :none

    # a listener that arms anyway (SessionStart, Stop) clears it; none there is fine
    assert HubRearm.mark(sock, me) == :ok
    assert HubRearm.clear(sock, me.pid) == :ok
    refute File.exists?(mark)
    assert HubRearm.clear(sock, me.pid) == :ok
  end

  test "the count: quick re-armed deliveries in a row; after five the next listener holds back first",
       %{sock: sock, me: me} do
    # a listener a SessionStart or Stop armed (no count): 0, however quick
    assert HubRearm.quick(nil, 5) == 0
    assert HubRearm.pause_ms(nil) == 0

    # each quick one after it is one more; one that ran for a minute starts again
    assert HubRearm.quick(0, 5) == 1
    assert HubRearm.quick(4, 59_999) == 5
    assert HubRearm.quick(4, 60_000) == 0

    assert HubRearm.pause_ms(4) == 0
    assert HubRearm.pause_ms(5) == 60_000
    assert HubRearm.quick(5, HubRearm.pause_ms(5)) == 0

    assert HubRearm.mark(sock, me, 5) == :ok
    assert HubRearm.claim(sock, me.pid) == {:ok, 5, false, nil}

    # that the session was only told of waiting mail stays with the mark
    assert HubRearm.mark(sock, me, 2, true) == :ok
    assert HubRearm.claim(sock, me.pid) == {:ok, 2, true, nil}

    # with a listener there that can only say so: since when
    assert HubRearm.mark(sock, me, 2, true, 1_700_000_000_000) == :ok
    assert HubRearm.claim(sock, me.pid) == {:ok, 2, true, 1_700_000_000_000}

    # a mark it cannot read counts as the most: its listener holds back
    File.write!(HubRearm.path(sock, me.pid), "{")
    assert {:ok, n, false, nil} = HubRearm.claim(sock, me.pid)
    assert HubRearm.pause_ms(n) > 0
  end

  test "the tools whose hook text reaches the model; anything else counts as withheld" do
    for tool <- ~w(Bash Read Write Edit Yield mcp__hub__ask mcp__hub__inbox) do
      assert HubRearm.shown?(%{"tool_name" => tool})
    end

    for tool <- ["Poll", "REPL", "mcp__memory__memory_read", "SomethingNew", nil, 7] do
      refute HubRearm.shown?(%{"tool_name" => tool})
    end

    refute HubRearm.shown?(%{})
  end

  # In one VM (one `System.pid()`): this catches a claim that is not one rename only when the
  # tasks interleave; wait_hook_test.exs's two hooks after parallel tool calls are two processes.
  test "of hooks claiming one mark at once (parallel tool calls), one goes on", %{
    sock: sock,
    me: me
  } do
    for _round <- 1..20 do
      :ok = HubRearm.mark(sock, me)

      won =
        1..8
        |> Task.async_stream(fn _ -> HubRearm.claim(sock, me.pid) end, max_concurrency: 8)
        |> Enum.count(&(&1 == {:ok, {:ok, 0, false, nil}}))

      assert won == 1
      assert File.ls!(HubRearm.dir(sock)) == []
    end
  end

  test "a hook that takes over from no listener leaves the mark of one that can only give a notice: it only reads it",
       %{sock: sock, me: me} do
    mark = HubRearm.path(sock, me.pid)
    :ok = HubRearm.mark(sock, me, 2, true, 1_700_000_000_000)
    before = File.read!(mark)

    # no file can be renamed or written in this folder: nothing is taken and put back
    File.chmod!(HubRearm.dir(sock), 0o500)
    on_exit(fn -> File.chmod(HubRearm.dir(sock), 0o700) end)
    assert HubRearm.claim(sock, me.pid, true) == :left
    File.chmod!(HubRearm.dir(sock), 0o700)
    assert File.read!(mark) == before

    # so the hook of a call that ends at the same moment finds it, whoever looks first
    for _round <- 1..100 do
      :ok = HubRearm.mark(sock, me, 2, true)
      lookers = for _ <- 1..4, do: Task.async(fn -> looks(sock, me.pid) end)
      assert HubRearm.claim(sock, me.pid) == {:ok, 2, true, nil}
      assert Enum.all?(Task.await_many(lookers))
    end

    # any other mark it takes, as every hook does
    :ok = HubRearm.mark(sock, me, 3)
    assert HubRearm.claim(sock, me.pid, true) == {:ok, 3, false, nil}
    assert HubRearm.claim(sock, me.pid, true) == :none
    assert HubRearm.claim(sock, nil, true) == :none
  end

  test "the mark of a listener with a line for the running turn: over no other mark, left as a notice's is",
       %{sock: sock, me: me} do
    mark = HubRearm.path(sock, me.pid)
    assert HubRearm.mark(sock, me, 0, :line, 1_700_000_000_000) == :ok
    assert %{"line" => true, "count" => 0} = written = JSON.decode!(File.read!(mark))
    refute Map.has_key?(written, "noticed")
    assert File.ls!(HubRearm.dir(sock)) == ["#{me.pid}"]

    # a hook that takes over from no listener only reads it; the next one takes it
    assert HubRearm.claim(sock, me.pid, true) == :left_line
    assert HubRearm.claim(sock, me.pid) == {:ok, 0, :line, 1_700_000_000_000}
    assert HubRearm.claim(sock, me.pid) == :none

    # a mark that is there says more: the count of deliveries, or a notice. It stays
    for {count, noticed} <- [{4, false}, {2, true}] do
      :ok = HubRearm.mark(sock, me, count, noticed)
      assert HubRearm.mark(sock, me, 0, :line, 1_700_000_000_000) == :ok
      assert File.ls!(HubRearm.dir(sock)) == ["#{me.pid}"]
      assert HubRearm.claim(sock, me.pid) == {:ok, count, noticed, nil}
    end

    # so of the hooks of calls that end at the same moment, the main conversation's finds it,
    # whichever looks first
    for _round <- 1..100 do
      :ok = HubRearm.mark(sock, me, 0, :line)
      lookers = for _ <- 1..4, do: Task.async(fn -> looks(sock, me.pid) end)
      assert HubRearm.claim(sock, me.pid) == {:ok, 0, :line, nil}
      assert Enum.all?(Task.await_many(lookers))
    end

    # a delivery's mark goes over it
    :ok = HubRearm.mark(sock, me, 0, :line)
    :ok = HubRearm.mark(sock, me, 1)
    assert HubRearm.claim(sock, me.pid) == {:ok, 1, false, nil}
  end

  defp looks(sock, pid),
    do:
      Enum.all?(1..20, fn _ -> HubRearm.claim(sock, pid, true) in [:left, :left_line, :none] end)

  test "the sweep: marks of sessions that are gone, or whose pid another process has, and old pieces go",
       %{sock: sock, me: me} do
    :ok = HubRearm.mark(sock, me)
    dir = HubRearm.dir(sock)
    write = fn name, text -> File.write!(Path.join(dir, name), text) end

    # a process that has ended
    {gone, 0} = System.cmd("/bin/sh", ["-c", "echo $$"])
    gone = String.trim(gone)
    write.(gone, JSON.encode!(%{"pid" => String.to_integer(gone), "started" => "x"}))
    # a live pid that is not the session that left it (its start differs)
    write.("1", JSON.encode!(%{"pid" => 1, "started" => "Thu Jan  1 00:00:00 1970"}))
    # not a mark it wrote
    write.("77777", "garbage")
    # a write or a claim that died halfway: an old piece goes, a fresh one may be in use
    write.("123~mark-9", "")
    File.touch!(Path.join(dir, "123~mark-9"), System.os_time(:second) - 120)
    write.("124~claim-9", "")
    # not ours at all: left alone
    write.("notes.txt", "")

    assert HubRearm.sweep(sock) == :ok
    assert Enum.sort(File.ls!(dir)) == Enum.sort(["#{me.pid}", "124~claim-9", "notes.txt"])
  end

  test "with no folder, the sweep and a clear make nothing; a claim finds nothing", %{
    sock: sock,
    me: me
  } do
    assert HubRearm.sweep(sock) == :ok
    assert HubRearm.clear(sock, me.pid) == :ok
    assert HubRearm.claim(sock, me.pid) == :none
    refute File.exists?(HubRearm.dir(sock))
  end
end
