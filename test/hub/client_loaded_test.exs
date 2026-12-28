defmodule Hub.ClientLoadedTest do
  # The hub client's modules (priv/hub/hub.exs and its parts) are in no compile path: they are in
  # this VM once a test has called compile_client!, and stay for every test file after it. So a
  # test that calls one without loading the client passes after another file and fails alone, or
  # in an order that no run had before (stats_share_test.exs, one partition on Linux).
  # It reads the code of the test files, not their text: a module named in a comment or in a
  # script for another VM does not count, nor does one reached by a name built at run time.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @blocks [:describe, :setup_all, :setup, :test, :def, :defp]

  defp modules do
    ~r/^defmodule ([A-Z]\w*) do/m
    |> Regex.scan(Hub.Test.Helpers.client_source(), capture: :all_but_first)
    |> List.flatten()
  end

  # the {module, line} of each use that no compile_client! stands before for certain: one at the
  # top of the module, or in a setup of the module or of the same describe, or in the same test
  defp unloaded(source, modules) do
    found = source |> Code.string_to_quoted!() |> walk([], modules)
    loads = for {:load, blocks} <- found, do: scope(blocks)

    for {:use, blocks, name, line} <- found,
        not Enum.any?(loads, &List.starts_with?(Enum.reverse(blocks), Enum.reverse(&1))),
        do: {name, line}
  end

  # what a load holds for: a setup's is for the block around it
  defp scope([{kind, _} | around]) when kind in [:setup, :setup_all], do: around
  defp scope(blocks), do: blocks

  # blocks: those around the node, the innermost first. A @compile line only names a module.
  defp walk({:@, _, [{:compile, _, _}]}, _, _), do: []

  defp walk({kind, meta, args}, blocks, modules) when kind in @blocks and is_list(args),
    do: walk(args, [{kind, meta[:line]} | blocks], modules)

  defp walk({:compile_client!, _, args}, blocks, _) when is_list(args), do: [{:load, blocks}]

  defp walk({{:., _, [_, :compile_client!]}, _, _}, blocks, _), do: [{:load, blocks}]

  defp walk({:__aliases__, meta, [first | _]}, blocks, modules) do
    if is_atom(first) and to_string(first) in modules,
      do: [{:use, blocks, to_string(first), meta[:line]}],
      else: []
  end

  defp walk({form, _, args}, blocks, modules),
    do: walk(form, blocks, modules) ++ walk(args, blocks, modules)

  defp walk({a, b}, blocks, modules), do: walk(a, blocks, modules) ++ walk(b, blocks, modules)

  defp walk(list, blocks, modules) when is_list(list),
    do: Enum.flat_map(list, &walk(&1, blocks, modules))

  defp walk(_, _, _), do: []

  test "a test file that calls the client's modules loads the client itself" do
    modules = modules()
    assert "HubCli" in modules and "HubStats" in modules

    files = Path.wildcard(Path.join(@root, "test/**/*_test.exs"))
    assert __ENV__.file in files

    missing =
      for file <- files, {name, line} <- unloaded(File.read!(file), modules) do
        "#{Path.relative_to(file, @root)}:#{line}: #{name}"
      end

    assert missing == [],
           "these pass only after a test file that loads the client. Call " <>
             "Hub.Test.Helpers.compile_client!/1 in the file's setup_all:\n" <>
             Enum.join(missing, "\n")
  end

  test "a load counts for its own block: in a setup for the block around it, in a test for that test" do
    load = "Hub.Test.Helpers.compile_client!(@script)"
    use_it = ~s|test "b" do\n HubStats.shared(%{})\nend|
    at = fn body -> unloaded("defmodule T do\n#{body}\nend", ["HubStats"]) end

    # what stats_share_test.exs did: the load in one test, a call in another
    assert [{"HubStats", 6}] = at.(~s|test "a" do\n #{load}\nend\n| <> use_it)
    assert [{"HubStats", 3}] = at.(use_it)

    assert [{"HubStats", 8}] =
             at.(~s|describe "a" do\n setup do\n #{load}\n end\nend\n| <> use_it)

    assert [] = at.("setup_all do\n #{load}\n :ok\nend\n" <> use_it)
    assert [] = at.("setup do\n compile_client!(@script)\n :ok\nend\n" <> use_it)
    assert [] = at.(~s|describe "a" do\n setup do\n #{load}\n end\n #{use_it}\nend|)
    assert [] = at.(~s|test "a" do\n #{load}\n HubStats.shared(%{})\nend|)

    # only named: no call
    assert [] =
             at.(~s|@compile {:no_warn_undefined, HubStats}\n# HubStats\n@s "HubStats.shared()"|)
  end
end
