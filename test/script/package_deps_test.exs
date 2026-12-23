defmodule Hub.PackageDepsTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../../rel/package_deps.exs", __DIR__)
  @source "oban/lib/oban/testing.ex"

  setup %{tmp_dir: tmp} do
    source = Path.join([tmp, "deps", @source])
    File.mkdir_p!(Path.dirname(source))
    File.cp!(Path.join(Mix.Project.deps_path(), @source), source)
    File.cp!("mix.lock", Path.join(tmp, "mix.lock"))
    %{source: source, copy: Path.join([tmp, "package-deps", @source])}
  end

  defp prepare(tmp) do
    System.cmd("elixir", [@script, "package-deps"], cd: tmp, stderr_to_stdout: true)
  end

  test "sorts the keys only in the archive build's copy", %{
    tmp_dir: tmp,
    source: source,
    copy: copy
  } do
    original = File.read!(source)
    assert {out, 0} = prepare(tmp)
    assert out =~ "Oban 2.24.3"
    assert File.read!(copy) =~ ~r/\|> Map.keys\(\)\n +\|> Enum.sort\(\)/
    assert File.read!(source) == original
  end

  test "refuses changed source even if the patch still fits", %{tmp_dir: tmp, source: source} do
    File.write!(source, "\n", [:append])
    assert {out, 1} = prepare(tmp)
    assert out =~ "SHA-256"
    assert out =~ "upstream"
  end

  test "refuses a different locked version even with the known source", %{tmp_dir: tmp} do
    File.write!(
      Path.join(tmp, "mix.lock"),
      ~s(%{oban: {:hex, :oban, "2.24.4", "", [], [], "hexpm", ""}})
    )

    assert {out, 1} = prepare(tmp)
    assert out =~ "mix.lock"
    assert out =~ "upstream"
  end
end
