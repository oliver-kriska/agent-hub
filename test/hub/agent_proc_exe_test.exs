defmodule Hub.AgentProcExeTest do
  # `ps` for the process checks: from its fixed places, else from PATH's absolute entries only
  # (a relative entry would run a program placed in the folder the hub was started from).
  # Not async: one test changes the working folder.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  defp exe!(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(dir)
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
    path
  end

  test "the first fixed place that holds it", ctx do
    fixed = exe!(Path.join(ctx.tmp_dir, "fixed"), "ps")
    assert Hub.AgentProc.executable("ps", [fixed], "/nowhere") == fixed
  end

  test "else an absolute PATH entry; a relative one never", ctx do
    File.cd!(ctx.tmp_dir, fn ->
      exe!("rel", "ps")
      abs = exe!(Path.join(ctx.tmp_dir, "abs"), "ps")
      missing = Path.join(ctx.tmp_dir, "none/ps")

      assert Hub.AgentProc.executable("ps", [missing], "rel:#{Path.dirname(abs)}") == abs
      assert Hub.AgentProc.executable("ps", [missing], "rel:.") == missing
      assert Hub.AgentProc.executable("ps", [missing], nil) == missing
    end)
  end

  test "a file that is not executable, or a folder, is passed over", ctx do
    plain = Path.join([ctx.tmp_dir, "plain", "ps"])
    File.mkdir_p!(Path.dirname(plain))
    File.write!(plain, "")
    File.mkdir_p!(Path.join([ctx.tmp_dir, "dir", "ps"]))
    missing = Path.join(ctx.tmp_dir, "none/ps")
    path = "#{Path.dirname(plain)}:#{Path.join(ctx.tmp_dir, "dir")}"

    assert Hub.AgentProc.executable("ps", [missing], path) == missing
  end
end
