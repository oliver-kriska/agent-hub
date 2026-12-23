defmodule Hub.ReleaseLinuxCompareTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "a mismatch lists changed entries and BEAM chunks and still fails", %{tmp_dir: tmp} do
    [first, second] =
      for {name, mode, byte} <- [{"first", 0o755, 1}, {"second", 0o644, 2}] do
        archive = Path.join(tmp, name <> ".tar.gz")
        File.write!(Path.join(tmp, name), "only here")
        File.write!(Path.join(tmp, "hub"), "same")
        File.chmod!(Path.join(tmp, "hub"), mode)
        File.write!(Path.join(tmp, "config"), String.duplicate("x", byte))
        {:ok, beam} = :beam_lib.build_module([{~c"Attr", <<1>>}, {~c"LitT", <<byte>>}])
        File.write!(Path.join(tmp, "module.beam"), beam)

        {_, 0} =
          System.cmd("tar", ["-czf", archive, "-C", tmp, name, "hub", "config", "module.beam"])

        archive
      end

    assert {"", 0} = compare(first, first)
    assert {out, 1} = compare(first, second)
    assert out =~ ~r/^-.*'first'/m
    assert out =~ ~r/^\+.*'second'/m
    assert out =~ ~r/^-.*0755 4 .*'hub'/m
    assert out =~ ~r/^\+.*0644 4 .*'hub'/m
    assert out =~ "contents differ: 'config'"
    assert out =~ "contents differ: 'module.beam' (chunks: LitT)"
    refute out =~ "contents differ: 'hub'"
  end

  defp compare(first, second) do
    System.cmd("sh", ["script/release-linux-compare.sh", first, second], stderr_to_stdout: true)
  end
end
