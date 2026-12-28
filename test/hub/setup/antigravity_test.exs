defmodule Hub.Setup.AntigravityTest do
  # Every case runs on a throwaway home and fake release under tmp_dir: never ~/.gemini.
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @client "/prefix/bin/hub"

  # how a user's file looks: two servers of another tool, and a key of its own
  @theirs """
  {
    "mcpServers": {
      "alpha": {
        "command": "/opt/alpha",
        "args": [
          "serve"
        ]
      },
      "beta": {
        "url": "https://beta.invalid/mcp"
      }
    },
    "extra": true
  }
  """

  @ours %{
    "command" => @client,
    "args" => ["mcp", "--harness", "antigravity"],
    "timeoutSeconds" => 630
  }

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

    %{home: home, rel: rel, config: Path.join(home, ".gemini/config")}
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
        codex_home: Path.join(ctx.home, ".codex"),
        antigravity_config: ctx.config,
        antigravity_cli: Path.join(ctx.home, ".gemini/antigravity-cli"),
        # Claude Code found, whatever this machine has
        claude_code: "~/.claude",
        amp: nil,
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

  defp at(ctx), do: Hub.CLI.home(ctx.config)
  defp mcp(ctx), do: Path.join(ctx.config, "mcp_config.json")
  defp hooks(ctx), do: Path.join(ctx.config, "hooks.json")
  defp skill(ctx), do: Path.join(ctx.config, "skills/hub")
  defp claude_skill(ctx), do: Path.join(ctx.home, ".claude/skills/hub")
  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp put(path, text, mode \\ 0o644) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    File.chmod!(path, mode)
  end

  defp servers(ctx), do: Jason.decode!(File.read!(mcp(ctx)), objects: :ordered_objects)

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
  defp refused_alike(ctx, extra) do
    before = tree(ctx)
    message = refused(opts(ctx, extra))
    assert tree(ctx) == before
    assert refused(opts(ctx, Map.put(extra, :dry_run, true))) == message
    assert tree(ctx) == before
    message
  end

  describe "found or not" do
    test "a plain run says nothing about Antigravity without ~/.gemini/config", ctx do
      out = run(opts(ctx, %{}))
      refute out =~ "antigravity: "
      refute out =~ "mcp_config.json"
      refute File.exists?(Path.join(ctx.home, ".gemini"))
    end

    test "--antigravity without ~/.gemini/config: not found, no folder made, the rest runs",
         ctx do
      File.mkdir_p!(Path.join(ctx.home, ".gemini"))
      out = run(opts(ctx, %{antigravity: :add}))

      assert out =~
               "antigravity: not found (no #{at(ctx)}, the folder Antigravity makes at " <>
                 "install): nothing written for it"

      refute File.exists?(ctx.config)
      assert File.read_link(claude_skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "not found"
      assert out =~ "nothing to remove"
      refute File.exists?(ctx.config)
    end
  end

  test "the first state, an empty mcp_config.json: the server is added, the mode kept, the skill linked; a second run changes nothing",
       ctx do
    put(mcp(ctx), "")
    out = run(opts(ctx, %{antigravity: :add}))

    assert File.read!(mcp(ctx)) ==
             """
             {
               "mcpServers": {
                 "hub": {
                   "command": "/prefix/bin/hub",
                   "args": [
                     "mcp",
                     "--harness",
                     "antigravity"
                   ],
                   "timeoutSeconds": 630
                 }
               }
             }
             """

    assert mode(mcp(ctx)) == 0o644
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.read_link(claude_skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
    assert File.exists?(hooks(ctx))

    assert out =~
             "antigravity: #{at(ctx)}/mcp_config.json: added mcpServers.hub:\n    {\n" <>
               ~s|      "command": "/prefix/bin/hub",|

    assert out =~ "#{at(ctx)}/skills/hub -> #{ctx.rel}/skills/hub (linked)"

    assert out =~ "antigravity: #{at(ctx)}/hooks.json: added the hook \"hub\":"

    assert out =~ "restart open agy sessions to be sure"
    refute out =~ "Antigravity App"
    # the restart line for Claude Code is about its own skill, which this run also linked
    assert out =~ "Restart Claude Code to pick these up."

    before = tree(ctx)
    again = run(opts(ctx, %{antigravity: :add}))
    assert tree(ctx) == before
    assert again =~ "#{at(ctx)}/mcp_config.json: the hub's MCP server is there already"
    assert again =~ "#{at(ctx)}/skills/hub -> #{ctx.rel}/skills/hub (already there)"
    refute again =~ "restart open agy sessions"
    refute again =~ "Restart Claude Code"
  end

  test "a file of only whitespace holds no entries; a missing one is made 0600", ctx do
    put(mcp(ctx), " \n\t\n")
    run(opts(ctx, %{antigravity: :add}))
    assert Jason.decode!(File.read!(mcp(ctx))) == %{"mcpServers" => %{"hub" => @ours}}

    File.rm!(mcp(ctx))
    run(opts(ctx, %{antigravity: :add}))
    assert Jason.decode!(File.read!(mcp(ctx))) == %{"mcpServers" => %{"hub" => @ours}}
    assert mode(mcp(ctx)) == 0o600
  end

  test "next to other servers: they and their order stay, and --remove-antigravity gives the file back",
       ctx do
    put(mcp(ctx), @theirs, 0o640)
    run(opts(ctx, %{antigravity: :add}))

    doc = servers(ctx)
    assert Enum.map(doc.values, &elem(&1, 0)) == ["mcpServers", "extra"]
    assert Enum.map(doc["mcpServers"].values, &elem(&1, 0)) == ["alpha", "beta", "hub"]
    assert Jason.decode!(File.read!(mcp(ctx)))["mcpServers"]["hub"] == @ours
    assert mode(mcp(ctx)) == 0o640

    out = run(opts(ctx, %{antigravity: :remove}))
    # @theirs is in Jason's layout, so it comes back to the byte
    assert File.read!(mcp(ctx)) == @theirs
    assert mode(mcp(ctx)) == 0o640
    assert out =~ "antigravity: #{at(ctx)}/mcp_config.json: removed mcpServers.hub\n"
    # the hook went with it, and the hooks.json it made
    assert out =~ "#{at(ctx)}/hooks.json: removed the hook \"hub\" (it is empty now: deleted)"
    refute File.exists?(hooks(ctx))
    assert out =~ "#{at(ctx)}/skills/hub: removed a link to"
    assert out =~ ~r/\ndone\n\z/
    refute File.exists?(skill(ctx))
    # --remove-antigravity does nothing else
    assert File.read_link(claude_skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
  end

  test "a file in another layout is rewritten in Jason's, meaning the same; one that needs no change is not touched",
       ctx do
    compact = ~s({"mcpServers":{"alpha":{"command":"/opt/alpha","env":{"K":"\\u00e9"}}}})
    put(mcp(ctx), compact)
    run(opts(ctx, %{antigravity: :add}))

    assert Jason.decode!(File.read!(mcp(ctx))) == %{
             "mcpServers" => %{
               "alpha" => %{"command" => "/opt/alpha", "env" => %{"K" => "é"}},
               "hub" => @ours
             }
           }

    # ours, written by hand in one line: the same entry, so nothing to write
    by_hand =
      ~s({"mcpServers":{"hub":{"timeoutSeconds":630,"args":["mcp","--harness","antigravity"],"command":"#{@client}"}}})

    put(mcp(ctx), by_hand)
    out = run(opts(ctx, %{antigravity: :add}))
    assert File.read!(mcp(ctx)) == by_hand
    assert out =~ "the hub's MCP server is there already"
  end

  describe "the entry of an earlier setup, without a limit for a tool call" do
    defp hub_entry!(ctx, extra) do
      hub = @ours |> Map.delete("timeoutSeconds") |> Map.merge(extra)
      put(mcp(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => hub}, "extra" => 1}))
      hub
    end

    defp hub_now(ctx), do: Jason.decode!(File.read!(mcp(ctx)))["mcpServers"]["hub"]

    test "gets it from --antigravity, after a dry run that says so; then nothing more", ctx do
      hub_entry!(ctx, %{})
      before = tree(ctx)
      out = run(opts(ctx, %{}))
      assert out =~ "the hub MCP server of an earlier setup, without timeoutSeconds"
      assert out =~ "no hub hook (hubctl hub.setup --antigravity adds it)"
      assert out =~ "--antigravity sets the tool timeout"
      refute out =~ "would refuse"

      # a plain run writes nothing here
      assert File.read!(mcp(ctx)) == elem(before[mcp(ctx)], 2)
      out = run(opts(ctx, %{antigravity: :add, dry_run: true}))

      assert out =~
               "mcp_config.json: would set the tool timeout of mcpServers.hub (it was missing"

      assert out =~ ~s("timeoutSeconds": 630)
      assert File.read!(mcp(ctx)) == elem(before[mcp(ctx)], 2)

      out = run(opts(ctx, %{antigravity: :add}))
      assert out =~ "mcp_config.json: set the tool timeout of mcpServers.hub (it was missing"
      assert out =~ "restart open agy sessions"
      # the entries survive an upgrade; that a later release adds nothing is not promised
      refute out =~ "needs no step"
      assert out =~ "`hub doctor` says so and this command adds it"
      assert hub_now(ctx) == @ours
      assert Jason.decode!(File.read!(mcp(ctx)))["extra"] == 1

      assert run(opts(ctx, %{antigravity: :add})) =~ "the hub's MCP server is there already"
    end

    test "is still the hub's: named by --remove, taken out by --remove-antigravity", ctx do
      hub_entry!(ctx, %{})
      assert run(opts(ctx, %{mode: :remove})) =~ "hubctl hub.setup --remove-antigravity"
      assert hub_now(ctx)
      assert run(opts(ctx, %{antigravity: :remove})) =~ "removed mcpServers.hub"
      assert hub_now(ctx) == nil
    end

    test "--listen replaces it, with the limit off", ctx do
      hub_entry!(ctx, %{})
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      assert %{"timeoutSeconds" => -1, "tools" => _} = hub_now(ctx)
    end

    test "the refresh at a hub start mends the skill link and leaves the entry alone", ctx do
      put(mcp(ctx), "")
      run(opts(ctx, %{antigravity: :add}))
      hub_entry!(ctx, %{})
      before = File.read!(mcp(ctx))
      File.rm!(skill(ctx))
      File.ln_s!(Path.join(ctx.tmp_dir, "Cellar/agent-hub/1/libexec/skills/hub"), skill(ctx))

      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      data = Path.join(ctx.tmp_dir, "data")
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)

      assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}
      assert File.read!(mcp(ctx)) == before
    end

    test "the limit goes into that entry alone: the rest of the file as it was", ctx do
      text = fn limit ->
        """
        {
          "mcpServers": {
            "alpha": {
              "command": "/opt/alpha"
            },
            "hub": {
              "command": "#{@client}",
              "args": [
                "mcp",
                "--harness",
                "antigravity"
              ]#{limit}
            },
            "beta": {
              "url": "https://example.com/mcp"
            }
          },
          "extra": 1
        }
        """
      end

      put(mcp(ctx), text.(""))
      run(opts(ctx, %{antigravity: :add}))
      assert File.read!(mcp(ctx)) == text.(~s(,\n      "timeoutSeconds": 630))
    end

    test "0 is Antigravity's default: as if the limit were missing", ctx do
      hub_entry!(ctx, %{"timeoutSeconds" => 0})
      assert run(opts(ctx, %{})) =~ "of an earlier setup, without timeoutSeconds or with 0"
      assert run(opts(ctx, %{antigravity: :add})) =~ "set the tool timeout of mcpServers.hub"
      assert hub_now(ctx) == @ours

      hub_entry!(ctx, %{"timeoutSeconds" => 0})
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      assert %{"timeoutSeconds" => -1, "tools" => _} = hub_now(ctx)
    end

    test "a limit of the user's own stays", ctx do
      for seconds <- [900, 60, -1] do
        hub = hub_entry!(ctx, %{"timeoutSeconds" => seconds})
        out = run(opts(ctx, %{antigravity: :add}))
        assert out =~ "the hub's MCP server is there already"
        assert hub_now(ctx) == hub
      end
    end

    test "--listen refuses to turn off a number of the user's own, and says what is enough",
         ctx do
      listen = %{antigravity: :add, antigravity_listen: true}

      for seconds <- [900, 60] do
        hub_entry!(ctx, %{"timeoutSeconds" => seconds})
        message = refused_alike(ctx, listen)
        assert message =~ "mcpServers.hub has a timeoutSeconds of your own (#{seconds})"
        assert message =~ "take the timeoutSeconds line out and run this again"
        # that would take the tool rules out too
        refute message =~ "--remove-antigravity"
      end

      # done as it says
      hub_entry!(ctx, %{})
      run(opts(ctx, listen))
      assert %{"timeoutSeconds" => -1, "tools" => _} = hub_now(ctx)

      # their own -1 is what --listen writes
      hub_entry!(ctx, %{"timeoutSeconds" => -1})
      run(opts(ctx, listen))
      assert %{"timeoutSeconds" => -1, "tools" => _} = hub_now(ctx)
    end

    test "any other limit is named, by a plain run and by each refusal; still the hub's", ctx do
      why = "the timeoutSeconds of mcpServers.hub is not a whole number above 0 (or -1, no limit)"

      for bad <- ["630", nil, %{"call" => 630}, 630.5, -5] do
        hub_entry!(ctx, %{"timeoutSeconds" => bad})
        out = run(opts(ctx, %{}))
        assert out =~ "the hub MCP server is there, with a wrong timeoutSeconds"
        assert out =~ "--antigravity would refuse: #{why}"

        for listen <- [false, true] do
          message = refused_alike(ctx, %{antigravity: :add, antigravity_listen: listen})
          assert message =~ "mcp_config.json: #{why}; write it as \"timeoutSeconds\": 630, or"
          refute message =~ "is not what --antigravity writes"
        end
      end
    end

    test "--remove-antigravity takes the entry out whatever its limit", ctx do
      for limit <- [900, 0, -1, "630", nil] do
        hub_entry!(ctx, %{"timeoutSeconds" => limit})
        assert run(opts(ctx, %{mode: :remove})) =~ "hubctl hub.setup --remove-antigravity"
        assert run(opts(ctx, %{antigravity: :remove})) =~ "removed mcpServers.hub"
        assert hub_now(ctx) == nil
      end
    end
  end

  test "a removal that leaves no server makes the file empty again, as Antigravity made it",
       ctx do
    put(mcp(ctx), "")
    run(opts(ctx, %{antigravity: :add}))
    out = run(opts(ctx, %{antigravity: :remove, dry_run: true}))
    assert out =~ "would remove mcpServers.hub (it would be empty again)"
    assert out =~ "dry run: nothing changed"
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}

    out = run(opts(ctx, %{antigravity: :remove}))
    assert File.read!(mcp(ctx)) == ""
    assert out =~ "removed mcpServers.hub (it is empty again, as Antigravity made it)"
    refute File.exists?(skill(ctx))

    out = run(opts(ctx, %{antigravity: :remove}))
    assert out =~ "#{at(ctx)}/mcp_config.json: no hub MCP server there"
    assert out =~ "#{at(ctx)}/skills/hub: nothing there"
  end

  test "--dry-run prints the entry, writes nothing, and makes no folder", ctx do
    File.mkdir_p!(ctx.config)
    before = tree(ctx)
    out = run(opts(ctx, %{antigravity: :add, dry_run: true}))
    assert tree(ctx) == before
    assert out =~ "#{at(ctx)}/mcp_config.json: would add mcpServers.hub:\n    {"
    assert out =~ ~s|"command": "/prefix/bin/hub"|
    assert out =~ "#{at(ctx)}/skills/hub -> #{ctx.rel}/skills/hub (would be linked)"
    assert out =~ "#{at(ctx)}/hooks.json: would add the hook \"hub\":"
    refute out =~ "restart open agy sessions"
    assert out =~ "dry run: nothing changed"
  end

  test "an mcpServers.hub that is not ours: refused with and without --dry-run, both shown, nothing written",
       ctx do
    put(
      mcp(ctx),
      ~s({"mcpServers": {"hub": {"command": "/somewhere/else/hub", "args": ["mcp"]}}})
    )

    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ "changed nothing:"

    assert message =~
             "mcp_config.json: mcpServers.hub is there and is not what --antigravity writes"

    assert message =~ ~s|"command": "/somewhere/else/hub"|
    assert message =~ ~s|"command": "/prefix/bin/hub"|
    assert message =~ "Edit it or take it out by hand."
    refute File.exists?(skill(ctx))
    refute File.exists?(claude_skill(ctx))

    # a plain run says so, and which flag would refuse
    out = run(opts(ctx, %{}))
    assert out =~ "an mcpServers.hub that is not what --antigravity writes"
    assert out =~ "--antigravity would refuse"

    # it does not run a client named hub with our arguments: a removal leaves it
    before = File.read!(mcp(ctx))
    out = run(opts(ctx, %{antigravity: :remove}))
    assert File.read!(mcp(ctx)) == before
    assert out =~ "not the hub's, left alone"
  end

  test "another install's entry is the hub's: refused on add, with the flag that takes it out, and removed",
       ctx do
    other = %{"command" => "/old/place/bin/hub", "args" => ["mcp", "--harness", "antigravity"]}
    put(mcp(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => other}}))
    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ "It runs a client named hub: --remove-antigravity takes it out."

    run(opts(ctx, %{antigravity: :remove}))
    assert File.read!(mcp(ctx)) == ""
    run(opts(ctx, %{antigravity: :add}))
    assert Jason.decode!(File.read!(mcp(ctx)))["mcpServers"]["hub"] == @ours
  end

  test "a file that is not a JSON object, or whose mcpServers is not one, is refused", ctx do
    for {text, why} <- [
          {"[]", "it is not a JSON object"},
          {"{not json", "it is not valid JSON (byte 1)"},
          {~s({"mcpServers": []}), ~s|its "mcpServers" is not an object|}
        ] do
      put(mcp(ctx), text)
      assert refused_alike(ctx, %{antigravity: :add}) =~ "mcp_config.json: " <> why
    end
  end

  test "a refusal does not show the values of a foreign entry's env or headers", ctx do
    entry = %{"command" => "/x/hub", "env" => %{"TOKEN" => "s3cret-value"}}
    put(mcp(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => entry}}))
    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ ~s|"TOKEN": "(hidden)"|
    refute message =~ "s3cret-value"
  end

  test "a refusal shows a foreign server's command, other values only as --antigravity writes them",
       ctx do
    entry =
      Map.merge(@ours, %{
        "args" => ["mcp", "--api-key=s3cret-arg"],
        "url" => "https://t:s3cret-url@x"
      })

    put(mcp(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => entry}}))
    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ ~s|"command": #{Jason.encode!(@ours["command"])}|
    assert message =~ ~s|"args": "…"|
    assert message =~ ~s|"url": "…"|
    refute message =~ "s3cret"

    put(mcp(ctx), "")

    put(
      hooks(ctx),
      ~s({"hub": {"Stop": [{"command": "curl -H 'Authorization: s3cret-hook' x"}]}}\n)
    )

    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ ~s|"Stop": "…"|
    refute message =~ "s3cret"
  end

  test "a broken hooks.json refuses a removal too: nothing is changed", ctx do
    put(mcp(ctx), "")
    run(opts(ctx, %{antigravity: :add}))
    put(hooks(ctx), "{broken")
    message = refused_alike(ctx, %{antigravity: :remove})
    assert message =~ "hooks.json: it is not valid JSON"
  end

  test "the refresh at hub start repairs the link once it is there, and never adds it", ctx do
    put(mcp(ctx), "")
    run(opts(ctx, %{antigravity: :add}))
    data = Path.join(ctx.tmp_dir, "data")
    context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end

    File.rm!(skill(ctx))
    File.ln_s!(Path.join(ctx.tmp_dir, "Cellar/agent-hub/1/libexec/skills/hub"), skill(ctx))
    ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
    assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}

    File.rm!(skill(ctx))
    ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
    refute File.exists?(skill(ctx))
  end

  test "links: through a link to the user's own file it writes the file; a dangling one is refused",
       ctx do
    own = Path.join(ctx.tmp_dir, "dotfiles/mcp_config.json")
    put(own, @theirs)
    File.mkdir_p!(ctx.config)
    File.ln_s!(own, mcp(ctx))
    run(opts(ctx, %{antigravity: :add}))
    assert {:ok, ^own} = File.read_link(mcp(ctx))
    assert Jason.decode!(File.read!(own))["mcpServers"]["hub"] == @ours

    File.rm!(mcp(ctx))
    File.ln_s!(Path.join(ctx.tmp_dir, "nowhere.json"), mcp(ctx))
    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ "nowhere.json, which is not there; nothing written"
  end

  test "a hooks.json that is a link and is left empty is kept, {} written through it", ctx do
    own = Path.join(ctx.tmp_dir, "dotfiles/hooks.json")
    put(own, "{}\n")
    File.mkdir_p!(ctx.config)
    File.ln_s!(own, hooks(ctx))
    run(opts(ctx, %{antigravity: :add}))
    assert Jason.decode!(File.read!(own))["hub"]

    dry = run(opts(ctx, %{antigravity: :remove, dry_run: true}))
    assert dry =~ ~s|would remove the hook "hub" (it would be empty: a link, so kept)|

    out = run(opts(ctx, %{antigravity: :remove}))
    assert out =~ ~s|removed the hook "hub" (it is empty now: a link, so kept)|
    refute out =~ "(it is empty now: deleted)"
    assert {:ok, ^own} = File.read_link(hooks(ctx))
    assert File.read!(own) == "{}\n"
  end

  test "a read-only file is refused, on a dry run too", ctx do
    put(mcp(ctx), @theirs, 0o444)
    message = refused_alike(ctx, %{antigravity: :add})
    assert message =~ "mcp_config.json: it is read-only"
  end

  test "a client path that changes with each version is refused", ctx do
    File.mkdir_p!(ctx.config)

    message =
      refused_alike(ctx, %{
        antigravity: :add,
        stable?: false,
        client: Path.join(ctx.rel, "bin/hub")
      })

    assert message =~ "a path that changes with each version"
    assert message =~ "hub.setup --antigravity from the installed hubctl"

    # the preview names both files
    o = opts(ctx, %{antigravity: :add, stable?: false, client: Path.join(ctx.rel, "bin/hub")})
    out = capture_io(fn -> assert_raise Mix.Error, fn -> Hub.Setup.run(o) end end)

    for file <- ["mcp_config.json", "hooks.json"],
        do: assert(out =~ "#{at(ctx)}/#{file}: not planned without a version-free client")
  end

  describe "the skill link" do
    test "a skills/hub of the user's own is refused by --antigravity and never touched by a plain run",
         ctx do
      File.mkdir_p!(skill(ctx))
      File.write!(Path.join(skill(ctx), "SKILL.md"), "mine")

      message = refused_alike(ctx, %{antigravity: :add})
      assert message =~ "#{at(ctx)}/skills/hub holds a directory (1 entries)"

      out = run(opts(ctx, %{}))
      refute out =~ "#{at(ctx)}/skills/hub"
      assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "mine"

      out = run(opts(ctx, %{antigravity: :remove}))

      assert out =~
               "#{at(ctx)}/skills/hub: left alone, a directory (1 entries) (not a link of this hub's)"

      assert File.read!(Path.join(skill(ctx), "SKILL.md")) == "mine"
    end

    test "a plain run keeps it current and only --remove-antigravity takes it away", ctx do
      put(mcp(ctx), "")
      run(opts(ctx, %{antigravity: :add}))

      # a link into a version that is gone, as an older setup left it
      File.rm!(skill(ctx))
      File.ln_s!(Path.join(ctx.tmp_dir, "Cellar/agent-hub/1/libexec/skills/hub"), skill(ctx))
      out = run(opts(ctx, %{}))
      assert out =~ "#{at(ctx)}/skills/hub -> #{ctx.rel}/skills/hub (replaced a link to"
      assert File.read_link(skill(ctx)) == {:ok, Path.join(ctx.rel, "skills/hub")}

      hook = File.read!(hooks(ctx))

      for dry_run <- [true, false] do
        out = run(opts(ctx, %{mode: :remove, dry_run: dry_run}))
        assert out =~ "hubctl hub.setup --remove-antigravity"
        refute out =~ "hubctl hub.setup --remove-opencode"
        refute out =~ Hub.CLI.home(skill(ctx))
        assert File.exists?(claude_skill(ctx)) == dry_run
        assert File.read_link!(skill(ctx)) == Path.join(ctx.rel, "skills/hub")
        assert File.read!(hooks(ctx)) == hook
        assert Jason.decode!(File.read!(mcp(ctx)))["mcpServers"]["hub"] == @ours
      end

      run(opts(ctx, %{antigravity: :remove}))
      refute File.exists?(skill(ctx))
      refute run(opts(ctx, %{mode: :remove})) =~ "hubctl hub.setup --remove-antigravity"
    end
  end

  describe "the hook" do
    test "added as the hook \"hub\" on PreInvocation and Stop, next to the user's; removed again",
         ctx do
      theirs =
        ~s({"lint": {"PostToolUse": [{"matcher": "*", "hooks": [{"command": "./lint.sh"}]}]}}\n)

      put(hooks(ctx), theirs)
      out = run(opts(ctx, %{antigravity: :add}))

      doc = Jason.decode!(File.read!(hooks(ctx)), objects: :ordered_objects)
      assert Enum.map(doc.values, &elem(&1, 0)) == ["lint", "hub"]

      handler = %{
        "type" => "command",
        "command" => "/prefix/bin/hub antigravity-hook",
        "timeout" => 5
      }

      assert Jason.decode!(File.read!(hooks(ctx)))["hub"] == %{
               "PreInvocation" => [handler],
               "Stop" => [handler]
             }

      assert out =~ "#{at(ctx)}/hooks.json: added the hook \"hub\":"

      again = run(opts(ctx, %{antigravity: :add}))
      assert again =~ "#{at(ctx)}/hooks.json: the hub hook is there already"

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "#{at(ctx)}/hooks.json: removed the hook \"hub\"\n"
      assert Jason.decode!(File.read!(hooks(ctx))) == Jason.decode!(theirs)
    end

    test "a hooks.json it made is deleted when the hub's hook goes; a hook \"hub\" of the user's stays",
         ctx do
      File.mkdir_p!(ctx.config)
      run(opts(ctx, %{antigravity: :add}))
      assert File.exists?(hooks(ctx))
      assert mode(hooks(ctx)) == 0o600

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "removed the hook \"hub\" (it is empty now: deleted)"
      refute File.exists?(hooks(ctx))

      mine = ~s({"hub": {"Stop": [{"command": "say done"}]}}\n)
      put(hooks(ctx), mine)
      message = refused_alike(ctx, %{antigravity: :add})

      assert message =~
               ~s|hooks.json: the hook "hub" is there and is not what --antigravity writes|

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "runs something other than `hub antigravity-hook`: left alone"
      assert File.read!(hooks(ctx)) == mine

      # one that runs the client inside a longer command of the user's is not ours either
      mine = ~s({"hub": {"Stop": [{"command": "x && /prefix/bin/hub antigravity-hook"}]}}\n)
      put(hooks(ctx), mine)
      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "runs something other than `hub antigravity-hook`: left alone"
      assert File.read!(hooks(ctx)) == mine
    end
  end

  test "a plain run's status: what is there, and which flag adds or removes it", ctx do
    put(mcp(ctx), @theirs)
    out = run(opts(ctx, %{}))
    assert out =~ "antigravity: #{at(ctx)}/mcp_config.json: no hub MCP server."

    assert out =~
             "hubctl hub.setup --antigravity adds the hub's MCP server to mcp_config.json " <>
               "and its mail hook to hooks.json, and links the hub skill"

    assert File.read!(mcp(ctx)) == @theirs
    refute File.exists?(skill(ctx))

    run(opts(ctx, %{antigravity: :add}))
    out = run(opts(ctx, %{}))

    assert out =~
             "antigravity: #{at(ctx)}/mcp_config.json: the hub MCP server is there; " <>
               "#{at(ctx)}/hooks.json: the hub hook is there."

    # set up before the hook existed
    File.rm!(hooks(ctx))
    out = run(opts(ctx, %{}))

    assert out =~
             "#{at(ctx)}/hooks.json: no hub hook (hubctl hub.setup --antigravity adds it)."

    assert out =~ "--remove-antigravity takes the hub's part out"

    put(mcp(ctx), "{oops")
    out = run(opts(ctx, %{}))
    assert out =~ "mcp_config.json: cannot tell (it is not valid JSON (byte 1))"
    assert out =~ "--antigravity would refuse: mcp_config.json cannot be read as it is."

    # a hook "hub" of the user's, and no server: --antigravity would refuse, not add
    File.rm!(mcp(ctx))
    put(hooks(ctx), ~s({"hub": {"Stop": [{"command": "say done"}]}}\n))
    out = run(opts(ctx, %{}))

    assert out =~
             ~s(hubctl hub.setup --antigravity would refuse: the hook "hub" is there and different.)

    refute out =~ "--antigravity adds"
  end

  describe "--allow-tools: the hub tools' rules in agy's settings.json" do
    # how agy keeps it: two keys, mode 0600, a rule it added at "always allow" and one of another
    @agy_settings """
    {
      "permissions": {
        "allow": [
          "mcp(hub/whoami)",
          "Bash(ls)"
        ]
      },
      "trustedWorkspaces": [
        "/work"
      ]
    }
    """

    defp cli(ctx), do: Path.join(ctx.home, ".gemini/antigravity-cli")
    defp agy(ctx), do: Path.join(cli(ctx), "settings.json")
    defp allow(ctx), do: Jason.decode!(File.read!(agy(ctx)))["permissions"]["allow"]
    defp others(rules), do: Hub.Setup.Antigravity.rules() -- rules

    defp record(ctx),
      do: Jason.decode!(File.read!(Path.join([ctx.tmp_dir, "data", "hub-setup.json"])))

    setup ctx do
      File.mkdir_p!(ctx.config)
      put(agy(ctx), @agy_settings, 0o600)
      :ok
    end

    test "the tool list is the client's (HubMcp.tools/0 in priv/hub/client/mcp.exs)" do
      ebin = Path.join(Path.dirname(Hub.Test.Helpers.client()), "ebin")

      {out, 0} =
        System.cmd("elixir", [
          "-pa",
          ebin,
          "-e",
          ~s|IO.puts(Enum.map_join(HubMcp.tools(), " ", & &1["name"]))|
        ])

      assert String.split(out) == Hub.Setup.Antigravity.tools()
      assert length(Hub.Setup.Antigravity.rules()) == 13
    end

    test "adds each rule not there, after the others; the rest of the file and its mode stay",
         ctx do
      out = run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      missing = others(["mcp(hub/whoami)"])
      assert allow(ctx) == ["mcp(hub/whoami)", "Bash(ls)"] ++ missing
      assert Jason.decode!(File.read!(agy(ctx)))["trustedWorkspaces"] == ["/work"]
      assert mode(agy(ctx)) == 0o600

      assert out =~
               "antigravity: #{Hub.CLI.home(agy(ctx))}: added 12 rules to permissions.allow: " <>
                 Enum.join(missing, ", ")

      assert out =~
               "antigravity: with these rules an agy session uses every hub tool without " <>
                 "asking, ask, answer and post included. The hub's MCP server runs outside " <>
                 "Antigravity's sandbox, and what other agents send through the hub reaches " <>
                 "the session unreviewed."

      assert out =~
               "antigravity: whether a running agy reads the changed settings without a " <>
                 "restart is not known"

      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()

      before = File.read!(agy(ctx))
      again = run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      assert File.read!(agy(ctx)) == before
      assert again =~ "settings.json: every hub tool is allowed there already"

      # a later run without the flag keeps the recorded choice, and writes no rule
      run(opts(ctx, %{}))
      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()
    end

    test "without the flag nothing is written there; a dry run prints the rules and the path",
         ctx do
      out = run(opts(ctx, %{antigravity: :add}))
      assert File.read!(agy(ctx)) == @agy_settings
      refute out =~ "permissions.allow"
      refute Map.has_key?(record(ctx), "allow_tools")

      dry = run(opts(ctx, %{antigravity: :add, antigravity_allow: true, dry_run: true}))
      assert File.read!(agy(ctx)) == @agy_settings

      assert dry =~
               "#{Hub.CLI.home(agy(ctx))}: would add 12 rules to permissions.allow: " <>
                 Enum.join(others(["mcp(hub/whoami)"]), ", ")
    end

    test "no antigravity-cli folder: said, no permission written, the rest goes on; a missing settings.json is made 0600",
         ctx do
      File.rm_rf!(cli(ctx))
      out = run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))

      assert out =~
               "antigravity: not found (no #{Hub.CLI.home(cli(ctx))}, the folder agy makes): " <>
                 "no permission written now; the hub adds the rules at its first start after " <>
                 "agy makes that folder"

      refute File.exists?(cli(ctx))
      assert File.exists?(mcp(ctx))

      # the choice is kept with no tool in it: once agy makes the folder, the refresh adds them
      assert record(ctx)["allow_tools"] == []
      File.mkdir_p!(cli(ctx))
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      data = Path.join(ctx.tmp_dir, "data")
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      assert allow(ctx) == Hub.Setup.Antigravity.rules()
      assert mode(agy(ctx)) == 0o600
      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()
    end

    test "a file that is not an object, a permissions or an allow of another kind, a dangling link: refused, nothing changed",
         ctx do
      for {text, why} <- [
            {"[1]\n", "it is not a JSON object"},
            {~s({"permissions": []}\n), ~s(its "permissions" is not an object)},
            {~s({"permissions": {"allow": "all"}}\n), ~s(its "permissions.allow" is not a list)}
          ] do
        put(agy(ctx), text, 0o600)
        message = refused_alike(ctx, %{antigravity: :add, antigravity_allow: true})
        assert message =~ "settings.json: #{why}"
        assert File.read!(agy(ctx)) == text
        refute File.exists?(mcp(ctx))
      end

      File.rm!(agy(ctx))
      File.ln_s!(Path.join(ctx.tmp_dir, "nowhere.json"), agy(ctx))
      message = refused_alike(ctx, %{antigravity: :add, antigravity_allow: true})
      assert message =~ "nowhere.json, which is not there; nothing written"
    end

    test "--remove-antigravity takes the hub tools' rules out, every copy; the others stay; the choice is dropped",
         ctx do
      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      # one allowed again by hand, twice now
      doc = Jason.decode!(File.read!(agy(ctx)))
      doc = put_in(doc, ["permissions", "allow"], doc["permissions"]["allow"] ++ ["mcp(hub/ask)"])
      put(agy(ctx), Jason.encode!(doc), 0o600)

      dry = run(opts(ctx, %{antigravity: :remove, dry_run: true}))

      assert dry =~
               "#{Hub.CLI.home(agy(ctx))}: would remove 13 rules from permissions.allow: " <>
                 Enum.join(Hub.Setup.Antigravity.rules(), ", ")

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "removed 13 rules from permissions.allow"
      assert allow(ctx) == ["Bash(ls)"]
      assert Jason.decode!(File.read!(agy(ctx)))["trustedWorkspaces"] == ["/work"]
      refute Map.has_key?(record(ctx), "allow_tools")

      again = run(opts(ctx, %{antigravity: :remove}))
      assert again =~ "settings.json: no hub tool rules there"
    end

    test "a removal is not stopped by a settings.json that cannot be read as rules; a dry run keeps the choice",
         ctx do
      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      run(opts(ctx, %{antigravity: :remove, dry_run: true}))
      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()

      put(agy(ctx), "[1]\n", 0o600)
      out = run(opts(ctx, %{antigravity: :remove}))

      assert out =~
               "settings.json: it is not a JSON object: left alone, no hub tool rule removed"

      assert File.read!(agy(ctx)) == "[1]\n"
      refute File.read!(mcp(ctx)) =~ "hub"
      refute Map.has_key?(record(ctx), "allow_tools")
    end

    test "refresh remembers a new tool already allowed by hand without restoring it later", ctx do
      data = Path.join(ctx.tmp_dir, "data")
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      before = File.read!(agy(ctx))
      older = Map.update!(record(ctx), "allow_tools", &(&1 -- ["whoami"]))
      File.write!(Path.join(data, "hub-setup.json"), Jason.encode!(older))

      log = ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      assert "whoami" in record(ctx)["allow_tools"]
      refute log =~ "not checked"
      assert File.read!(agy(ctx)) == before

      kept = allow(ctx) -- ["mcp(hub/whoami)"]
      doc = put_in(Jason.decode!(before), ["permissions", "allow"], kept)
      put(agy(ctx), Jason.encode!(doc), 0o600)
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      refute "mcp(hub/whoami)" in allow(ctx)
    end

    test "the refresh at hub start adds only a tool not in the recorded list; a rule taken out by hand stays out",
         ctx do
      data = Path.join(ctx.tmp_dir, "data")
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end

      run(opts(ctx, %{antigravity: :add}))
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      assert File.read!(agy(ctx)) == @agy_settings

      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()

      # the person takes one rule out by hand: the refresh does not put it back
      drop = fn rule ->
        doc = Jason.decode!(File.read!(agy(ctx)))

        put(
          agy(ctx),
          Jason.encode!(update_in(doc, ["permissions", "allow"], &(&1 -- [rule]))),
          0o600
        )
      end

      drop.("mcp(hub/post)")
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      refute "mcp(hub/post)" in allow(ctx)
      assert record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools()

      # as if this release brought `channel`: the record of an older one lists the other eleven
      drop.("mcp(hub/channel)")
      older = Map.put(record(ctx), "allow_tools", Hub.Setup.Antigravity.tools() -- ["channel"])
      File.write!(Path.join([ctx.tmp_dir, "data", "hub-setup.json"]), Jason.encode!(older))

      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      assert List.last(allow(ctx)) == "mcp(hub/channel)"
      refute "mcp(hub/post)" in allow(ctx)
      assert Enum.sort(record(ctx)["allow_tools"]) == Enum.sort(Hub.Setup.Antigravity.tools())

      # asking again puts back what was taken out
      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      assert "mcp(hub/post)" in allow(ctx)
    end

    test "the task takes --allow-tools with --antigravity only" do
      assert Mix.Tasks.Hub.Setup.flags!(["--antigravity", "--allow-tools"]) ==
               [antigravity: true, allow_tools: true]

      # with --hooks or --codex it is Claude Code's or Codex's (test/hub/setup/allow_test.exs)
      for argv <- [
            ["--allow-tools"],
            ["--remove-antigravity", "--allow-tools"]
          ] do
        e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end

        assert e.message =~ "[--antigravity [--allow-tools] [--listen | --no-listen]]",
               inspect(argv)
      end
    end
  end

  describe "--listen: a conversation whose turn ended waits on the hub" do
    defp entry(ctx), do: Jason.decode!(File.read!(mcp(ctx)))["mcpServers"]["hub"]

    defp hook_command(ctx),
      do: hd(Jason.decode!(File.read!(hooks(ctx)))["hub"]["Stop"])["command"]

    defp listen_record(ctx),
      do: Jason.decode!(File.read!(Path.join([ctx.tmp_dir, "data", "hub-setup.json"])))

    setup ctx do
      File.mkdir_p!(ctx.config)
      :ok
    end

    test "the server takes --listen, a call limit and listen in the background; the hook --listen; recorded and kept",
         ctx do
      out = run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))

      assert entry(ctx) == %{
               "command" => @client,
               "args" => ["mcp", "--harness", "antigravity", "--listen"],
               "timeoutSeconds" => -1,
               "tools" => %{"listen" => %{"background" => "always"}}
             }

      assert hook_command(ctx) == "#{@client} antigravity-hook --listen"
      assert listen_record(ctx)["antigravity_listen"] == true
      assert out =~ "antigravity: listen: an agy conversation whose turn ended waits on the hub"
      assert out =~ "Each return is one model step of your quota"

      assert out =~
               "3-minute limit per tool call (timeoutSeconds -1) is off for every hub tool call"

      # a later run without the flag keeps it, and changes nothing
      before = {File.read!(mcp(ctx)), File.read!(hooks(ctx))}
      again = run(opts(ctx, %{antigravity: :add}))
      assert {File.read!(mcp(ctx)), File.read!(hooks(ctx))} == before
      assert again =~ "the hub's MCP server is there already"
      run(opts(ctx, %{}))
      assert listen_record(ctx)["antigravity_listen"] == true
    end

    test "--remove recognises the listening entries an older removal left without a skill or record",
         ctx do
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      File.rm!(skill(ctx))
      File.rm!(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
      plain = opts(ctx, %{mode: :remove})
      assert run(plain) =~ "hubctl hub.setup --remove-antigravity"
      File.rm!(mcp(ctx))
      assert run(plain) =~ "hubctl hub.setup --remove-antigravity"
      put(hooks(ctx), ~s({"hub":{"Stop":[{"command":"mine"}]}}))
      refute run(plain) =~ "hubctl hub.setup --remove-antigravity"
    end

    test "on and off again: this install's entries are replaced, not refused; another entry still is",
         ctx do
      run(opts(ctx, %{antigravity: :add}))
      assert entry(ctx) == @ours
      refute Map.has_key?(listen_record(ctx), "antigravity_listen")

      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      assert "--listen" in entry(ctx)["args"]
      assert hook_command(ctx) =~ "--listen"

      run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
      assert entry(ctx) == @ours
      assert hook_command(ctx) == "#{@client} antigravity-hook"
      refute Map.has_key?(listen_record(ctx), "antigravity_listen")

      # an entry of another client is not this install's: refused, nothing written
      other = Map.put(@ours, "command", "/elsewhere/bin/hub")

      put(
        mcp(ctx),
        Jason.encode!(%{"mcpServers" => %{"hub" => other}})
      )

      assert refused(opts(ctx, %{antigravity: :add, antigravity_listen: true})) =~
               "mcpServers.hub"

      assert entry(ctx) == other
    end

    # the listening entry with its limit changed by hand (:gone: that line taken out), and with
    # `extra` in it
    defp listening!(ctx, limit, extra \\ %{}) do
      hub = @client |> Hub.Setup.Antigravity.server(true) |> Jason.encode!() |> Jason.decode!()

      hub =
        if limit == :gone,
          do: Map.delete(hub, "timeoutSeconds"),
          else: Map.put(hub, "timeoutSeconds", limit)

      put(mcp(ctx), Jason.encode!(%{"mcpServers" => %{"hub" => Map.merge(hub, extra)}}))
    end

    test "a listening entry whose limit is not -1 any more gets it back, after a dry run that says so",
         ctx do
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      listening = entry(ctx)

      for {limit, was} <- [
            {900, "it was 900"},
            {0, "it was 0"},
            {:gone, "it was missing"},
            {"630", "it was no whole number"},
            {nil, "it was no whole number"}
          ],
          # the choice of the earlier run, and said again
          flag <- [%{}, %{antigravity_listen: true}] do
        listening!(ctx, limit)
        before = tree(ctx)
        add = Map.put(flag, :antigravity, :add)

        out = run(opts(ctx, %{}))

        assert out =~
                 "the hub MCP server is there with --listen, but its timeoutSeconds is not -1"

        assert out =~ "hubctl hub.setup --antigravity sets it back"
        refute out =~ "would refuse"

        out = run(opts(ctx, Map.put(add, :dry_run, true)))
        assert out =~ "would set timeoutSeconds of mcpServers.hub back to -1 (#{was})"
        assert tree(ctx) == before

        out = run(opts(ctx, add))
        assert out =~ "mcp_config.json: set timeoutSeconds of mcpServers.hub back to -1 (#{was})"
        assert out =~ "restart open agy sessions"
        assert entry(ctx) == listening
        assert run(opts(ctx, add)) =~ "the hub's MCP server is there already"
      end
    end

    test "--no-listen on such an entry: a number of the user's own stays, anything else is 630",
         ctx do
      for {limit, then} <- [{900, 900}, {0, 630}, {:gone, 630}, {"630", 630}, {-1, 630}] do
        run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
        listening!(ctx, limit)
        run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
        assert entry(ctx) == %{@ours | "timeoutSeconds" => then}
        # a number that stayed would refuse the next --listen
        run(opts(ctx, %{antigravity: :remove}))
      end
    end

    test "a listening entry with no recorded choice goes on listening: the add records it, a plain run does not",
         ctx do
      for limit <- [-1, 900] do
        run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
        listening = entry(ctx)
        listening!(ctx, limit)
        File.rm!(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
        before = tree(ctx)

        out = run(opts(ctx, %{}))
        refute out =~ "turns listening"
        refute out =~ "would refuse"
        refute Map.has_key?(listen_record(ctx), "antigravity_listen")

        File.rm!(Path.join(ctx.tmp_dir, "data/hub-setup.json"))
        out = run(opts(ctx, %{antigravity: :add, dry_run: true}))
        refute out =~ "without --listen"
        assert tree(ctx) == before

        out = run(opts(ctx, %{antigravity: :add}))
        assert out =~ "antigravity: listen: an agy conversation whose turn ended waits on the hub"
        assert entry(ctx) == listening
        assert hook_command(ctx) =~ "--listen"
        assert listen_record(ctx)["antigravity_listen"] == true

        # only --no-listen turns it off, and says so
        out = run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
        assert out =~ "mcp_config.json: set mcpServers.hub without --listen: listening is off"
        assert out =~ "--antigravity --listen` turns it on again"
        refute "--listen" in entry(ctx)["args"]
        refute Map.has_key?(listen_record(ctx), "antigravity_listen")

        # and off it stays, with no flag
        run(opts(ctx, %{antigravity: :add}))
        refute "--listen" in entry(ctx)["args"]
        run(opts(ctx, %{antigravity: :remove}))
      end
    end

    test "a listening server whose hook is the plain one: an add with no flag gives the hook --listen",
         ctx do
      run(opts(ctx, %{antigravity: :add}))
      listening!(ctx, -1)

      assert run(opts(ctx, %{})) =~ "--antigravity turns listening on again"
      run(opts(ctx, %{antigravity: :add}))
      assert hook_command(ctx) =~ "--listen"
      assert "--listen" in entry(ctx)["args"]
    end

    test "a listening entry of another client is no choice of this install: refused as before",
         ctx do
      run(opts(ctx, %{antigravity: :add}))
      other = "/elsewhere/bin/hub" |> Hub.Setup.Antigravity.server(true) |> Jason.encode!()
      put(mcp(ctx), ~s({"mcpServers":{"hub":#{other}}}))

      assert refused(opts(ctx, %{antigravity: :add})) =~ "mcpServers.hub"
      refute Map.has_key?(listen_record(ctx), "antigravity_listen")
    end

    test "any other change of a listening entry is refused as before; its limit is shown, no secret",
         ctx do
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      listening!(ctx, 900, %{"env" => %{"TOKEN" => "SECRET"}, "note" => "SECRET"})

      for flag <- [%{}, %{antigravity_listen: true}, %{antigravity_listen: false}] do
        message = refused_alike(ctx, Map.put(flag, :antigravity, :add))
        assert message =~ "mcpServers.hub is there and is not what --antigravity writes"
        assert message =~ ~s("timeoutSeconds": 900)
        assert message =~ ~s|"TOKEN": "(hidden)"|
        refute message =~ "SECRET"
      end

      # a limit that is no number could hold anything
      listening!(ctx, "SECRET", %{"note" => 1})
      refute refused_alike(ctx, %{antigravity: :add}) =~ "SECRET"
    end

    test "--remove names, and --remove-antigravity takes out, a listening entry whatever its limit",
         ctx do
      for limit <- [900, 0, :gone, "630"] do
        run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
        listening!(ctx, limit)
        assert run(opts(ctx, %{mode: :remove})) =~ "hubctl hub.setup --remove-antigravity"
        assert run(opts(ctx, %{antigravity: :remove})) =~ "removed mcpServers.hub"
        refute File.read!(mcp(ctx)) =~ "hub"
      end
    end

    test "a dry run shows it and writes nothing; with --allow-tools the rule of listen too",
         ctx do
      dry = run(opts(ctx, %{antigravity: :add, antigravity_listen: true, dry_run: true}))
      refute File.exists?(mcp(ctx))
      assert dry =~ "would add mcpServers.hub"
      assert dry =~ "--listen"
      assert dry =~ "\"timeoutSeconds\": -1"
      assert dry =~ "is off for every hub tool call of agy and for connecting"

      File.mkdir_p!(cli(ctx))

      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))

      assert allow(ctx) == Hub.Setup.Antigravity.rules(true)
      assert List.last(allow(ctx)) == "mcp(hub/listen)"
      assert listen_record(ctx)["allow_tools"] == Hub.Setup.Antigravity.tools(true)
    end

    test "--remove-antigravity takes the listening entries, the rule of listen and the choice out",
         ctx do
      File.mkdir_p!(cli(ctx))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))

      out = run(opts(ctx, %{antigravity: :remove}))
      assert out =~ "removed 14 rules from permissions.allow"
      refute File.read!(mcp(ctx)) =~ "hub"
      refute File.exists?(hooks(ctx))
      refute Map.has_key?(listen_record(ctx), "antigravity_listen")
      refute Map.has_key?(listen_record(ctx), "allow_tools")
    end

    test "the refresh at hub start adds the rule of listen when listening was chosen after the tools were allowed",
         ctx do
      data = Path.join(ctx.tmp_dir, "data")
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      File.mkdir_p!(cli(ctx))

      run(opts(ctx, %{antigravity: :add, antigravity_allow: true}))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      refute "mcp(hub/listen)" in allow(ctx)

      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      assert "mcp(hub/listen)" in allow(ctx)
      assert "listen" in listen_record(ctx)["allow_tools"]

      run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
      refute "mcp(hub/listen)" in allow(ctx)
    end

    test "plain setup and --no-listen leave a personal listen rule in place and name it", ctx do
      rule = "mcp(hub/listen)"
      before = Jason.encode!(%{"permissions" => %{"allow" => [rule]}})
      put(agy(ctx), before)
      out = run(opts(ctx, %{antigravity: :add}))
      assert File.read!(agy(ctx)) == before
      assert out =~ "mcp(hub/listen) left alone"
      assert out =~ "delete that entry from permissions.allow"

      # Opting in later is not evidence that setup wrote the pre-existing rule.
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))
      assert "listen" in listen_record(ctx)["allow_tools"]
      out = run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
      assert rule in allow(ctx)
      assert out =~ "mcp(hub/listen) left alone"
      refute "--listen" in entry(ctx)["args"]
    end

    test "an observed removal ends setup's ownership of a later identical rule", ctx do
      File.mkdir_p!(cli(ctx))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))
      before = File.read!(agy(ctx))
      put(agy(ctx), "{}")
      run(opts(ctx, %{antigravity: :add}))
      assert File.read!(agy(ctx)) == "{}"

      put(agy(ctx), before)
      out = run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
      assert out =~ "mcp(hub/listen) left alone"
      assert File.read!(agy(ctx)) == before
    end

    test "plain Antigravity setup does not require readable permission rules", ctx do
      put(agy(ctx), "[1]\n")
      out = run(opts(ctx, %{antigravity: :add}))
      assert out =~ "left alone"
      assert entry(ctx) == @ours
      assert File.read!(agy(ctx)) == "[1]\n"
    end

    test "--no-listen takes the rule of listen out, with or without --allow-tools; the refresh does not put it back",
         ctx do
      File.mkdir_p!(cli(ctx))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))
      assert "mcp(hub/listen)" in allow(ctx)

      dry = run(opts(ctx, %{antigravity: :add, antigravity_listen: false, dry_run: true}))
      assert dry =~ "would take mcp(hub/listen) out of permissions.allow: listening is off"
      assert "mcp(hub/listen)" in allow(ctx)

      out = run(opts(ctx, %{antigravity: :add, antigravity_listen: false}))
      assert out =~ "took mcp(hub/listen) out of permissions.allow: listening is off"
      assert allow(ctx) == Hub.Setup.Antigravity.rules()

      data = Path.join(ctx.tmp_dir, "data")
      context = fn home, mode -> opts(ctx, %{home: home, mode: mode}) end
      ExUnit.CaptureLog.capture_log(fn -> Hub.Setup.refresh(data, context) end)
      refute "mcp(hub/listen)" in allow(ctx)

      # with --allow-tools in the same run as well
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true, antigravity_allow: true}))
      run(opts(ctx, %{antigravity: :add, antigravity_listen: false, antigravity_allow: true}))
      assert allow(ctx) == Hub.Setup.Antigravity.rules()
    end

    test "the write order leaves the harmless half: hooks.json last turning listening on, first turning it off or removing",
         ctx do
      paths = fn extra ->
        {:change, changes} = Hub.Setup.Antigravity.plan(opts(ctx, extra))
        for c <- changes, c.path in [mcp(ctx), hooks(ctx)], do: c.path
      end

      assert paths.(%{antigravity: :add, antigravity_listen: true}) == [mcp(ctx), hooks(ctx)]
      run(opts(ctx, %{antigravity: :add, antigravity_listen: true}))
      assert paths.(%{antigravity: :add, antigravity_listen: false}) == [hooks(ctx), mcp(ctx)]
      assert paths.(%{antigravity: :remove}) == [hooks(ctx), mcp(ctx)]
    end

    test "only Antigravity's hook may end in --listen to count as ours" do
      assert Hub.Setup.Hooks.ours?(
               %{"command" => "/x/hub antigravity-hook --listen"},
               :antigravity
             )

      assert Hub.Setup.Hooks.ours?(%{"command" => "/x/hub antigravity-hook"}, :antigravity)

      refute Hub.Setup.Hooks.ours?(
               %{"command" => "/x/hub antigravity-hook --other"},
               :antigravity
             )

      refute Hub.Setup.Hooks.ours?(%{"command" => "/x/hub wait-hook --listen"}, :claude)
    end

    test "the task takes --listen and --no-listen with --antigravity only" do
      assert Mix.Tasks.Hub.Setup.flags!(["--antigravity", "--listen"]) ==
               [antigravity: true, listen: true]

      assert Mix.Tasks.Hub.Setup.flags!(["--antigravity", "--no-listen"]) ==
               [antigravity: true, listen: false]

      for argv <- [["--listen"], ["--no-listen"], ["--remove-antigravity", "--listen"]] do
        e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
        assert e.message =~ "[--listen | --no-listen]", inspect(argv)
      end
    end
  end

  test "--antigravity leaves Codex's and Claude Code's settings alone", ctx do
    put(mcp(ctx), "")
    run(opts(ctx, %{antigravity: :add}))
    refute File.exists?(Path.join(ctx.home, ".codex"))
    refute File.exists?(Path.join(ctx.home, ".claude/settings.json"))
  end

  test "the config folder is ~/.gemini/config" do
    assert Hub.Setup.Antigravity.config_dir("/h") == "/h/.gemini/config"
  end

  test "--no-antigravity and --no-remove-antigravity ask for neither" do
    choice = &Mix.Tasks.Hub.Setup.antigravity_choice/1
    assert choice.(antigravity: true) == :add
    assert choice.(remove_antigravity: true) == :remove
    assert choice.(antigravity: false) == nil
    assert choice.([]) == nil
  end

  test "the task refuses flags that do not go together with --remove-antigravity" do
    for argv <- [
          ["--remove-antigravity", "--antigravity"],
          ["--remove-antigravity", "--codex"],
          ["--remove", "--antigravity"],
          ["--remove-codex", "--antigravity"]
        ] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "--remove-antigravity [--dry-run]", inspect(argv)
    end

    # another taking-out option: refused by name, one run each (hub_setup_test has the text)
    for argv <- [["--remove-antigravity", "--remove-codex"], ["--remove-antigravity", "--remove"]] do
      e = assert_raise Mix.Error, fn -> Mix.Tasks.Hub.Setup.flags!(argv) end
      assert e.message =~ "takes one --remove option a run", inspect(argv)
    end

    assert Mix.Tasks.Hub.Setup.flags!(["--remove-antigravity", "--dry-run"]) ==
             [remove_antigravity: true, dry_run: true]

    assert Mix.Tasks.Hub.Setup.flags!(["--antigravity", "--codex"]) ==
             [antigravity: true, codex: true]
  end
end
