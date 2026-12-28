defmodule Hub.SetupTest do
  # Every case runs on a throwaway home and fake release/checkout roots under tmp_dir.
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    home = Path.join(tmp, "home")
    File.mkdir_p!(home)
    %{home: home, rel: release(Path.join(tmp, "Cellar/agent-hub/2/libexec"), "v2")}
  end

  defp release(root, tag) do
    for {path, body} <- [
          {"bin/hubd", ""},
          {"bin/hub", ""},
          {"releases/start_erl.data", "17 #{tag}"},
          {"skills/hub/SKILL.md", "skill #{tag}"},
          {"opencode/hub-inbox.ts", "OpenCode #{tag}\n"},
          {"amp/hub-inbox.ts", "plugin #{tag}\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    root
  end

  defp opts(ctx, extra \\ %{}) do
    Map.merge(
      %{
        home: ctx.home,
        kind: :release,
        root: ctx.rel,
        link_root: ctx.rel,
        stable?: true,
        client: "/prefix/bin/hub",
        mode: :link,
        force: false,
        dry_run: false,
        command: "hubctl hub.setup",
        data_dir: Path.join(ctx.tmp_dir, "data"),
        # never the real file, whatever CLAUDE_CONFIG_DIR says
        settings: Path.join(ctx.home, ".claude/settings.json"),
        # never the real Codex home, whatever CODEX_HOME says
        codex_home: Path.join(ctx.home, ".codex"),
        # Claude Code found, whatever this machine has
        claude_code: "~/.claude",
        # Amp found, whatever this machine has
        amp: "~/.config/amp",
        # never the real claude, never the real ~/.claude.json
        claude: nil,
        # Claude Code's version as `claude --version` would give it: never read here
        claude_version: "2.1.400 (Claude Code)",
        claude_json: Path.join(ctx.home, ".claude.json"),
        # never the real Amp settings, whatever AMP_SETTINGS_FILE says
        amp_settings: Path.join(ctx.home, ".config/amp/settings.json")
      },
      extra
    )
  end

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

  defp run(o), do: capture_io(fn -> Hub.Setup.run(o) end)

  defp refused(o),
    do: capture_io(fn -> assert_raise Mix.Error, fn -> Hub.Setup.run(o) end end)

  defp skill(ctx), do: Path.join(ctx.home, ".claude/skills/hub")
  defp plugin(ctx), do: Path.join(ctx.home, ".config/amp/plugins/hub-inbox.ts")

  describe "OpenCode" do
    alias Hub.Setup.OpenCode
    alias Mix.Tasks.Hub.Setup, as: TaskSetup

    setup ctx do
      config = OpenCode.config_dir(ctx.home, Path.join(ctx.tmp_dir, "xdg"))

      %{
        config: config,
        json: Path.join(config, "opencode.json"),
        inbox: Path.join(config, "plugins/hub-inbox.ts"),
        native_skill: Path.join(config, "skills/hub"),
        install: opts(ctx, %{opencode_config: config, opencode: :add}),
        remove: opts(ctx, %{opencode_config: config, opencode: :remove})
      }
    end

    test "the task scopes the tiers and keeps removal separate", ctx do
      assert OpenCode.config_dir(ctx.home, nil) == Path.join(ctx.home, ".config/opencode")
      assert ctx.config == Path.join(ctx.tmp_dir, "xdg/opencode")

      for {args, choice} <- [
            {[], nil},
            {["--allow-tools"], :reply},
            {["--allow-tools=all"], :all},
            {["--allow-tools=read"], :read},
            {["--no-allow-tools"], :off}
          ] do
        flags = TaskSetup.context_flags(TaskSetup.flags!(["--opencode" | args]))
        assert flags[:opencode] == :add
        assert flags[:opencode_allow] == choice
        refute flags[:claude_allow] || flags[:codex_allow] || flags[:antigravity_allow]
      end

      flags = TaskSetup.context_flags(TaskSetup.flags!(~w(--remove-opencode --dry-run)))
      assert flags[:opencode] == :remove and flags[:dry_run]

      for args <- [
            ~w(--opencode --remove),
            ~w(--remove-opencode --hooks),
            ~w(--remove-opencode --remove-codex),
            ~w(--remove-opencode --no-rearm),
            ~w(--opencode --antigravity --allow-tools)
          ] do
        assert_raise Mix.Error, fn -> TaskSetup.flags!(args) end
      end
    end

    test "only on request, one local server with no permissions, two links, isolated removal",
         ctx do
      assert run(Map.put(ctx.install, :dry_run, true)) =~ "would add mcp.hub"
      refute File.exists?(ctx.install.data_dir)
      run(%{ctx.install | opencode: nil})
      refute File.exists?(ctx.config)
      run(ctx.install)

      assert Jason.decode!(File.read!(ctx.json)) == %{
               "mcp" => %{
                 "hub" => %{
                   "type" => "local",
                   "command" => [ctx.install.client, "mcp", "--harness", "opencode"],
                   "enabled" => true,
                   "timeout" => 630_000
                 }
               }
             }

      assert File.read_link!(ctx.inbox) == Path.join(ctx.rel, "opencode/hub-inbox.ts")
      assert File.read_link!(ctx.native_skill) == Path.join(ctx.rel, "skills/hub")
      assert run(ctx.install) =~ "mcp.hub already there"
      assert Path.wildcard(ctx.json <> "*.bak") == []
      assert run(%{ctx.remove | dry_run: true}) =~ "would remove mcp.hub"
      assert File.exists?(ctx.inbox)
      run(ctx.remove)
      run(ctx.remove)
      assert Jason.decode!(File.read!(ctx.json)) == %{}
      assert File.lstat(ctx.inbox) == {:error, :enoent}
      assert File.lstat(ctx.native_skill) == {:error, :enoent}
      assert File.exists?(skill(ctx)) and File.exists?(plugin(ctx))
    end

    test "--remove keeps OpenCode's session plugin, skill, server and recorded permissions",
         ctx do
      run(Map.put(ctx.install, :opencode_allow, :reply))
      plain = %{ctx.install | mode: :remove, opencode: nil}
      config = File.read!(ctx.json)
      record = Hub.Setup.record(plain.data_dir)
      assert "hub_answer" in record["opencode_allow"]["wrote"]

      for dry_run <- [true, false] do
        out = run(%{plain | dry_run: dry_run})
        assert out =~ "hubctl hub.setup --remove-opencode"
        refute out =~ "hubctl hub.setup --remove-antigravity"
        refute out =~ Hub.CLI.home(ctx.inbox)
        assert File.read_link!(ctx.inbox) == Path.join(ctx.rel, "opencode/hub-inbox.ts")
        assert File.read_link!(ctx.native_skill) == Path.join(ctx.rel, "skills/hub")
        assert File.read!(ctx.json) == config
        assert File.exists?(skill(ctx)) == dry_run
        assert File.exists?(plugin(ctx)) == dry_run
        if dry_run, do: assert(Hub.Setup.record(plain.data_dir) == record)
      end

      assert Hub.Setup.record(plain.data_dir)["opencode_allow"] == record["opencode_allow"]
      run(ctx.remove)
      assert Jason.decode!(File.read!(ctx.json)) == %{}
      refute File.exists?(ctx.inbox)
      refute File.exists?(ctx.native_skill)
      refute run(plain) =~ "hubctl hub.setup --remove-opencode"
    end

    test "--remove reports partial installs but not unrelated config folders", ctx do
      plain = %{ctx.install | mode: :remove, opencode: nil}
      File.mkdir_p!(ctx.config)
      File.mkdir_p!(Hub.Setup.Antigravity.config_dir(ctx.home))
      out = run(plain)
      refute out =~ "hubctl hub.setup --remove-opencode"
      refute out =~ "hubctl hub.setup --remove-antigravity"

      run(ctx.install)
      File.rm!(ctx.inbox)
      File.rm!(ctx.native_skill)
      assert run(plain) =~ "hubctl hub.setup --remove-opencode"
      run(ctx.remove)
      assert Jason.decode!(File.read!(ctx.json)) == %{}

      run(ctx.install)
      File.rm!(ctx.json)
      assert run(plain) =~ "hubctl hub.setup --remove-opencode"
      assert File.exists?(ctx.inbox)
    end

    test "a checkout plugin stays a symlink even with --copy", ctx do
      root = Path.join(ctx.tmp_dir, "checkout")

      for file <- [
            "rel/overlays/bin/hubctl",
            "rel/overlays/skills/hub/SKILL.md",
            "priv/opencode/hub-inbox.ts"
          ] do
        path = Path.join(root, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, file)
      end

      o = %{ctx.install | kind: :checkout, root: root, link_root: root, mode: :copy}
      run(o)
      assert File.read_link!(ctx.inbox) == Path.join(root, "priv/opencode/hub-inbox.ts")
      assert File.regular?(Path.join(ctx.native_skill, "SKILL.md"))
    end

    test "JSONC comments, escaped strings, unrelated keys and trailing commas survive both edits",
         ctx do
      path = ctx.json <> "c"

      original = ~S"""
      {
        // héllo
        "mcp": {"mine": {"url": "https://example.org/\"/*,}//",}, /* only mine */},
        "permission": {"bash": "ask", "hub_inbox": "deny", "hub_status": "allow",},
        "plugin": ["my-plugin",],
      }
      """

      File.mkdir_p!(ctx.config)
      File.write!(path, original)
      install = Map.put(ctx.install, :opencode_allow, :reply)
      preview = run(%{install | dry_run: true})
      assert preview =~ "would back up"
      assert preview =~ "hub_answer"
      refute preview =~ "hub_ask"
      assert File.ls!(ctx.config) == ["opencode.jsonc"]
      run(install)
      refute File.exists?(ctx.json)
      assert {:ok, ^path, text, config, :same} = OpenCode.status(install)
      assert text =~ "// héllo"
      assert text =~ "/* only mine */"
      assert config["permission"]["hub_inbox"] == "deny"
      assert config["permission"]["hub_answer"] == "allow"
      run(install)
      assert [backup] = Path.wildcard(path <> "*.bak")
      assert File.read!(backup) == original
      assert Bitwise.band(File.stat!(backup).mode, 0o777) == 0o600
      run(ctx.remove)
      assert File.read!(path) == original
    end

    test "a comment stays with the line it ends, and both edits give the file back", ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)

      for original <- [
            # no comma after the last server, then one with a comma, in the file's own layout
            """
            {
              "mcp": {
                // servers
                "mine": {"type": "remote", "url": "https://example.org"} // my server
              }
            }
            """,
            """
            {
              "mcp": {
                "mine": {"type": "remote", "url": "https://example.org"},  /* a */ // my, server
              }, // that is all
            }
            """,
            # nothing under mcp yet
            """
            {
              "theme": "x" // dark
            }
            """
          ] do
        File.write!(path, original)
        run(ctx.install)
        text = File.read!(path)

        for comment <- ["// my server", "// my, server", "// dark"], original =~ comment do
          assert [line] = text |> String.split("\n") |> Enum.filter(&(&1 =~ comment))
          refute line =~ ctx.install.client
        end

        run(ctx.remove)
        assert File.read!(path) == original
      end
    end

    test "an add after a comma between two comments: taken, and both comments stay", ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)
      mine = ~s("mine": {"type": "remote", "url": "https://example.org"})
      File.write!(path, ~s({\n  "mcp": {\n    #{mine} /* a */, /* b */\n  }\n}\n))

      assert run(ctx.install) =~ "mcp.hub"
      text = File.read!(path)
      assert text =~ ctx.install.client
      assert text =~ "/* a */"
      assert text =~ "/* b */"

      assert run(ctx.remove) =~ "removed mcp.hub"
      text = File.read!(path)
      refute text =~ ctx.install.client
      assert text =~ mine
      assert text =~ "/* a */"
      assert text =~ "/* b */"
    end

    test "a removal keeps comments whole, each on a line of its own, and leaves no stray comma",
         ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)
      File.write!(path, earlier_entry(ctx))
      run(ctx.remove)

      # the comment inside the hub's entry, in the place of the entry
      assert File.read!(path) == """
             {
               // servers
               "mcp": {
                 // ours
                 "mine": {"type": "remote", "url": "https://example.org"},
               },
             }
             """

      hub =
        ~s("hub": {"type": "local", "command": ["#{ctx.install.client}", "mcp", "--harness", "opencode"], ) <>
          ~s("enabled": true, "timeout": 630000})

      for {before, then} <- [
            # last, with the closing brace on its line and a comment above it
            {~s({\n  "mcp": {\n    "a": {}, // one, two\n    #{hub}}\n}\n),
             ~s({\n  "mcp": {\n    "a": {} // one, two\n  }\n}\n)},
            # a comment of its own at its end
            {~s({\n  "mcp": {\n    "a": {},\n    #{hub} // hub's\n  }\n}\n),
             ~s({\n  "mcp": {\n    "a": {} // hub's\n  }\n}\n)},
            # alone
            {~s({\n  "mcp": {\n    // none yet\n    #{hub}\n  },\n  "theme": "x"\n}\n),
             ~s({\n  // none yet\n  "theme": "x"\n}\n)},
            {~s({"mcp": {/* a */ #{hub}}}\n), ~s({ /* a */ }\n)}
          ] do
        File.write!(path, before)
        assert run(ctx.remove) =~ "removed mcp.hub"
        assert File.read!(path) == then
      end
    end

    test "a restart is asked for only by a run that changed something for OpenCode", ctx do
      restart = "Restart OpenCode"
      refute run(%{ctx.install | dry_run: true}) =~ restart
      assert run(ctx.install) =~ restart
      refute run(ctx.install) =~ restart

      # a link alone
      File.rm!(ctx.inbox)
      assert run(ctx.install) =~ restart

      assert run(ctx.remove) =~ restart
      out = run(ctx.remove)
      assert out =~ "no mcp.hub to remove"
      refute out =~ restart
    end

    # an entry as a setup before the timeout wrote it, with a person's comments around it
    defp earlier_entry(ctx, timeout \\ "") do
      """
      {
        // servers
        "mcp": {
          "hub": {
            "type": "local", // ours
            "command": ["#{ctx.install.client}", "mcp", "--harness", "opencode"],
            "enabled": true#{timeout},
          },
          "mine": {"type": "remote", "url": "https://example.org"},
        },
      }
      """
    end

    test "an earlier setup's server gets the timeout, and nothing else in the file changes",
         ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)
      File.write!(path, earlier_entry(ctx))
      assert {:ok, _, _, _, :no_timeout} = OpenCode.status(ctx.install)

      out = run(%{ctx.install | dry_run: true})
      assert out =~ "would add to mcp.hub (from an earlier setup) the tool timeout"
      assert out =~ ~s("timeout": 630000)
      assert out =~ "would back up"
      assert File.read!(path) == earlier_entry(ctx)

      out = run(ctx.install)
      assert out =~ "opencode.jsonc: added to mcp.hub (from an earlier setup)"
      assert File.read!(path) == earlier_entry(ctx, ~s(,\n      "timeout": 630000))
      assert [backup] = Path.wildcard(path <> "*.bak")
      assert File.read!(backup) == earlier_entry(ctx)

      assert run(ctx.install) =~ "mcp.hub already there"
      assert [^backup] = Path.wildcard(path <> "*.bak")
    end

    test "an earlier setup's server is still ours: named by --remove, taken out by --remove-opencode",
         ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)
      File.write!(path, earlier_entry(ctx))
      plain = %{ctx.install | mode: :remove, opencode: nil}
      assert run(plain) =~ "hubctl hub.setup --remove-opencode"
      assert File.read!(path) == earlier_entry(ctx)

      assert run(ctx.remove) =~ "removed mcp.hub"
      refute File.read!(path) =~ ctx.install.client
      assert File.read!(path) =~ "https://example.org"
    end

    test "only explicit removal accepts another install's exact hub server", ctx do
      File.mkdir_p!(ctx.config)
      path = ctx.json <> "c"
      moved = String.replace(earlier_entry(ctx), ctx.install.client, "/old/bin/hub")

      for other <- [
            String.replace(moved, "/old/bin/hub", "/old/bin/not-hub"),
            String.replace(moved, ~s("enabled": true), ~s("enabled": true, "env": {}))
          ] do
        File.write!(path, other)
        refused(ctx.remove)
        assert File.read!(path) == other
      end

      for timeout <- ["", ~s(, "timeout": 630000), ~s(, "timeout": "30s")] do
        text = String.replace(earlier_entry(ctx, timeout), ctx.install.client, "/old/bin/hub")
        File.write!(path, text)

        capture_io(fn ->
          assert_raise Mix.Error, ~r/--remove-opencode/, fn -> Hub.Setup.run(ctx.install) end
        end)

        assert run(%{ctx.remove | dry_run: true}) =~ "would remove mcp.hub"
        assert File.read!(path) == text
        assert run(ctx.remove) =~ "removed mcp.hub"
        assert File.read!(path) =~ "https://example.org"
        refute File.read!(path) =~ "/old/bin/hub"
      end

      assert run(ctx.install) =~ "added mcp.hub"
    end

    test "a whole number of the user's stays; any other timeout is refused by name", ctx do
      path = ctx.json <> "c"
      File.mkdir_p!(ctx.config)

      mine = earlier_entry(ctx, ~s(, "timeout": 90000))
      File.write!(path, mine)
      assert run(ctx.install) =~ "mcp.hub already there"
      assert File.read!(path) == mine
      assert run(ctx.remove) =~ "removed mcp.hub"

      for bad <- [~s({"execution": 630000}), ~s("630000"), "0", "null"] do
        text = earlier_entry(ctx, ~s(, "timeout": #{bad}))
        File.write!(path, text)

        capture_io(fn ->
          assert_raise Mix.Error,
                       ~r/the timeout of mcp\.hub is not a whole number above 0; write it as "timeout": 630000/,
                       fn -> Hub.Setup.run(ctx.install) end
        end)

        assert File.read!(path) == text
      end

      # another server under that name is not ours to correct, whatever its timeout
      text = String.replace(earlier_entry(ctx, ~s(, "timeout": 0)), ~s("mcp",), ~s("mcp", "-x",))
      File.write!(path, text)

      capture_io(fn ->
        assert_raise Mix.Error, ~r/mcp\.hub is different; edit it by hand/, fn ->
          Hub.Setup.run(ctx.install)
        end
      end)

      assert File.read!(path) == text
    end

    test "the refresh at a hub start mends the plugin link and leaves an earlier setup's server alone",
         ctx do
      run(ctx.install)
      File.rm!(ctx.json)
      path = ctx.json <> "c"
      File.write!(path, earlier_entry(ctx))
      linked = File.read_link!(ctx.inbox)
      File.rm!(ctx.inbox)
      File.ln_s!(String.replace(linked, "agent-hub/2/", "agent-hub/1/"), ctx.inbox)

      refresh_with(ctx, %{opencode_config: ctx.config})
      assert File.read_link!(ctx.inbox) == linked
      assert File.read!(path) == earlier_entry(ctx)
      assert Path.wildcard(path <> "*.bak") == []
    end

    test "Hub-specific ask patterns survive --allow-tools and the report names them", ctx do
      File.mkdir_p!(ctx.config)
      install = Map.put(ctx.install, :opencode_allow, :all)
      run(ctx.install)
      initial = Jason.decode!(File.read!(ctx.json))
      original = Jason.encode!(Map.put(initial, "permission", %{"hub_*" => "ask"}))
      File.write!(ctx.json, original)

      dry = run(%{install | dry_run: true})
      actual = run(install)
      assert File.read!(ctx.json) == original

      for out <- [dry, actual] do
        assert out =~ ~s("hub_*": "ask")
        assert out =~ "could allow matching tools without asking"
      end

      File.write!(ctx.json, Jason.encode!(Map.put(initial, "permission", %{"hub_a*" => "ask"})))
      run(install)
      permissions = Jason.decode!(File.read!(ctx.json))["permission"]
      refute permissions["hub_answer"] || permissions["hub_ask"]
      assert permissions["hub_status"] == "allow"
    end

    test "exact tier exceptions only; never override wildcard denials, legacy false, or exact ask",
         ctx do
      initial = %{
        "permission" => %{
          "*" => "ask",
          "hub_a*" => "deny",
          "hub_inbo?" => "deny",
          "hub_hold" => "ask",
          "hub_note" => "allow"
        },
        "tools" => %{"hub_post" => false}
      }

      File.mkdir_p!(ctx.config)
      File.write!(ctx.json, Jason.encode!(initial))
      run(Map.put(ctx.install, :opencode_allow, :all))
      read = fn -> Jason.decode!(File.read!(ctx.json))["permission"] end

      assert read.() ==
               Map.merge(
                 initial["permission"],
                 Map.new(
                   ~w(hub_whoami hub_status hub_channel hub_progress hub_tell hub_cancel),
                   &{&1, "allow"}
                 )
               )

      run(Map.put(ctx.install, :opencode_allow, :read))
      refute read.()["hub_cancel"] || read.()["hub_progress"]
      run(Map.put(ctx.install, :opencode_allow, :off))
      assert read.() == initial["permission"]
      run(ctx.remove)
      assert Jason.decode!(File.read!(ctx.json)) == initial
    end

    test "a changed permission and replacement plugin stay on removal", ctx do
      run(Map.put(ctx.install, :opencode_allow, :reply))
      changed = put_in(Jason.decode!(File.read!(ctx.json)), ["permission", "hub_answer"], "deny")
      File.write!(ctx.json, Jason.encode!(changed))
      File.rm!(ctx.inbox)
      File.write!(ctx.inbox, "mine")
      run(ctx.remove)
      assert Jason.decode!(File.read!(ctx.json)) == %{"permission" => %{"hub_answer" => "deny"}}
      assert File.read!(ctx.inbox) == "mine"
      refute Hub.Setup.record(ctx.install.data_dir)["opencode_allow"]
    end

    test "ambiguous or invalid files, different server and foreign plugin refuse before any write",
         ctx do
      File.mkdir_p!(ctx.config)
      url = "https://foreign.invalid/mcp"

      for original <- [
            "{",
            ~s({"mcp":false}),
            ~s({"mcp":{},"mcp":{}}),
            ~s({"mcp":{"hub":{"type":"remote","url":"#{url}"}}})
          ] do
        File.write!(ctx.json, original)

        for o <- [
              ctx.install,
              ctx.remove,
              %{ctx.install | dry_run: true},
              %{ctx.install | force: true}
            ] do
          refute refused(o) =~ url
        end

        assert File.read!(ctx.json) == original
      end

      File.write!(ctx.json, "{}")
      File.write!(ctx.json <> "c", "{}")
      refused(ctx.install)
      File.rm!(ctx.json <> "c")
      File.mkdir_p!(Path.dirname(ctx.inbox))
      File.write!(ctx.inbox, "mine")
      refused(ctx.install)
      assert File.read!(ctx.json) == "{}"
      assert Path.wildcard(ctx.json <> "*.bak") == []
      assert File.read!(ctx.inbox) == "mine"

      refute File.exists?(ctx.native_skill) || File.exists?(plugin(ctx)) ||
               File.exists?(ctx.install.data_dir)
    end
  end

  test "a skills folder that is a file is refused, on a dry run too: not read as nothing there",
       ctx do
    File.mkdir_p!(Path.join(ctx.home, ".claude"))
    File.write!(Path.join(ctx.home, ".claude/skills"), "mine")

    for flags <- [%{}, %{dry_run: true}] do
      e =
        assert_raise Mix.Error, fn ->
          capture_io(fn -> Hub.Setup.run(opts(ctx, flags)) end)
        end

      assert e.message =~ "skills/hub cannot be checked (not a directory); nothing changed there"
      refute e.message =~ "--force"
    end

    assert File.read!(Path.join(ctx.home, ".claude/skills")) == "mine"
    refute File.exists?(plugin(ctx))
  end

  @tag skip: match?({"0\n", 0}, System.cmd("id", ["-u"])) && "root can write the folder"
  test "a step that fails stops the run, after saying only what was done", ctx do
    skills = Path.join(ctx.home, ".claude/skills")
    File.mkdir_p!(skills)
    File.chmod!(skills, 0o500)
    on_exit(fn -> File.chmod(skills, 0o700) end)

    out =
      capture_io(fn ->
        e = assert_raise Mix.Error, fn -> Hub.Setup.run(opts(ctx)) end
        send(self(), {:message, e.message})
      end)

    assert_received {:message, message}
    assert message =~ "stopped: skill: "
    refute out =~ "skills/hub -> "
    refute File.exists?(skill(ctx))
  end

  test "links both, making the parents; a second run leaves them and says so", ctx do
    out = run(opts(ctx))
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.read_link(plugin(ctx)) == {:ok, Path.join(ctx.rel, "amp/hub-inbox.ts")}
    assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "skill v2"
    assert out =~ "(linked)"
    assert out =~ "claude mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
    assert out =~ "amp mcp add hub -- /prefix/bin/hub mcp --harness amp"
    assert out =~ "not run by this command"
    refute out =~ "again after an upgrade"

    assert out =~ "to pick these up."

    again = run(opts(ctx))
    assert again =~ "(already there)"
    refute again =~ "(linked)"
    # nothing changed: nothing to restart for
    refute again =~ "pick these up"
  end

  describe "Claude Code's MCP server with --hooks: claude mcp add, run by setup" do
    # a stand-in for claude: it writes its arguments to a log beside it and exits with `code`
    # (the log path comes from $0: the test's folder name has a quote in it)
    defp stub(ctx, code \\ 0, out \\ "") do
      bin = Path.join(ctx.tmp_dir, "stub")
      File.mkdir_p!(bin)
      path = Path.join(bin, "claude")
      log = Path.join(bin, "claude.log")

      File.write!(path, """
      #!/bin/sh
      printf '%s\\n' "$*" >> "$(dirname "$0")/claude.log"
      printf '%s' '#{out}'
      exit #{code}
      """)

      File.chmod!(path, 0o755)
      {path, log}
    end

    defp claude_json(ctx), do: Path.join(ctx.home, ".claude.json")

    defp put_claude_json(ctx, hub) do
      File.write!(claude_json(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => hub}}))
    end

    @add "mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
    @line "claude " <> @add

    test "no hub server: the dry run says what it would run and runs nothing; the run runs it",
         ctx do
      {claude, log} = stub(ctx)

      out = run(opts(ctx, %{hooks: :add, claude: claude, dry_run: true}))
      assert out =~ "mcp:    #{Hub.CLI.home(claude_json(ctx))}: would run #{@line} (claude at "
      refute File.exists?(log)
      refute out =~ "  claude mcp add"

      out = run(opts(ctx, %{hooks: :add, claude: claude}))
      assert File.read!(log) == @add <> "\n"
      assert out =~ "the hub's MCP server added for every Claude Code session (ran #{@line})"
      # the step is done: not repeated as one for the user
      refute out =~ "  claude mcp add"
      assert out =~ "  amp mcp add hub"
    end

    test "the same server there: nothing run; another hub there: left alone and named", ctx do
      {claude, log} = stub(ctx)

      put_claude_json(ctx, %{
        "type" => "stdio",
        "command" => "/prefix/bin/hub",
        "args" => ["mcp", "--harness", "claude"],
        "env" => %{}
      })

      out = run(opts(ctx, %{hooks: :add, claude: claude}))
      assert out =~ ".claude.json: the hub's MCP server is there already"
      refute File.exists?(log)

      other = Path.join(ctx.home, "other hub")

      put_claude_json(ctx, %{
        "command" => other,
        "args" => ["mcp", "--harness", "claude", "--token", "s3cret"]
      })

      original = File.read!(claude_json(ctx))
      out = run(opts(ctx, %{hooks: :add, claude: claude}))

      assert out =~
               "an MCP server named hub is there already and runs #{other} (file missing): left " <>
                 "alone. To use this one: claude mcp remove --scope user hub, then run this again."

      refute out =~ "s3cret"
      File.touch!(other)
      preview = opts(ctx, %{hooks: :add, claude: claude, dry_run: true})
      assert run(preview) =~ "runs #{other} (path exists): left alone"
      File.rm!(other)
      File.ln_s!(other, other)
      assert run(preview) =~ "runs #{other} (could not be checked): left alone"
      assert File.read!(claude_json(ctx)) == original

      # Don't resolve PATH or variables as this process, or check a sanitized display path.
      for {command, shown} <- [
            {"hub", "hub"},
            {"/opt/${BIN}/hub", "/opt/${BIN}/hub"},
            {"/x/\e[2J\nhub", "/x/?[2J?hub"},
            {"/café/λ\u2060x\u0085y\u2028z", "/café/λ?x?y?z"}
          ] do
        put_claude_json(ctx, %{"command" => command})
        assert run(preview) =~ "runs #{shown}: left alone"
      end

      refute File.exists?(log)
      # the hooks are added all the same
      assert File.read!(Path.join(ctx.home, ".claude/settings.json")) =~ "wait-hook"
    end

    test "no claude on PATH, a file it cannot read, a failing claude: the line to run by hand",
         ctx do
      out = run(opts(ctx, %{hooks: :add}))

      assert out =~
               "mcp:    claude is not on PATH: nothing run. Run the claude line below yourself."

      assert out =~ "\n  #{@line}"

      {claude, log} = stub(ctx)
      File.write!(claude_json(ctx), "not json")
      out = run(opts(ctx, %{hooks: :add, claude: claude}))
      assert out =~ ".claude.json: it is not the JSON Claude Code writes: nothing run."
      refute File.exists?(log)

      File.rm!(claude_json(ctx))
      {claude, _log} = stub(ctx, 3, "échec\u2060ici" <> <<255>> <> "\nsecond line")
      out = run(opts(ctx, %{hooks: :add, claude: claude}))

      assert out =~
               "mcp:    #{@line} failed (exit 3): échec?ici?. Run the claude line below yourself."

      refute out =~ "second line"
      assert out =~ "\n  #{@line}"

      # a claude gone since it was found: said, not a crash
      gone = Path.join(ctx.tmp_dir, "gone/claude")
      out = run(opts(ctx, %{hooks: :add, claude: gone}))
      # (the long tmp path is cut at 200 characters, so only its start is asserted)
      assert out =~ "mcp:    #{@line} failed (exit 127): cannot run #{String.slice(gone, 0, 40)}"
      assert out =~ "Run the claude line below yourself."
      assert out =~ "\n  #{@line}"
    end

    test "--remove-hooks takes the hooks only: the MCP server stays, with the line that removes it",
         ctx do
      {claude, log} = stub(ctx)
      settings = Path.join(ctx.home, ".claude/settings.json")

      put_claude_json(ctx, %{
        "type" => "stdio",
        "command" => "/prefix/bin/hub",
        "args" => ["mcp", "--harness", "claude"],
        "env" => %{}
      })

      run(opts(ctx, %{hooks: :add, claude: claude}))
      assert File.read!(settings) =~ "wait-hook"
      json = File.read!(claude_json(ctx))

      for dry_run <- [true, false] do
        out = run(opts(ctx, %{hooks: :remove, claude: claude, dry_run: dry_run}))

        assert out =~
                 ".claude.json: Claude Code's hub MCP server stays (--remove-hooks takes the " <>
                   "hooks only). To remove it too: claude mcp remove --scope user hub"
      end

      refute File.read!(settings) =~ "wait-hook"
      # claude was never run, and its file is as it was
      refute File.exists?(log)
      assert File.read!(claude_json(ctx)) == json

      # no hub server there: nothing said about one
      File.rm!(claude_json(ctx))
      refute run(opts(ctx, %{hooks: :remove, claude: claude})) =~ "mcp:"
    end

    test "Claude Code's file: ~/.claude.json, or in CLAUDE_CONFIG_DIR" do
      assert Hub.Setup.Claude.config_path("/h", nil) == "/h/.claude.json"
      assert Hub.Setup.Claude.config_path("/h", "") == "/h/.claude.json"
      assert Hub.Setup.Claude.config_path("/h", "/c") == "/c/.claude.json"
    end
  end

  describe "the closing lines name only the registrations still to do" do
    defp put_amp_hub(ctx, hub) do
      path = Path.join(ctx.home, ".config/amp/settings.json")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"amp.mcpServers" => %{"hub" => hub}, "amp.other" => 1}))
    end

    defp put_claude_hub(ctx, hub) do
      File.write!(
        Path.join(ctx.home, ".claude.json"),
        Jason.encode!(%{"mcpServers" => %{"hub" => hub}})
      )
    end

    test "both registered with this install's client: no Next block, no add line", ctx do
      put_claude_hub(ctx, %{
        "type" => "stdio",
        "command" => "/prefix/bin/hub",
        "args" => ["mcp", "--harness", "claude"],
        "env" => %{}
      })

      put_amp_hub(ctx, %{"command" => "/prefix/bin/hub", "args" => ["mcp", "--harness", "amp"]})
      out = run(opts(ctx))
      refute out =~ "Next, not run by this command"
      refute out =~ "mcp add"
    end

    test "only the one still missing is printed", ctx do
      put_amp_hub(ctx, %{"command" => "/prefix/bin/hub", "args" => ["mcp", "--harness", "amp"]})
      out = run(opts(ctx))
      assert out =~ "Next, not run by this command"
      assert out =~ "  claude mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
      refute out =~ "amp mcp add"
    end

    test "another install's client: named, with the line that takes it out first", ctx do
      put_amp_hub(ctx, %{
        "command" => "/old/prefix/bin/hub",
        "args" => ["mcp", "--harness", "amp"],
        "env" => %{"TOKEN" => "secret-value"}
      })

      put_claude_hub(ctx, %{"command" => "/other/tool\e[2J", "args" => ["x"]})
      out = run(opts(ctx))

      assert out =~
               "(Amp's hub MCP server runs /old/prefix/bin/hub, another install's client: " <>
                 "to use this one, run amp mcp remove hub first)\n  amp mcp add hub -- /prefix/bin/hub mcp --harness amp"

      assert out =~
               "(Claude Code has an MCP server named hub that runs /other/tool …: " <>
                 "to use this install's, run claude mcp remove --scope user hub first)"

      refute out =~ "secret-value"
      refute out =~ "\e"
    end

    test "an Amp settings file that is not plain JSON prints the line as before", ctx do
      path = Path.join(ctx.home, ".config/amp/settings.json")
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "// a comment\n{}")
      assert run(opts(ctx)) =~ "  amp mcp add hub -- /prefix/bin/hub mcp --harness amp"
    end
  end

  describe "Claude Code's skill only when it is there" do
    test "not found: no skill, no ~/.claude made, no Claude Code lines; the dry run says so",
         ctx do
      for dry_run <- [true, false] do
        out = run(opts(ctx, %{claude_code: nil, dry_run: dry_run}))

        assert out =~
                 "claude: not found (no ~/.claude, no claude on PATH): no Claude Code skill, no Claude Code lines"

        refute out =~ "skills/hub"
        refute out =~ "claude mcp add"
        # Amp's part as before
        assert out =~ "plugin: "
        assert out =~ "amp mcp add hub -- /prefix/bin/hub mcp --harness amp"
        assert out =~ "Restart Amp (or reload the plugin) to pick these up." == not dry_run
        refute out =~ "Restart Claude Code"
        refute File.exists?(Path.join(ctx.home, ".claude"))
      end
    end

    test "neither found: nothing to link and nothing to restart", ctx do
      out = run(opts(ctx, %{claude_code: nil, amp: nil}))
      assert out =~ "claude: not found"
      assert out =~ "amp:    not found"
      refute out =~ "pick these up"
      refute File.exists?(Path.join(ctx.home, ".claude"))
    end

    test "found: the skill, and the run says where it found Claude Code", ctx do
      out = run(opts(ctx, %{dry_run: true}))
      assert out =~ "claude: found ~/.claude"
      assert out =~ "skills/hub -> #{ctx.rel}/skills/hub"
      assert out =~ "claude mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
    end

    test "--hooks with no Claude Code folder yet: the skill and the Claude Code lines go with it",
         ctx do
      out = run(opts(ctx, %{claude_code: nil, hooks: :add, dry_run: true}))
      assert out =~ "claude: not found yet (no ~/.claude, no claude on PATH); --hooks sets it up"
      assert out =~ "skills/hub -> #{ctx.rel}/skills/hub"
      assert out =~ "claude mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
    end

    test "a ~/.claude already there counts, whatever CLAUDE_CONFIG_DIR names", ctx do
      claude = Path.join(ctx.home, ".claude")
      elsewhere = Path.join(ctx.tmp_dir, "config-dir-not-there")
      assert Hub.Setup.find_claude_code([elsewhere, claude], "") == nil
      File.mkdir_p!(claude)
      assert Hub.Setup.find_claude_code([elsewhere, claude], "") == Hub.CLI.home(claude)
    end

    test "a removal takes the skill out even when Claude Code is no longer found", ctx do
      run(opts(ctx))
      assert File.exists?(skill(ctx))
      run(opts(ctx, %{claude_code: nil, mode: :remove}))
      refute File.exists?(skill(ctx))
    end

    test "find_claude_code: its folder first, else an executable claude on PATH, else nil", ctx do
      dir = Path.join(ctx.home, ".claude")
      bin = Path.join(ctx.tmp_dir, "cbin")
      File.mkdir_p!(bin)
      claude = Path.join(bin, "claude")

      assert Hub.Setup.find_claude_code(dir, "") == nil
      assert Hub.Setup.find_claude_code(dir, nil) == nil

      # a file named claude that is not executable is not Claude Code; a relative entry is skipped
      File.write!(claude, "")
      assert Hub.Setup.find_claude_code(dir, bin) == nil
      File.chmod!(claude, 0o755)
      assert Hub.Setup.find_claude_code(dir, Path.relative_to_cwd(bin)) == nil

      assert Hub.Setup.find_claude_code(dir, bin) ==
               "claude on PATH (#{Hub.CLI.home(claude)})"

      File.mkdir_p!(dir)
      assert Hub.Setup.find_claude_code(dir, bin) == Hub.CLI.home(dir)
    end
  end

  describe "Amp only when it is there" do
    test "not found: no plugin, no ~/.config/amp made, no Amp lines; the dry run says so", ctx do
      for dry_run <- [true, false] do
        out = run(opts(ctx, %{amp: nil, dry_run: dry_run}))

        assert out =~
                 "amp:    not found (no ~/.config/amp, no amp on PATH): no Amp plugin, no Amp lines"

        assert out =~ "skills/hub -> #{ctx.rel}/skills/hub"
        refute out =~ "plugin:"
        refute out =~ "amp mcp add"
        refute out =~ "HUB_BIN"
        assert out =~ "Restart Claude Code to pick these up." == not dry_run
        assert out =~ "claude mcp add --scope user hub -- /prefix/bin/hub mcp --harness claude"
        refute File.exists?(Path.join(ctx.home, ".config/amp"))
      end

      # a removal names only Claude Code's MCP entry, and only while ~/.claude.json holds one
      put_claude_json(ctx, %{
        "command" => "/prefix/bin/hub",
        "args" => ["mcp", "--harness", "claude"]
      })

      out = run(opts(ctx, %{amp: nil, mode: :remove}))

      assert out =~
               "done. The MCP entry is yours to remove: `claude mcp remove --scope user hub`."

      refute out =~ "amp mcp remove"

      File.rm!(claude_json(ctx))
      out = run(opts(ctx, %{amp: nil, mode: :remove}))
      assert out =~ "done. Claude Code has no hub MCP entry left.\n"
      refute out =~ "mcp remove"

      # a file it cannot read counts as holding one: the line stays
      File.write!(claude_json(ctx), "not json")
      out = run(opts(ctx, %{amp: nil, mode: :remove, dry_run: true}))
      assert out =~ "dry run: nothing changed. The MCP entry is yours to remove"
    end

    test "found: the plugin and Amp's lines, and the run says where it found it", ctx do
      out = run(opts(ctx, %{dry_run: true}))
      assert out =~ "amp:    found ~/.config/amp"
      assert out =~ "plugin: "
      assert out =~ "amp mcp add hub -- /prefix/bin/hub mcp --harness amp"
      # a dry run changes nothing: nothing to restart for
      refute out =~ "pick these up"

      assert run(opts(ctx)) =~
               "Restart Claude Code and Amp (or reload the plugin) to pick these up."

      # a removal names Amp's MCP entry whenever Amp is found, Claude Code's while it is there
      assert run(opts(ctx, %{mode: :remove})) =~
               "Claude Code has no hub MCP entry left; Amp's is yours to remove: `amp mcp remove hub`."

      put_claude_json(ctx, %{
        "command" => "/prefix/bin/hub",
        "args" => ["mcp", "--harness", "claude"]
      })

      assert run(opts(ctx, %{mode: :remove})) =~
               "The MCP entries are yours to remove: `claude mcp remove --scope user hub`, `amp mcp remove hub`."
    end

    test "find_amp: its folder first, else an executable amp on PATH, else nil", ctx do
      bin = Path.join(ctx.tmp_dir, "bin")
      File.mkdir_p!(bin)
      amp = Path.join(bin, "amp")
      empty = Path.join(ctx.tmp_dir, "empty")
      File.mkdir_p!(empty)

      assert Hub.Setup.find_amp(ctx.home, empty) == nil
      assert Hub.Setup.find_amp(ctx.home, nil) == nil

      # a file named amp that is not executable is not Amp
      File.write!(amp, "")
      assert Hub.Setup.find_amp(ctx.home, "#{empty}:#{bin}") == nil

      File.chmod!(amp, 0o755)

      assert Hub.Setup.find_amp(ctx.home, "#{empty}:#{bin}") ==
               "amp on PATH (#{Hub.CLI.home(amp)})"

      File.mkdir_p!(Path.join(ctx.home, ".config/amp"))
      found = Hub.Setup.find_amp(ctx.home, "")
      assert found == Hub.CLI.home(Path.join(ctx.home, ".config/amp"))
      assert Hub.Setup.find_amp(ctx.home, bin) == found
    end
  end

  test "a link of ours to another version is replaced, also when that version is gone", ctx do
    old = release(Path.join(ctx.tmp_dir, "Cellar/agent-hub/1/libexec"), "v1")
    File.mkdir_p!(Path.dirname(skill(ctx)))
    File.mkdir_p!(Path.dirname(plugin(ctx)))
    File.ln_s!(Path.join(old, "skills/hub"), skill(ctx))
    # an upgraded-away version: the link dangles; its path has an agent-hub… directory
    File.ln_s!(Path.join(ctx.tmp_dir, "Cellar/agent-hub/0/libexec/amp/hub-inbox.ts"), plugin(ctx))

    out = run(opts(ctx))
    assert out =~ "replaced a link to #{old}/skills/hub"
    # only replaced, nothing made: still something to restart for
    assert out =~ "to pick these up."
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.read_link(plugin(ctx)) == {:ok, Path.join(ctx.rel, "amp/hub-inbox.ts")}
  end

  test "anything else is left alone and nothing is changed; --force replaces it", ctx do
    File.mkdir_p!(skill(ctx))
    File.write!(Path.join(skill(ctx), "SKILL.md"), "someone else's")
    other = Path.join(ctx.tmp_dir, "elsewhere/hub-inbox.ts")
    File.mkdir_p!(Path.dirname(other))
    File.write!(other, "")
    File.mkdir_p!(Path.dirname(plugin(ctx)))
    File.ln_s!(other, plugin(ctx))

    out = refused(opts(ctx))
    assert out =~ "a directory (1 entries), not a link of this hub's: left alone"
    refute out =~ "(linked)"
    assert out =~ "a link to #{other}, not a link of this hub's"
    assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "someone else's"
    assert File.read_link(plugin(ctx)) == {:ok, other}

    out = run(opts(ctx, %{force: true}))
    assert out =~ "replaced a directory"
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.read_link(plugin(ctx)) == {:ok, Path.join(ctx.rel, "amp/hub-inbox.ts")}
    assert File.read!(other) == ""
  end

  test "one refusal stops both: the free destination is not linked either", ctx do
    File.mkdir_p!(Path.dirname(plugin(ctx)))
    File.write!(plugin(ctx), "mine")
    assert refused(opts(ctx)) =~ "skills/hub -> #{ctx.rel}/skills/hub (would be linked)"

    assert_raise Mix.Error,
                 ~r/changed nothing: .*hub-inbox.ts holds a file \(4 bytes\), not a link of this hub's/,
                 fn ->
                   capture_io(fn -> Hub.Setup.run(opts(ctx)) end)
                 end

    assert File.lstat(skill(ctx)) |> elem(0) == :error
    assert File.read!(plugin(ctx)) == "mine"
  end

  test "a dangling link is ours only where a release used to be", ctx do
    File.mkdir_p!(Path.dirname(skill(ctx)))
    File.mkdir_p!(Path.dirname(plugin(ctx)))
    File.ln_s!(Path.join(ctx.tmp_dir, "agent-hub-notes/gone/skills/hub"), skill(ctx))

    File.ln_s!(
      Path.join(ctx.tmp_dir, ".local/agent-hub/agent-hub-0.0.1/amp/hub-inbox.ts"),
      plugin(ctx)
    )

    out = refused(opts(ctx))
    assert out =~ "agent-hub-notes/gone/skills/hub, not a link of this hub's"

    assert out =~
             "(would replace a link to #{ctx.tmp_dir}/.local/agent-hub/agent-hub-0.0.1/amp/hub-inbox.ts)"
  end

  test "only this home's dangling archive skill and plugin links are replaced", ctx do
    current = Path.join(ctx.home, ".local/agent-hub/current")
    version = Path.join(Path.dirname(current), "agent-hub-0.1.0")
    File.mkdir_p!(Path.join(version, "skills/hub"))
    File.ln_s!(Path.basename(version), current)

    links = [
      {skill(ctx), "skills/hub",
       Path.join(ctx.tmp_dir, "other/.local/agent-hub/current/skills/hub")},
      {plugin(ctx), "amp/hub-inbox.ts", Path.join(current, "priv/amp/hub-inbox.ts")}
    ]

    for {dest, _, other} <- links do
      File.mkdir_p!(Path.dirname(dest))
      File.ln_s!(other, dest)
    end

    out = refused(opts(ctx))

    for {dest, suffix, other} <- links do
      assert out =~ "a link to #{other}, not a link of this hub's"
      assert File.read_link!(dest) == other
      File.rm!(dest)
      File.ln_s!(Path.join(current, suffix), dest)
    end

    # The exact name alone must not claim a live skill outside a recognised release.
    assert refused(opts(ctx)) =~ "a link to #{current}/skills/hub, not a link of this hub's"
    File.rename!(version, version <> "-aside")
    run(opts(ctx))

    for {dest, suffix, _} <- links,
        do: assert(File.read_link!(dest) == Path.join(ctx.rel, suffix))
  end

  test "a relative link of ours that is right is left", ctx do
    File.mkdir_p!(Path.dirname(skill(ctx)))

    File.ln_s!(
      Path.relative_to(Path.join(ctx.rel, "skills/hub"), Path.dirname(skill(ctx)), force: true),
      skill(ctx)
    )

    assert run(opts(ctx)) =~ ~r{skills/hub -> .* \(already there\)}
  end

  test "--force and --remove never follow a link into the directory it points at", ctx do
    mine = Path.join(ctx.tmp_dir, "mine")
    File.mkdir_p!(mine)
    File.write!(Path.join(mine, "keep"), "x")
    File.mkdir_p!(Path.dirname(skill(ctx)))
    File.ln_s!(mine, skill(ctx))

    assert run(opts(ctx, %{mode: :remove})) =~ "left alone"
    run(opts(ctx, %{force: true}))
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.read!(Path.join(mine, "keep")) == "x"
  end

  test "--force --copy replaces a real directory and leaves no temporary behind", ctx do
    File.mkdir_p!(skill(ctx))
    File.write!(Path.join(skill(ctx), "SKILL.md"), "someone else's")
    run(opts(ctx, %{mode: :copy, force: true}))
    assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "skill v2"
    assert File.ls!(Path.dirname(skill(ctx))) == ["hub"]
  end

  test "--dry-run says what it would do and writes nothing", ctx do
    out = run(opts(ctx, %{dry_run: true}))
    assert out =~ "(would be linked)"
    assert out =~ "dry run: nothing changed"
    refute out =~ "pick these up"
    refute File.exists?(Path.join(ctx.home, ".claude"))
    refute File.exists?(Path.join(ctx.home, ".config"))
  end

  test "--remove takes away only links of ours", ctx do
    run(opts(ctx))
    File.rm!(plugin(ctx))
    File.write!(plugin(ctx), "mine")

    out = run(opts(ctx, %{mode: :remove}))
    assert out =~ "removed a link to #{ctx.rel}/skills/hub"
    assert out =~ "left alone, a file (4 bytes)"
    assert File.lstat(skill(ctx)) |> elem(0) == :error
    assert File.read!(plugin(ctx)) == "mine"
    assert File.read!(Path.join(ctx.rel, "skills/hub/SKILL.md")) == "skill v2"
  end

  test "--copy copies with a mark, keeps a right copy, replaces an old one; --remove takes it",
       ctx do
    out = run(opts(ctx, %{mode: :copy}))
    assert out =~ "(copied)"

    assert out =~
             "These are copies: the installed hub renews them when it starts after an upgrade."

    refute match?({:ok, _}, File.read_link(skill(ctx)))
    assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "skill v2"

    assert File.read!(plugin(ctx)) =~
             ~r{\A// Copied by agent-hub hub.setup from .*\nplugin v2\n\z}

    assert run(opts(ctx, %{mode: :copy})) =~ "(already there)"

    File.write!(Path.join(ctx.rel, "skills/hub/SKILL.md"), "skill v3")
    assert run(opts(ctx, %{mode: :copy})) =~ "replaced a copy made by hub.setup"
    assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "skill v3"

    # a copy of ours is replaced by a link too
    assert run(opts(ctx)) =~ "replaced a copy made by hub.setup"
    assert {:ok, _} = File.read_link(skill(ctx))

    run(opts(ctx, %{mode: :copy}))
    run(opts(ctx, %{mode: :remove}))
    refute File.exists?(skill(ctx))
    refute File.exists?(plugin(ctx))
  end

  test "without a stable path it says to run it again after an upgrade", ctx do
    out = run(opts(ctx, %{stable?: false}))
    assert out =~ "These point into #{ctx.rel}, a path that changes with each version"
  end

  test "stable_root takes the first candidate that is the running release", ctx do
    opt = Path.join(ctx.tmp_dir, "opt/agent-hub")
    File.mkdir_p!(Path.dirname(opt))
    File.ln_s!(Path.dirname(ctx.rel), opt)
    old = release(Path.join(ctx.tmp_dir, "Cellar/agent-hub/1/libexec"), "v1")
    current = Path.join(ctx.tmp_dir, "current")
    File.ln_s!(old, current)

    assert Hub.Setup.stable_root(ctx.rel, [nil, "", current, opt <> "/libexec"]) ==
             opt <> "/libexec"

    assert Hub.Setup.stable_root(ctx.rel, [current, Path.join(ctx.tmp_dir, "missing")]) ==
             nil
  end

  test "release_start_command names the start command as the hub client does", ctx do
    start = &"`#{&1} start`"
    own = Path.join(ctx.rel, "bin/hubd")
    assert Hub.Setup.release_start_command(ctx.rel, ctx.home, nil) == start.(own)
    # no home (a service without HOME): the release's own
    assert Hub.Setup.release_start_command(ctx.rel, nil, nil) == start.(own)

    # Homebrew: its wrapper for the opt path the wrapper passed
    prefix = Path.join(ctx.tmp_dir, "brew prefix")
    opt = Path.join(prefix, "opt/agent-hub/libexec")
    File.mkdir_p!(Path.dirname(opt))
    File.ln_s!(ctx.rel, opt)

    # no wrapper beside it: the opt path's own
    assert Hub.Setup.release_start_command(ctx.rel, ctx.home, opt) ==
             start.("'#{opt}/bin/hubd'")

    File.mkdir_p!(Path.join(prefix, "bin"))
    File.write!(Path.join(prefix, "bin/hubd"), "")

    assert Hub.Setup.release_start_command(ctx.rel, ctx.home, opt) ==
             start.("'#{prefix}/bin/hubd'")

    # an archive install: ~/.local/agent-hub/current, when it is this release
    File.mkdir_p!(Path.join(ctx.home, ".local/agent-hub"))
    File.ln_s!(ctx.rel, Path.join(ctx.home, ".local/agent-hub/current"))

    assert Hub.Setup.release_start_command(ctx.rel, ctx.home, nil) ==
             start.(Path.join(ctx.home, ".local/agent-hub/current/bin/hubd"))
  end

  # what a checkout holds that a checkout is known by: this repository's own layout
  @checkout_marks ["rel/overlays/bin/hubctl"]

  defp checkout(dir) do
    for {path, body} <- [
          {"rel/overlays/skills/hub/SKILL.md", "skill " <> dir},
          {"priv/amp/hub-inbox.ts", "plugin " <> dir}
          | Enum.map(@checkout_marks, &{&1, ""})
        ] do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), body)
    end

    dir
  end

  defp checkout_opts(ctx, co),
    do:
      opts(ctx, %{
        kind: :checkout,
        root: co,
        link_root: co,
        client: co <> "/bin/hub",
        stable?: false
      })

  test "a checkout is known by files this repository has" do
    root = Path.expand("../..", __DIR__)
    for mark <- @checkout_marks, do: assert(File.regular?(Path.join(root, mark)), mark)
  end

  test "from a checkout it links the checkout files and names HUB_BIN for Amp", ctx do
    co = checkout(Path.join(ctx.tmp_dir, "proj"))

    out = run(checkout_opts(ctx, co))

    assert File.read_link(skill(ctx)) == {:ok, Path.join(co, "rel/overlays/skills/hub")}
    assert File.read_link(plugin(ctx)) == {:ok, Path.join(co, "priv/amp/hub-inbox.ts")}
    assert out =~ "start Amp with HUB_BIN=#{co}/bin/hub"
    refute out =~ "again after an upgrade"

    # another checkout's run (a worktree) replaces them: they are a hub checkout's
    other = checkout(Path.join(ctx.tmp_dir, "worktree"))
    assert run(checkout_opts(ctx, other)) =~ "replaced a link to #{co}/rel/overlays/skills/hub"
    assert File.read_link(skill(ctx)) == {:ok, Path.join(other, "rel/overlays/skills/hub")}

    # and a release's run replaces the checkout's links, which are ours
    assert run(opts(ctx)) =~ "replaced a link to #{other}/rel/overlays/skills/hub"
  end

  test "a client path with a space is quoted in the printed commands", ctx do
    out = run(opts(ctx, %{client: "/Users/a b/hub"}))
    assert out =~ "claude mcp add --scope user hub -- '/Users/a b/hub' mcp --harness claude"
  end

  describe "a standing choice: refreshed at every hub start" do
    import ExUnit.CaptureLog

    defp refresh(ctx, root \\ nil),
      do: refresh_with(ctx, %{root: root || ctx.rel, link_root: root || ctx.rel})

    # its info lines too (tests log at :warning), from Hub.Setup alone
    defp refresh_with(ctx, extra) do
      context = fn home, mode -> opts(ctx, Map.merge(%{home: home, mode: mode}, extra)) end
      Logger.put_module_level(Hub.Setup, :info)

      try do
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          assert Hub.Setup.refresh(Path.join(ctx.tmp_dir, "data"), context) == :ok
        end)
      after
        Logger.delete_module_level(Hub.Setup)
      end
    end

    test "without a record nothing is touched", ctx do
      refute refresh(ctx) =~ "hub.setup at start"
      refute File.exists?(Path.join(ctx.home, ".claude"))
    end

    test "a linked record is ignored on refresh and replaced by explicit setup", ctx do
      record = Path.join(ctx.tmp_dir, "data/hub-setup.json")
      saved = Jason.encode!(%{home: ctx.home, mode: :copy})
      File.mkdir_p!(Path.dirname(record))
      File.write!(record <> ".saved", saved)
      File.ln_s!(record <> ".saved", record)

      refresh(ctx)
      refute File.exists?(skill(ctx))
      run(opts(ctx))
      assert File.lstat!(record).type == :regular
      assert Jason.decode!(File.read!(record)) == %{"home" => ctx.home, "mode" => "link"}
      assert File.read!(record <> ".saved") == saved
    end

    test "a later release's new skill and plugin file appear; what is not ours is left and named",
         ctx do
      run(opts(ctx))
      assert File.read!(Path.join(ctx.tmp_dir, "data/hub-setup.json")) =~ ~s("mode":"link")

      new = release(Path.join(ctx.tmp_dir, "Cellar/agent-hub/3/libexec"), "v3")
      File.mkdir_p!(Path.join(new, "skills/hub-extra"))
      File.write!(Path.join(new, "skills/hub-extra/SKILL.md"), "extra")
      File.write!(Path.join(new, "amp/hub-more.ts"), "more")
      File.mkdir_p!(Path.join(new, "skills/theirs"))
      theirs = Path.join(ctx.home, ".claude/skills/theirs")
      File.mkdir_p!(theirs)

      log = refresh(ctx, new)

      assert File.read_link(Path.join(ctx.home, ".claude/skills/hub-extra")) ==
               {:ok, Path.join(new, "skills/hub-extra")}

      assert File.read_link(Path.join(ctx.home, ".config/amp/plugins/hub-more.ts")) ==
               {:ok, Path.join(new, "amp/hub-more.ts")}

      # A live version-fixed link could belong to a second installation.
      assert File.read_link!(skill(ctx)) == Path.join(ctx.rel, "skills/hub")
      assert File.read_link!(plugin(ctx)) == Path.join(ctx.rel, "amp/hub-inbox.ts")
      assert log =~ "a link to #{ctx.rel}/skills/hub"
      assert log =~ "a link to #{ctx.rel}/amp/hub-inbox.ts"
      assert File.dir?(theirs) and File.ls!(theirs) == []

      assert log =~ ".claude/skills/theirs (a directory (0 entries))"

      # Once the old keg is gone its recognised dangling links can be repaired.
      File.rename!(ctx.rel, ctx.rel <> "-gone")
      assert refresh(ctx, new) =~ ".claude/skills/theirs (a directory (0 entries))"
      assert File.read_link(skill(ctx)) == {:ok, Path.join(new, "skills/hub")}
      assert File.read_link(plugin(ctx)) == {:ok, Path.join(new, "amp/hub-inbox.ts")}
    end

    test "alternating archive and brew starts preserve the chosen links until explicit setup",
         ctx do
      current = Path.join(ctx.home, ".local/agent-hub/current")
      opt = Path.join(ctx.tmp_dir, "opt/agent-hub/libexec")
      archive = release(Path.join(Path.dirname(current), "agent-hub-1.0"), "archive")
      File.ln_s!(archive, current)
      File.mkdir_p!(Path.dirname(opt))
      File.ln_s!(ctx.rel, opt)
      run(opts(ctx, %{root: archive, link_root: current}))

      for root <- [current, opt, current] do
        log = refresh(ctx, root)

        for {dest, suffix} <- [{skill(ctx), "skills/hub"}, {plugin(ctx), "amp/hub-inbox.ts"}] do
          assert File.read_link!(dest) == Path.join(current, suffix)
          assert log =~ "a link to #{current}/#{suffix}" == (root == opt)
        end
      end

      run(opts(ctx, %{link_root: opt}))
      assert File.read_link!(skill(ctx)) == Path.join(opt, "skills/hub")
      assert File.read_link!(plugin(ctx)) == Path.join(opt, "amp/hub-inbox.ts")
    end

    test "a brew start leaves both links to a live checkout, even with a standing copy choice",
         ctx do
      co = checkout(Path.join(ctx.tmp_dir, "checkout"))

      for mode <- [:link, :copy] do
        run(opts(ctx, %{mode: mode}))
        run(Map.put(checkout_opts(ctx, co), :data_dir, Path.join(ctx.tmp_dir, "checkout-data")))
        log = refresh(ctx)
        assert log =~ "a link to #{co}/rel/overlays/skills/hub"
        assert log =~ "a link to #{co}/priv/amp/hub-inbox.ts"
        assert File.read_link!(skill(ctx)) == Path.join(co, "rel/overlays/skills/hub")
        assert File.read_link!(plugin(ctx)) == Path.join(co, "priv/amp/hub-inbox.ts")
      end
    end

    test "copy mode keeps the copies current", ctx do
      run(opts(ctx, %{mode: :copy}))
      new = release(Path.join(ctx.tmp_dir, "Cellar/agent-hub/3/libexec"), "v3")
      refresh(ctx, new)
      assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "skill v3"
      assert File.read!(plugin(ctx)) =~ "plugin v3"

      assert {:error, _} = File.read_link(skill(ctx))
    end

    test "a hub start after --remove keeps opt-in choices without restoring the plain items",
         ctx do
      config = Hub.Setup.Antigravity.config_dir(ctx.home)
      File.mkdir_p!(config)
      File.mkdir_p!(Hub.Setup.Antigravity.cli_dir(ctx.home))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))
      run(opts(ctx, %{mode: :copy, opencode: :add, opencode_allow: :read}))
      data = opts(ctx).data_dir
      before = Hub.Setup.record(data)
      assert before["antigravity_listen"]
      assert "listen" in before["allow_tools"]
      assert before["opencode_allow"]["tier"] == "read"

      out = run(opts(ctx, %{mode: :remove}))
      assert out =~ "--remove-antigravity"
      assert out =~ "--remove-opencode"
      refresh(ctx)
      assert Hub.Setup.record(data) == Map.drop(before, ["home", "mode"])
      assert File.lstat(skill(ctx)) == {:error, :enoent}
      assert File.lstat(plugin(ctx)) == {:error, :enoent}
      assert File.read!(Path.join(config, "skills/hub/SKILL.md")) == "skill v2"
      assert File.read!(Path.join(ctx.home, ".config/opencode/skills/hub/SKILL.md")) == "skill v2"
      assert File.exists?(Path.join(ctx.home, ".config/opencode/plugins/hub-inbox.ts"))
    end

    test "--remove clears the record; a failure is a log line, never a crash", ctx do
      run(opts(ctx))
      run(opts(ctx, %{mode: :remove}))
      refute File.exists?(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
      refute refresh(ctx) =~ "hub.setup at start"

      run(opts(ctx))

      log =
        capture_log(fn ->
          assert Hub.Setup.refresh(Path.join(ctx.tmp_dir, "data"), fn _, _ ->
                   raise "boom"
                 end) == :ok
        end)

      assert log =~ "hub.setup at start failed (the hub runs regardless): boom"
    end
  end

  describe "Claude Code hooks (--hooks, --remove-hooks)" do
    defp settings(ctx), do: Path.join(ctx.home, ".claude/settings.json")

    defp put_settings(ctx, text) do
      File.mkdir_p!(Path.dirname(settings(ctx)))
      File.write!(settings(ctx), text)
    end

    defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

    # what Claude Code reads: event => the commands of its hooks, in order
    defp commands(ctx) do
      for {event, groups} <- Jason.decode!(File.read!(settings(ctx)))["hooks"], into: %{} do
        {event, for(g <- groups, h <- g["hooks"], do: h["command"])}
      end
    end

    # written by hand, as a person might: four-space indent, its own key order, a unicode
    # escape, a trailing newline; and the same file with the re-arm entries, also by hand
    @two_by_hand ~S"""
    {
        "model": "opus",
        "env": {"GREETING": "caf\u00e9"},
        "hooks": {
            "Stop": [
                {"hooks": [{"type": "command", "command": "/prefix/bin/hub wait-hook", "asyncRewake": true}]}
            ],
            "SessionStart": [
                {"hooks": [{"type": "command", "command": "/prefix/bin/hub wait-hook", "asyncRewake": true}]}
            ]
        }
    }
    """
    @four_by_hand ~S"""
    {
        "model": "opus",
        "env": {"GREETING": "caf\u00e9"},
        "hooks": {
            "Stop": [
                {"hooks": [{"type": "command", "command": "/prefix/bin/hub wait-hook", "asyncRewake": true}]}
            ],
            "SessionStart": [
                {"hooks": [{"type": "command", "command": "/prefix/bin/hub wait-hook", "asyncRewake": true}]}
            ],
            "PostToolUse": [
                {
                    "hooks": [
                        {
                            "type": "command",
                            "command": "/prefix/bin/hub",
                            "args": [
                                "wait-hook",
                                "--rearm"
                            ],
                            "asyncRewake": true,
                            "timeout": 2147483
                        }
                    ]
                }
            ],
            "PostToolUseFailure": [
                {
                    "hooks": [
                        {
                            "type": "command",
                            "command": "/prefix/bin/hub",
                            "args": [
                                "wait-hook",
                                "--rearm"
                            ],
                            "asyncRewake": true,
                            "timeout": 2147483
                        }
                    ]
                }
            ]
        }
    }
    """

    defp record(ctx), do: Jason.decode!(File.read!(Path.join(ctx.tmp_dir, "data/hub-setup.json")))

    defp write_record(ctx, record) do
      path = Path.join(ctx.tmp_dir, "data/hub-setup.json")
      File.mkdir_p!(Path.dirname(path))
      File.rm(path)
      Hub.Release.write_record!(path, Jason.encode!(record) <> "\n")
    end

    # as a record from before the add was recorded
    defp forget_added(ctx), do: write_record(ctx, Map.delete(record(ctx), "rearm_added"))

    defp put(path, text, mode) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      File.chmod!(path, mode)
    end

    @ours "/prefix/bin/hub wait-hook"
    # the re-arm entry after a tool call: the client in exec form (its `command`; `args` apart)
    @rearm "/prefix/bin/hub"
    @all %{
      "SessionStart" => [@ours],
      "Stop" => [@ours],
      "PostToolUse" => [@rearm],
      "PostToolUseFailure" => [@rearm]
    }

    @theirs """
    {
      "model": "opus",
      "hooks": {
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "say done"
              }
            ]
          }
        ],
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [{"type": "command", "command": "check"}]
          }
        ]
      },
      "env": {"A": "1"}
    }
    """

    test "a plain run writes no settings: it says they are missing and which flag adds them",
         ctx do
      out = run(opts(ctx))
      assert out =~ ".claude/settings.json"

      assert out =~
               "the Claude Code hooks are not installed. hubctl hub.setup --hooks adds them"

      refute File.exists?(settings(ctx))

      put_settings(ctx, @theirs)
      assert run(opts(ctx)) =~ "not installed"
      assert File.read!(settings(ctx)) == @theirs
    end

    test "with no file: every entry, a new file of mode 0600; a second run changes nothing",
         ctx do
      out = run(opts(ctx, %{hooks: :add}))
      assert out =~ "added to SessionStart, Stop:"
      assert out =~ "added to PostToolUse, PostToolUseFailure:"
      assert out =~ ~s("asyncRewake": true)
      assert out =~ ~s("timeout": 2147483)
      assert out =~ ~s("--rearm")
      assert commands(ctx) == @all
      assert mode(settings(ctx)) == 0o600
      # and the usual setup ran too
      assert {:ok, _} = File.read_link(skill(ctx))

      hooks = Jason.decode!(File.read!(settings(ctx)))["hooks"]
      [hook] = hd(hooks["Stop"])["hooks"]

      assert hook == %{
               "type" => "command",
               "command" => @ours,
               "asyncRewake" => true,
               "timeout" => 2_147_483
             }

      # after every tool call (no matcher), spawned without a shell: the launcher's parent is
      # Claude Code, whose mark it looks for
      for event <- ["PostToolUse", "PostToolUseFailure"] do
        assert [%{"hooks" => [hook]} = group] = hooks[event]
        assert Map.keys(group) == ["hooks"]

        assert hook == %{
                 "type" => "command",
                 "command" => @rearm,
                 "args" => ["wait-hook", "--rearm"],
                 "asyncRewake" => true,
                 "timeout" => 2_147_483
               }
      end

      before = File.read!(settings(ctx))
      assert run(opts(ctx, %{hooks: :add})) =~ "the Claude Code hooks are there already"
      assert File.read!(settings(ctx)) == before
      plain = run(opts(ctx))

      assert plain =~
               "the Claude Code hooks are there (SessionStart, Stop, PostToolUse, PostToolUseFailure)"

      refute plain =~ "not on "
      assert plain =~ "hubctl hub.setup --remove-hooks takes them out."

      # where a person with the hooks first learns that every interactive session listens:
      # what it costs and how to turn a folder off (an upgrade takes no step)
      for out <- [plain, run(opts(ctx, %{hooks: :add}))] do
        assert out =~ "Every interactive Claude Code session listens"
        assert out =~ "one small background process per open session"
        # by the client's path: an archive install puts no `hub` on PATH
        assert out =~ "#{opts(ctx).client} listen off FOLDER turns a folder off"
        assert out =~ "next to no CPU"
      end
    end

    test "setup reports only other literal hook paths without changing a matcher or its siblings",
         ctx do
      client = Path.join(ctx.rel, "bin/hub")
      alias_path = Path.join(ctx.tmp_dir, "alias/hub")
      live = Path.join(ctx.tmp_dir, "reviewer's tools/hub")
      gone = Path.join(ctx.tmp_dir, "removed/hub")
      File.mkdir_p!(Path.dirname(alias_path))
      File.ln_s!(client, alias_path)
      File.mkdir_p!(Path.dirname(live))
      File.write!(live, "a directly named wrapper, not an installation of the hub")

      group = fn commands ->
        %{
          "matcher" => "resume",
          "hooks" => Enum.map(commands, &%{"type" => "command", "command" => &1})
        }
      end

      start = [Hub.Setup.Hooks.command(live), "hub wait-hook", Hub.Setup.Hooks.command(client)]

      stop = [
        Hub.Setup.Hooks.command(gone),
        "exec /kept/bin/hub wait-hook",
        "/bin/echo /x/hub wait-hook",
        "'/unclosed/hub wait-hook",
        Hub.Setup.Hooks.command(alias_path)
      ]

      text =
        Jason.encode!(%{
          "hooks" => %{
            "SessionStart" => [group.(start)],
            "Stop" => [group.(stop)],
            "PostToolUse" => [Hub.Setup.Hooks.entry_for("PostToolUse", client)],
            "PostToolUseFailure" => [Hub.Setup.Hooks.entry_for("PostToolUseFailure", client)]
          }
        })

      put_settings(ctx, text)
      where = Hub.CLI.home(settings(ctx))
      hint = "If you meant this install, change only this path to #{inspect(client)}."

      for flags <- [%{}, %{dry_run: true}, %{hooks: :add, dry_run: true}, %{hooks: :add}] do
        out = run(opts(ctx, Map.put(flags, :client, client)))
        assert out =~ "the Claude Code hooks are there"

        assert Enum.filter(String.split(out, "\n"), &String.contains?(&1, hint)) == [
                 "SessionStart in #{where} runs #{inspect(live)}: file present. #{hint}",
                 "Stop in #{where} runs #{inspect(gone)}: file missing; no session can listen through that hook. #{hint}"
               ]

        refute out =~ "hubctl hub.setup --remove-hooks"
        refute out =~ "Every interactive Claude Code session listens"
        assert File.read!(settings(ctx)) == text
      end
    end

    @tag skip: match?({"0\n", 0}, System.cmd("id", ["-u"])) && "root can traverse the directory"
    test "an inaccessible client is not reported as missing when the other event is added", ctx do
      parent = Path.join(ctx.tmp_dir, "private")
      path = Path.join(parent, "hub")
      File.mkdir_p!(parent)
      File.write!(path, "")
      File.chmod!(parent, 0o600)
      on_exit(fn -> File.chmod!(parent, 0o700) end)
      assert File.stat(path) == {:error, :eacces}

      entry = Hub.Setup.Hooks.entry(Hub.Setup.Hooks.command(path))
      original = Jason.encode!(%{"hooks" => %{"Stop" => [entry]}})
      put_settings(ctx, original)

      for dry <- [true, false] do
        out = run(opts(ctx, %{hooks: :add, dry_run: dry}))

        assert out =~
                 "Stop in #{Hub.CLI.home(settings(ctx))} runs #{inspect(path)}: could not be checked."

        refute out =~ "file missing"
        if dry, do: assert(File.read!(settings(ctx)) == original)
      end

      assert commands(ctx) == %{@all | "Stop" => [Hub.Setup.Hooks.command(path)]}
    end

    test "an empty file and an empty object get both entries", ctx do
      for text <- ["", "{}\n"] do
        put_settings(ctx, text)
        run(opts(ctx, %{hooks: :add}))
        assert commands(ctx) == @all
      end
    end

    test "an install from before the hook after each tool call: a plain run says so; --hooks adds only it",
         ctx do
      two =
        Jason.encode!(
          %{
            "model" => "opus",
            "hooks" => %{
              "SessionStart" => [Hub.Setup.Hooks.entry_for("SessionStart", @rearm)],
              "Stop" => [Hub.Setup.Hooks.entry_for("Stop", @rearm)]
            }
          },
          pretty: true
        ) <> "\n"

      put_settings(ctx, two)
      plain = run(opts(ctx))
      assert plain =~ "the Claude Code hooks are there (SessionStart, Stop)"

      assert plain =~
               "not on PostToolUse, PostToolUseFailure: a session that gets something from the hub " <>
                 "inside a turn hears nothing more until that turn ends. hubctl hub.setup --hooks " <>
                 "adds the hook after each tool call"

      assert File.read!(settings(ctx)) == two

      out = run(opts(ctx, %{hooks: :add}))
      assert out =~ "added to PostToolUse, PostToolUseFailure:"
      refute out =~ "added to SessionStart"
      assert commands(ctx) == @all
      assert Jason.decode!(File.read!(settings(ctx)))["model"] == "opus"
      refute run(opts(ctx)) =~ "not on "

      # all four go with --remove-hooks, and the file means what it meant before them
      assert run(opts(ctx, %{hooks: :remove})) =~
               "removed the hub hook from SessionStart, Stop, PostToolUse, PostToolUseFailure"

      assert Jason.decode!(File.read!(settings(ctx))) == %{"model" => "opus"}
    end

    test "a Claude Code before 2.1.139 or one not read: the first two only, and why; --rearm: all four",
         ctx do
      for {version, why} <- [
            {"2.1.138 (Claude Code)",
             "Claude Code 2.1.138 is older than 2.1.139: no listening again inside a turn; nothing to do but upgrade Claude Code, then hubctl hub.setup --hooks"}
          ] do
        File.rm_rf!(settings(ctx))
        preview = run(opts(ctx, %{hooks: :add, claude_version: version, dry_run: true}))
        assert preview =~ "not after each tool call: " <> why
        refute preview =~ "PostToolUse"
        refute File.exists?(settings(ctx))

        out = run(opts(ctx, %{hooks: :add, claude_version: version}))
        assert out =~ "added to SessionStart, Stop:"
        assert out =~ "not after each tool call: " <> why
        assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])

        # a plain run says the same
        assert run(opts(ctx, %{claude_version: version})) =~
                 "not on PostToolUse, PostToolUseFailure: " <> why
      end

      # a newer one: --hooks adds them
      run(opts(ctx, %{hooks: :add}))
      assert commands(ctx) == @all

      # all four there and an older Claude Code: said, with what to do
      out = run(opts(ctx, %{hooks: :add, claude_version: "2.1.138 (Claude Code)"}))
      assert out =~ "the Claude Code hooks are there already."

      assert out =~
               "after each tool call: Claude Code 2.1.138 is older than 2.1.139, which these " <>
                 "entries need (`args`)"

      assert out =~ "hubctl hub.setup --no-rearm takes them out."

      # not read (no claude found; text that does not parse): the first two only, and why
      for version <- [nil, "Claude Code"] do
        File.rm_rf!(settings(ctx))
        out = run(opts(ctx, %{hooks: :add, claude_version: version}))
        assert out =~ "added to SessionStart, Stop:"

        assert out =~
                 "not after each tool call: Claude Code's version could not be read: the re-arm " <>
                   "entries are left out; `hubctl hub.setup --hooks --rearm` adds them if your " <>
                   "Claude Code is 2.1.139 or later."

        assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      end

      # --rearm: all four whatever the version, and the minimum said
      out = run(opts(ctx, %{hooks: :add, rearm: true, claude_version: nil}))
      assert out =~ "added to PostToolUse, PostToolUseFailure:"

      assert out =~
               "after each tool call: as --rearm asks; these entries need Claude Code 2.1.139 or newer"

      assert commands(ctx) == @all
    end

    test "a Claude Code before 2.1.69 gets no entries, --rearm included, and the line says why",
         ctx do
      why =
        "Claude Code 2.1.68 is older than 2.1.69, which they need (`asyncRewake`): it drops " <>
          "that key and runs each as a blocking hook"

      for extra <- [%{}, %{rearm: true}] do
        old = Map.merge(%{hooks: :add, claude_version: "2.1.68 (Claude Code)"}, extra)

        preview = run(opts(ctx, Map.put(old, :dry_run, true)))
        assert preview =~ "no hub hooks added: " <> why
        refute preview =~ "would add"

        out = run(opts(ctx, old))
        assert out =~ "no hub hooks added: " <> why
        assert out =~ "upgrade Claude Code, then hubctl hub.setup --hooks."
        refute out =~ "added to"
        refute out =~ "Every interactive Claude Code session listens"
        refute File.exists?(settings(ctx))
      end

      # there from before: left, and said, with the way out
      put_settings(ctx, @two_by_hand)
      out = run(opts(ctx, %{hooks: :add, claude_version: "2.1.68 (Claude Code)"}))
      assert out =~ "the hub hooks on SessionStart, Stop: " <> why
      assert out =~ "upgrade Claude Code, or hubctl hub.setup --remove-hooks takes them out."
      refute out =~ "there already"
      assert File.read!(settings(ctx)) == @two_by_hand
    end

    test "Claude Code 2.1.69 to 2.1.138: the first two; 2.1.139 on: all four; not read: the first two and a line",
         ctx do
      for version <- ["2.1.69 (Claude Code)", "2.1.100", "2.1.138 (Claude Code)"] do
        File.rm_rf!(settings(ctx))
        out = run(opts(ctx, %{hooks: :add, claude_version: version}))
        assert out =~ "added to SessionStart, Stop:"
        refute out =~ "`asyncRewake`"
        assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      end

      for version <- ["2.1.139 (Claude Code)", "2.2.0"] do
        File.rm_rf!(settings(ctx))
        out = run(opts(ctx, %{hooks: :add, claude_version: version}))
        refute out =~ "`asyncRewake`"
        assert commands(ctx) == @all
      end

      # not read: as before the version mattered, and the line says what they need
      for version <- [nil, "Claude Code"] do
        File.rm_rf!(settings(ctx))
        out = run(opts(ctx, %{hooks: :add, claude_version: version}))
        assert out =~ "added to SessionStart, Stop:"

        assert out =~
                 "on SessionStart, Stop: Claude Code's version could not be read " <>
                   "(`claude --version`); these entries need 2.1.69 or newer (`asyncRewake`): " <>
                   "an older one runs them as blocking hooks."

        assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      end
    end

    test "a refused run never runs claude; --remove-hooks forgets the add, --remove keeps it",
         ctx do
      claude = Path.join(ctx.tmp_dir, "bin/claude")
      put(claude, "#!/bin/sh\ntouch \"$0.ran\"\necho '2.1.400 (Claude Code)'\n", 0o755)
      ran = claude <> ".ran"
      reads = opts(ctx, %{hooks: :add, claude: claude}) |> Map.delete(:claude_version)

      # refused for a file of someone else's where a link goes: no claude, nothing written
      File.mkdir_p!(Path.dirname(plugin(ctx)))
      File.write!(plugin(ctx), "mine")
      assert_raise Mix.Error, ~r/not a link of this hub's/, fn -> run(reads) end
      refute File.exists?(ran)
      refute File.exists?(settings(ctx))
      File.rm!(plugin(ctx))

      # not refused: read once, all four, the add recorded
      run(reads)
      assert File.exists?(ran)
      assert commands(ctx) == @all
      assert record(ctx)["rearm_added"] == settings(ctx)

      # --remove keeps it (the hooks stay); --remove-hooks forgets it, with the hooks gone
      run(opts(ctx, %{mode: :remove}))
      assert record(ctx)["rearm_added"] == settings(ctx)
      run(opts(ctx))
      assert record(ctx)["rearm_added"] == settings(ctx)
      run(opts(ctx, %{hooks: :remove}))
      refute Map.has_key?(record(ctx), "rearm_added")
      assert record(ctx)["mode"] == "link"
    end

    test "claude found at a usual place under home when PATH has none",
         ctx do
      claude = Path.join(ctx.home, ".local/bin/claude")
      put(claude, "#!/bin/sh\necho '2.1.400 (Claude Code)'\n", 0o755)

      assert Hub.Setup.claude_places("/h") ==
               ["/h/.local/bin/claude", "/h/.claude/local/claude", "/opt/homebrew/bin/claude"]

      # the usual places under this home (Homebrew's left out here: never the real claude)
      places = Hub.Setup.claude_places(ctx.home) -- ["/opt/homebrew/bin/claude"]

      found =
        opts(ctx, %{hooks: :add, claude: nil, claude_places: places})
        |> Map.delete(:claude_version)

      run(found)
      assert commands(ctx) == @all
      assert record(ctx)["claude_version"] == "2.1.400 (Claude Code)"

      # none there (a relative name is never looked at): the first two only
      File.rm_rf!(settings(ctx))
      File.rm!(claude)

      none =
        opts(ctx, %{hooks: :add, claude: nil, claude_places: places ++ ["claude"]})
        |> Map.delete(:claude_version)

      run(none)
      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
    end

    test "--no-rearm: the two after each tool call out, recorded; --hooks keeps them out; --rearm puts them back",
         ctx do
      record = Path.join(ctx.tmp_dir, "data/hub-setup.json")
      run(opts(ctx, %{hooks: :add}))
      put = Jason.decode!(File.read!(settings(ctx)))

      recorded = File.read!(record)
      preview = run(opts(ctx, %{hooks: :rearm_off, rearm: false, dry_run: true}))
      assert File.read!(record) == recorded

      assert preview =~
               "would remove the hub hook from PostToolUse, PostToolUseFailure; would record"

      assert Jason.decode!(File.read!(settings(ctx))) == put

      out = run(opts(ctx, %{hooks: :rearm_off, rearm: false}))
      assert out =~ "removed the hub hook from PostToolUse, PostToolUseFailure; recorded: neither"
      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      assert Jason.decode!(File.read!(record))["rearm"] == false

      # the choice holds: a later --hooks (and a plain run) leaves them out and says so
      out = run(opts(ctx, %{hooks: :add}))
      assert out =~ "the Claude Code hooks are there already."

      assert out =~
               "not after each tool call: left out by choice (hubctl hub.setup --no-rearm, recorded)"

      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      assert run(opts(ctx)) =~ "not on PostToolUse, PostToolUseFailure: left out by choice"
      assert Jason.decode!(File.read!(record))["rearm"] == false

      # and the hub at start adds nothing
      refresh(ctx)
      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])

      out = run(opts(ctx, %{hooks: :add, rearm: true}))
      assert out =~ "added to PostToolUse, PostToolUseFailure:"
      assert commands(ctx) == @all
      refute Map.has_key?(Jason.decode!(File.read!(record)), "rearm")

      # --hooks --no-rearm on a file with all four: the re-arm two out, the first two stay
      out = run(opts(ctx, %{hooks: :add, rearm: false}))
      assert out =~ "removed the hub hook from PostToolUse, PostToolUseFailure"
      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])

      # --no-rearm with none there: says so, records; a --copy run keeps the choice, and so
      # does --remove, which otherwise clears the record
      out = run(opts(ctx, %{hooks: :rearm_off, rearm: false}))
      assert out =~ "no re-arm hook entries there; recorded"
      run(opts(ctx, %{mode: :copy}))
      assert Jason.decode!(File.read!(record))["rearm"] == false
      run(opts(ctx, %{mode: :remove}))

      assert %{"rearm" => false, "rearm_added" => _, "claude_settings" => _} =
               kept = Jason.decode!(File.read!(record))

      refute Map.has_key?(kept, "mode")
      run(opts(ctx))
      assert Jason.decode!(File.read!(record))["rearm"] == false
      refresh(ctx)
      assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
    end

    test "the refresh at a hub start adds the two after each tool call where both of ours are, once per install",
         ctx do
      # a record from an earlier release: no settings path, no add, no version
      run(opts(ctx))
      put_settings(ctx, @two_by_hand)
      log = refresh(ctx)
      assert log =~ "hub.setup at start: added the hub's re-arm hook entries to "

      assert log =~
               "a Claude Code session now listens again inside a turn after a delivery; " <>
                 "`hubctl hub.setup --no-rearm` takes them out"

      # every byte that was there stays; the entries come after it
      assert File.read!(settings(ctx)) == @four_by_hand
      assert record(ctx)["rearm_added"] == settings(ctx)

      # the second start: nothing to add, nothing said
      refute refresh(ctx) =~ "re-arm"
      assert File.read!(settings(ctx)) == @four_by_hand

      # taken out by hand: they stay out, at this start and the next
      put_settings(ctx, @two_by_hand)
      refute refresh(ctx) =~ "re-arm"
      refute refresh(ctx) =~ "re-arm"
      assert File.read!(settings(ctx)) == @two_by_hand

      # --hooks puts them back, and records it
      run(opts(ctx, %{hooks: :add}))
      assert commands(ctx) == @all
      assert record(ctx)["rearm_added"] == settings(ctx)
      assert record(ctx)["claude_settings"] == settings(ctx)
      assert record(ctx)["claude_version"] == "2.1.400 (Claude Code)"
    end

    test "the refresh at a hub start goes by Claude Code's version: read, else the one setup recorded, else nothing",
         ctx do
      record_as = fn extra ->
        write_record(ctx, Map.merge(%{"mode" => "link", "home" => ctx.home}, extra))
        put_settings(ctx, @two_by_hand)
      end

      # older: nothing, and nothing said
      record_as.(%{})
      refute refresh_with(ctx, %{claude_version: "2.1.138 (Claude Code)"}) =~ "re-arm"
      assert File.read!(settings(ctx)) == @two_by_hand

      # not read, none recorded (or an older one): nothing
      for extra <- [%{}, %{"claude_version" => "2.1.100 (Claude Code)"}] do
        record_as.(extra)
        refute refresh_with(ctx, %{claude_version: nil}) =~ "re-arm"
        assert File.read!(settings(ctx)) == @two_by_hand
      end

      # it never adds the first two: none there, whatever the version, nothing added
      for version <- ["2.1.68 (Claude Code)", "2.1.400 (Claude Code)"] do
        record_as.(%{})
        put_settings(ctx, ~s({"model": "opus"}\n))
        refute refresh_with(ctx, %{claude_version: version}) =~ "hook entries"
        assert File.read!(settings(ctx)) == ~s({"model": "opus"}\n)
      end

      # the first two there, under one older than `asyncRewake`: nothing added
      record_as.(%{})
      refute refresh_with(ctx, %{claude_version: "2.1.68 (Claude Code)"}) =~ "re-arm"
      assert File.read!(settings(ctx)) == @two_by_hand

      # not read, a new enough one recorded by setup: added, and the line says it may be stale
      record_as.(%{"claude_version" => "2.1.400 (Claude Code)"})
      log = refresh_with(ctx, %{claude_version: nil})
      assert log =~ "added the hub's re-arm hook entries"

      assert log =~
               "(Claude Code 2.1.400 (Claude Code) as hub.setup read it: `claude --version` " <>
                 "could not be run here, and it may have changed since)"

      assert File.read!(settings(ctx)) == @four_by_hand

      # a --no-rearm, or an add to this file, recorded: nothing
      for extra <- [%{"rearm" => false}, %{"rearm_added" => settings(ctx)}] do
        record_as.(extra)
        refute refresh(ctx) =~ "re-arm"
        assert File.read!(settings(ctx)) == @two_by_hand
      end

      # an add recorded for another file (setup since pointed at this one): this one gets its add
      record_as.(%{"rearm_added" => Path.join(ctx.tmp_dir, "old/settings.json")})
      assert refresh(ctx) =~ "added the hub's re-arm hook entries"
      assert record(ctx)["rearm_added"] == settings(ctx)
    end

    test "the refresh at a hub start edits the settings file setup recorded, and only for this install's client",
         ctx do
      # the file --hooks wrote, although the hub's environment names another
      recorded = Path.join(ctx.tmp_dir, "config/settings.json")
      File.mkdir_p!(Path.dirname(recorded))
      File.write!(recorded, @two_by_hand)
      put_settings(ctx, @two_by_hand)

      write_record(ctx, %{"mode" => "link", "home" => ctx.home, "claude_settings" => recorded})
      assert refresh(ctx) =~ "added the hub's re-arm hook entries"
      assert File.read!(recorded) == @four_by_hand
      assert File.read!(settings(ctx)) == @two_by_hand
      assert record(ctx)["rearm_added"] == recorded

      # listener entries that run another client (a checkout's, another install's): nothing
      other = String.replace(@two_by_hand, "/prefix/bin/hub", "/other/bin/hub")
      put_settings(ctx, other)
      write_record(ctx, %{"mode" => "link", "home" => ctx.home})
      refute refresh(ctx) =~ "re-arm"
      assert File.read!(settings(ctx)) == other

      # one of the two another client's: nothing
      mixed =
        String.replace(
          @two_by_hand,
          ~s("Stop": [\n            {"hooks": [{"type": "command", "command": "/prefix/bin/hub),
          ~s("Stop": [\n            {"hooks": [{"type": "command", "command": "/other/bin/hub)
        )

      assert mixed != @two_by_hand
      put_settings(ctx, mixed)
      refute refresh(ctx) =~ "re-arm"
      assert File.read!(settings(ctx)) == mixed

      # the client through a link: the same file, so added
      real = Path.join(ctx.tmp_dir, "real/hub")
      put(real, "#!/bin/sh\n", 0o755)
      link = Path.join(ctx.tmp_dir, "linked/hub")
      File.mkdir_p!(Path.dirname(link))
      File.ln_s!(real, link)
      # (the command quoted as setup writes it: this test's folder name has ( , and ')
      put_settings(
        ctx,
        String.replace(
          @two_by_hand,
          ~s("/prefix/bin/hub wait-hook"),
          Jason.encode!(Hub.Setup.Hooks.command(link))
        )
      )

      assert refresh_with(ctx, %{client: real}) =~ "added the hub's re-arm hook entries"
      assert commands(ctx)["PostToolUse"] == [real]
    end

    test "the refresh at a hub start: one of ours, a hand-written hook, a bad file, a link elsewhere: nothing, no crash",
         ctx do
      run(opts(ctx))

      # only the Stop entry of ours
      only_stop =
        Jason.encode!(%{
          "hooks" => %{"Stop" => [Hub.Setup.Hooks.entry_for("Stop", "/prefix/bin/hub")]}
        })

      # invalid JSON, a JSON array, hooks not an object
      for text <- [only_stop, "{\"hooks\": ", "[]", ~s({"hooks": 3})] do
        put_settings(ctx, text)
        refute refresh(ctx) =~ "re-arm"
        assert File.read!(settings(ctx)) == text
      end

      # a user's own hook after each tool call stays where it is, ours after it
      hand = %{"type" => "command", "command" => "notify"}
      File.rm!(settings(ctx))
      run(opts(ctx, %{hooks: :add, claude_version: "2.1.100"}))
      two = Jason.decode!(File.read!(settings(ctx)))

      put_settings(
        ctx,
        Jason.encode!(
          put_in(two, ["hooks", "PostToolUse"], [%{"matcher" => "Bash", "hooks" => [hand]}]),
          pretty: true
        )
      )

      assert refresh(ctx) =~ "added the hub's re-arm hook entries"
      assert commands(ctx) == %{@all | "PostToolUse" => ["notify", @rearm]}

      assert hd(Jason.decode!(File.read!(settings(ctx)))["hooks"]["PostToolUse"])["matcher"] ==
               "Bash"

      # a file it would add to, but cannot read or cannot write: nothing, the hub runs on
      put_settings(ctx, Jason.encode!(two))
      forget_added(ctx)

      for mode <- [0o000, 0o400] do
        File.chmod!(settings(ctx), mode)

        try do
          log = refresh(ctx)
          refute log =~ "added the hub's re-arm"
          refute log =~ "failed (the hub runs regardless)"
        after
          File.chmod!(settings(ctx), 0o600)
        end

        assert commands(ctx) == Map.take(@all, ["SessionStart", "Stop"])
      end

      # a link to this user's own file elsewhere (a dotfiles folder): written through, as
      # --hooks does; a link that points nowhere: nothing
      elsewhere = Path.join(ctx.tmp_dir, "elsewhere.json")
      File.write!(elsewhere, Jason.encode!(two))
      File.rm!(settings(ctx))
      File.ln_s!(elsewhere, settings(ctx))
      assert refresh(ctx) =~ "added the hub's re-arm"
      assert File.lstat!(settings(ctx)).type == :symlink
      assert commands(ctx) == @all
      File.rm!(settings(ctx))
      forget_added(ctx)
      File.ln_s!(Path.join(ctx.tmp_dir, "nowhere.json"), settings(ctx))
      refute refresh(ctx) =~ "re-arm"
      File.rm!(settings(ctx))

      # only SessionStart of ours: nothing; one re-arm entry there already: the other added
      put_settings(ctx, Jason.encode!(%{"hooks" => Map.take(two["hooks"], ["SessionStart"])}))
      refute refresh(ctx) =~ "re-arm"
      assert record(ctx)["rearm_added"] == nil

      one =
        put_in(two, ["hooks", "PostToolUseFailure"], [
          Hub.Setup.Hooks.entry_for("PostToolUseFailure", "/prefix/bin/hub")
        ])

      put_settings(ctx, Jason.encode!(one))
      assert refresh(ctx) =~ "added the hub's re-arm hook entries"
      assert commands(ctx) == @all

      # a release whose client path changes with each version: nothing
      File.rm!(settings(ctx))
      run(opts(ctx, %{hooks: :add, claude_version: "2.1.100"}))
      forget_added(ctx)
      text = File.read!(settings(ctx))

      refute refresh_with(ctx, %{stable?: false, client: Path.join(ctx.rel, "bin/hub")}) =~
               "re-arm"

      assert File.read!(settings(ctx)) == text
    end

    test "the version check, the launcher's folder rules and reading claude --version", ctx do
      assert Hub.Setup.Hooks.rearm_support("2.1.139 (Claude Code)") == :ok
      assert Hub.Setup.Hooks.rearm_support("2.2.0") == :ok
      assert Hub.Setup.Hooks.rearm_support("3.0.1") == :ok
      assert Hub.Setup.Hooks.rearm_support("2.1.138 (Claude Code)") == {:old, "2.1.138"}
      assert Hub.Setup.Hooks.rearm_support("1.0.99") == {:old, "1.0.99"}
      assert Hub.Setup.Hooks.rearm_support("2.1.99") == {:old, "2.1.99"}
      assert Hub.Setup.Hooks.rearm_support("2.10.0") == :ok
      assert Hub.Setup.Hooks.rearm_support("Claude Code") == :unknown
      assert Hub.Setup.Hooks.rearm_support(nil) == :unknown
      assert Hub.Setup.Hooks.wake_support("2.1.69 (Claude Code)") == :ok
      assert Hub.Setup.Hooks.wake_support("2.1.68 (Claude Code)") == {:old, "2.1.68"}
      assert Hub.Setup.Hooks.wake_support("2.0.99") == {:old, "2.0.99"}
      assert Hub.Setup.Hooks.wake_support("Claude Code") == :unknown
      assert Hub.Setup.Hooks.wake_support(nil) == :unknown

      # a stand-in claude: never the real one
      stand_in = fn name, body ->
        path = Path.join(ctx.tmp_dir, name)
        File.write!(path, "#!/bin/sh\n" <> body)
        File.chmod!(path, 0o755)
        path
      end

      assert Hub.Setup.Hooks.claude_version(
               stand_in.("claude", "echo '2.1.200 (Claude Code)'\necho more\n")
             ) == "2.1.200 (Claude Code)"

      assert Hub.Setup.Hooks.claude_version(stand_in.("claude-fails", "exit 3\n")) == nil

      # one that hangs: given up at the time limit, and the program stopped
      slow = stand_in.("claude-slow", "echo $$ > \"$0.pid\"\nexec sleep 30\n")
      pid_file = slow <> ".pid"
      started = System.monotonic_time(:millisecond)
      assert Hub.Setup.Hooks.claude_version(slow, 1_500) == nil
      assert System.monotonic_time(:millisecond) - started < 5_000
      pid = pid_file |> File.read!() |> String.trim()
      Process.sleep(100)
      assert {_, 1} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      assert Hub.Setup.Hooks.claude_version(Path.join(ctx.tmp_dir, "gone")) == nil
      assert Hub.Setup.Hooks.claude_version(nil) == nil
    end

    test "a plain wait-hook after every tool call (written by hand) is not the re-arm entry: that is added beside it",
         ctx do
      hand = %{"type" => "command", "command" => @ours}
      put_settings(ctx, Jason.encode!(%{"hooks" => %{"PostToolUse" => [%{"hooks" => [hand]}]}}))
      run(opts(ctx, %{hooks: :add}))
      assert commands(ctx) == %{@all | "PostToolUse" => [@ours, @rearm]}

      # and, not counted as ours there, it stays at a removal: the user's own
      run(opts(ctx, %{hooks: :remove}))
      assert commands(ctx) == %{"PostToolUse" => [@ours]}
    end

    test "the re-arm entry's exec form is ours with any client named hub and exactly its args" do
      args = ["wait-hook", "--rearm"]

      for client <- ["/x/hub", "hub", "/my tools/hub"],
          do: assert(Hub.Setup.Hooks.ours?(%{"command" => client, "args" => args}), client)

      for hook <- [
            %{"command" => "/x/hub", "args" => ["wait-hook"]},
            %{"command" => "/x/hub", "args" => args ++ ["--as", "x"]},
            %{"command" => "/x/nothub", "args" => args},
            %{"command" => "/x/hub wait-hook", "args" => []}
          ],
          do: refute(Hub.Setup.Hooks.ours?(hook), inspect(hook))

      refute Hub.Setup.Hooks.ours?(%{"command" => "/x/hub", "args" => args}, :codex)
      # the plain form means what it did
      assert Hub.Setup.Hooks.ours?(%{"command" => "/x/hub wait-hook"})
    end

    test "other hooks stay, in their order, after them; every other byte stays; the mode stays",
         ctx do
      put_settings(ctx, @theirs)
      File.chmod!(settings(ctx), 0o644)
      run(opts(ctx, %{hooks: :add}))

      assert commands(ctx) ==
               Map.merge(@all, %{"Stop" => ["say done", @ours], "PreToolUse" => ["check"]})

      new = File.read!(settings(ctx))
      assert Jason.decode!(new)["model"] == "opus"
      assert Jason.decode!(new)["env"] == %{"A" => "1"}
      # the keys keep their order: SessionStart is added at the end of hooks
      assert [_, _, _] = Regex.scan(~r/"(Stop|PreToolUse|SessionStart)": \[/, new)
      assert new =~ ~r/"Stop".*"PreToolUse".*"SessionStart".*"PostToolUse".*"PostToolUseFailure"/s
      assert mode(settings(ctx)) == 0o644

      # removal gives the very bytes back, and takes nothing else
      out = run(opts(ctx, %{hooks: :remove}))

      assert out =~
               "removed the hub hook from SessionStart, Stop, PostToolUse, PostToolUseFailure"

      assert File.read!(settings(ctx)) == @theirs
      assert mode(settings(ctx)) == 0o644
      assert run(opts(ctx, %{hooks: :remove})) =~ "no hub hooks there"
    end

    test "--remove-hooks takes only its hooks and does no other setup", ctx do
      put_settings(
        ctx,
        ~s({"hooks":{"Stop":[{"hooks":[{"type":"command","command":"a"},) <>
          ~s({"type":"command","command":"/old/bin/hub wait-hook"}]}]}})
      )

      run(opts(ctx, %{hooks: :remove}))

      assert File.read!(settings(ctx)) ==
               ~s({"hooks":{"Stop":[{"hooks":[{"type":"command","command":"a"}]}]}})

      refute File.exists?(skill(ctx))
      refute File.exists?(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
    end

    test "an event list holding plain values gets the entry after them, and gives them back",
         ctx do
      odd = ~s({"hooks":{"Stop":[1,"x"]}})
      put_settings(ctx, odd)
      run(opts(ctx, %{hooks: :add}))

      assert [1, "x", %{"hooks" => [%{"command" => _}]}] =
               Jason.decode!(File.read!(settings(ctx)))["hooks"]["Stop"]

      run(opts(ctx, %{hooks: :remove}))
      assert File.read!(settings(ctx)) == odd
    end

    test "a file it cannot read as settings is refused and nothing at all is written", ctx do
      for bad <- [
            "{nope",
            "[1]",
            ~s({"hooks": []}),
            ~s({"hooks": null}),
            ~s({"hooks": {"Stop": {}}})
          ] do
        put_settings(ctx, bad)
        e = assert_raise Mix.Error, fn -> run(opts(ctx, %{hooks: :add})) end
        assert e.message =~ "changed nothing: "
        assert e.message =~ ".claude/settings.json: it"
        assert File.read!(settings(ctx)) == bad
        refute File.exists?(skill(ctx))
        refused(opts(ctx, %{hooks: :remove}))
        assert File.read!(settings(ctx)) == bad
      end

      # a plain run is not stopped by it: it says it cannot tell
      put_settings(ctx, "{nope")
      assert run(opts(ctx)) =~ "cannot tell whether the hub hooks are there"
    end

    test "the settings file is under CLAUDE_CONFIG_DIR when that is set" do
      assert Hub.Setup.Hooks.settings_path("/h", nil) == "/h/.claude/settings.json"
      assert Hub.Setup.Hooks.settings_path("/h", "") == "/h/.claude/settings.json"
      assert Hub.Setup.Hooks.settings_path("/h", "/cfg/claude") == "/cfg/claude/settings.json"
      assert Hub.Setup.Hooks.settings_path("/h", "/cfg/./x/..") == "/cfg/settings.json"
    end

    test "a file that changed while this ran is not overwritten, and no temp file is left",
         ctx do
      put_settings(ctx, ~s({"model": "opus"}))
      {:ok, old} = Hub.Setup.Hooks.read(settings(ctx))
      {:ok, new, _} = Hub.Setup.Hooks.add(old, @rearm)

      # Claude Code (or the user) wrote the file after it was read
      put_settings(ctx, ~s({"model": "haiku"}))

      assert Hub.Setup.Hooks.write(settings(ctx), old, new) ==
               {:error, "it changed while this ran and was left alone; run the command again"}

      assert File.read!(settings(ctx)) == ~s({"model": "haiku"})
      assert File.ls!(Path.dirname(settings(ctx))) == ["settings.json"]

      # a file that appeared where there was none counts too
      File.rm!(settings(ctx))
      {:ok, fresh, _} = Hub.Setup.Hooks.add(nil, @rearm)
      put_settings(ctx, "{}")

      assert {:error, "it changed while this ran" <> _} =
               Hub.Setup.Hooks.write(settings(ctx), nil, fresh)

      assert File.read!(settings(ctx)) == "{}"
    end

    # root writes into a folder of mode 0o500 all the same
    @tag skip: match?({"0\n", 0}, System.cmd("id", ["-u"])) && "root ignores the folder's mode"
    test "a settings write that fails stops the run before any link is made", ctx do
      put_settings(ctx, @theirs)
      dir = Path.dirname(settings(ctx))
      File.chmod!(dir, 0o500)
      on_exit(fn -> File.chmod(dir, 0o700) end)

      e = assert_raise Mix.Error, fn -> run(opts(ctx, %{hooks: :add})) end
      assert e.message =~ "changed nothing: "
      assert e.message =~ "cannot write it"
      refute File.exists?(skill(ctx))
      refute File.exists?(plugin(ctx))
      refute File.exists?(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
      assert File.read!(settings(ctx)) == @theirs
    end

    # a JSON file of root's (macOS has this one); the rename would have put a copy of this
    # user's in its place
    @root_json "/usr/share/misc/syscalls.json"
    @tag skip:
           not (match?({:ok, %File.Stat{uid: 0}}, File.stat(@root_json)) and
                  elem(Integer.parse(to_string(:os.cmd(~c"id -u"))), 0) != 0) &&
             "needs #{@root_json}, root's, and a user other than root"
    test "a settings file another user owns is refused, on a dry run too", ctx do
      File.mkdir_p!(Path.dirname(settings(ctx)))
      File.ln_s!(@root_json, settings(ctx))

      for extra <- [%{hooks: :add}, %{hooks: :add, dry_run: true}] do
        e = assert_raise Mix.Error, fn -> run(opts(ctx, extra)) end
        # the link is refused before the file is read, as for Codex's files
        assert e.message =~
                 "it is a link to #{@root_json}, a file another user owns; nothing written"
      end

      assert File.read_link!(settings(ctx)) == @root_json
    end

    @tag timeout: 3 * Hub.Test.Helpers.child_wait_ms()
    test "a settings file that is a pipe: a plain run says so, --hooks refuses", ctx do
      File.mkdir_p!(Path.dirname(settings(ctx)))
      fifo!(settings(ctx))
      out = within(fn -> capture_io(fn -> Hub.Setup.run(opts(ctx)) end) end)
      assert out =~ "a special file (a pipe or a socket), not a file"

      e =
        within(fn ->
          assert_raise Mix.Error, fn -> run(opts(ctx, %{hooks: :add})) end
        end)

      assert e.message =~ "a special file (a pipe or a socket), not a file"
    end

    test "a settings file another user owns, outside the home: no sudo line", _ctx do
      assert {:error, why} = Hub.Setup.Hooks.unwritable("/usr/bin/not-there-126.json")
      refute why =~ "sudo"
    end

    test "a settings file its owner made read-only is refused: --hooks, --remove-hooks, dry run",
         ctx do
      put_settings(ctx, @theirs)
      File.chmod!(settings(ctx), 0o444)
      on_exit(fn -> File.chmod(settings(ctx), 0o644) end)

      for extra <- [%{hooks: :add}, %{hooks: :add, dry_run: true}] do
        e = assert_raise Mix.Error, fn -> run(opts(ctx, extra)) end
        assert e.message =~ "changed nothing: "
        assert e.message =~ "it is read-only (mode 0444)"
      end

      refute File.exists?(skill(ctx))
      assert File.read!(settings(ctx)) == @theirs

      # one with our hooks in it, made read-only: removal is refused the same way
      {:ok, with_ours, _} = Hub.Setup.Hooks.add(@theirs, "/x/hub")
      File.chmod!(settings(ctx), 0o644)
      File.write!(settings(ctx), with_ours)
      File.chmod!(settings(ctx), 0o400)

      for extra <- [%{hooks: :remove}, %{hooks: :remove, dry_run: true}] do
        e = assert_raise Mix.Error, fn -> run(opts(ctx, extra)) end
        assert e.message =~ "it is read-only (mode 0400)"
      end

      assert File.read!(settings(ctx)) == with_ours

      assert {:error, "it is read-only" <> _} =
               Hub.Setup.Hooks.write(settings(ctx), with_ours, @theirs)

      assert File.read!(settings(ctx)) == with_ours
    end

    test "a removal leaves exactly the settings without its hooks, whatever the shape", ctx do
      ours = %{"type" => "command", "command" => @ours, "asyncRewake" => true}
      other = %{"type" => "command", "command" => "say done"}
      wrapper = %{"type" => "command", "command" => "'/my tools/hub' wait-hook"}
      # a longer command of the user's that runs the client is not ours, and stays
      runs_it = %{"type" => "command", "command" => "my-check && /prefix/bin/hub wait-hook"}

      for {before, expected} <- [
            # two of ours in one group, beside a group of the user's
            {%{"Stop" => [%{"hooks" => [ours, ours]}, %{"hooks" => [other]}]},
             %{"Stop" => [%{"hooks" => [other]}]}},
            # a matcher group that held only ours goes whole; another event stays
            {%{
               "SessionStart" => [%{"matcher" => "startup", "hooks" => [ours]}],
               "PreToolUse" => []
             }, %{"PreToolUse" => []}},
            # ours inside a group with the user's hook: only ours goes, the matcher stays
            {%{"Stop" => [%{"matcher" => "", "hooks" => [other, wrapper, ours]}]},
             %{"Stop" => [%{"matcher" => "", "hooks" => [other]}]}},
            {%{"Stop" => [%{"hooks" => [runs_it, ours]}]},
             %{"Stop" => [%{"hooks" => [runs_it]}]}},
            # nothing else in hooks: hooks goes too
            {%{"SessionStart" => [%{"hooks" => [ours]}], "Stop" => [%{"hooks" => [ours]}]}, nil}
          ] do
        text = Jason.encode!(%{"model" => "opus", "hooks" => before}, pretty: true)
        put_settings(ctx, text)
        run(opts(ctx, %{hooks: :remove}))

        want =
          if expected, do: %{"model" => "opus", "hooks" => expected}, else: %{"model" => "opus"}

        assert Jason.decode!(File.read!(settings(ctx))) == want
      end
    end

    test "--dry-run prints the exact JSON and writes nothing", ctx do
      put_settings(ctx, @theirs)
      out = run(opts(ctx, %{hooks: :add, dry_run: true}))
      assert out =~ "would add to SessionStart, Stop:"
      assert out =~ ~s("command": "/prefix/bin/hub wait-hook")
      assert out =~ "would add to PostToolUse, PostToolUseFailure:"
      assert out =~ ~s("command": "/prefix/bin/hub",)
      assert out =~ ~s("--rearm")
      assert File.read!(settings(ctx)) == @theirs

      run(opts(ctx, %{hooks: :add}))
      after_add = File.read!(settings(ctx))
      assert run(opts(ctx, %{hooks: :remove, dry_run: true})) =~ "would remove"
      assert File.read!(settings(ctx)) == after_add
    end

    test "through a link, the file it points at is written and the link stays", ctx do
      real = Path.join(ctx.tmp_dir, "dotfiles/settings.json")
      File.mkdir_p!(Path.dirname(real))
      File.write!(real, @theirs)
      File.mkdir_p!(Path.dirname(settings(ctx)))
      File.ln_s!(real, settings(ctx))

      run(opts(ctx, %{hooks: :add}))
      assert File.read_link(settings(ctx)) == {:ok, real}
      assert File.read!(real) =~ "wait-hook"
    end

    test "a link that points nowhere is refused, with and without --dry-run; nothing is made where it points",
         ctx do
      real = Path.join(ctx.tmp_dir, "dotfiles/settings.json")
      File.mkdir_p!(Path.dirname(settings(ctx)))
      File.ln_s!(real, settings(ctx))

      for flags <- [%{hooks: :add}, %{hooks: :add, dry_run: true}, %{hooks: :remove}] do
        e =
          assert_raise Mix.Error, fn ->
            capture_io(fn -> Hub.Setup.run(opts(ctx, flags)) end)
          end

        assert e.message =~ "it is a link to #{real}, which is not there"
      end

      refute File.exists?(Path.dirname(real))
      assert run(opts(ctx, %{})) =~ "cannot tell whether the hub hooks are there"
    end

    test "a client path that changes with each version is refused", ctx do
      o = opts(ctx, %{hooks: :add, stable?: false, client: Path.join(ctx.rel, "bin/hub")})
      refused(o)
      refute File.exists?(settings(ctx))
    end

    test "the refresh at a hub start never adds hooks", ctx do
      run(opts(ctx))
      put_settings(ctx, @theirs)

      ExUnit.CaptureLog.capture_log(fn ->
        Hub.Setup.refresh(Path.join(ctx.tmp_dir, "data"), fn home, mode ->
          opts(ctx, %{home: home, mode: mode})
        end)
      end)

      assert File.read!(settings(ctx)) == @theirs
    end
  end

  test "--no-hooks and --no-remove-hooks ask for neither" do
    choice = &Mix.Tasks.Hub.Setup.hooks_choice/1
    assert choice.(hooks: true) == :add
    assert choice.(remove_hooks: true) == :remove
    assert choice.(remove_hooks: false) == nil
    assert choice.(hooks: false) == nil
    assert choice.([]) == nil
    assert choice.(rearm: true) == :add
    assert choice.(rearm: false) == :rearm_off
    assert choice.(hooks: true, rearm: false) == :add
  end

  test "service setup and removal each run alone, never alongside client setup" do
    for flag <- ["--systemd", "--remove-systemd"] do
      assert Mix.Tasks.Hub.Setup.flags!([flag, "--dry-run"])[:dry_run]

      for other <- ["--hooks", "--remove", "--force", "--no-rearm", "extra"] do
        assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!([flag, other]) end
      end
    end

    for args <- [~w(--systemd --remove-systemd), ~w(--no-systemd), ~w(--no-remove-systemd)] do
      assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(args) end
    end
  end

  # A person taking the hub out types every harness at once: one run each, named
  test "more than one --remove option: refused by name, with the runs to make" do
    command = Hub.CLI.command("hub.setup")

    for {argv, runs} <- [
          {["--remove-hooks", "--remove-codex"], ["--remove-hooks", "--remove-codex"]},
          {["--remove-codex", "--remove-hooks", "--dry-run"],
           ["--remove-codex --dry-run", "--remove-hooks --dry-run"]},
          {["--remove-hooks", "--remove-codex", "--remove-antigravity", "--remove"],
           ["--remove-hooks", "--remove-codex", "--remove-antigravity", "--remove"]},
          {["--remove-hooks", "--remove"], ["--remove-hooks", "--remove"]}
        ] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end

      # lined up under Mix's "** (Mix) " as every refusal is (`Hub.CLI.after_prefix/2`)
      text =
        "#{command} takes one --remove option a run. Run them one at a time:\n" <>
          Enum.map_join(runs, "\n", &"  #{command} #{&1}")

      assert e.message == Hub.CLI.after_prefix(text, "** (Mix) "), inspect(argv)
    end

    # with anything else beside them, the usage as before
    for argv <- [
          ["--remove-hooks", "--remove-codex", "--hooks"],
          ["--remove-hooks", "--remove-codex", "x"]
        ] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "usage: ", inspect(argv)
    end

    # one alone, or a negation beside one, is no refusal
    assert Mix.Tasks.Hub.Setup.flags!(["--remove-hooks", "--no-remove-codex"])[:remove_hooks]
    assert Mix.Tasks.Hub.Setup.flags!(["--remove-codex", "--dry-run"])[:remove_codex]
  end

  # The flag check alone (`flags!/1`): it never runs the setup, so if it ever let one of these
  # through, nothing would touch the real home.
  test "the task refuses flags that do not go together, before it looks at anything" do
    for argv <- [
          ["extra"],
          ["--remove", "--hooks"],
          ["--remove", "--copy"],
          ["--remove-hooks", "--hooks"],
          ["--remove-hooks", "--copy"],
          ["--remove-hooks", "--no-rearm"],
          ["--remove-hooks", "--rearm"],
          ["--remove", "--no-rearm"],
          ["--remove-codex", "--no-rearm"],
          ["--remove-antigravity", "--rearm"]
        ] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "usage: "
      assert e.message =~ "--remove-hooks [--dry-run]"
    end
  end

  describe "--help" do
    alias Mix.Tasks.Hub.Setup

    # Each of these with --help: one the parser refuses, one a usage refusal. Had the task
    # looked at them first, it would have raised; nothing here can reach a setup run.
    test "--help and -h print the help, exit 0 and run nothing, before the option check" do
      for argv <- [["--help"], ["-h"], ["--bogus", "--help"], ["--remove", "--hooks", "-h"]] do
        assert capture_io(fn -> assert Setup.run(argv) == :ok end) == Setup.help() <> "\n"
      end

      assert Setup.help() =~ ~r/\Ausage: mix hub.setup /
    end

    test "every option the parser takes is in the help, and every option the help names parses" do
      help = Setup.help()
      # a line of its own in the lists, not only in the usage block above them
      [_usage, body] = String.split(help, "Setting up:")

      for {key, :boolean} <- Setup.switches() do
        flag = "--" <> String.replace(Atom.to_string(key), "_", "-")
        assert body =~ ~r/^  #{flag}(?![a-z-])/m, flag
      end

      # the negations that mean something of their own, and the tiers
      for flag <- ~w(--no-rearm --no-listen --no-allow-tools --allow-tools=read --allow-tools=all),
          do: assert(help =~ flag, flag)

      named = Regex.scan(~r/--(no-)?([a-z][a-z-]*)/, help) |> Enum.map(&List.last/1)

      keys =
        Enum.map(Setup.switches(), fn {k, _} -> String.replace(Atom.to_string(k), "_", "-") end)

      assert Enum.reject(named, &(&1 in keys)) == []
    end

    test "the option lists are one column: each entry's text and every line it continues on" do
      [_usage, body] = String.split(Setup.help(), "Setting up:")
      [lists, _rest] = String.split(body, "\n\n--allow-tools for")

      lines =
        lists
        |> String.split("\n")
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "Taking out ")))

      columns =
        for line <- lines, String.starts_with?(line, "  --") do
          # the entry and its text are apart by two spaces or more; an entry has single ones
          [_, entry, gap] = Regex.run(~r/^(  --.*?\S)( {2,})\S/, line)
          String.length(entry) + String.length(gap)
        end
        |> Enum.uniq()

      assert [column] = columns

      for line <- lines, not String.starts_with?(line, "  --") do
        assert String.length(line) - String.length(String.trim_leading(line)) == column, line
      end
    end

    test "the tiers in the dry run's words, from one source" do
      help = Setup.help()
      limits = %{hops: 3, open_calls: 20, wakes: 30}

      for tier <- [:read, :reply, :all] do
        assert help =~ Hub.Setup.Allow.summary(tier)
        assert Hub.Setup.Allow.explain(tier, limits) =~ Hub.Setup.Allow.summary(tier)
      end

      for {tier, tools} <- Hub.Setup.Allow.tiers(),
          do: assert(help =~ ~r/  #{tier} tools:\s+#{Enum.join(tools, ", ")}\n/, "#{tier}")

      assert help =~ Hub.Setup.Allow.not_requests()
      assert Hub.Setup.Allow.explain(:read, limits) =~ Hub.Setup.Allow.not_requests()
    end

    test "the reference sections it names are headings there" do
      [_, names] = String.split(Setup.help(), "In the reference (docs/hub-reference.md):")

      names =
        Regex.scan(~r/"([^"]+)"/, String.replace(names, ~r/\s+/, " ")) |> Enum.map(&List.last/1)

      assert length(names) == 5

      headings =
        File.read!(Path.expand("../../docs/hub-reference.md", __DIR__))
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "## "))

      for name <- names,
          do: assert(("## " <> name) in headings, name)
    end

    test "an unknown option and a usage refusal both end by naming --help" do
      e = assert_raise Mix.Error, fn -> Setup.flags!(["--bogus", "--dry-run=yes"]) end

      assert e.message ==
               "hub.setup: unknown or malformed option(s): --bogus, --dry-run=yes; " <>
                 "see mix hub.setup --help"

      e = assert_raise Mix.Error, fn -> Setup.flags!(["extra"]) end

      assert e.message =~
               ~r/--remove-antigravity \[--dry-run\]\n\nWhat each option does: mix hub.setup --help\z/
    end
  end
end
