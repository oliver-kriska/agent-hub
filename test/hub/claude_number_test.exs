defmodule Hub.ClaudeNumberTest do
  # ClaudeNumber (priv/hub/client/claude_code.exs): the session a Claude Code process serves
  # now, as its hook last saw it, recorded for its own MCP server, which states it at each
  # attach instead of its environment's (stale after /clear). Run in this VM on the compiled
  # client, against a throwaway directory as the socket's.
  use ExUnit.Case, async: true

  import Bitwise

  @compile {:no_warn_undefined, [ClaudeNumber]}
  @moduletag :tmp_dir

  setup_all do
    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
    :ok
  end

  setup %{tmp_dir: tmp} do
    File.chmod!(tmp, 0o700)
    %{socket: Path.join(tmp, "hub.sock")}
  end

  @me %{pid: 4_100_001, started: "Mon Jan  1 00:00:00 2001"}

  test "written for one process, read back by that process only, 0600", %{socket: socket} do
    assert :ok = ClaudeNumber.write(socket, @me, "claude:abc-1")
    assert ClaudeNumber.read(socket, @me) == "claude:abc-1"
    path = Path.join(ClaudeNumber.dir(socket), "4100001")
    assert (File.stat!(path).mode &&& 0o777) == 0o600

    # the same pid with another start (the OS reused it): not its number
    assert ClaudeNumber.read(socket, %{@me | started: "Tue Jan  2 00:00:00 2001"}) == nil
    assert ClaudeNumber.read(socket, %{@me | pid: 4_100_002}) == nil
  end

  test "what the MCP server states: the recorded number, else the environment's, as start", %{
    socket: socket
  } do
    assert ClaudeNumber.stated(socket, @me, "claude:env-first") == {"claude:env-first", "start"}
    assert ClaudeNumber.stated(socket, @me, nil) == nil
    :ok = ClaudeNumber.write(socket, @me, "claude:after-clear")
    assert ClaudeNumber.stated(socket, @me, "claude:env-first") == {"claude:after-clear", "start"}
    # another process's record is not this one's
    other = %{@me | pid: 4_100_003}
    assert ClaudeNumber.stated(socket, other, "claude:env-other") == {"claude:env-other", "start"}
  end

  test "a hook that started earlier never overwrites a later one's", %{socket: socket} do
    :ok = ClaudeNumber.write(socket, @me, "claude:newer", 200)
    :ok = ClaudeNumber.write(socket, @me, "claude:older", 100)
    assert ClaudeNumber.read(socket, @me) == "claude:newer"
  end

  test "a newer session replaces it; the same one leaves the file as it is", %{socket: socket} do
    :ok = ClaudeNumber.write(socket, @me, "claude:first", 1)
    path = Path.join(ClaudeNumber.dir(socket), "4100001")
    :ok = ClaudeNumber.write(socket, @me, "claude:first", 2)
    assert JSON.decode!(File.read!(path))["at"] == 1
    :ok = ClaudeNumber.write(socket, @me, "claude:after-clear", 3)
    assert ClaudeNumber.read(socket, @me) == "claude:after-clear"
  end

  test "nothing malformed is written or read", %{socket: socket} do
    assert :ok = ClaudeNumber.write(socket, @me, "codex:abc")
    assert :ok = ClaudeNumber.write(socket, @me, "claude:has space")
    assert ClaudeNumber.read(socket, @me) == nil
    assert :ok = ClaudeNumber.write(socket, %{pid: nil, started: nil}, "claude:x")

    dir = ClaudeNumber.dir(socket)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "4100001")

    File.write!(
      path,
      ~s({"version":1,"pid":4100001,"started":"Mon Jan  1 00:00:00 2001","number":"x"})
    )

    File.chmod!(path, 0o600)
    assert ClaudeNumber.read(socket, @me) == nil
  end

  test "a gone process's file goes at the next write", %{socket: socket} do
    gone = %{pid: 4_100_009, started: "Mon Jan  1 00:00:00 2001"}
    :ok = ClaudeNumber.write(socket, gone, "claude:old")
    assert File.exists?(Path.join(ClaudeNumber.dir(socket), "4100009"))
    me = %{pid: String.to_integer(System.pid()), started: "Mon Jan  1 00:00:00 2001"}
    :ok = ClaudeNumber.write(socket, me, "claude:new")
    refute File.exists?(Path.join(ClaudeNumber.dir(socket), "4100009"))
  end
end
