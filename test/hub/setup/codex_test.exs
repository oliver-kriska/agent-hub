defmodule Hub.Setup.CodexTest do
  # Every case runs on a throwaway home, Codex home and fake release under tmp_dir.
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @client "/prefix/bin/hub"

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    rel = Path.join(tmp, "Cellar/agent-hub/2/libexec")

    for {path, body} <- [
          {"bin/hubd", ""},
          {"bin/hub", ""},
          {"releases/start_erl.data", "17 v2"},
          {"skills/hub/SKILL.md", "skill"},
          {"amp/hub-inbox.ts", "plugin\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(rel, path)))
      File.write!(Path.join(rel, path), body)
    end

    %{home: home, rel: rel, codex: Path.join(home, ".codex")}
  end

  defp opts(ctx, extra) do
    Map.merge(
      %{
        home: ctx.home,
        kind: :release,
        root: ctx.rel,
        link_root: ctx.rel,
        stable?: true,
        client: @client,
        mode: :link,
        force: false,
        dry_run: false,
        command: "hubctl hub.setup",
        data_dir: Path.join(ctx.tmp_dir, "data"),
        settings: Path.join(ctx.home, ".claude/settings.json"),
        codex_home: ctx.codex,
        # Claude Code found, whatever this machine has
        claude_code: "~/.claude",
        # Amp found, whatever this machine has
        amp: "~/.config/amp",
        # never the real claude, never the real ~/.claude.json
        claude: nil,
        claude_json: Path.join(ctx.home, ".claude.json")
      },
      extra
    )
  end

  defp run(o), do: capture_io(fn -> Hub.Setup.run(o) end)

  defp refused(o) do
    capture_io(fn ->
      e = assert_raise Mix.Error, fn -> Hub.Setup.run(o) end
      send(self(), {:refused, e.message})
    end)

    assert_received {:refused, message}
    message
  end

  # how a path under the Codex home is printed (shortened against the real HOME)
  defp at(ctx), do: Hub.CLI.home(ctx.codex)

  # A checkout name isn't a leaked config value or part of a suggested command.
  defp without_tmp_dir(text, ctx) do
    prefix = ctx.tmp_dir <> "/"
    prefixes = [prefix, Hub.CLI.home(prefix), String.replace(prefix, "'", ~S('\''))]
    String.replace(text, prefixes, "<tmp>/")
  end

  defp config(ctx), do: Path.join(ctx.codex, "config.toml")
  defp hooks(ctx), do: Path.join(ctx.codex, "hooks.json")
  defp skill(ctx), do: Path.join(ctx.home, ".claude/skills/hub")
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp put(path, text, mode \\ 0o644) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    File.chmod!(path, mode)
  end

  # what Codex reads from hooks.json: event => the commands of its hooks, in order
  defp commands(ctx) do
    for {event, groups} <- Jason.decode!(File.read!(hooks(ctx)))["hooks"], into: %{} do
      {event, for(g <- groups, h <- g["hooks"], do: h["command"])}
    end
  end

  defp table, do: Hub.Setup.CodexConfig.table(@client)

  test "a moved MCP client does not conceal stale hook commands in status or --codex", ctx do
    client = Path.join(ctx.tmp_dir, "current/bin/hub")
    gone = Path.join(ctx.tmp_dir, "gone tools/bin/hub")
    put(client, "")
    trust = "\n[hooks.state.manual]\ntrusted_hash = \"leave-this-record-alone\"\n"
    original_config = Hub.Setup.CodexConfig.table(client) <> trust
    put(config(ctx), original_config)

    {:ok, original_hooks, _} =
      Hub.Setup.Hooks.add(nil, Hub.Setup.Hooks.command(gone, :codex), :codex)

    put(hooks(ctx), original_hooks)

    for flags <- [
          %{codex: nil},
          %{codex: :add, dry_run: true},
          %{codex: :add, dry_run: false}
        ] do
      out = run(opts(ctx, Map.put(flags, :client, client)))
      assert out =~ "SessionStart runs #{gone}, which is not there"
      assert out =~ "edit #{hooks(ctx)} to run #{Hub.Setup.Hooks.command(client, :codex)}"
      assert out =~ "review the changed hooks in /hooks"
      assert out =~ "does not rewrite existing hook commands or grant trust"
      refute out =~ "hooks.json: the hub's part is there already"
      assert File.read!(config(ctx)) == original_config
      assert File.read!(hooks(ctx)) == original_hooks
    end
  end

  test "a partial Codex hook add diagnoses the retained stale command in the dry-run plan", ctx do
    client = Path.join(ctx.tmp_dir, "current/bin/hub")
    gone = Path.join(ctx.tmp_dir, "removed/bin/hub")
    put(client, "")
    put(config(ctx), Hub.Setup.CodexConfig.table(client))

    {:ok, original, _} =
      Hub.Setup.Hooks.add(nil, Hub.Setup.Hooks.command(gone, :codex), :codex, ["SessionStart"])

    put(hooks(ctx), original)
    o = opts(ctx, %{codex: :add, client: client, dry_run: true})
    plan = Hub.Setup.Codex.plan(o)
    put(hooks(ctx), "{changed after planning")
    out = Hub.Setup.Codex.report(o, plan) |> Enum.join("\n")
    assert out =~ "would add to UserPromptSubmit"
    assert out =~ "SessionStart runs #{gone}, which is not there"
    assert out =~ Hub.Setup.Hooks.command(client, :codex)
  end

  # every path under tmp_dir: its type, mode, and content or link target
  defp tree(ctx) do
    for path <- Path.wildcard(Path.join(ctx.tmp_dir, "**"), match_dot: true), into: %{} do
      st = File.lstat!(path)

      body =
        case st.type do
          :regular -> File.read!(path)
          :symlink -> File.read_link!(path)
          _ -> nil
        end

      {path, {st.type, Bitwise.band(st.mode, 0o777), body}}
    end
  end

  # the same refusal with and without --dry-run, and not one byte, mode or path changed
  # A pipe for a test, and `within/1` for what touches it: a read that should never have
  # started blocks for good, so the test says so instead of hanging the suite. The limit only
  # has to end: a setup run on a loaded machine has taken more than 5 s.
  defp fifo!(path) do
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  defp within(fun) do
    task = Task.async(fun)

    case Task.yield(task, Hub.Test.Helpers.child_wait_ms()) do
      {:ok, result} -> result
      _ -> flunk("it hung, reading a pipe")
    end
  end

  defp refused_alike(ctx, extra) do
    before = tree(ctx)
    message = refused(opts(ctx, extra))
    assert tree(ctx) == before
    assert refused(opts(ctx, Map.put(extra, :dry_run, true))) == message
    assert tree(ctx) == before
    message
  end

  test "--codex over an earlier setup's table: the dry run shows the timeout line, the run adds it, a second run changes nothing",
       ctx do
    earlier = String.replace(table(), Hub.Setup.CodexConfig.timeout_line(), "")
    put(config(ctx), earlier)

    out = run(opts(ctx, %{codex: :add, dry_run: true}))

    assert out =~
             "codex:  #{at(ctx)}/config.toml: would add to [mcp_servers.hub] (from an earlier " <>
               "setup) the tool timeout, so a wait up to 600 s is not cut at Codex's default " <>
               "(300 s, less before 0.141):\n" <>
               "    tool_timeout_sec = 630"

    assert File.read!(config(ctx)) == earlier

    # a plain run says what is missing
    assert run(opts(ctx, %{})) =~ "the hub MCP server is there without its tool timeout"

    out = run(opts(ctx, %{codex: :add}))
    assert out =~ "config.toml: added to [mcp_servers.hub]"
    assert File.read!(config(ctx)) == table()

    again = File.read!(config(ctx))
    assert run(opts(ctx, %{codex: :add})) =~ "config.toml: the hub's part is there already"
    assert File.read!(config(ctx)) == again
  end

  test "a run that changes only Codex's files names Codex's restart, not Claude Code's", ctx do
    assert run(opts(ctx, %{})) =~ "pick these up"
    out = run(opts(ctx, %{codex: :add}))
    assert out =~ "config.toml: appended"
    assert out =~ "Restart Codex"
    refute out =~ "pick these up"
  end

  test "a run that changes both sides names both restarts", ctx do
    out = run(opts(ctx, %{codex: :add}))
    assert out =~ "config.toml: appended"
    assert out =~ "Restart Codex"
    assert out =~ "pick these up"
  end

  @their_config """
  model = "gpt-5"

  [projects."/w"]
  trust_level = "trusted"
  """

  @their_hooks """
  {
    "hooks": {
      "SessionStart": [
        {
          "hooks": [{"type": "command", "command": "echo start"}]
        }
      ],
      "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]
    }
  }
  """

  test "a plain run says nothing about Codex when there is no Codex home", ctx do
    out = run(opts(ctx, %{}))
    refute out =~ "codex:"
    refute File.exists?(ctx.codex)
  end

  test "a plain run says what is missing and which flag adds it, and writes nothing there", ctx do
    put(config(ctx), @their_config)
    out = run(opts(ctx, %{}))

    assert out =~
             "codex:  #{at(ctx)}/config.toml: no hub MCP server; #{at(ctx)}/hooks.json: no hub hooks."

    assert out =~ "hubctl hub.setup --codex adds what is missing"
    assert File.read!(config(ctx)) == @their_config
    refute File.exists?(hooks(ctx))

    run(opts(ctx, %{codex: :add}))
    out = run(opts(ctx, %{}))
    assert out =~ "the hub MCP server is there"
    assert out =~ "the hub hooks are there (SessionStart, UserPromptSubmit)"
    assert out =~ "push needs Codex started as `codex --no-daemon`"
    assert out =~ "--remove-codex takes them out"
  end

  test "--codex in a fresh Codex home: both files, mode 0600, the trust line; a second run changes nothing",
       ctx do
    out = run(opts(ctx, %{codex: :add}))

    assert File.read!(config(ctx)) == table()
    assert mode(config(ctx)) == 0o600
    assert mode(hooks(ctx)) == 0o600
    assert mode(ctx.codex) == 0o700

    assert commands(ctx) == %{
             "SessionStart" => ["/prefix/bin/hub codex-hook"],
             "UserPromptSubmit" => ["/prefix/bin/hub codex-hook"]
           }

    [hook] = hd(Jason.decode!(File.read!(hooks(ctx)))["hooks"]["SessionStart"])["hooks"]

    assert hook == %{
             "type" => "command",
             "command" => "/prefix/bin/hub codex-hook",
             "timeout" => 5,
             "async" => true
           }

    assert out =~ "codex:  #{at(ctx)}/config.toml: appended:\n    [mcp_servers.hub]"
    assert out =~ "codex:  #{at(ctx)}/hooks.json: added to SessionStart, UserPromptSubmit:"
    assert out =~ "the hooks do nothing until you trust them, once: in Codex, /hooks"
    assert out =~ "This command does not do that, and cannot."

    assert out =~
             "codex:  a plain `codex` runs its thread in Codex's shared background server: it is " <>
               "on the hub under the thread's folder name, without push. `codex --no-daemon` gives " <>
               "it a name of its own (its folder name, or HUB_NAME) and, once the hooks are " <>
               "trusted, push; `hub listen off FOLDER` turns push off there.\n"

    refute without_tmp_dir(out, ctx) =~ "alias"
    # the usual setup ran too
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}

    before = {File.read!(config(ctx)), File.read!(hooks(ctx))}
    again = run(opts(ctx, %{codex: :add}))
    assert {File.read!(config(ctx)), File.read!(hooks(ctx))} == before
    assert again =~ "#{at(ctx)}/config.toml: the hub's part is there already"
    assert again =~ "#{at(ctx)}/hooks.json: the hub's part is there already"
  end

  test "next to the user's own: every other byte and the mode stay; --remove-codex gives both back to the byte",
       ctx do
    put(config(ctx), @their_config, 0o640)
    put(hooks(ctx), @their_hooks, 0o644)

    run(opts(ctx, %{codex: :add}))
    assert File.read!(config(ctx)) == @their_config <> "\n" <> table()
    assert mode(config(ctx)) == 0o640
    assert mode(hooks(ctx)) == 0o644

    assert commands(ctx) == %{
             "SessionStart" => ["echo start", "/prefix/bin/hub codex-hook"],
             "Stop" => ["say done"],
             "UserPromptSubmit" => ["/prefix/bin/hub codex-hook"]
           }

    # Codex records the trust in config.toml after the table
    trust = "\n[hooks.state.\"#{hooks(ctx)}:session_start:0:1\"]\ntrusted_hash = \"sha256:00\"\n"
    File.write!(config(ctx), File.read!(config(ctx)) <> trust)

    out = run(opts(ctx, %{codex: :remove}))
    assert File.read!(config(ctx)) == @their_config <> trust
    assert File.read!(hooks(ctx)) == @their_hooks
    assert mode(config(ctx)) == 0o640
    assert mode(hooks(ctx)) == 0o644
    assert out =~ "#{at(ctx)}/config.toml: removed:\n    [mcp_servers.hub]"

    assert out =~
             "#{at(ctx)}/hooks.json: removed the hub hook from SessionStart, UserPromptSubmit"

    assert out =~ "Codex's own records of your trust in these hooks stay"
    assert out =~ ~r/\ndone\n\z/
    # --remove-codex does nothing else: the links the --codex run made stay
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
  end

  test "Codex's tool approvals: there, nothing to add, removed with the table and said so",
       ctx do
    put(config(ctx), @their_config, 0o640)
    run(opts(ctx, %{codex: :add}))

    # what Codex writes after "Always allow" on two tools, and its trust records
    approvals =
      "\n[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n" <>
        "\n[mcp_servers.hub.tools.agents]\napproval_mode = \"approve\"\n"

    trust = "\n[hooks.state.\"#{hooks(ctx)}:session_start:0:0\"]\ntrusted_hash = \"sha256:00\"\n"
    File.write!(config(ctx), File.read!(config(ctx)) <> approvals <> trust)
    approved = File.read!(config(ctx))

    assert run(opts(ctx, %{})) =~
             "the hub MCP server is there (Codex holds 2 tool approvals for it)"

    assert run(opts(ctx, %{codex: :add})) =~ "config.toml: the hub's part is there already"

    before = tree(ctx)
    dry = run(opts(ctx, %{codex: :remove, dry_run: true}))
    assert tree(ctx) == before
    assert File.read!(config(ctx)) == approved

    for out <- [dry, run(opts(ctx, %{codex: :remove}))] do
      assert out =~
               "[mcp_servers.hub.tools.whoami]\n    approval_mode = \"approve\"\n" <>
                 "    [mcp_servers.hub.tools.agents]\n    approval_mode = \"approve\"\n"

      assert out =~
               "the 2 tool approvals Codex holds for it are part of it: after a new --codex, " <>
                 "Codex asks about the hub's tools again"
    end

    assert File.read!(config(ctx)) == @their_config <> trust
    assert mode(config(ctx)) == 0o640

    # one approval, said in the singular; none, nothing said
    run(opts(ctx, %{codex: :add}))
    one = "\n[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"
    File.write!(config(ctx), File.read!(config(ctx)) <> one)
    assert run(opts(ctx, %{})) =~ "(Codex holds 1 tool approval for it)"

    assert run(opts(ctx, %{codex: :remove})) =~
             "the tool approval Codex holds for it is part of it"

    run(opts(ctx, %{codex: :add}))
    refute run(opts(ctx, %{})) =~ "tool approval"
    refute run(opts(ctx, %{codex: :remove})) =~ "tool approval"
  end

  test "an older table of the hub's: named; --codex --dry-run says what changes, --codex changes it",
       ctx do
    earlier = [%{"args" => ["mcp"], "env_vars" => ~w(HUB_NAME HUB_SOCKET REX_BLOCK CODEX_HOME)}]
    approval = "\n[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"

    older =
      "[mcp_servers.hub]\ncommand = \"#{@client}\"\nargs = [\"mcp\"]\n" <>
        "env_vars = [\"HUB_NAME\", \"HUB_SOCKET\", \"REX_BLOCK\", \"CODEX_HOME\"]\n" <> approval

    what =
      ~s|args ["mcp"] becomes ["mcp", "--harness", "codex"]; env_vars gains HUB_HOME, XDG_DATA_HOME; | <>
        "tool_timeout_sec = 630 is added"

    put(config(ctx), older)
    out = run(opts(ctx, %{codex_earlier: earlier}))
    assert out =~ "config.toml: an older table of the hub's MCP server (#{what})"
    assert out =~ "--codex updates the older table, and adds what is missing."

    out = run(opts(ctx, %{codex: :add, dry_run: true, codex_earlier: earlier}))

    assert out =~
             "config.toml: would update [mcp_servers.hub], a table an older build of the hub " <>
               "wrote, to this build's: #{what}; Codex's tool approvals for it stay"

    assert File.read!(config(ctx)) == older

    out = run(opts(ctx, %{codex: :add, codex_earlier: earlier}))
    assert out =~ "config.toml: updated [mcp_servers.hub], a table an older build"
    assert File.read!(config(ctx)) == table() <> approval
  end

  test "a table that is not the hub's keeps its tool approvals: named, and left", ctx do
    foreign =
      "[mcp_servers.hub]\ncommand = \"/elsewhere/serve\"\nargs = [\"s3cret\"]\n\n" <>
        "[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"

    put(config(ctx), foreign)
    assert run(opts(ctx, %{})) =~ "an mcp_servers.hub that is not what --codex writes"
    out = run(opts(ctx, %{codex: :remove}))
    assert out =~ "[mcp_servers.hub] there does not run a hub client"
    refute out =~ "tool approval"
    refute out =~ "s3cret"
    assert File.read!(config(ctx)) == foreign
  end

  test "--remove-codex after a setup in a fresh home deletes the files it made; the folder stays",
       ctx do
    run(opts(ctx, %{codex: :add}))
    out = run(opts(ctx, %{codex: :remove}))
    refute File.exists?(config(ctx))
    refute File.exists?(hooks(ctx))
    assert File.dir?(ctx.codex)
    assert out =~ "(it is empty now: deleted)"

    again = run(opts(ctx, %{codex: :remove}))
    assert again =~ "no hub MCP server there"
    assert again =~ "no hub hooks there"

    # a hooks.json that is a link: kept, emptied through it
    own = Path.join(ctx.tmp_dir, "dotfiles/hooks.json")
    File.mkdir_p!(Path.dirname(own))
    File.write!(own, "{}\n")
    File.ln_s!(own, hooks(ctx))
    run(opts(ctx, %{codex: :add}))
    linked = run(opts(ctx, %{codex: :remove}))
    assert linked =~ "(it is empty now: a link, so kept)"
    assert {:ok, ^own} = File.read_link(hooks(ctx))
    assert String.trim(File.read!(own)) == "{}"
  end

  test "hooks of the user's after ours are named: Codex will ask to review them again", ctx do
    run(opts(ctx, %{codex: :add}))
    {:ok, text} = Hub.Setup.Hooks.read(hooks(ctx))

    later =
      String.replace(
        text,
        ~s|"async": true\n          }|,
        ~s|"async": true\n          },\n          {"type": "command", "command": "echo mine"}|,
        global: false
      )

    assert later != text
    File.write!(hooks(ctx), later)

    out = run(opts(ctx, %{codex: :remove, dry_run: true}))
    assert out =~ "1 other hook on SessionStart came after the hub's"
    assert out =~ "it will ask you to review it again"
    assert File.read!(hooks(ctx)) == later
  end

  test "--dry-run prints the exact text, writes nothing, and makes no folder", ctx do
    out = run(opts(ctx, %{codex: :add, dry_run: true}))
    refute File.exists?(ctx.codex)
    refute File.exists?(skill(ctx))

    assert out =~
             "would append:\n" <>
               (table()
                |> String.trim_trailing()
                |> String.split("\n")
                |> Enum.map_join("\n", &("    " <> &1)))

    assert out =~ "would add to SessionStart, UserPromptSubmit:"
    assert out =~ ~s|"command": "/prefix/bin/hub codex-hook"|
    assert out =~ "dry run: nothing changed"

    run(opts(ctx, %{codex: :add}))
    before = {File.read!(config(ctx)), File.read!(hooks(ctx))}
    out = run(opts(ctx, %{codex: :remove, dry_run: true}))
    assert out =~ "would remove (it would be empty: would delete it)"
    assert out =~ "dry run: nothing changed"
    assert {File.read!(config(ctx)), File.read!(hooks(ctx))} == before
  end

  test "a refused setup shows independent blockers and previews without changing anything", ctx do
    claude = Path.join(ctx.tmp_dir, "claude")
    put(claude, "#!/bin/sh\ntouch \"$0.ran\"\n", 0o755)
    o = opts(ctx, %{hooks: :add, codex: :add, claude: claude})
    put(o.settings, ~s({"counter":345678901e999999}))
    put(config(ctx), "[mcp_servers.hub]\ncommand = \"foreign-private-value\"\n")
    before = tree(ctx)

    for dry_run <- [false, true] do
      {error, out} =
        with_io(fn ->
          assert_raise Mix.Error, fn -> Hub.Setup.run(%{o | dry_run: dry_run}) end
        end)

      message = without_tmp_dir(error.message, ctx)
      assert message =~ "changed nothing:"
      assert message =~ ".claude/settings.json:"
      assert message =~ "config.toml: it defines mcp_servers.hub already"
      refute message =~ "345678901e999999"
      refute message =~ "foreign-private-value"

      out = without_tmp_dir(out, ctx)
      assert out =~ "would be linked"
      assert out =~ "hooks.json: would add SessionStart, UserPromptSubmit"
      assert out =~ "would register"
      refute out =~ "foreign-private-value"
      refute out =~ "Trust all and continue"
      assert tree(ctx) == before
    end
  end

  test "a refused Codex removal reports both files without inspecting unrelated setup", ctx do
    put(config(ctx), "value = \"unfinished\n")
    put(hooks(ctx), "not JSON")
    message = refused_alike(ctx, %{codex: :remove})
    assert message =~ "config.toml: it could not be read as TOML"
    assert message =~ "hooks.json:"

    put(config(ctx), table())

    out =
      capture_io(fn ->
        assert_raise Mix.Error, fn -> Hub.Setup.run(opts(ctx, %{codex: :remove})) end
      end)

    assert "codex:" <> preview = out
    assert String.trim(preview) == "#{at(ctx)}/config.toml: would remove [mcp_servers.hub]"
    assert File.read!(config(ctx)) == table()
  end

  test "an mcp_servers.hub that is not ours: refused with and without --dry-run, nothing anywhere written",
       ctx do
    theirs = "[mcp_servers.hub]\ncommand = \"/elsewhere/serve\"\nargs = [\"x\"]\n"
    put(config(ctx), theirs)

    for extra <- [%{codex: :add}, %{codex: :add, dry_run: true}] do
      message = refused(opts(ctx, extra))

      assert message =~
               "changed nothing: #{at(ctx)}/config.toml: it defines mcp_servers.hub already"

      assert message =~ "command = …"
      refute message =~ "/elsewhere/serve"
      assert message =~ ~s|command = "/prefix/bin/hub"|
      assert message =~ "--remove-codex does not"
    end

    assert File.read!(config(ctx)) == theirs
    refute File.exists?(hooks(ctx))
    refute File.exists?(skill(ctx))

    # removal leaves it, and says so
    out = run(opts(ctx, %{codex: :remove}))
    assert out =~ "[mcp_servers.hub] there does not run a hub client"
    assert out =~ "left alone"
    assert File.read!(config(ctx)) == theirs
  end

  test "an older client's table is ours: --remove-codex takes it, then --codex writes the new one",
       ctx do
    put(config(ctx), String.replace(table(), @client, "/usr/local/bin/hub"))
    assert refused(opts(ctx, %{codex: :add})) =~ "--remove-codex does that"
    run(opts(ctx, %{codex: :remove}))
    run(opts(ctx, %{codex: :add}))
    assert File.read!(config(ctx)) == table()
  end

  test "a file it cannot read as TOML or as hooks is refused, and nothing is written", ctx do
    put(config(ctx), "a = \"open\n")
    assert refused(opts(ctx, %{codex: :add})) =~ "could not be read as TOML"
    refute File.exists?(hooks(ctx))

    put(config(ctx), "")
    put(hooks(ctx), "{not json")
    assert refused(opts(ctx, %{codex: :add})) =~ "changed nothing: #{at(ctx)}/hooks.json"
    assert File.read!(config(ctx)) == ""
  end

  test "links: through a link to the user's own file it writes the file; a dangling or foreign one is refused",
       ctx do
    dot = Path.join(ctx.tmp_dir, "dotfiles/config.toml")
    put(dot, @their_config)
    File.mkdir_p!(ctx.codex)
    File.ln_s!(dot, config(ctx))
    run(opts(ctx, %{codex: :add}))
    assert File.read_link(config(ctx)) == {:ok, dot}
    assert File.read!(dot) == @their_config <> "\n" <> table()
    run(opts(ctx, %{codex: :remove}))
    assert File.read!(dot) == @their_config

    File.rm!(config(ctx))
    File.ln_s!(Path.join(ctx.tmp_dir, "gone/config.toml"), config(ctx))

    for extra <- [%{codex: :add}, %{codex: :add, dry_run: true}, %{codex: :remove}] do
      assert refused(opts(ctx, extra)) =~ "which is not there; nothing written"
    end

    refute File.exists?(Path.join(ctx.tmp_dir, "gone"))
    refute File.exists?(hooks(ctx))

    File.rm!(config(ctx))
    File.mkdir_p!(Path.join(ctx.tmp_dir, "adir"))
    File.ln_s!(Path.join(ctx.tmp_dir, "adir"), config(ctx))
    assert refused(opts(ctx, %{codex: :add})) =~ "which is a directory, not a file"
  end

  # /etc/hosts is root's; the link is this user's (run as root, there is no other user to test)
  @foreign_hosts match?({:ok, %File.Stat{uid: 0}}, File.stat("/etc/hosts")) and
                   elem(Integer.parse(to_string(:os.cmd(~c"id -u"))), 0) != 0
  @tag skip: not @foreign_hosts && "needs /etc/hosts of root's, run as another user"
  test "a link to a file another user owns is refused", ctx do
    File.mkdir_p!(ctx.codex)
    File.ln_s!("/etc/hosts", config(ctx))

    for extra <- [%{codex: :add}, %{codex: :remove}] do
      assert refused_alike(ctx, extra) =~ "a file another user owns; nothing written"
    end

    refute File.exists?(hooks(ctx))
  end

  # root writes any folder, whatever its mode
  @tag skip: elem(Integer.parse(to_string(:os.cmd(~c"id -u"))), 0) == 0 && "run as root"
  test "a Codex home this user cannot write is refused before anything is written, dry run alike",
       ctx do
    File.mkdir_p!(ctx.codex)
    File.chmod!(ctx.codex, 0o500)
    on_exit(fn -> File.chmod(ctx.codex, 0o700) end)

    for extra <- [%{codex: :add}, %{codex: :add, hooks: :add}] do
      message = refused_alike(ctx, extra)
      assert message =~ "changed nothing: #{at(ctx)}/config.toml: you cannot write its folder"
      assert message =~ "nothing written"
    end

    # nor a fresh one under a folder this user cannot write
    File.chmod!(ctx.codex, 0o700)
    File.rm_rf!(ctx.codex)
    locked = Path.join(ctx.tmp_dir, "locked")
    File.mkdir_p!(locked)
    File.chmod!(locked, 0o500)
    on_exit(fn -> File.chmod(locked, 0o700) end)
    fresh = Path.join(locked, "codex")

    assert refused_alike(ctx, %{codex: :add, codex_home: fresh}) =~
             "you cannot write its folder #{Hub.CLI.home(locked)}"

    # and a removal that would rewrite or delete a file there
    File.chmod!(locked, 0o700)
    run(opts(ctx, %{codex: :add}))
    File.chmod!(ctx.codex, 0o500)
    assert refused_alike(ctx, %{codex: :remove}) =~ "you cannot write its folder"

    # a plain run still just says what is there
    assert run(opts(ctx, %{})) =~ "the hub MCP server is there"
  end

  @tag skip: not @foreign_hosts && "needs /etc/hosts of root's, run as another user"
  test "a file another user owns is not written: the rename would leave a copy of ours" do
    assert {:error, why} = Hub.Setup.Hooks.unwritable("/etc/hosts")

    assert why =~
             "it belongs to another user (uid #{File.stat!("/etc/hosts").uid}); nothing written"

    # /etc is not the user's to take: no sudo line to run
    refute why =~ "sudo"
    assert why =~ "Edit it by hand"
  end

  @tag skip: elem(Integer.parse(to_string(:os.cmd(~c"id -u"))), 0) == 0 && "run as root"
  test "a folder it cannot enter, and a write-permission hint for a folder you own", ctx do
    # without x nothing in it can be read: refused at the read, dry run alike
    shut = Path.join(ctx.tmp_dir, "shut")
    File.mkdir_p!(shut)
    File.chmod!(shut, 0o600)
    on_exit(fn -> File.chmod(shut, 0o700) end)

    assert refused_alike(ctx, %{codex: :add, codex_home: Path.join(shut, "codex")}) =~
             "config.toml: cannot read it (permission denied)"

    File.mkdir_p!(ctx.codex)
    File.chmod!(ctx.codex, 0o500)
    on_exit(fn -> File.chmod(ctx.codex, 0o700) end)
    why = refused_alike(ctx, %{codex: :add}) |> without_tmp_dir(ctx)
    assert why =~ "chmod u+w"
    refute why =~ "sudo"

    assert {:error, why} = Hub.Setup.Hooks.unwritable("/usr/bin/not-there-126/config.toml")
    assert why =~ "you cannot write its folder /usr/bin"
    refute why =~ "sudo"
    refute why =~ "chmod"
  end

  # a pipe would block the read, and the run with it, if anything read it
  @tag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
  test "a pipe or a device in the Codex home: a plain run says so, --codex refuses", ctx do
    File.mkdir_p!(ctx.codex)
    fifo!(config(ctx))
    out = within(fn -> run(opts(ctx, %{})) end)

    assert out =~
             "config.toml: cannot tell (it is a special file (a pipe or a socket), not a file"

    assert within(fn -> refused_alike(ctx, %{codex: :add}) end) =~
             "a special file (a pipe or a socket), not a file"

    File.rm!(config(ctx))
    File.ln_s!("/dev/null", hooks(ctx))
    assert run(opts(ctx, %{})) =~ "hooks.json: cannot tell (it is a device, not a file"
    assert refused_alike(ctx, %{codex: :add}) =~ "which is a device, not a file"
  end

  test "a read-only config.toml is refused, on a dry run too", ctx do
    put(config(ctx), @their_config, 0o444)
    on_exit(fn -> File.chmod(config(ctx), 0o644) end)

    for extra <- [%{codex: :add}, %{codex: :add, dry_run: true}] do
      assert refused(opts(ctx, extra)) =~ "it is read-only (mode 0444)"
    end

    assert File.read!(config(ctx)) == @their_config
    refute File.exists?(hooks(ctx))
  end

  test "a client path that changes with each version is refused", ctx do
    o = opts(ctx, %{codex: :add, stable?: false, client: Path.join(ctx.rel, "bin/hub")})
    assert refused(o) =~ "run hubctl hub.setup --codex from the installed hubctl"
    refute File.exists?(ctx.codex)
  end

  test "--codex leaves the Claude Code settings alone, and --hooks leaves Codex alone", ctx do
    run(opts(ctx, %{codex: :add}))
    refute File.exists?(Path.join(ctx.home, ".claude/settings.json"))
    File.rm_rf!(ctx.codex)
    run(opts(ctx, %{hooks: :add}))
    refute File.exists?(ctx.codex)
  end

  test "every refusal is the same with and without --dry-run, and changes nothing", ctx do
    put(config(ctx), "a = \"open\n")
    assert refused_alike(ctx, %{codex: :add}) =~ "config.toml: it could not be read as TOML"
    assert refused_alike(ctx, %{codex: :remove}) =~ "could not be read as TOML"

    put(config(ctx), "")
    put(hooks(ctx), "{not json")
    assert refused_alike(ctx, %{codex: :add}) =~ "changed nothing: #{at(ctx)}/hooks.json"
    assert refused_alike(ctx, %{codex: :remove}) =~ "changed nothing: #{at(ctx)}/hooks.json"

    File.rm!(hooks(ctx))
    File.rm!(config(ctx))
    File.mkdir_p!(config(ctx))
    assert refused_alike(ctx, %{codex: :add}) =~ "config.toml: it is a directory, not a file"

    File.rmdir!(config(ctx))
    File.mkdir_p!(Path.join(ctx.tmp_dir, "adir"))
    File.ln_s!(Path.join(ctx.tmp_dir, "adir"), config(ctx))
    assert refused_alike(ctx, %{codex: :remove}) =~ "which is a directory, not a file"
  end

  test "read-only: refused on --remove-codex and for hooks.json; a read-only file that needs no change is fine",
       ctx do
    run(opts(ctx, %{codex: :add}))
    File.chmod!(config(ctx), 0o444)
    File.chmod!(hooks(ctx), 0o444)

    on_exit(fn ->
      File.chmod(config(ctx), 0o644)
      File.chmod(hooks(ctx), 0o644)
    end)

    out = run(opts(ctx, %{codex: :add}))
    assert out =~ "config.toml: the hub's part is there already"
    assert out =~ "hooks.json: the hub's part is there already"

    assert refused_alike(ctx, %{codex: :remove}) =~ "config.toml: it is read-only (mode 0444)"

    File.chmod!(config(ctx), 0o644)
    assert refused_alike(ctx, %{codex: :remove}) =~ "hooks.json: it is read-only (mode 0444)"
  end

  test "hooks.json through a link to the user's own file; emptied, the link stays and the file is {}",
       ctx do
    dot = Path.join(ctx.tmp_dir, "dotfiles/hooks.json")
    put(dot, "{}\n", 0o640)
    File.mkdir_p!(ctx.codex)
    File.ln_s!(dot, hooks(ctx))

    run(opts(ctx, %{codex: :add}))
    assert File.read_link(hooks(ctx)) == {:ok, dot}

    assert commands(%{ctx | codex: Path.dirname(dot)})["SessionStart"] == [
             "/prefix/bin/hub codex-hook"
           ]

    assert mode(dot) == 0o640

    run(opts(ctx, %{codex: :remove}))
    assert File.read_link(hooks(ctx)) == {:ok, dot}
    assert File.read!(dot) == "{}\n"
    assert mode(dot) == 0o640
  end

  test "no temporary file is left next to the files it wrote", ctx do
    put(config(ctx), @their_config)
    put(hooks(ctx), @their_hooks)
    run(opts(ctx, %{codex: :add}))
    run(opts(ctx, %{codex: :remove}))
    assert File.ls!(ctx.codex) |> Enum.sort() == ["config.toml", "hooks.json"]
  end

  test "a hooks.json with other keys keeps them, and is not deleted, when the hub's hooks go",
       ctx do
    put(hooks(ctx), ~s|{"version": 1}\n|)
    run(opts(ctx, %{codex: :add}))
    run(opts(ctx, %{codex: :remove}))
    assert Jason.decode!(File.read!(hooks(ctx))) == %{"version" => 1}
  end

  test "two hooks after the hub's are named in the plural", ctx do
    run(opts(ctx, %{codex: :add}))
    data = Jason.decode!(File.read!(hooks(ctx)))
    mine = %{"type" => "command", "command" => "echo mine"}

    data =
      update_in(data, ["hooks", "UserPromptSubmit"], fn [group] ->
        [Map.update!(group, "hooks", &(&1 ++ [mine, mine]))]
      end)

    File.write!(hooks(ctx), Jason.encode!(data))
    out = run(opts(ctx, %{codex: :remove}))
    assert out =~ "2 other hooks on UserPromptSubmit came after the hub's"
    assert out =~ "review them again"
    assert commands(ctx) == %{"UserPromptSubmit" => ["echo mine", "echo mine"]}
  end

  test "--remove-codex with a table not ours and the hub's hooks: the hooks go, the table stays",
       ctx do
    run(opts(ctx, %{codex: :add}))
    theirs = "[mcp_servers.hub]\ncommand = \"/elsewhere/serve\"\n"
    File.write!(config(ctx), theirs)
    out = run(opts(ctx, %{codex: :remove}))
    assert File.read!(config(ctx)) == theirs
    refute File.exists?(hooks(ctx))
    assert out =~ "config.toml: [mcp_servers.hub] there does not run a hub client"
    assert out =~ "hooks.json: removed the hub hook from SessionStart, UserPromptSubmit"
  end

  # Both plans read an empty file. The Claude write changes the bytes the Codex destination
  # points at, so its recheck fails at the chosen step without racing a second process.
  defp stopped_after_settings(ctx, dest) do
    o = opts(ctx, %{hooks: :add, codex: :add})
    put(o.settings, "")
    File.mkdir_p!(ctx.codex)
    File.ln_s!(o.settings, dest)

    message = refused(o)
    assert message =~ "stopped: #{Hub.CLI.home(dest)}: it changed while this ran"
    assert [_ | _] = Jason.decode!(File.read!(o.settings))["hooks"]["Stop"]
    refute File.exists?(skill(ctx))
    {message, Hub.CLI.home(o.settings)}
  end

  test "stopping on Codex config names the Claude settings already changed", ctx do
    {message, settings} = stopped_after_settings(ctx, config(ctx))
    assert message =~ "(already changed: #{settings})"
    refute File.exists?(hooks(ctx))
  end

  test "stopping on Codex hooks names both the Claude settings and the Codex config", ctx do
    {message, settings} = stopped_after_settings(ctx, hooks(ctx))
    assert message =~ "(already changed: #{settings} and #{at(ctx)}/config.toml)"
    assert File.read!(config(ctx)) == table()
  end

  test "stopping on Codex hooks does not name Claude settings it left alone", ctx do
    o = opts(ctx, %{hooks: :add})
    run(o)
    settings = File.read!(o.settings)
    File.mkdir_p!(ctx.codex)
    File.ln_s!(config(ctx), hooks(ctx))

    for flags <- [%{codex: :add}, %{codex: :add, hooks: :add}] do
      put(config(ctx), "")
      message = refused(opts(ctx, flags))
      assert message =~ "stopped: #{at(ctx)}/hooks.json: it changed while this ran"
      assert message =~ "(already changed: #{at(ctx)}/config.toml)"
      refute message =~ Hub.CLI.home(o.settings)
      assert File.read!(o.settings) == settings
      assert File.read!(config(ctx)) == table()
    end
  end

  describe "a plain run's status line" do
    test "a table not ours, and only one of the two hooks", ctx do
      put(config(ctx), "[mcp_servers.hub]\ncommand = \"/x\"\n")

      put(
        hooks(ctx),
        ~s|{"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "/prefix/bin/hub codex-hook"}]}]}}|
      )

      out = run(opts(ctx, %{}))
      assert out =~ "config.toml: an mcp_servers.hub that is not what --codex writes"
      assert out =~ "hooks.json: the hub hooks are there (SessionStart)."
      assert out =~ "--codex would refuse: mcp_servers.hub is already defined differently."
      assert out =~ "Removal flag: --remove-codex."
      refute out =~ "--codex adds what is missing"
    end

    test "files it cannot read: it says so, and the rest of the setup still runs", ctx do
      put(config(ctx), "a = [1\n")
      put(hooks(ctx), "{not json")
      out = run(opts(ctx, %{}))
      assert out =~ "config.toml: cannot tell (it could not be read as TOML"
      assert out =~ "hooks.json: cannot tell ("
      assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    end

    test "a dangling link", ctx do
      File.mkdir_p!(ctx.codex)
      File.ln_s!(Path.join(ctx.tmp_dir, "gone"), config(ctx))
      out = run(opts(ctx, %{}))
      assert out =~ "config.toml: no hub MCP server"
    end
  end

  test "Codex's home is CODEX_HOME when set, else ~/.codex" do
    assert Hub.Setup.Codex.home("/h", nil) == "/h/.codex"
    assert Hub.Setup.Codex.home("/h", "") == "/h/.codex"
    assert Hub.Setup.Codex.home("/h", "/elsewhere/codex") == "/elsewhere/codex"
  end

  test "--no-codex and --no-remove-codex ask for neither" do
    choice = &Mix.Tasks.Hub.Setup.codex_choice/1
    assert choice.(codex: true) == :add
    assert choice.(remove_codex: true) == :remove
    assert choice.(codex: false) == nil
    assert choice.([]) == nil
  end

  # The flag check alone (`flags!/1`): it never runs the setup, so if it ever let one of these
  # through, nothing would touch the real home.
  test "the task refuses flags that do not go together with --remove-codex, before it looks at anything" do
    for argv <- [
          ["--remove-codex", "--codex"],
          ["--remove-codex", "--hooks"],
          ["--remove-codex", "--force"],
          ["--remove", "--codex"],
          ["--remove-hooks", "--codex"]
        ] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "--remove-codex [--dry-run]", inspect(argv)
    end

    # another taking-out option: refused by name, one run each (hub_setup_test has the text)
    for argv <- [["--remove-codex", "--remove-hooks"], ["--remove-codex", "--remove"]] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "takes one --remove option a run", inspect(argv)
    end

    assert Mix.Tasks.Hub.Setup.flags!(["--remove-codex", "--dry-run"]) ==
             [remove_codex: true, dry_run: true]

    assert Mix.Tasks.Hub.Setup.flags!(["--codex", "--hooks"]) == [codex: true, hooks: true]
  end

  test "no test runs the hub.setup task itself: it would work on the real home" do
    paths = Path.wildcard("test/**/*.exs")
    assert length(paths) > 10

    for path <- paths do
      refute File.read!(path) =~ "Mix.Tasks.Hub.Setup." <> "run(", path
      refute File.read!(path) =~ ~s|Mix.Task.run("hub.| <> ~s|setup"|, path
    end
  end
end
