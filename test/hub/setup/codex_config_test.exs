defmodule Hub.Setup.CodexConfigTest do
  use ExUnit.Case, async: true

  alias Hub.Setup.CodexConfig

  @client "/opt/homebrew/bin/hub"

  # a config.toml with every shape the reader has to step over
  @busy ~S'''
  # a comment, with [mcp_servers.hub] in it
  model = "gpt-5"
  when = 1979-05-27 07:32:00Z
  note = """
  [mcp_servers.hub]
  command = "not a table"
  """
  raw = \'''
  [mcp_servers.hub]\'''
  path = 'C:\x'
  esc = "a \"quoted\" \u00e9 [x]"
  list = [
    1, # one
    2,
  ]
  inline = { a = 1, b = "x]", c = [1, 2] }
  "quoted key" = true

  [projects."/a b/c"]
  trust_level = "trusted"

  [mcp_servers.other]
  command = "foo"
  args = ["mcp"]
  '''

  defp table, do: CodexConfig.table(@client)

  test "the table forwards the variables the client and its runtime read" do
    assert table() == """
           [mcp_servers.hub]
           command = "/opt/homebrew/bin/hub"
           args = ["mcp", "--harness", "codex"]
           env_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "XDG_DATA_HOME", "REX_BLOCK", "CODEX_HOME"]
           tool_timeout_sec = 630
           """

    hub = Hub.Test.Helpers.client_source() <> File.read!("config/runtime.exs")

    # CODEX_HOME reaches `codex queue` through the client's environment
    for var <- CodexConfig.env_vars() -- ["CODEX_HOME"],
        do: assert(hub =~ ~s|System.get_env("#{var}")|, "hub.exs no longer reads #{var}")

    assert hub =~ "CODEX_HOME when the MCP entry forwards it with `env_vars`"
  end

  test "setup only needs to upgrade the previous table off macOS" do
    previous = String.replace(table(), ~s|"XDG_DATA_HOME", |, "")

    if :os.type() == {:unix, :darwin} do
      assert CodexConfig.status(previous, @client) == {:ok, :same}
      assert CodexConfig.add(previous, @client) == {:ok, previous, false}
    else
      assert {:ok, new, {:updated, "env_vars gains XDG_DATA_HOME"}} =
               CodexConfig.add(previous, @client)

      assert new == table()
    end
  end

  describe "the tool timeout" do
    # the table of a setup before the timeout: the first three keys
    defp earlier, do: String.replace(table(), CodexConfig.timeout_line(), "")

    test "covers the hub's longest wait: 600 s, the top of wait_seconds in the client" do
      hub = Hub.Test.Helpers.client_source()
      assert hub =~ "Seconds to wait (0-600)."
      assert CodexConfig.timeout_line() == "tool_timeout_sec = 630\n"
    end

    test "an earlier setup's table gets the line after its last key; then the same" do
      text =
        "model = \"x\"\n\n" <> earlier() <> "\n[projects.\"/w\"]\ntrust_level = \"trusted\"\n"

      assert CodexConfig.status(text, @client) == {:ok, :no_timeout}

      assert {:ok, new, :timeout} = CodexConfig.add(text, @client)

      assert new ==
               "model = \"x\"\n\n" <>
                 table() <> "\n[projects.\"/w\"]\ntrust_level = \"trusted\"\n"

      assert CodexConfig.status(new, @client) == {:ok, :same}
      assert CodexConfig.add(new, @client) == {:ok, new, false}

      # and a removal takes the whole table, timeout included
      assert {:ok, back, _} = CodexConfig.remove(new)
      refute back =~ "mcp_servers.hub"
      refute back =~ "tool_timeout_sec"
    end

    test "at the end of a file without a last newline, with CRLF, and before Codex's approvals" do
      bare = String.trim_trailing(earlier())
      assert {:ok, new, :timeout} = CodexConfig.add(bare, @client)
      assert new == table()

      crlf = String.replace(earlier(), "\n", "\r\n")
      assert {:ok, new, :timeout} = CodexConfig.add(crlf, @client)
      assert new == String.replace(table(), "\n", "\r\n")

      approval = "\n[mcp_servers.hub.tools.ask]\napproval_mode = \"approve\"\n"
      assert {:ok, new, :timeout} = CodexConfig.add(earlier() <> approval, @client)
      assert new == table() <> approval
      assert CodexConfig.status(new, @client) == {:ok, :same}
    end

    test "any whole number there is the user's; another kind of value is not ours" do
      for n <- ["900", "60", "0"] do
        text = String.replace(table(), "= 630", "= " <> n)
        assert CodexConfig.status(text, @client) == {:ok, :same}, n
        assert CodexConfig.add(text, @client) == {:ok, text, false}
      end

      for v <- ["630.0", "\"630\"", "1_000", "+630"] do
        text = String.replace(table(), "= 630", "= " <> v)
        assert {:ok, {:other, found}} = CodexConfig.status(text, @client), v
        assert found =~ "tool_timeout_sec = …"
        assert {:error, _} = CodexConfig.add(text, @client)
      end
    end
  end

  test "the table is pinned: a change lists the old one in earlier/0 first" do
    assert CodexConfig.table("/x/hub") ==
             """
             [mcp_servers.hub]
             command = "/x/hub"
             args = ["mcp", "--harness", "codex"]
             env_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "XDG_DATA_HOME", "REX_BLOCK", "CODEX_HOME"]
             tool_timeout_sec = 630
             """,
           "the table changed: add the one it was before (its keys but command and " <>
             "tool_timeout_sec) to @earlier in Hub.Setup.CodexConfig, so that --codex updates a " <>
             "table that build wrote; then pin the new one here"

    now = %{"args" => CodexConfig.args(), "env_vars" => CodexConfig.env_vars()}
    for was <- CodexConfig.earlier(), do: assert(was != now)
  end

  describe "an older table of the hub's is updated to this build's" do
    # a made-up earlier build: two fewer variables, the args of an older client, no timeout
    @older_env ~w(HUB_NAME HUB_SOCKET REX_BLOCK CODEX_HOME)
    @earlier [%{"args" => ["mcp"], "env_vars" => @older_env}]

    defp older(timeout \\ nil) do
      "[mcp_servers.hub]\ncommand = \"/opt/homebrew/bin/hub\"\nargs = [\"mcp\"]\n" <>
        "env_vars = [\"HUB_NAME\", \"HUB_SOCKET\", \"REX_BLOCK\", \"CODEX_HOME\"]\n" <>
        if(timeout, do: "tool_timeout_sec = #{timeout}\n", else: "")
    end

    test "replaced in place, every other byte kept, Codex's approvals kept; then the same" do
      before = "model = \"gpt-5\"\n\n"
      rest = "\n[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n\n[x]\ny = 1\n"
      text = before <> older() <> rest

      assert {:ok, {:older, what}} = CodexConfig.status(text, @client, @earlier)

      assert what ==
               ~s|args ["mcp"] becomes ["mcp", "--harness", "codex"]; env_vars gains HUB_HOME, XDG_DATA_HOME; | <>
                 "tool_timeout_sec = 630 is added"

      assert {:ok, new, {:updated, ^what}} = CodexConfig.add(text, @client, @earlier)
      assert new == before <> table() <> rest
      assert CodexConfig.status(new, @client, @earlier) == {:ok, :same}
      assert CodexConfig.approval_modes(new) == {:ok, %{"whoami" => "approve"}}
      assert CodexConfig.add(new, @client, @earlier) == {:ok, new, false}
    end

    test "a whole number of the user's as the timeout stays; CRLF and a missing last newline too" do
      text = older(900) |> String.replace("\n", "\r\n") |> String.trim_trailing("\r\n")
      assert {:ok, new, {:updated, what}} = CodexConfig.add(text, @client, @earlier)
      refute what =~ "tool_timeout_sec"

      assert new ==
               CodexConfig.table(@client, 900)
               |> String.replace("\n", "\r\n")
               |> String.trim_trailing("\r\n")
    end

    test "what changes, said in one line" do
      args = CodexConfig.args()
      env = CodexConfig.env_vars()

      for {old_env, line} <- [
            {Enum.reverse(env), "env_vars in this build's order"},
            {env ++ ["OLD_ONE"], "env_vars loses OLD_ONE"},
            {(env -- ["HUB_HOME"]) ++ ["OLD_ONE"], "env_vars gains HUB_HOME and loses OLD_ONE"}
          ] do
        text = String.replace(table(), array(env), array(old_env))

        assert {:ok, {:older, ^line}} =
                 CodexConfig.status(text, @client, [%{"args" => args, "env_vars" => old_env}])
      end
    end

    test "a key an earlier build wrote and this one does not is dropped, and said" do
      text = older(900) <> "startup_timeout_sec = 20\n"
      earlier = [%{"args" => ["mcp"], "env_vars" => @older_env, "startup_timeout_sec" => 20}]
      assert {:ok, new, {:updated, what}} = CodexConfig.add(text, @client, earlier)
      assert what =~ "startup_timeout_sec is dropped"
      assert new == CodexConfig.table(@client, 900)
    end

    test "approvals before it, CRLF with approvals after it, comments in and after it" do
      approval = "[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"
      text = approval <> "\n" <> older()
      assert {:ok, new, {:updated, _}} = CodexConfig.add(text, @client, @earlier)
      assert new == approval <> "\n" <> table()

      crlf = fn s -> String.replace(s, "\n", "\r\n") end
      text = crlf.(older() <> "\n" <> approval)
      assert {:ok, new, {:updated, _}} = CodexConfig.add(text, @client, @earlier)
      assert new == crlf.(table() <> "\n" <> approval)

      # a comment line in the table and one on its last key go with it; one after it stays
      text =
        String.replace(older(), "args = ", "# set by hand\nargs = ")
        |> String.replace(~s|"CODEX_HOME"]\n|, ~s|"CODEX_HOME"] # the client's\n|)
        |> Kernel.<>("# after the table\n")

      assert {:ok, {:older, what}} = CodexConfig.status(text, @client, @earlier)
      assert what =~ "; the comments in the table go with it"
      assert {:ok, new, _} = CodexConfig.add(text, @client, @earlier)
      assert new == table() <> "# after the table\n"

      # a file that mixes line endings: the table keeps its own
      text = "a = 1\r\n\r\n" <> older()
      assert {:ok, new, _} = CodexConfig.add(text, @client, @earlier)
      assert new == "a = 1\r\n\r\n" <> table()
    end

    test "nothing but an earlier build's pair, this install's command and no other key: else refused as before" do
      # no earlier build is listed today: such a table is refused
      assert {:ok, {:other, _}} = CodexConfig.status(older(), @client)
      assert {:error, _} = CodexConfig.add(older(), @client)

      for {name, text} <- [
            another_install:
              String.replace(older(), "/opt/homebrew/bin/hub", "/usr/local/bin/hub"),
            env_vars_edited:
              String.replace(older(), ~s|"CODEX_HOME"]|, ~s|"CODEX_HOME", "HTTPS_PROXY"]|),
            args_edited:
              String.replace(older(), ~s|args = ["mcp"]|, ~s|args = ["mcp", "--as", "me"]|),
            another_key: older() <> "startup_timeout_sec = 20\n",
            timeout_not_whole: older() <> ~s|tool_timeout_sec = "630"\n|,
            tool_table_with_another_key:
              older() <> "\n[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\nx = 1\n"
          ] do
        assert {:ok, {:other, _}} = CodexConfig.status(text, @client, @earlier), "#{name}"
        assert {:error, why} = CodexConfig.add(text, @client, @earlier)
        assert why =~ "it defines mcp_servers.hub already", "#{name}"
      end
    end
  end

  defp array(list), do: "[" <> Enum.map_join(list, ", ", &~s("#{&1}")) <> "]"

  test "a client path with a quote or a backslash is written as a TOML basic string" do
    text = CodexConfig.table(~S|/a "b"\c/hub|)
    assert text =~ ~S|command = "/a \"b\"\\c/hub"|
    assert CodexConfig.status(text, ~S|/a "b"\c/hub|) == {:ok, :same}
  end

  test "added after every other byte, one blank line between; then the same; then removed to the byte" do
    assert CodexConfig.status(@busy, @client) == {:ok, :absent}
    {:ok, new, true} = CodexConfig.add(@busy, @client)
    assert new == @busy <> "\n" <> table()
    assert CodexConfig.status(new, @client) == {:ok, :same}
    assert CodexConfig.add(new, @client) == {:ok, new, false}

    {:ok, back, removed} = CodexConfig.remove(new)
    assert back == @busy
    assert removed == table()
  end

  test "no file, an empty file, a file without a last newline" do
    assert CodexConfig.add(nil, @client) == {:ok, table(), true}
    assert CodexConfig.add("", @client) == {:ok, table(), true}
    {:ok, new, true} = CodexConfig.add("a = 1", @client)
    assert new == "a = 1\n\n" <> table()
    # the newline it had to add stays
    assert {:ok, "a = 1\n", _} = CodexConfig.remove(new)
    assert {:ok, "", _} = CodexConfig.remove(table())
  end

  test "what Codex writes later, after the table, stays when it is removed" do
    {:ok, new, true} = CodexConfig.add("model = \"x\"\n", @client)

    later =
      new <>
        "\n[hooks.state.\"/h/hooks.json:session_start:0:0\"]\ntrusted_hash = \"sha256:ab\"\n"

    {:ok, back, _} = CodexConfig.remove(later)

    assert back ==
             "model = \"x\"\n\n[hooks.state.\"/h/hooks.json:session_start:0:0\"]\ntrusted_hash = \"sha256:ab\"\n"
  end

  test "CRLF lines around it are kept" do
    text = "a = 1\r\n\r\n[x]\r\nb = 2\r\n"
    {:ok, new, true} = CodexConfig.add(text, @client)
    {:ok, back, _} = CodexConfig.remove(new)
    assert back == text
  end

  describe "anything else that defines mcp_servers.hub is refused, and named" do
    for {name, text} <- [
          other_values: "[mcp_servers.hub]\ncommand = \"/x/hub\"\nargs = [\"mcp\"]\n",
          another_key:
            "[mcp_servers.hub]\ncommand = \"/opt/homebrew/bin/hub\"\nargs = [\"mcp\", \"--harness\", \"codex\"]\nenv_vars = [\"HUB_NAME\", \"HUB_SOCKET\", \"HUB_HOME\", \"REX_BLOCK\", \"CODEX_HOME\"]\nstartup_timeout_sec = 20\n",
          sub_table: "[mcp_servers.hub.env]\nA = \"1\"\n",
          dotted_root: "mcp_servers.hub.command = \"x\"\n",
          dotted_in_table: "[mcp_servers]\nhub.command = \"x\"\n",
          inline_hub: "[mcp_servers]\nhub = { command = \"x\" }\n",
          inline_servers: "mcp_servers = { hub = { command = \"x\" } }\n",
          quoted_header: "[\"mcp_servers\" . 'hub']\ncommand = \"x\"\n",
          array_of_tables: "[[mcp_servers]]\nname = \"hub\"\n",
          twice:
            "[mcp_servers.hub]\ncommand = \"/opt/homebrew/bin/hub\"\nargs = [\"mcp\", \"--harness\", \"codex\"]\nenv_vars = [\"HUB_NAME\", \"HUB_SOCKET\", \"HUB_HOME\", \"REX_BLOCK\", \"CODEX_HOME\"]\n[mcp_servers.hub]\nx = 1\n"
        ] do
      test "#{name}" do
        text = unquote(text)
        assert {:ok, {:other, found}} = CodexConfig.status(text, @client)
        assert found != ""
        assert {:error, why} = CodexConfig.add(text, @client)
        assert why =~ "it defines mcp_servers.hub already"
        assert why =~ String.trim(found) |> String.split("\n") |> hd()
        assert why =~ ~s|command = "/opt/homebrew/bin/hub"|
      end
    end
  end

  test "a table of ours with another client is replaced only through --remove-codex" do
    old =
      "[mcp_servers.hub]\ncommand = \"/usr/local/bin/hub\"\nargs = [\"mcp\", \"--harness\", \"codex\"]\n"

    assert {:error, why} = CodexConfig.add(old, @client)
    assert why =~ "--remove-codex does that"
    assert {:ok, "", ^old} = CodexConfig.remove(old)
  end

  test "removal leaves a table that does not run a hub client, and anything not a plain table" do
    for text <- [
          "[mcp_servers.hub]\ncommand = \"/x/other\"\nargs = [\"mcp\"]\n",
          "[mcp_servers.hub]\ncommand = \"/x/hub\"\nargs = [\"serve\"]\n",
          "[mcp_servers.hub]\ncommand = \"/x/hub-wrapper\"\nargs = [\"mcp\"]\n",
          "[mcp_servers]\nhub = { command = \"/x/hub\", args = [\"mcp\"] }\n"
        ] do
      assert {:left, _why} = CodexConfig.remove(text), text
      assert {:error, why} = CodexConfig.add(text, @client)
      assert why =~ "--remove-codex does not"
    end

    assert CodexConfig.remove("a = 1\n") == {:ok, "a = 1\n", nil}
    assert CodexConfig.remove(nil) == {:ok, nil, nil}
  end

  test "a table of ours with a key added by hand is left whole, and named" do
    text = table() <> "env = { HUB_TOKEN = \"s3cret\" }\nstartup_timeout_sec = 20\n"
    assert {:left, why} = CodexConfig.remove(text)
    assert why =~ "has keys this command does not write (env, startup_timeout_sec); left alone"
    refute why =~ "s3cret"

    # a key name with a control byte is shown escaped, as TOML would have it
    assert {:left, why} = CodexConfig.remove(table() <> ~s|"a\\u001bb" = 1\n|)
    assert why =~ ~s|("a\\u001Bb")|
    refute why =~ "\e"
  end

  test "what is there is printed without the values of keys this command does not write" do
    for text <- [
          table() <> "env = { HUB_TOKEN = \"s3cret\" }\nbearer_token = \"s3cret\"\n",
          "[mcp_servers.hub.env]\nHUB_TOKEN = \"s3cret\"\n",
          "[mcp_servers]\nhub = { command = \"/x/hub\", env = { T = \"s3cret\" } }\n",
          "[mcp_servers.hub]\ncommand = { s = \"s3cret\" }\n"
        ] do
      assert {:ok, {:other, found}} = CodexConfig.status(text, @client)
      refute found =~ "s3cret", text
      assert {:error, why} = CodexConfig.add(text, @client)
      refute why =~ "s3cret", text
      assert why =~ " = …"
    end

    {:ok, {:other, found}} =
      CodexConfig.status(table() <> "env = { HUB_TOKEN = \"s3cret\" }\n", @client)

    assert found == table() <> "env = …\n"
  end

  test "a value of command, args or env_vars is printed only when it is what this command writes" do
    for text <- [
          ~s|[mcp_servers.hub]\ncommand = "npx"\nargs = ["-y", "srv", "--api-key", "sk-s3cret"]\n|,
          ~s|[mcp_servers.hub]\ncommand = "/opt/s3cret/serve"\n|,
          ~s|[mcp_servers.hub]\ncommand = "/x/hub" # token s3cret\nargs = ["mcp"]\n|,
          ~s|mcp_servers.hub.args = ["--token", "s3cret"]\n|,
          ~s|[mcp_servers]\nhub.env_vars = ["S3CRET_KEY"] # s3cret\n|,
          String.replace(table(), "args =", "# s3cret\nargs =") <> "env = {}\n",
          String.replace(table(), "\"codex\"]", "\"codex\"] # s3cret") <> "x = 1\n"
        ] do
      assert {:ok, {:other, found}} = CodexConfig.status(text, @client), text
      refute found =~ ~r/s3cret/i, text
      assert {:error, why} = CodexConfig.add(text, @client)
      refute why =~ ~r/s3cret/i, text
    end

    # what equals this command's own value is shown, so the difference can be seen
    {:ok, {:other, found}} =
      CodexConfig.status(String.replace(table(), @client, "/elsewhere/hub"), @client)

    assert found =~ "command = …\n"
    assert found =~ ~s|args = ["mcp", "--harness", "codex"]\n|
    assert found =~ "env_vars = ["

    {:ok, {:other, found}} =
      CodexConfig.status(~s|mcp_servers."hub".args = ["mcp"]\n|, @client)

    assert found == "mcp_servers.hub.args = …\n"
  end

  test "what --remove-codex prints of a table of ours holds no value it does not write" do
    text = ~s|[mcp_servers.hub]\ncommand = "/x/hub"\nargs = ["mcp", "--token", "s3cret"]\n|
    assert {:ok, "", removed} = CodexConfig.remove(text)
    refute removed =~ "s3cret"
    # the command is a hub client's path (that is what makes the table ours), so it is shown
    assert removed == "[mcp_servers.hub]\ncommand = \"/x/hub\"\nargs = …\n"
  end

  test "a key under [mcp_servers] is shown with its whole name" do
    assert {:ok, {:other, "mcp_servers.hub.command = …\n"}} =
             CodexConfig.status(~s|[mcp_servers]\nhub.command = "s3cret"\n|, @client)

    assert {:ok, {:other, "mcp_servers.hub = …\n"}} =
             CodexConfig.status(~s|[mcp_servers]\nhub = { command = "s3cret" }\n|, @client)
  end

  describe "Codex's tool approvals for the hub's table count with it" do
    defp approval(tool, mode \\ "approve"),
      do: "[mcp_servers.hub.tools.#{tool}]\napproval_mode = \"#{mode}\"\n"

    # what Codex writes after "Always allow": each right after the table, a blank line before
    defp approved(text, tools) do
      [head, rest] = String.split(text, table(), parts: 2)
      head <> table() <> Enum.map_join(tools, "", &("\n" <> approval(&1))) <> rest
    end

    test "one and two, as Codex writes them: there, nothing to add, removed to the byte" do
      {:ok, base, true} = CodexConfig.add("model = \"x\"\n", @client)

      trust =
        "\n[hooks.state.\"/h/hooks.json:session_start:0:0\"]\ntrusted_hash = \"sha256:ab\"\n"

      for tools <- [["whoami"], ["whoami", "agents"]] do
        text = approved(base <> trust, tools)
        assert CodexConfig.status(text, @client) == {:ok, :same}
        assert CodexConfig.approvals(text) == length(tools)
        assert CodexConfig.add(text, @client) == {:ok, text, false}

        assert {:ok, back, removed} = CodexConfig.remove(text)
        assert back == "model = \"x\"\n" <> trust
        assert removed == table() <> Enum.map_join(tools, "", &approval/1)
      end
    end

    test "apart from the table, with another table between, before it, quoted" do
      tui = "[tui]\na = 1\n"
      whoami = "[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"
      agents = "[mcp_servers.hub.tools.agents]\napproval_mode = \"approve\"\n"

      # {text, what stays, what is printed}
      for {text, back, removed} <- [
            # first in the file, the table has no blank line before it: the one after it stays
            {table() <> "\n" <> tui <> "\n" <> approval("whoami") <> "\n" <> approval("agents"),
             "\n" <> tui, table() <> whoami <> agents},
            {approval("whoami") <> "\n" <> tui <> "\n" <> table(), "\n" <> tui,
             whoami <> table()},
            {table() <> "\n[mcp_servers . hub . tools . \"my tool\"]\napproval_mode = \"auto\"\n",
             "", table() <> "[mcp_servers.hub.tools.\"my tool\"]\napproval_mode = \"auto\"\n"},
            {table() <> "\n[mcp_servers.hub.tools.'x.y']\napproval_mode = 'prompt' # Codex's\n",
             "", table() <> "[mcp_servers.hub.tools.\"x.y\"]\napproval_mode = \"prompt\"\n"}
          ] do
        assert CodexConfig.status(text, @client) == {:ok, :same}, text
        assert CodexConfig.approvals(text) == length(String.split(removed, "approval_mode")) - 1
        assert CodexConfig.remove(text) == {:ok, back, removed}
      end
    end

    test "only Codex's four values are printed; any other one-line string is still Codex's" do
      text = table() <> "\n" <> approval("x", "writes") <> "\n" <> approval("y", "s3cret")
      assert CodexConfig.approvals(text) == 2
      assert {:ok, "", removed} = CodexConfig.remove(text)
      assert removed =~ ~s|[mcp_servers.hub.tools.x]\napproval_mode = "writes"\n|
      assert removed =~ "[mcp_servers.hub.tools.y]\napproval_mode = …\n"
      refute removed =~ "s3cret"
    end

    test "CRLF: added, approved, removed to the byte" do
      text = "a = 1\r\n\r\n[x]\r\nb = 2\r\n"
      {:ok, new, true} = CodexConfig.add(text, @client)
      crlf = String.replace(table(), "\n", "\r\n")

      approved =
        String.replace(
          new,
          crlf,
          crlf <> "\r\n" <> String.replace(approval("whoami"), "\n", "\r\n")
        )

      assert approved != new
      assert CodexConfig.status(approved, @client) == {:ok, :same}
      assert CodexConfig.approvals(approved) == 1
      assert {:ok, ^text, removed} = CodexConfig.remove(approved)
      assert removed == table() <> approval("whoami")
    end

    for {name, extra} <- [
          another_key:
            "[mcp_servers.hub.tools.x]\napproval_mode = \"approve\"\ntoken = \"s3cret\"\n",
          no_mode: "[mcp_servers.hub.tools.x]\ntoken = \"s3cret\"\n",
          empty: "[mcp_servers.hub.tools.x]\n",
          dotted: "[mcp_servers.hub.tools.x]\napproval_mode.y = \"s3cret\"\n",
          not_a_string: "[mcp_servers.hub.tools.x]\napproval_mode = [\"s3cret\"]\n",
          many_lines: "[mcp_servers.hub.tools.x]\napproval_mode = \"\"\"\ns3cret\"\"\"\n",
          twice:
            "[mcp_servers.hub.tools.x]\napproval_mode = \"approve\"\n[mcp_servers.hub.tools.x]\napproval_mode = \"s3cret\"\n",
          tools_itself: "[mcp_servers.hub.tools]\nx = { approval_mode = \"s3cret\" }\n",
          deeper: "[mcp_servers.hub.tools.x.y]\napproval_mode = \"s3cret\"\n",
          other_sub_table: "[mcp_servers.hub.env]\nTOKEN = \"s3cret\"\n",
          array: "[[mcp_servers.hub.tools.x]]\napproval_mode = \"s3cret\"\n",
          # a valid one next to a foreign one: the foreign one decides
          mixed:
            "[mcp_servers.hub.tools.ok]\napproval_mode = \"approve\"\n\n[mcp_servers.hub.tools.x]\ntoken = \"s3cret\"\n",
          # in the table itself, no blank line before
          dotted_in_table: "\b" <> "tools.x.approval_mode = \"s3cret\"\n"
        ] do
      test "anything else stays someone else's, named without its values: #{name}" do
        text =
          case unquote(extra) do
            "\b" <> in_table -> table() <> in_table
            extra -> table() <> "\n" <> extra
          end

        assert {:ok, {:other, found}} = CodexConfig.status(text, @client)
        refute found =~ "s3cret"
        assert {:error, why} = CodexConfig.add(text, @client)
        refute why =~ "s3cret"
        assert {:left, why} = CodexConfig.remove(text)
        refute why =~ "s3cret"
        assert CodexConfig.approvals(text) == 0
      end
    end

    test "a tool's table with another key is named whole, its values left out" do
      text = table() <> "\n" <> approval("whoami") <> "token = \"s3cret\"\n"
      assert {:ok, {:other, found}} = CodexConfig.status(text, @client)
      assert found =~ "[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\ntoken = …\n"
      refute found =~ "s3cret"
    end

    test "a table that is not ours: its approvals stay with it" do
      foreign = "[mcp_servers.hub]\ncommand = \"/x/other\"\nargs = [\"mcp\"]\n"
      text = foreign <> "\n" <> approval("whoami")
      assert {:left, _} = CodexConfig.remove(text)
      assert {:ok, {:other, found}} = CodexConfig.status(text, @client)
      assert found =~ "[mcp_servers.hub.tools.whoami]"

      hand = table() <> "startup_timeout_sec = 20\n\n" <> approval("whoami")
      assert {:left, why} = CodexConfig.remove(hand)
      assert why =~ "(startup_timeout_sec)"
    end

    test "approvals without the table are no table of ours: refused, and left" do
      text = "a = 1\n\n" <> approval("whoami")

      assert {:ok, {:other, "[mcp_servers.hub.tools.whoami]\napproval_mode = \"approve\"\n"}} =
               CodexConfig.status(text, @client)

      assert {:error, why} = CodexConfig.add(text, @client)
      assert why =~ "--remove-codex does not: there is no table"
      assert {:left, why} = CodexConfig.remove(text)
      assert why =~ "only Codex's tool approvals for mcp_servers.hub are there, without the table"
      assert CodexConfig.approvals(text) == 0
    end

    test "a table that is not ours, with approvals: the refusal says they go with it" do
      text = "[mcp_servers.hub]\ncommand = \"/x/other\"\n\n" <> approval("whoami")
      assert {:error, why} = CodexConfig.add(text, @client)
      assert why =~ "were given to that server: take them out with it"

      assert {:error, why} =
               CodexConfig.add("[mcp_servers.hub]\ncommand = \"/x/other\"\n", @client)

      refute why =~ "given to that server"
    end
  end

  test "what --remove-codex prints of the removed table holds no comment" do
    text = String.replace(table(), "args =", "# token s3cret\nargs =")
    assert {:ok, "", removed} = CodexConfig.remove(text)
    refute removed =~ "s3cret"
    assert removed == table()
  end

  test "taken out of the middle of a file, with what comes after it" do
    {:ok, new, true} = CodexConfig.add("a = 1\n", @client)
    later = new <> "\n[other]\nb = 2\n"
    assert {:ok, "a = 1\n\n[other]\nb = 2\n", _} = CodexConfig.remove(later)
  end

  test "comments in and after the table, and a file that starts with a blank line" do
    text = "\n" <> String.replace(table(), "args =", "# why\nargs =") <> "# after\n"
    assert CodexConfig.status(text, @client) == {:ok, :same}
    assert {:ok, "# after\n", _} = CodexConfig.remove(text)
  end

  test "a CRLF file gets the table in CRLF" do
    {:ok, new, true} = CodexConfig.add("a = 1\r\n", @client)
    refute new =~ ~r/[^\r]\n/
    assert CodexConfig.status(new, @client) == {:ok, :same}
  end

  test "a client path with DEL in it is escaped, as TOML wants" do
    client = "/a\x7Fb/hub"
    assert CodexConfig.table(client) =~ ~S|command = "/a\u007Fb/hub"|
    assert CodexConfig.status(CodexConfig.table(client), client) == {:ok, :same}
  end

  test "a date at the very end of the file is read, not crashed on" do
    assert {:ok, [_]} = CodexConfig.scan("d = 1979-05-27 ")
    assert {:ok, [_]} = CodexConfig.scan("d = 1979-05-27 07:32:00")
  end

  test "a file it cannot follow is refused, never guessed at" do
    for text <- [
          "a = \"no end\n",
          "a = '''\nno end\n",
          "[mcp_servers.hub\n",
          "a = [1, 2\n",
          "a = { b = 1\n",
          "= 1\n",
          "a = 1 b = 2\n",
          "a = \"\\q\"\n",
          "a = \"\\u+123\"\n",
          "a = \"\\uD800\"\n"
        ] do
      assert {:error, why} = CodexConfig.add(text, @client), inspect(text)
      assert why =~ "could not be read as TOML"
      assert {:error, _} = CodexConfig.remove(text)
    end
  end
end
