defmodule Hub.BuildGitTest do
  # PATH is the VM's own environment: not async
  use ExUnit.Case, async: false

  # a git placed in the folder the hub was started from is not run: PATH's relative entries
  # are skipped, as the client does
  @tag :tmp_dir
  test "git comes only from PATH's absolute entries", %{tmp_dir: dir} do
    planted = Path.join(dir, "git")
    File.write!(planted, "#!/bin/sh\necho #{String.duplicate("a", 40)}\n")
    File.chmod!(planted, 0o755)
    relative = Path.relative_to_cwd(dir)
    assert Path.type(relative) == :relative

    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    old = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", old) end)

    System.put_env("PATH", relative)
    assert Hub.Build.checkout(File.cwd!()) == "agent-hub checkout (commit unknown)"

    real = old |> String.split(":") |> Enum.filter(&(Path.type(&1) == :absolute))
    System.put_env("PATH", Enum.join([relative | real], ":"))
    assert Hub.Build.checkout(File.cwd!()) == "agent-hub checkout (commit #{String.trim(sha)})"
  end
end
