defmodule Hub.AppBoundaryTest do
  # The OTP application is :hub since step 5 of the extraction. A branch that merges that step
  # late can keep a reading of the old name: Application.get_env(:chief, …) compiles and
  # returns nil. So nothing in the top folder's files or under lib/, config/, rel/, script/,
  # test/, priv/ and .github/ names the application :chief in the forms the step rewrote;
  # fixtures, the third-party notices and this file's own patterns aside. The release's own
  # names are step 6's (Hub.CommandBoundaryTest, Hub.NameBoundaryTest), and the keyword chief:
  # is not the app. The ledger import's reader of an old install
  # says lib/(?:chief|hub)-, which is not a hit. A name built over two lines (a Path.join
  # with "lib" and "chief-" on separate lines) is not seen.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @skip ~r{(^|/)fixtures?/|^rel/notices/|^test/hub/app_boundary_test\.exs$}
  @forms [
    {"the app as an atom", ~r/(?<![\w:@.?])(?<!\[:releases\]\[):chief(?![\w?!:@])/},
    {"the app's folder in a release",
     ~r{(?<![\w-])lib/chief-(?=[0-9\[<*$#A-Z])|"lib", "chief-(?=[0-9#])}},
    {"the app's resource file",
     ~r/(?<![\w.-])chief\.app\b|\{application,\s*chief,|%\{chief: \[vsn:/}
  ]
  @folder_calls ~r/\b(app_dir|lib_dir|priv_dir)\b/

  test "nothing names the application :chief" do
    files =
      for dir <- ~w(lib config rel script test priv .github),
          path <- Path.wildcard(Path.join([@root, dir, "**", "*"]), match_dot: true),
          File.regular?(path),
          do: path

    # the top folder's own files (mix.exs, .formatter.exs, .gitleaks.toml, …), not .git
    top =
      for path <- Path.wildcard(Path.join(@root, "*"), match_dot: true),
          File.regular?(path),
          Path.basename(path) != ".git",
          do: path

    hits =
      for path <- top ++ files,
          rel = Path.relative_to(path, @root),
          not Regex.match?(@skip, rel),
          text = File.read!(path),
          not String.contains?(text, <<0>>),
          {line, n} <- text |> String.split("\n") |> Enum.with_index(1),
          {what, re} <- @forms,
          Regex.match?(re, line),
          do: "#{rel}:#{n}: #{what}"

    assert hits == [],
           "these still name the application :chief (it is :hub):\n" <> Enum.join(hits, "\n")
  end

  # bin/hub puts priv/hub/ebin first on the code path, and its folder is named hub: OTP takes a
  # folder's name up to its first "-" for an application's, so from then on
  # :code.lib_dir(:hub) and Application.app_dir(:hub, …) answer …/priv/hub. bin/hub asks for
  # its one folder before the prepend; the client's own sources ask for none. A search by name
  # sees direct calls in the client's sources only: an apply/3 with a built name, or a release
  # module the client calls after the prepend, is not followed (none asks for a folder today).
  test "the client asks for no folder of an application after bin/hub's prepend" do
    sources = Path.wildcard(Path.join(@root, "priv/hub/**/*.exs"))
    assert length(sources) > 3

    hits =
      for path <- sources,
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(@folder_calls, line),
          do: "#{Path.relative_to(path, @root)}:#{n}"

    assert hits == [], "the client asks for an application's folder:\n" <> Enum.join(hits, "\n")

    bin = File.read!(Path.join(@root, "lib/hub/client_start.ex"))
    assert [before, rest] = String.split(bin, "Code.prepend_path(", parts: 2)
    assert before =~ ~r/Application\.app_dir\(:hub, "priv\/hub"\)/
    refute rest =~ @folder_calls
  end
end
