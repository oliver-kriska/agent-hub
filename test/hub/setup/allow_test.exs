defmodule Hub.Setup.AllowTest do
  # Every case runs on a throwaway home, Codex home, data folder and fake release under
  # tmp_dir: never ~/.claude, ~/.codex or the hub's data folder; no claude or codex runs.
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @client "/prefix/bin/hub"
  @limits %{hops: 3, open_calls: 20, wakes: 30}

  # HubMcp's tool descriptions, HubMcpRouted's listen tool, the MCP instructions in each form
  # and Codex's addition to them, as JSON, at the commit this branch started from (e1ed2f0):
  # the rules this change writes change none of them. Re-pinned by agents-idle, whose agents
  # description gained its `idle_since` sentence (read and accepted); by owed-view, whose
  # `status` description names `why` and a call not taken; by block-lookup, whose `agents`
  # tool gained `block` and the instructions the sentence on a Rex block id; by plug-points,
  # whose `agents` description no longer lists the old project's agents; by usage-improvements,
  # which added the tool `tell`, `answer`'s `also`, the instructions' sentences on both, and an
  # `agents` that lists short rows and takes `full`, `harness` and `here`; and by status-wait,
  # which added `wait_seconds` to `status`, explains unseen holds and delivery notices, and
  # says to read `inbox` on `other_mail`. The inbox description now shows how to wait
  # for new mail instead of polling. Re-pinned by say-if-idle: `tell` gained `if_idle`.
  # Person discovery: `agents`, `ask`, `whoami` and the instructions point to live routes.
  # Linked conversations: `status` gained the read-only `thread` option.
  @texts_sha256 "34fdfeeeccb1857380fb835435d577fd1cf53701a9aed071ba6cef6340c226e3"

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

    %{home: home, rel: rel, codex: Path.join(home, ".codex"), data: Path.join(tmp, "data")}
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
        data_dir: ctx.data,
        # never the real files, whatever CLAUDE_CONFIG_DIR or CODEX_HOME say
        settings: settings(ctx),
        codex_home: ctx.codex,
        antigravity_config: Path.join(ctx.home, ".gemini/config"),
        antigravity_cli: Path.join(ctx.home, ".gemini/antigravity-cli"),
        claude_code: "~/.claude",
        amp: nil,
        # never the real claude: its version as it would give it
        claude: nil,
        claude_version: "2.1.400 (Claude Code)",
        claude_json: Path.join(ctx.home, ".claude.json"),
        amp_settings: Path.join(ctx.home, ".config/amp/settings.json"),
        hub_limits: @limits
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

  defp settings(ctx), do: Path.join(ctx.home, ".claude/settings.json")
  defp config(ctx), do: Path.join(ctx.codex, "config.toml")
  defp allow(ctx), do: Jason.decode!(File.read!(settings(ctx)))["permissions"]["allow"]

  defp record(ctx) do
    case File.read(Path.join(ctx.data, "hub-setup.json")) do
      {:ok, text} -> Jason.decode!(text)
      _ -> %{}
    end
  end

  defp put(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp approvals(ctx) do
    {:ok, modes} = Hub.Setup.CodexConfig.approval_modes(File.read!(config(ctx)))
    modes
  end

  defp drop_rules(ctx, rules) do
    doc = Jason.decode!(File.read!(settings(ctx)))
    put(settings(ctx), Jason.encode!(update_in(doc, ["permissions", "allow"], &(&1 -- rules))))
  end

  # a person's own settings: four-space indent, rules of their own, one hub rule they added
  # by hand, a deny rule on a hub tool
  @by_hand ~S"""
  {
      "model": "opus",
      "permissions": {
          "allow": [
              "Bash(ls)",
              "mcp__hub__whoami"
          ],
          "deny": [
              "mcp__hub__post"
          ]
      }
  }
  """

  # Codex's own: a table it wrote at "Always allow", and one a person set to prompt
  @codex_own """
  model = "o5"

  [mcp_servers.hub]
  command = "/prefix/bin/hub"
  args = ["mcp", "--harness", "codex"]
  env_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "XDG_DATA_HOME", "REX_BLOCK", "CODEX_HOME"]
  tool_timeout_sec = 630

  [mcp_servers.hub.tools.whoami]
  approval_mode = "approve"

  [mcp_servers.hub.tools.answer]
  approval_mode = "prompt"

  [profiles.x]
  model = "o5-mini"
  """

  describe "the tiers" do
    test "every tool of the hub's MCP server is in one tier; listen in none" do
      ebin = Path.join(Path.dirname(Hub.Test.Helpers.client()), "ebin")

      {out, 0} =
        System.cmd("elixir", [
          "-pa",
          ebin,
          "-e",
          ~s|IO.puts(Enum.map_join(HubMcp.tools() ++ [HubMcpRouted.listen_tool()], " ", & &1["name"]))|
        ])

      names = String.split(out)
      tiered = Enum.flat_map(Hub.Setup.Allow.tiers(), &elem(&1, 1))
      assert Enum.sort(tiered) == Enum.sort(names -- ["listen"])
      assert Enum.uniq(tiered) == tiered
      assert "listen" in names
      refute "listen" in Hub.Setup.Allow.tools(:all)
      assert Enum.sort(Hub.Setup.Allow.tools(:all)) == Enum.sort(Hub.Setup.Antigravity.tools())

      assert Hub.Setup.Allow.tools(:read) == ~w(whoami agents status inbox channel)

      assert Hub.Setup.Allow.tools(:reply) -- Hub.Setup.Allow.tools(:read) ==
               ~w(answer progress hold)

      assert Hub.Setup.Allow.tools(:all) -- Hub.Setup.Allow.tools(:reply) ==
               ~w(ask tell note post cancel)
    end

    test "the tool descriptions and the MCP instructions are as they were" do
      ebin = Path.join(Path.dirname(Hub.Test.Helpers.client()), "ebin")

      term =
        ~s|%{"tools" => HubMcp.tools(), "listen" => HubMcpRouted.listen_tool(), | <>
          ~s|"instructions" => (for name <- ["x-claude", nil], push <- [true, false], | <>
          ~s|do: HubMcp.instructions(name, push)), "codex" => CodexPush.instructions(self())}|

      {out, 0} =
        System.cmd("elixir", [
          "-pa",
          ebin,
          "-e",
          "term = #{term}; " <>
            "IO.write(:crypto.hash(:sha256, JSON.encode!(term)) |> Base.encode16(case: :lower))"
        ])

      assert out == @texts_sha256,
             "HubMcp's tool descriptions, the listen tool, the MCP instructions or Codex's " <>
               "addition changed: this branch must not change them. Re-pin @texts_sha256 only " <>
               "in a change that means to, after reading the new text."
    end

    test "the explanation takes the hub's limits from the code" do
      text = Hub.Setup.Allow.explain(:all, Hub.Setup.Allow.limits())
      assert text =~ "The hub's limits are #{Hub.max_hops()} hops"
      assert text =~ "#{Hub.max_open_calls()} open calls"

      assert Hub.Setup.Allow.explain(:all, @limits) =~
               "3 hops, 20 open calls and 30 wakes an hour"

      assert Hub.Setup.Allow.explain(:all, %{@limits | wakes: 0}) =~ "; the wake cap is off."
      refute Hub.Setup.Allow.explain(:reply, @limits) =~ "hops"

      assert Hub.Setup.Allow.explain(:read, @limits) =~
               "those still meet that session's own permission settings, which by default ask you"
    end
  end

  describe "Claude Code: --hooks --allow-tools" do
    test "a dry run prints each rule and what they mean, and writes nothing", ctx do
      out = run(opts(ctx, %{hooks: :add, claude_allow: :reply, dry_run: true}))
      refute File.exists?(settings(ctx))
      refute File.exists?(Path.join(ctx.data, "hub-setup.json"))

      assert out =~
               "/home/.claude/settings.json: would add 8 rules to permissions.allow: " <>
                 Enum.join(Hub.Setup.Allow.rules(:reply), ", ")

      assert out =~
               "allow:  These rules let a session use the hub's own tools without asking you. " <>
                 "They do not allow what a request asks for: an edit, a command or a push still " <>
                 "meets that session's own rules and prompts. With them a session can answer " <>
                 "another agent while you are away. An allowed answer, progress or hold sends " <>
                 "what the session writes to the agent that asked, without you reading it first. " <>
                 "In Claude Code's auto mode an allowed tool call is not reviewed before it runs."

      assert out =~
               "allow:  hubctl hub.setup --hooks --no-allow-tools takes out the rules setup wrote."
    end

    test "each tier: exact names only, in permissions.allow of the settings file --hooks writes",
         ctx do
      for {tier, n} <- [read: 5, reply: 8, all: 13] do
        File.rm_rf!(Path.join(ctx.home, ".claude"))
        File.rm_rf!(ctx.data)
        out = run(opts(ctx, %{hooks: :add, claude_allow: tier}))
        assert allow(ctx) == Hub.Setup.Allow.rules(tier)
        assert length(allow(ctx)) == n
        assert Enum.all?(allow(ctx), &(&1 =~ ~r/\Amcp__hub__[a-z]+\z/))
        assert Map.keys(Jason.decode!(File.read!(settings(ctx)))["permissions"]) == ["allow"]

        assert record(ctx)["claude_allow"] == %{
                 "tier" => Atom.to_string(tier),
                 "file" => settings(ctx),
                 "tools" => Hub.Setup.Allow.tools(tier),
                 "wrote" => Hub.Setup.Allow.rules(tier),
                 # the file held no permissions: setup made it, and takes it out again
                 "made" => "permissions"
               }

        assert out =~ "added #{n} rules to permissions.allow"
      end
    end

    test "a person's rules stay: a hub rule written by hand is not setup's, a deny rule wins and is named; --no-allow-tools takes out exactly what setup wrote",
         ctx do
      run(opts(ctx, %{hooks: :add}))
      hooks = Jason.encode!(Jason.decode!(File.read!(settings(ctx)))["hooks"])

      put(
        settings(ctx),
        String.replace(
          @by_hand,
          ~s("model": "opus",),
          ~s("model": "opus",\n    "hooks": #{hooks},)
        )
      )

      before = File.read!(settings(ctx))

      out = run(opts(ctx, %{hooks: :add, claude_allow: :all}))
      added = Hub.Setup.Allow.rules(:all) -- ["mcp__hub__whoami"]
      assert allow(ctx) == ["Bash(ls)", "mcp__hub__whoami"] ++ added
      assert Jason.decode!(File.read!(settings(ctx)))["permissions"]["deny"] == ["mcp__hub__post"]
      assert record(ctx)["claude_allow"]["wrote"] == added
      assert out =~ "left as yours (setup did not write them): mcp__hub__whoami"

      assert out =~
               "your own rule mcp__hub__post in permissions.deny still wins: " <>
                 "Claude Code refuses that tool"

      # the file's own indentation for the lines added
      assert File.read!(settings(ctx)) =~ ~s(\n            "mcp__hub__agents",\n)

      dry = run(opts(ctx, %{hooks: :add, claude_allow: :off, dry_run: true}))
      assert dry =~ "would take out the 12 rules hubctl hub.setup --allow-tools wrote: "

      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert out =~ "took out the 12 rules hubctl hub.setup --allow-tools wrote"
      assert out =~ "left as yours (setup did not write them): mcp__hub__whoami"
      assert File.read!(settings(ctx)) == before
      refute Map.has_key?(record(ctx), "claude_allow")

      again = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert again =~ "no rules from hubctl hub.setup --allow-tools there; nothing to take out"
      assert File.read!(settings(ctx)) == before
    end

    test "after --allow-tools and --no-allow-tools the file is byte for byte as it was", ctx do
      run(opts(ctx, %{hooks: :add}))
      before = File.read!(settings(ctx))
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      assert File.read!(settings(ctx)) != before
      run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert File.read!(settings(ctx)) == before
    end

    test "a narrower choice takes out only what setup wrote beyond it; a rule taken out by hand comes back only when asked",
         ctx do
      run(opts(ctx, %{hooks: :add, claude_allow: :all}))
      out = run(opts(ctx, %{hooks: :add, claude_allow: :read}))
      assert allow(ctx) == Hub.Setup.Allow.rules(:read)
      assert out =~ "took out 8 rules an earlier --allow-tools wrote, not in this choice"
      assert record(ctx)["claude_allow"]["tier"] == "read"

      drop_rules(ctx, ["mcp__hub__inbox"])
      run(opts(ctx, %{hooks: :add}))
      refute "mcp__hub__inbox" in allow(ctx)
      run(opts(ctx, %{hooks: :add, claude_allow: :read}))
      assert "mcp__hub__inbox" in allow(ctx)
    end

    test "--hooks alone, a plain run and the refresh at hub start write no rule, also for a tool a later release added",
         ctx do
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      run(opts(ctx, %{hooks: :add}))
      before = File.read!(settings(ctx))
      run(opts(ctx, %{}))
      run(opts(ctx, %{hooks: :add}))
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(ctx.data, context) end)
      assert File.read!(settings(ctx)) == before

      # as if an older release recorded the choice before it had hold
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))

      older =
        put_in(record(ctx), ["claude_allow", "tools"], Hub.Setup.Allow.tools(:reply) -- ["hold"])

      older = update_in(older, ["claude_allow", "wrote"], &(&1 -- ["mcp__hub__hold"]))
      File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(older))
      drop_rules(ctx, ["mcp__hub__hold"])
      text = File.read!(settings(ctx))
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(ctx.data, context) end)
      run(opts(ctx, %{hooks: :add}))
      assert File.read!(settings(ctx)) == text
    end

    test "--remove-hooks takes the recorded rules out with the hooks; a hand-made one stays",
         ctx do
      put(settings(ctx), ~s({"permissions": {"allow": ["mcp__hub__whoami"]}}\n))
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      out = run(opts(ctx, %{hooks: :remove}))
      assert out =~ "took out the 7 rules hubctl hub.setup --allow-tools wrote"
      assert out =~ "left as yours (setup did not write them): mcp__hub__whoami"
      assert out =~ "\ndone\n"
      assert allow(ctx) == ["mcp__hub__whoami"]
      refute Map.has_key?(record(ctx), "claude_allow")
    end

    test "a permissions.allow that is not a list is refused, with nothing written, the hooks included",
         ctx do
      text = ~s({"permissions": {"allow": "all"}}\n)
      put(settings(ctx), text)

      for dry <- [false, true] do
        message = refused(opts(ctx, %{hooks: :add, claude_allow: :reply, dry_run: dry}))
        assert message =~ ~s(settings.json: its "permissions.allow" is not a list)
        assert File.read!(settings(ctx)) == text
      end

      refute File.exists?(Path.join(ctx.home, ".claude/skills/hub"))
    end

    test "only permissions.allow, never the server's name or a wildcard" do
      {:ok, new, added} = Hub.Setup.Hooks.add_allow(nil, Hub.Setup.Allow.rules(:all))
      assert added == Hub.Setup.Allow.rules(:all)
      doc = Jason.decode!(new)
      assert Map.keys(doc["permissions"]) == ["allow"]
      refute Enum.any?(doc["permissions"]["allow"], &(&1 in ["mcp__hub", "mcp__hub__*"]))
    end

    test "the text edit: exact bytes back; an empty container goes only when setup made it" do
      for {text, made} <- [
            {~s({"a":1}), "permissions"},
            {~s({"permissions":{}}), "allow"},
            {~s({\n  "permissions": {\n    "allow": []\n  }\n}\n), nil},
            {~s({\r\n  "x": [1]\r\n}\r\n), "permissions"},
            {~s({\n    "permissions": {\n        "deny": []\n    }\n}\n), "allow"}
          ] do
        assert Hub.Setup.Hooks.missing_container(text) == made
        {:ok, new, added} = Hub.Setup.Hooks.add_allow(text, ["mcp__hub__a", "mcp__hub__b"])
        assert added == ["mcp__hub__a", "mcp__hub__b"]
        assert get_in(Jason.decode!(new), ["permissions", "allow"]) == added
        assert Hub.Setup.Hooks.remove_allow(new, added, made) == {:ok, text, added}, text
      end

      # a person's own empty containers stay when setup did not make them
      for text <- [~s({"permissions":{"allow":[]}}), ~s({"permissions":{"allow":[]},"a":1})] do
        {:ok, new, added} = Hub.Setup.Hooks.add_allow(text, ["mcp__hub__a"])
        assert Hub.Setup.Hooks.remove_allow(new, added) == {:ok, text, added}
        assert Hub.Setup.Hooks.remove_allow(new, added, nil) == {:ok, text, added}
      end

      assert Hub.Setup.Hooks.add_allow(~s({"a":1}), ["mcp__hub__a"]) ==
               {:ok, ~s({"a":1,"permissions":{"allow":["mcp__hub__a"]}}), ["mcp__hub__a"]}
    end

    test "a CRLF settings file gets CRLF lines" do
      text = ~s({\r\n  "x": [1]\r\n}\r\n)
      {:ok, new, _} = Hub.Setup.Hooks.add_allow(text, ["mcp__hub__a"])

      assert new ==
               ~s({\r\n  "x": [1],\r\n  "permissions": {\r\n    "allow": [\r\n      "mcp__hub__a"\r\n    ]\r\n  }\r\n}\r\n)

      {:ok, newer, _} = Hub.Setup.Hooks.add_allow(new, ["mcp__hub__b"])
      assert newer =~ ~s(\r\n      "mcp__hub__a",\r\n      "mcp__hub__b"\r\n    ]\r\n)
      refute Regex.match?(~r/(?<!\r)\n/, newer)
    end

    test "a CRLF settings file through setup: no bare LF after the hooks and the rules", ctx do
      put(settings(ctx), ~s({\r\n  "model": "opus"\r\n}\r\n))
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      text = File.read!(settings(ctx))
      assert allow(ctx) == Hub.Setup.Allow.rules(:reply)
      refute Regex.match?(~r/(?<!\r)\n/, text)
      run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      refute Regex.match?(~r/(?<!\r)\n/, File.read!(settings(ctx)))
    end

    test "a person's own empty allow list and permissions object stay after --no-allow-tools",
         ctx do
      run(opts(ctx, %{hooks: :add}))
      doc = Jason.decode!(File.read!(settings(ctx)))

      for perms <- [%{}, %{"allow" => []}] do
        text = Jason.encode!(Map.put(doc, "permissions", perms), pretty: true) <> "\n"
        put(settings(ctx), text)
        run(opts(ctx, %{hooks: :add, claude_allow: :all}))
        assert allow(ctx) == Hub.Setup.Allow.rules(:all)
        run(opts(ctx, %{hooks: :add, claude_allow: :off}))
        assert File.read!(settings(ctx)) == text
      end
    end

    test "a permissions or allow key given twice is refused, with nothing written", ctx do
      for text <- [
            ~s({"permissions": 1, "permissions": {"allow": []}}\n),
            ~s({"permissions": {"allow": 1, "allow": []}}\n)
          ] do
        put(settings(ctx), text)
        assert {:error, why} = Hub.Setup.Hooks.permissions(text)
        assert why =~ "is there twice"
        message = refused(opts(ctx, %{hooks: :add, claude_allow: :reply}))
        assert message =~ "is there twice"
        assert File.read!(settings(ctx)) == text
        refute File.exists?(Path.join(ctx.data, "hub-setup.json"))
      end
    end
  end

  describe "Codex: --codex --allow-tools" do
    test "a dry run prints each table, writes nothing", ctx do
      out = run(opts(ctx, %{codex: :add, codex_allow: :reply, dry_run: true}))
      refute File.exists?(config(ctx))
      refute File.exists?(Path.join(ctx.data, "hub-setup.json"))

      assert out =~
               "/home/.codex/config.toml: would add approval_mode = \"approve\" for 8 hub tools:\n" <>
                 "    [mcp_servers.hub.tools.whoami]\n    approval_mode = \"approve\"\n\n" <>
                 "    [mcp_servers.hub.tools.agents]\n"

      assert out =~
               "allow:  These rules let a session use the hub's own tools without asking you."

      assert out =~ "hubctl hub.setup --codex --no-allow-tools takes out the rules setup wrote."
    end

    test "each table after the hub's; Codex's own tables stay and are named; --no-allow-tools takes out exactly what setup wrote",
         ctx do
      put(config(ctx), @codex_own)
      out = run(opts(ctx, %{codex: :add, codex_allow: :all}))
      text = File.read!(config(ctx))

      assert approvals(ctx) ==
               Map.merge(Map.new(Hub.Setup.Allow.tools(:all), &{&1, "approve"}), %{
                 "answer" => "prompt"
               })

      assert record(ctx)["codex_allow"]["wrote"] ==
               Hub.Setup.Allow.tools(:all) -- ["whoami", "answer"]

      assert out =~
               ~s(approval_mode = "approve" there from Codex's own prompt, left as yours: whoami)

      assert out =~ ~s(your own approval_mode = "prompt" for answer stays, and still wins)

      {:ok, line, nil} =
        Hub.Setup.Allow.doctor(
          :codex,
          config(ctx),
          Hub.Setup.Hooks.read(config(ctx)),
          record(ctx)["codex_allow"],
          "hubctl hub.setup"
        )

      assert line =~ ~s(your own approval_mode "prompt" for answer still wins)
      refute line =~ "taken out by hand"
      refute text =~ "default_tools_approval_mode"
      refute text =~ "approval_policy"
      refute text =~ "sandbox_mode"

      assert text =~
               "tool_timeout_sec = 630\n\n[mcp_servers.hub.tools.agents]\napproval_mode = \"approve\"\n"

      out = run(opts(ctx, %{codex: :add, codex_allow: :off}))
      assert out =~ "took out the 11 approvals hubctl hub.setup --allow-tools wrote"
      assert File.read!(config(ctx)) == @codex_own
      refute Map.has_key?(record(ctx), "codex_allow")
    end

    test "--remove-codex takes every approval out with the table, as before, and says which setup wrote",
         ctx do
      put(config(ctx), @codex_own)
      run(opts(ctx, %{codex: :add, codex_allow: :reply}))
      out = run(opts(ctx, %{codex: :remove}))
      assert out =~ "the 8 tool approvals Codex holds for it are part of it"

      assert out =~
               "of those, hubctl hub.setup --allow-tools wrote agents, status, inbox, channel, " <>
                 "progress, hold; any other is Codex's own record"

      refute File.read!(config(ctx)) =~ "mcp_servers.hub"
      refute Map.has_key?(record(ctx), "codex_allow")
    end

    test "a CRLF file keeps its line ending" do
      text = String.replace(Hub.Setup.CodexConfig.table(@client), "\n", "\r\n")
      {:ok, new, ["ask"]} = Hub.Setup.CodexConfig.add_approvals(text, ["ask"])
      assert new == text <> "\r\n[mcp_servers.hub.tools.ask]\r\napproval_mode = \"approve\"\r\n"
      assert Hub.Setup.CodexConfig.remove_approvals(new, ["ask"]) == {:ok, text, ["ask"]}
    end
  end

  describe "the record, the writers and the fixed words" do
    @first "These rules let a session use the hub's own tools without asking you. They do " <>
             "not allow what a request asks for: an edit, a command or a push still meets " <>
             "that session's own rules and prompts. "
    @auto " In Claude Code's auto mode an allowed tool call is not reviewed before it runs."
    @read_text @first <>
                 "With them a session can read its hub mail while you are away. They do not " <>
                 "allow answer, progress or hold: those still meet that session's own " <>
                 "permission settings, which by default ask you."
    @reply_text @first <>
                  "With them a session can answer another agent while you are away. An allowed " <>
                  "answer, progress or hold sends what the session writes to the agent that " <>
                  "asked, without you reading it first."
    @all_text @first <>
                "With them a session can answer another agent while you are away, and start " <>
                "requests to other agents by itself. An allowed answer, progress, hold, ask, " <>
                "tell, note or post sends what the session writes to other agents without you " <>
                "reading it first. The hub's limits are 3 hops, 20 open calls and 30 wakes an " <>
                "hour."

    test "the fixed words for each tier, for Claude Code and Codex, in a dry run and a real run",
         ctx do
      for {tier, codex_text} <- [read: @read_text, reply: @reply_text, all: @all_text],
          harness <- [:claude, :codex, :both],
          dry <- [true, false] do
        File.rm_rf!(Path.join(ctx.home, ".claude"))
        File.rm_rf!(ctx.codex)
        File.rm_rf!(ctx.data)

        claude = %{hooks: :add, claude_allow: tier}
        codex = %{codex: :add, codex_allow: tier}

        {extra, harnesses} =
          case harness do
            :claude -> {claude, [:claude]}
            :codex -> {codex, [:codex]}
            :both -> {Map.merge(claude, codex), [:claude, :codex]}
          end

        out = run(opts(ctx, Map.put(extra, :dry_run, dry)))
        # Codex has no auto mode: a Codex-only run leaves Claude Code's clause out
        text = if harness == :codex, do: codex_text, else: codex_text <> @auto
        refute harness == :codex and out =~ "auto mode"
        assert Hub.Setup.Allow.explain(tier, @limits, harnesses) == text
        assert out =~ "\nallow:  " <> text <> "\n", inspect({tier, harness, dry})
      end
    end

    test "a write that fails puts the record back as it was", ctx do
      run(opts(ctx, %{hooks: :add, claude_allow: :read}))
      text = File.read!(settings(ctx))

      prior = %{
        record(ctx)["claude_allow"]
        | "wrote" => Hub.Setup.Allow.rules(:read) ++ ["Bash(ls)"]
      }

      File.write!(
        Path.join(ctx.data, "hub-setup.json"),
        Jason.encode!(Map.put(record(ctx), "claude_allow", prior))
      )

      # the write fails after the plan passed, and after the record covered the new rules
      failing = fn _path, _old, _new -> {:error, "no space left on the device"} end

      message =
        refused(opts(ctx, %{hooks: :add, claude_allow: :all, allow_write: failing}))

      assert message =~ "stopped: "
      assert message =~ "no space left on the device"
      assert record(ctx)["claude_allow"] == prior
      assert File.read!(settings(ctx)) == text
    end

    test "a hand-edited record: only the hub's own rules are taken out; a record for another file is named, not edited, and dropped",
         ctx do
      run(opts(ctx, %{hooks: :add}))

      {:ok, text, _} =
        Hub.Setup.Hooks.add_allow(File.read!(settings(ctx)), [
          "Bash(git push:*)",
          "mcp__hub__inbox"
        ])

      put(settings(ctx), text)

      put_allow_record = fn key, value ->
        File.mkdir_p!(ctx.data)

        File.write!(
          Path.join(ctx.data, "hub-setup.json"),
          Jason.encode!(Map.put(record(ctx), key, value))
        )
      end

      put_allow_record.("claude_allow", %{
        "tier" => "read",
        "file" => settings(ctx),
        "tools" => ["inbox"],
        "wrote" => ["Bash(git push:*)", "mcp__hub__inbox", 7]
      })

      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert out =~ ~s|lists what is no hub rule, ignored: "Bash(git push:*)", 7|
      assert out =~ "took out the 1 rule hubctl hub.setup --allow-tools wrote: mcp__hub__inbox"
      assert allow(ctx) == ["Bash(git push:*)"]
      refute Map.has_key?(record(ctx), "claude_allow")

      # a record that names some other file: never edited
      notes = Path.join(ctx.home, "notes.json")
      put(notes, ~s({"permissions": {"allow": ["mcp__hub__inbox"]}}\n))
      put_allow_record.("claude_allow", %{"file" => notes, "wrote" => ["mcp__hub__inbox"]})
      before = File.read!(settings(ctx))
      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))

      assert out =~
               "notes.json, not for this file: setup does not edit that file; the rules it " <>
                 "wrote there stay (mcp__hub__inbox): take them out by hand if Claude Code " <>
                 "still reads that file; the record of them is dropped"

      assert File.read!(notes) == ~s({"permissions": {"allow": ["mcp__hub__inbox"]}}\n)
      assert File.read!(settings(ctx)) == before
      refute Map.has_key?(record(ctx), "claude_allow")

      {:ok, found, nil} = line(:claude, ctx, nil)
      assert found =~ "no hub tool is allowed"

      run(opts(ctx, %{codex: :add}))
      toml = Path.join(ctx.home, "x.toml")

      put(
        toml,
        Hub.Setup.CodexConfig.table(@client) <>
          "\n" <> Hub.Setup.CodexConfig.approval_table("ask")
      )

      put_allow_record.("codex_allow", %{"file" => toml, "wrote" => ["ask"]})
      out = run(opts(ctx, %{codex: :add, codex_allow: :off}))
      assert out =~ "x.toml, not for this file: setup does not edit that file"
      assert out =~ "the approvals it wrote there stay (ask): take them out by hand if Codex"
      assert File.read!(toml) =~ "[mcp_servers.hub.tools.ask]"
    end

    test "a choice recorded for another settings file: never edited, its rules named with their file",
         ctx do
      other = Path.join(ctx.home, "claude-b/settings.json")
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      a = File.read!(settings(ctx))

      # CLAUDE_CONFIG_DIR changed: this run writes the other file, and only that one
      out = run(opts(ctx, %{settings: other, hooks: :add, claude_allow: :read}))

      assert out =~
               "/home/.claude/settings.json, not for this file: setup does not edit that file; " <>
                 "the rules it wrote there stay (#{Enum.join(Hub.Setup.Allow.rules(:reply), ", ")})"

      assert File.read!(settings(ctx)) == a

      assert get_in(Jason.decode!(File.read!(other)), ["permissions", "allow"]) ==
               Hub.Setup.Allow.rules(:read)

      assert record(ctx)["claude_allow"]["file"] == other

      # back to the first file: the second is named, not edited
      b = File.read!(other)
      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert out =~ "claude-b/settings.json, not for this file: setup does not edit that file"
      assert File.read!(other) == b
      assert File.read!(settings(ctx)) == a
      refute Map.has_key?(record(ctx), "claude_allow")
    end

    test "a record naming a project's settings, or this file by another spelling, is not acted on",
         ctx do
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      text = File.read!(settings(ctx))
      project = Path.join(ctx.home, "proj/.claude/settings.json")
      put(project, ~s|{"permissions": {"allow": ["mcp__hub__inbox", "Bash(ls)"]}}\n|)
      dotted = Path.join(ctx.home, ".claude/../.claude/settings.json")

      for file <- [project, dotted] do
        rec = put_in(record(ctx), ["claude_allow", "file"], file)
        File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(rec))
        out = run(opts(ctx, %{hooks: :add, claude_allow: :off, dry_run: true}))
        assert out =~ "not for this file: setup does not edit that file", file
        assert out =~ "the record of them would be dropped"

        assert File.read!(project) ==
                 ~s|{"permissions": {"allow": ["mcp__hub__inbox", "Bash(ls)"]}}\n|

        assert File.read!(settings(ctx)) == text
      end
    end

    test "the rule writers refuse a read-only file; a recorded file that is a link to nothing is named, not read",
         ctx do
      run(opts(ctx, %{hooks: :add, codex: :add}))
      s = File.read!(settings(ctx))
      c = File.read!(config(ctx))

      for path <- [settings(ctx), config(ctx)], do: File.chmod!(path, 0o444)

      try do
        assert refused(opts(ctx, %{hooks: :add, claude_allow: :reply})) =~ "it is read-only"
        assert refused(opts(ctx, %{codex: :add, codex_allow: :reply})) =~ "it is read-only"
      after
        for path <- [settings(ctx), config(ctx)], do: File.chmod!(path, 0o644)
      end

      assert File.read!(settings(ctx)) == s
      assert File.read!(config(ctx)) == c
      refute Map.has_key?(record(ctx), "claude_allow")
      refute Map.has_key?(record(ctx), "codex_allow")

      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      old = Path.join(ctx.home, "old/settings.json")
      File.mkdir_p!(Path.dirname(old))
      File.ln_s!(Path.join(ctx.home, "gone.json"), old)
      rec = put_in(record(ctx), ["claude_allow", "file"], old)
      File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(rec))
      text = File.read!(settings(ctx))

      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert out =~ "/old/settings.json, not for this file: setup does not edit that file"
      assert File.read!(settings(ctx)) == text
      refute Map.has_key?(record(ctx), "claude_allow")
    end

    test "--codex alone, a plain run and the refresh write no approval, also for a tool a later release added",
         ctx do
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      run(opts(ctx, %{codex: :add}))
      before = File.read!(config(ctx))
      run(opts(ctx, %{}))
      run(opts(ctx, %{codex: :add}))
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(ctx.data, context) end)
      assert File.read!(config(ctx)) == before
      assert approvals(ctx) == %{}

      run(opts(ctx, %{codex: :add, codex_allow: :reply}))

      older =
        put_in(record(ctx), ["codex_allow", "tools"], Hub.Setup.Allow.tools(:reply) -- ["hold"])

      older = update_in(older, ["codex_allow", "wrote"], &(&1 -- ["hold"]))
      File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(older))

      {:ok, text, ["hold"]} =
        Hub.Setup.CodexConfig.remove_approvals(File.read!(config(ctx)), ["hold"])

      put(config(ctx), text)
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(ctx.data, context) end)
      run(opts(ctx, %{codex: :add}))
      assert File.read!(config(ctx)) == text

      assert {:warn, found, "hubctl hub.setup --codex --allow-tools"} =
               line(:codex, ctx, record(ctx)["codex_allow"])

      assert found =~
               "no rule for hold, which a later release added: a session asks before it uses it"
    end

    test "an upgrade, with the refresh through the real context: no rule, no approval", ctx do
      # the real context of a throwaway home; only what would reach outside it is replaced
      real = Hub.Setup.context(ctx.home, :link)
      assert real.claude_allow == nil
      assert real.codex_allow == nil

      rel3 = Path.join(Path.dirname(Path.dirname(ctx.rel)), "3/libexec")

      for {path, body} <- [
            {"bin/hubd", ""},
            {"bin/hub", ""},
            {"releases/start_erl.data", "18 v3"},
            {"skills/hub/SKILL.md", "skill 3"},
            {"amp/hub-inbox.ts", "plugin\n"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(rel3, path)))
        File.write!(Path.join(rel3, path), body)
      end

      outside =
        ~w(kind root link_root stable? client settings codex_home antigravity_config antigravity_cli
           claude_code amp claude claude_version claude_json amp_settings data_dir hub_limits)a

      context = fn home, mode ->
        Map.merge(
          Hub.Setup.context(home, mode),
          Map.take(opts(ctx, %{root: rel3, link_root: rel3}), outside)
        )
      end

      run(opts(ctx, %{hooks: :add, codex: :add}))
      s = File.read!(settings(ctx))
      c = File.read!(config(ctx))
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(ctx.data, context) end)
      run(opts(ctx, %{root: rel3, link_root: rel3, hooks: :add, codex: :add}))
      assert File.read!(settings(ctx)) == s
      assert File.read!(config(ctx)) == c
      refute Map.has_key?(record(ctx), "claude_allow")
      refute Map.has_key?(record(ctx), "codex_allow")
    end

    test "a person's deny on every hub tool and ask on the server: named by setup and doctor",
         ctx do
      run(opts(ctx, %{hooks: :add}))
      doc = Jason.decode!(File.read!(settings(ctx)))

      put(
        settings(ctx),
        Jason.encode!(
          Map.put(doc, "permissions", %{"deny" => ["mcp__hub__*"], "ask" => ["mcp__hub"]}),
          pretty: true
        )
      )

      out = run(opts(ctx, %{hooks: :add, claude_allow: :reply}))

      assert out =~
               "your own rule mcp__hub__* in permissions.deny still wins: " <>
                 "Claude Code refuses every hub tool"

      assert out =~
               "your own rule mcp__hub in permissions.ask still wins: " <>
                 "Claude Code still asks before every hub tool"

      assert {:ok, found, nil} = line(:claude, ctx, record(ctx)["claude_allow"])

      assert found =~
               "your own mcp__hub__* in permissions.deny, mcp__hub in permissions.ask still wins"

      assert {:ok, found, nil} = line(:claude, ctx)
      assert found =~ "rules setup did not write allow hub tools (yours)"
      assert found =~ "mcp__hub in permissions.ask still wins"
    end

    test "a Codex tool table with another key: named and left alone; doctor does not say none is allowed",
         ctx do
      text =
        Hub.Setup.CodexConfig.table(@client) <>
          "\n[mcp_servers.hub.tools.answer]\napproval_mode = \"approve\"\nnote = \"mine\"\n"

      assert {:error, why} = Hub.Setup.CodexConfig.add_approvals(text, ["ask"])
      assert why =~ "its [mcp_servers.hub.tools.answer] is not one approval_mode setup can read"
      assert Hub.Setup.CodexConfig.approval_modes(text) == {:error, why}
      assert Hub.Setup.CodexConfig.remove_approvals(text, ["answer"]) == {:error, why}

      put(config(ctx), text)
      assert {:skipped, found, nil} = line(:codex, ctx)
      refute found =~ "no hub tool is allowed"
      assert found =~ "cannot tell which hub tools are allowed"
    end
  end

  describe "the task's wiring, removals that cannot edit, and file shapes" do
    test "the flags reach the context as asked: Antigravity's choice only with --antigravity" do
      for {argv, want} <- [
            {["--hooks", "--allow-tools"], {false, :reply, nil}},
            {["--codex", "--allow-tools=all"], {false, nil, :all}},
            {["--hooks", "--codex", "--allow-tools=read"], {false, :read, :read}},
            {["--hooks", "--no-allow-tools"], {false, :off, nil}},
            {["--hooks"], {false, nil, nil}},
            {["--remove-hooks"], {false, nil, nil}},
            {["--antigravity"], {false, nil, nil}},
            {["--antigravity", "--allow-tools"], {true, nil, nil}},
            {["--antigravity", "--allow-tools=all"], {true, nil, nil}}
          ] do
        flags = argv |> Mix.Tasks.Hub.Setup.flags!() |> Mix.Tasks.Hub.Setup.context_flags()

        assert {flags[:antigravity_allow], flags[:claude_allow], flags[:codex_allow]} == want,
               inspect(argv)
      end
    end

    test "--hooks --allow-tools through the task's context records no Antigravity choice; the refresh writes no agy rule",
         ctx do
      agy = Path.join(ctx.home, ".gemini/antigravity-cli")
      File.mkdir_p!(agy)

      outside =
        ~w(kind root link_root stable? client settings codex_home antigravity_config antigravity_cli
           claude_code amp claude claude_version claude_json amp_settings data_dir hub_limits)a

      context = fn home, mode, flags ->
        Map.merge(Hub.Setup.context(home, mode, flags), Map.take(opts(ctx, %{}), outside))
      end

      for argv <- [["--hooks", "--allow-tools"], ["--codex", "--allow-tools=all"]] do
        flags = argv |> Mix.Tasks.Hub.Setup.flags!() |> Mix.Tasks.Hub.Setup.context_flags()
        capture_io(fn -> Hub.Setup.run(context.(ctx.home, :link, flags)) end)
        refute Map.has_key?(record(ctx), "allow_tools"), inspect(argv)
      end

      ExUnit.CaptureLog.capture_log(fn ->
        Hub.Setup.refresh(ctx.data, &context.(&1, &2, []))
      end)

      refute File.exists?(Path.join(agy, "settings.json"))

      # and the record's guard: an Antigravity choice without --antigravity is not kept
      run(opts(ctx, %{hooks: :add, antigravity_allow: true}))
      refute Map.has_key?(record(ctx), "allow_tools")
    end

    test "--remove-hooks with rules that cannot be taken out: the hooks go, a line names the rules left behind",
         ctx do
      run(opts(ctx, %{hooks: :add, claude_allow: :read}))

      broken =
        String.replace(File.read!(settings(ctx)), "{", ~s({\n  "permissions": 1,), global: false)

      put(settings(ctx), broken)

      out = run(opts(ctx, %{hooks: :remove}))

      assert out =~
               ~s(settings.json: its "permissions" is there twice; the rules --allow-tools wrote ) <>
                 "there stay (#{Enum.join(Hub.Setup.Allow.rules(:read), ", ")}), and so does the record of them"

      assert Jason.decode!(File.read!(settings(ctx)))["hooks"] == nil
      assert record(ctx)["claude_allow"]["wrote"] == Hub.Setup.Allow.rules(:read)

      # with the choice recorded for another file: that file is named too, and nothing dropped
      run(opts(ctx, %{hooks: :add}))
      other = Path.join(ctx.home, "claude-b/settings.json")
      rec = put_in(record(ctx), ["claude_allow", "file"], other)
      File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(rec))

      out = run(opts(ctx, %{hooks: :remove}))
      assert out =~ ~s(its "permissions" is there twice; nothing --allow-tools wrote is taken out)

      assert out =~
               "claude-b/settings.json, not for this file: setup does not edit that file; the " <>
                 "rules it wrote there stay"

      assert out =~ "; the record of them stays"
      assert Jason.decode!(File.read!(settings(ctx)))["hooks"] == nil
      assert record(ctx)["claude_allow"] == rec["claude_allow"]
    end

    test "--remove-codex with a choice recorded for another config.toml: named, that file untouched, the record dropped",
         ctx do
      run(opts(ctx, %{codex: :add, codex_allow: :reply}))
      other = Path.join(ctx.home, "codex-old/config.toml")
      put(other, File.read!(config(ctx)))
      rec = put_in(record(ctx), ["codex_allow", "file"], other)
      File.write!(Path.join(ctx.data, "hub-setup.json"), Jason.encode!(rec))

      out = run(opts(ctx, %{codex: :remove}))
      assert out =~ "codex-old/config.toml, not for this file: setup does not edit that file"
      assert out =~ "; the record of them is dropped"
      refute out =~ "of those, hubctl hub.setup --allow-tools wrote"
      refute Map.has_key?(record(ctx), "codex_allow")
      assert File.read!(other) =~ "[mcp_servers.hub.tools.answer]"
    end

    test "a rule taken out by hand, then --no-allow-tools: the others go, without an error",
         ctx do
      run(opts(ctx, %{hooks: :add}))
      before = File.read!(settings(ctx))
      run(opts(ctx, %{hooks: :add, claude_allow: :reply}))
      drop_rules(ctx, ["mcp__hub__inbox"])
      out = run(opts(ctx, %{hooks: :add, claude_allow: :off}))
      assert out =~ "took out the 7 rules hubctl hub.setup --allow-tools wrote"
      refute out =~ "mcp__hub__inbox"
      assert Jason.decode!(File.read!(settings(ctx))) == Jason.decode!(before)
    end

    test "JSON shapes: a nested permissions is not the one; an escaped key is; null or a list is refused; other items stay" do
      add = &Hub.Setup.Hooks.add_allow(&1, ["mcp__hub__a"])

      assert add.(~s({"x": {"permissions": {"allow": []}}})) ==
               {:ok,
                ~s({"x": {"permissions": {"allow": []}},"permissions":{"allow":["mcp__hub__a"]}}),
                ["mcp__hub__a"]}

      assert add.(~S({"permiss\u0069ons": {"allow": ["b"]}})) ==
               {:ok, ~S({"permiss\u0069ons": {"allow": ["b","mcp__hub__a"]}}), ["mcp__hub__a"]}

      for text <- [~s({"permissions": null}), ~s({"permissions": []})] do
        assert add.(text) == {:error, ~s(its "permissions" is not an object)}
      end

      assert add.(~s|{"permissions":{"allow":["Bash(ls)"]}}|) ==
               {:ok, ~s|{"permissions":{"allow":["Bash(ls)","mcp__hub__a"]}}|, ["mcp__hub__a"]}

      text = ~s|{"permissions":{"allow":[1,{"x":2},"Bash(ls)"]}}|
      {:ok, new, added} = add.(text)
      assert new == ~s|{"permissions":{"allow":[1,{"x":2},"Bash(ls)","mcp__hub__a"]}}|
      assert Hub.Setup.Hooks.remove_allow(new, added) == {:ok, text, added}
    end

    test "TOML shapes: tool settings setup cannot edit are refused; a comment and far tables are handled" do
      table = Hub.Setup.CodexConfig.table(@client)

      for text <- [
            "[mcp_servers]\nhub.tools.ask.approval_mode = \"approve\"\n" <> table,
            String.replace(
              table,
              "tool_timeout_sec = 630",
              "tool_timeout_sec = 630\ntools = { ask = { approval_mode = \"approve\" } }"
            ),
            String.replace(
              table,
              "tool_timeout_sec = 630",
              "tool_timeout_sec = 630\ntools.ask.approval_mode = \"approve\""
            ),
            table <> "\n[mcp_servers.hub.tools]\n",
            table <> "\n[[mcp_servers.hub.tools.ask]]\napproval_mode = \"approve\"\n"
          ] do
        assert {:error, why} = Hub.Setup.CodexConfig.add_approvals(text, ["inbox"]), text
        assert why =~ "nothing written"
      end

      # a comment line after the hub's table stays after the new tables, and comes back
      commented = table <> "# my note\n\n[profiles.x]\nmodel = \"o5\"\n"
      {:ok, new, ["inbox"]} = Hub.Setup.CodexConfig.add_approvals(commented, ["inbox"])
      assert new =~ "approval_mode = \"approve\"\n# my note\n"
      assert Hub.Setup.CodexConfig.remove_approvals(new, ["inbox"]) == {:ok, commented, ["inbox"]}

      # a file without a newline at its end gets one, and keeps it
      bare = String.trim_trailing(table)
      {:ok, new, _} = Hub.Setup.CodexConfig.add_approvals(bare, ["inbox"])

      assert Hub.Setup.CodexConfig.remove_approvals(new, ["inbox"]) ==
               {:ok, bare <> "\n", ["inbox"]}

      # an approval Codex wrote after another table: read, and taken out from there
      far =
        table <>
          "\n[profiles.x]\nmodel = \"o5\"\n\n[mcp_servers.hub.tools.ask]\napproval_mode = \"approve\"\n"

      assert Hub.Setup.CodexConfig.approval_modes(far) == {:ok, %{"ask" => "approve"}}

      assert Hub.Setup.CodexConfig.remove_approvals(far, ["ask"]) ==
               {:ok, table <> "\n[profiles.x]\nmodel = \"o5\"\n", ["ask"]}
    end
  end

  describe "hub.doctor's line" do
    defp line(harness, ctx, record \\ nil) do
      path = if harness == :claude, do: settings(ctx), else: config(ctx)

      Hub.Setup.Allow.doctor(
        harness,
        path,
        Hub.Setup.Hooks.read(path),
        record,
        "hubctl hub.setup"
      )
    end

    test "no rule: ok, each session asks", ctx do
      assert {:ok, found, nil} = line(:claude, ctx)

      assert found =~
               "no hub tool is allowed: each session asks before it uses a hub tool " <>
                 "(hubctl hub.setup --hooks --allow-tools allows the read and reply tools)"

      assert {:ok, found, nil} = line(:codex, ctx)
      assert found =~ "--codex --allow-tools allows the read and reply tools"
    end

    test "the chosen tier; a tool a later release added: warn; a rule taken out by hand and a person's own rule: named",
         ctx do
      put(settings(ctx), @by_hand)
      run(opts(ctx, %{hooks: :add, claude_allow: :all}))
      rec = record(ctx)["claude_allow"]
      assert {:ok, found, nil} = line(:claude, ctx, rec)

      assert found =~
               "the hub's read, reply and start tools are allowed " <>
                 "(13 rules, hubctl hub.setup --hooks --allow-tools=all)"

      assert found =~ "your own mcp__hub__post in permissions.deny still wins"

      older = %{
        rec
        | "tools" => rec["tools"] -- ["cancel"],
          "wrote" => rec["wrote"] -- ["mcp__hub__cancel"]
      }

      drop_rules(ctx, ["mcp__hub__cancel", "mcp__hub__note"])

      assert {:warn, found, "hubctl hub.setup --hooks --allow-tools=all"} =
               line(:claude, ctx, older)

      assert found =~
               "no rule for cancel, which a later release added: a session asks before it uses it"

      assert found =~ "taken out by hand, and left out: note"
    end

    test "rules setup did not write: ok, named as yours", ctx do
      put(settings(ctx), ~s({"permissions": {"allow": ["mcp__hub__answer", "mcp__hub__*"]}}))
      assert {:ok, found, nil} = line(:claude, ctx)

      assert found =~
               "permissions.allow holds mcp__hub__* (yours, not setup's): every hub tool is allowed"

      put(config(ctx), @codex_own)
      assert {:ok, found, nil} = line(:codex, ctx)
      assert found =~ ~s|Codex holds approval_mode "approve" from its own prompt (yours): whoami|
      assert found =~ ~s(your own approval_mode "prompt" for answer still wins)
    end
  end

  describe "the flags" do
    test "--allow-tools[=read|all] and --no-allow-tools go with --hooks or --codex" do
      flags = &Mix.Tasks.Hub.Setup.flags!/1
      choice = &Mix.Tasks.Hub.Setup.allow_choice/1

      assert flags.(["--hooks", "--allow-tools"]) == [hooks: true, allow_tools: true]
      assert flags.(["--codex", "--allow-tools=all"]) == [codex: true, allow_tools: "all"]
      assert flags.(["--hooks", "--allow-tools=read"]) == [hooks: true, allow_tools: "read"]
      assert flags.(["--hooks", "--no-allow-tools"]) == [hooks: true, allow_tools: false]

      assert flags.(["--antigravity", "--allow-tools=all"]) ==
               [antigravity: true, allow_tools: "all"]

      assert choice.(allow_tools: true) == :reply
      assert choice.(allow_tools: "read") == :read
      assert choice.(allow_tools: "all") == :all
      assert choice.(allow_tools: false) == :off
      assert choice.([]) == nil

      for argv <- [
            ["--allow-tools"],
            ["--allow-tools=all"],
            ["--hooks", "--allow-tools=start"],
            ["--hooks", "--allow-tools="],
            ["--no-allow-tools"],
            ["--antigravity", "--no-allow-tools"],
            ["--remove-hooks", "--no-allow-tools"],
            ["--remove-codex", "--allow-tools"],
            ["--hooks", "--allow-tools", "--no-allow-tools"],
            ["--hooks", "--antigravity", "--allow-tools=bogus"]
          ] do
        e = assert_raise Mix.Error, fn -> flags.(argv) end
        assert e.message =~ "[--allow-tools[=read|all] | --no-allow-tools]", inspect(argv)
      end

      e = assert_raise Mix.Error, fn -> flags.(["--antigravity", "--allow-tools=read"]) end
      assert e.message =~ "--allow-tools=read is for --hooks and --codex"

      # one flag for two harnesses in one run: refused, with the two runs to make instead
      for {argv, first, second} <- [
            {["--hooks", "--antigravity", "--allow-tools"], "--hooks --allow-tools",
             "--antigravity --allow-tools"},
            {["--hooks", "--codex", "--antigravity", "--allow-tools=all"],
             "--hooks --codex --allow-tools=all", "--antigravity --allow-tools"},
            {["--codex", "--antigravity", "--allow-tools=read"], "--codex --allow-tools=read",
             "--antigravity"},
            {["--hooks", "--antigravity", "--no-allow-tools"], "--hooks --no-allow-tools",
             "--antigravity"}
          ] do
        e = assert_raise Mix.Error, fn -> flags.(argv) end

        if "--no-allow-tools" in argv do
          assert e.message =~ "--no-allow-tools is for --hooks, not for --antigravity. Run them"
          refute e.message =~ "allows every hub tool"
        else
          assert e.message =~ "and another for --antigravity (there it allows every hub tool)"
        end

        assert e.message =~ "Run them one at a time:\n"
        assert e.message =~ " #{first}\n", inspect(argv)
        assert String.ends_with?(e.message, " #{second}"), inspect(argv)
      end

      # the refused line's other options go with the runs, each to the one it applies to:
      # pasted, a --dry-run line must stay a dry run
      for {extra, first, second} <- [
            {["--dry-run"], "--hooks --allow-tools --dry-run",
             "--antigravity --allow-tools --dry-run"},
            {["--copy"], "--hooks --allow-tools --copy", "--antigravity --allow-tools --copy"},
            {["--force"], "--hooks --allow-tools --force", "--antigravity --allow-tools --force"},
            {["--rearm"], "--hooks --allow-tools --rearm", "--antigravity --allow-tools"},
            {["--no-rearm"], "--hooks --allow-tools --no-rearm", "--antigravity --allow-tools"},
            {["--listen"], "--hooks --allow-tools", "--antigravity --allow-tools --listen"},
            {["--no-listen"], "--hooks --allow-tools", "--antigravity --allow-tools --no-listen"},
            {["--no-listen", "--dry-run", "--force", "--rearm", "--copy"],
             "--hooks --allow-tools --rearm --copy --force --dry-run",
             "--antigravity --allow-tools --no-listen --copy --force --dry-run"}
          ] do
        argv = ["--hooks", "--antigravity", "--allow-tools" | extra]
        e = assert_raise Mix.Error, fn -> flags.(argv) end
        command = Hub.CLI.command("hub.setup")
        assert e.message =~ "  #{command} #{first}\n", inspect(argv)
        assert String.ends_with?(e.message, "  #{command} #{second}"), inspect(argv)
      end

      # --no-allow-tools: the second run keeps what applies to it, with no --allow-tools
      e =
        assert_raise Mix.Error, fn ->
          flags.(["--codex", "--antigravity", "--no-allow-tools", "--listen", "--dry-run"])
        end

      assert e.message =~ " --codex --no-allow-tools --dry-run\n"
      assert String.ends_with?(e.message, " --antigravity --listen --dry-run")
    end
  end
end
