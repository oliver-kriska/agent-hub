defmodule Hub.DocsCliDriftTest do
  # Check the names in examples, not whether the examples run. Many show only part of
  # a command, and running a complete one could change the reader's setup.
  use ExUnit.Case, async: true

  alias Mix.Tasks.Hub.{Doctor, Setup}

  # These script modules are compiled in setup_all, after the test module.
  @compile {:no_warn_undefined, [HubCli, HubControl, HubDoctor, HubMcpRouted]}
  @root Path.expand("../..", __DIR__)
  @client "priv/hub/hub.exs"
  @reference "docs/hub-reference.md"
  @docs ["README.md", "docs/hub-quickstart.md", @reference]
  @help ["--help", "-h"]

  setup_all do
    Hub.Test.Helpers.compile_client!(Path.join(@root, @client))
    docs = Map.new(@docs, &{&1, read(&1)})

    assert [_, doctor] =
             Regex.run(~r/^## [^\n]*`hub doctor`\n(.*?)(?=^## |\z)/ms, docs[@reference])

    # Some hooks, `version` and `listen` dispatch before or outside the arity table.
    direct = captures(~r/(?:match\?\(|args == )\["([\w-]+)"/, read(@client))
    tasks = Map.new(Hub.ReleaseCLI.tasks(), fn {name, mod} -> {name, flags(mod.switches())} end)

    # Setup also advertises explicit opt-outs and tiers, not separate switches.
    extra = captures(~r/(--no-[\w-]+|--[\w-]+=[\w-]+)/, Setup.help())
    setup = Enum.uniq(tasks["hub.setup"] ++ extra)

    %{
      docs: docs,
      doctor: doctor,
      commands: HubCli.commands() ++ direct,
      tasks: Map.put(tasks, "hub.setup", setup),
      hubd: release_commands()
    }
  end

  test "the examples use existing commands and flags", ctx do
    for {file, text} <- ctx.docs do
      examples = examples(text)
      assert examples != [], file

      for line <- examples do
        unknown = invalid(line, ctx)
        assert unknown == [], "#{file}: #{line}: unknown #{inspect(unknown)}"
      end
    end
  end

  test "the checker rejects mistakes in code spans, shell blocks and forwarded commands", ctx do
    bad = """
    `hub --as me bogus` and `hub setup [--bogus]`
    ```sh
    hub ask alice "hi" --bogus
    hub setup --hooks --allow-tools=write
    hub doctor --dir /tmp
    hubd reload
    hubd start --bogus
    hubctl hub.bogus
    bin/hubctl hub.doctor --bogus
    mix hub.setup --bogus
    claude mcp add hub -- <hub> mcp --bogus
    ```
    """

    lines = examples(bad)
    assert length(lines) == 11
    for line <- lines, do: assert(invalid(line, ctx) != [], line)

    assert examples("```text\nhub bogus\n```\n") == []

    assert examples("`` `codex queue` failed `` then `hub setup\n--hooks`") == [
             "hub setup --hooks"
           ]

    assert invalid(~s(hub ask alice "try --bogus" -- --literal), ctx) == []
    assert invalid("hubctl hub.doctor --dir /tmp", ctx) == []
    assert invalid("hub ask --quiet", ctx) == ["--quiet"]
    assert invalid("hub status --block ID", ctx) == ["--block"]
  end

  test "the guides name every setup option and the reference covers both doctors", ctx do
    docs = Enum.join(Map.values(ctx.docs), "\n")
    for flag <- ctx.tasks["hub.setup"], do: assert(mentioned?(docs, flag), flag)

    for flag <- flags(Doctor.switches()) ++ Enum.map(HubDoctor.allowed_opts(), &flag/1),
        do: assert(mentioned?(ctx.doctor, flag), flag)
  end

  test "the Antigravity permission counts match the tools offered in each mode", ctx do
    [off, on] =
      for listen <- [false, true], do: length(HubMcpRouted.tools(%{opts: [listen: listen]}))

    assert ctx.docs[@reference] =~ "#{off} tools (#{on} with `--listen`)"
  end

  test "the doctor sample uses real groups and the section mentions every group", ctx do
    groups = captures(~r/^ +\{"([\w.]+)", &\w+\/1\}/m, read("lib/hub/doctor.ex"))
    # a group of one check has that check's name
    assert "hub.leftovers" in groups
    sample = captures(~r/^(?:ok|skipped|warn|fail) +([\w-]+)/m, ctx.doctor)
    assert sample != []
    assert Enum.uniq(sample) -- groups == []

    # The example is one installation. Other groups appear only in the explanation.
    for group <- groups -- Enum.uniq(sample),
        do: assert(ctx.doctor =~ ~r/`#{Regex.escape(group)}[.`]/, group)
  end

  defp read(file), do: File.read!(Path.join(@root, file))
  defp captures(regex, text), do: for([_, value] <- Regex.scan(regex, text), do: value)
  defp mentioned?(text, flag), do: Regex.match?(~r/#{Regex.escape(flag)}(?![\w=-])/, text)
  defp flag(key), do: "--" <> String.replace(to_string(key), "_", "-")
  defp flags(switches), do: Enum.map(Keyword.keys(switches), &flag/1)

  # Only lines in shell fences and code spans starting with a command. Skip output,
  # including the literal `hub ready` in the README. Don't parse a shell language.
  defp examples(text) do
    fence = ~r/^ *```([^\n]*)\n(.*?)^ *``` *$/ms
    prose = Regex.replace(fence, text, "")
    spans = for [_, _, span] <- Regex.scan(~r/(`+)(.*?)\1/s, prose), do: span

    shell =
      for [_, lang, block] <- Regex.scan(fence, text),
          lang in ["sh", "bash", ""],
          line <- String.split(String.replace(block, "\\\n", " "), "\n"),
          do: line

    for raw <- spans ++ shell,
        line = raw |> String.trim() |> String.replace(~r/\s+/, " "),
        line != "hub ready",
        # The actual command in an MCP registration follows `--`.
        line = String.replace(line, ~r/^(?:amp|claude|codex) mcp add .*? -- /, ""),
        line =~ ~r{^(?:"?(?:[^ ]+/)?hub(?:d|ctl)?"? |<hub> |mix hub\.)},
        do: line
  end

  defp invalid(line, ctx) do
    [exe | args] = OptionParser.split(String.replace(line, ["[", "]"], ""))
    args = Enum.take_while(args, &(&1 not in ["--", "&&", "||", "|", ";", "#"]))
    options = Enum.filter(args, &(String.starts_with?(&1, "-") and &1 != "-"))
    {unknown, allowed} = spec(Path.basename(exe), args, ctx)

    bad =
      for option <- options,
          name = hd(String.split(option, "=", parts: 2)),
          token = if(name == "--allow-tools", do: option, else: name),
          token not in allowed,
          do: token

    unknown ++ bad
  end

  defp spec(_, [], _), do: {[], []}

  defp spec(exe, [first | _] = args, ctx) when exe in ["hub", "<hub>"] do
    if HubControl.forward?(first) do
      task(HubControl.task(first), ctx)
    else
      switches = HubCli.switches()
      aliases = HubCli.aliases()
      {_, rest, _} = OptionParser.parse_head(args, strict: switches, aliases: aliases)
      command = List.first(rest)
      unknown = if command in [nil, "COMMAND" | ctx.commands], do: [], else: [command]

      allowed =
        if command == "doctor" do
          @help ++ Enum.map(HubDoctor.allowed_opts(), &flag/1)
        else
          short = for {key, _} <- aliases, do: "-#{key}"
          exclusive = for {key, only} <- [quiet: "say", block: "agents"], command != only, do: key
          flags(Keyword.drop(switches, exclusive)) ++ short
        end

      {unknown, allowed}
    end
  end

  defp spec("hubd", [command | _], ctx) do
    unknown = if command in @help or command in ctx.hubd, do: [], else: [command]
    {unknown, @help}
  end

  defp spec("hubctl", [first | _], _) when first in ["help", "--version" | @help],
    do: {[], ["--version" | @help]}

  defp spec(_, [name | _], ctx), do: task(name, ctx)

  defp task("hub.*", _), do: {[], []}

  defp task(name, ctx) do
    case Map.fetch(ctx.tasks, name) do
      {:ok, flags} -> {[], @help ++ flags}
      :error -> {[name], []}
    end
  end

  # hubd is the generated Mix release script plus the cases added in env.sh.
  defp release_commands do
    [_, table] =
      Regex.run(
        ~r/commands are supported by `bin\/RELEASE_NAME`:\s+```text\n(.*?)```/s,
        Mix.Task.moduledoc(Mix.Tasks.Release)
      )

    generated = captures(~r/^([a-z_]+) (?!.*Windows only)/m, table)
    cases = captures(~r/^  ([a-z_]+(?: \| [a-z_]+)*)\)/m, read("rel/env.sh.eex"))
    generated ++ Enum.flat_map(cases, &String.split(&1, " | "))
  end
end
