defmodule Hub.BuildTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "a release reports its BUILD, else its version with commit unknown", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "releases"))
    File.write!(Path.join([root, "releases", "start_erl.data"]), "15.2 0.1.0-pre.7\n")

    assert Hub.Build.release(root) ==
             "agent-hub 0.1.0-pre.7 (commit unknown: not built by rel/package.sh)"

    File.write!(Path.join(root, "BUILD"), "agent-hub 0.1.0-pre.7 (commit 0123abcd)\n")
    assert Hub.Build.release(root) == "agent-hub 0.1.0-pre.7 (commit 0123abcd)"
  end

  # ExUnit's tmp_dir is inside this repository: the outside one is under the system's
  test "a checkout reports its commit; a directory outside any repository, commit unknown" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hub-build-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"])
    assert Hub.Build.checkout(File.cwd!()) == "agent-hub checkout (commit #{String.trim(sha)})"
    assert Hub.Build.checkout(dir) == "agent-hub checkout (commit unknown)"
  end
end
