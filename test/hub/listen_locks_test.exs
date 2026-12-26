defmodule Hub.ListenLocksTest do
  # What listeners that have ended left in `hub/listen/` (`Hub.ListenLocks`): their locks go,
  # and nothing that a running process may hold, or that cannot be read.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  defp lock(dir, name, pid, started) do
    path = Path.join(dir, name)
    File.write!(path, JSON.encode!(%{"pid" => pid, "started" => started, "kind" => "hook"}))
    path
  end

  # a time at which what these tests just wrote is old enough to be looked at
  defp later, do: System.os_time(:second) + 7200

  defp me do
    pid = String.to_integer(System.pid())
    {:ok, started} = Hub.AgentProc.started_at(pid)
    {pid, started}
  end

  # a pid no process has now: its process has ended and was waited for
  defp ended_pid do
    {pid, 0} = System.cmd("/bin/sh", ["-c", "echo $$"])
    pid = pid |> String.trim() |> String.to_integer()
    if Hub.AgentProc.started_at(pid) == :gone, do: pid, else: ended_pid()
  end

  test "locks of ended processes go, also when another process has the pid now", %{tmp_dir: dir} do
    {pid, started} = me()
    ended = ended_pid()

    lock(dir, "work-claude", ended, started)
    lock(dir, "work-claude@#{ended}-0a1b2c3d", ended, started)
    lock(dir, "~session@#{ended}-0a1b2c3d", ended, started)
    lock(dir, "work-claude~stale-AAAA", ended, started)
    lock(dir, "reused", pid, "Mon Jan 1 00:00:00 2001")

    # this process's own; and with its start read a second apart
    lock(dir, "live", pid, started)
    [day, month, d, time, year] = String.split(started)
    second = Time.add(Time.from_iso8601!(time), 1)
    lock(dir, "live@1-0a1b2c3d", pid, Enum.join([day, month, d, second, year], " "))

    # what does not read as a lock
    File.write!(Path.join(dir, "text"), "not a lock")
    lock(dir, "odd-start", ended, "some day")
    File.mkdir!(Path.join(dir, "folder"))

    File.ln_s!(
      lock(Path.dirname(dir), "elsewhere-#{ended}", ended, started),
      Path.join(dir, "link")
    )

    on_exit(fn -> File.rm(Path.join(Path.dirname(dir), "elsewhere-#{ended}")) end)

    Logger.put_module_level(Hub.ListenLocks, :info)
    on_exit(fn -> Logger.delete_module_level(Hub.ListenLocks) end)
    log = ExUnit.CaptureLog.capture_log(fn -> assert Hub.ListenLocks.prune(dir, later()) == 5 end)
    assert log =~ "removed 5 lock file(s) of listeners that have ended"

    assert Enum.sort(File.ls!(dir)) == ~w(folder link live live@1-0a1b2c3d odd-start text)
    assert Hub.ListenLocks.prune(dir, later()) == 0
  end

  test "a file changed within the hour stays: a client may be taking or clearing it", %{
    tmp_dir: dir
  } do
    {_, started} = me()
    path = lock(dir, "fresh", ended_pid(), started)
    # its content is old; only its place in the folder is new, as when a client moves it aside
    File.touch!(path, System.os_time(:second) - 86_400)

    assert Hub.ListenLocks.prune(dir) == 0
    assert File.exists?(path)
  end

  test "no folder: nothing to do", %{tmp_dir: dir} do
    assert Hub.ListenLocks.prune(Path.join(dir, "none"), later()) == 0
  end
end
