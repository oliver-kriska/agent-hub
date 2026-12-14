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

    assert HubRearm.claim(sock, me.pid) == {:ok, 0}
    assert HubRearm.claim(sock, me.pid) == :none
    assert File.ls!(HubRearm.dir(sock)) == []
    assert HubRearm.claim(sock, nil) == :none

    # a listener that arms anyway (SessionStart, Stop) clears it; none there is fine
    assert HubRearm.mark(sock, me) == :ok
    assert HubRearm.clear(sock, me.pid) == :ok
    refute File.exists?(mark)
    assert HubRearm.clear(sock, me.pid) == :ok
  end

  test "the count: a SessionStart or Stop listener's delivery starts it; after five re-armed ones, no mark",
       %{sock: sock, me: me} do
    # a listener a SessionStart or Stop armed (no count): 0
    assert HubRearm.mark(sock, me, nil) == :ok
    assert {:ok, 0} = HubRearm.claim(sock, me.pid)

    # each listener a mark armed leaves one more, up to the fifth delivery of such listeners
    for n <- 0..3 do
      assert HubRearm.mark(sock, me, n) == :ok
      assert HubRearm.claim(sock, me.pid) == {:ok, n + 1}
    end

    assert HubRearm.mark(sock, me, 4) == :enough
    refute File.exists?(HubRearm.path(sock, me.pid))

    # a mark it cannot read counts as the most: its delivery leaves none
    File.write!(HubRearm.path(sock, me.pid), "{")
    assert {:ok, n} = HubRearm.claim(sock, me.pid)
    assert HubRearm.mark(sock, me, n) == :enough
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
        |> Enum.count(&(&1 == {:ok, {:ok, 0}}))

      assert won == 1
      assert File.ls!(HubRearm.dir(sock)) == []
    end
  end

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
