defmodule Script.AntigravityProbeTest do
  # script/antigravity-probe: the MCP server and the hook are fed what a client sends, and the
  # log must hold the markers, ids and key names the trial needs, and none of the text.
  use ExUnit.Case, async: true

  @dir Path.expand("../../script/antigravity-probe", __DIR__)

  @tag :tmp_dir
  test "the MCP probe answers the handshake and logs ids, never text", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    conversation = "6f1c2b9e-1111-4222-8333-944455556666"

    lines = [
      %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-06-18",
          clientInfo: %{name: "antigravity", version: "1.5.25"}
        }
      },
      %{jsonrpc: "2.0", method: "notifications/initialized"},
      %{jsonrpc: "2.0", id: "list-1", method: "tools/list"},
      %{
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: %{
          name: "probe",
          arguments: %{note: "A1"},
          _meta: %{
            "antigravity.google/conversation_id" => conversation,
            "antigravity.google/root_conversation_id" => "root-1",
            "antigravity.google/parent_conversation_id" => "parent-1",
            "antigravity.google/agent_name" => "worker",
            "antigravity.google/artifacts_dir" => "/home/someone/artifacts-private",
            "progressToken" => "tok-private-value",
            "key with\nnewline-private" => 1
          }
        }
      },
      %{
        jsonrpc: "2.0",
        id: 4,
        method: "tools/call",
        params: %{
          name: "probe",
          arguments: %{note: "please read my secret plan", other: "hidden"},
          _meta: %{"antigravity.google/conversation_id" => "an id with spaces-private"}
        }
      },
      %{
        jsonrpc: "2.0",
        id: 8,
        method: "tools/call",
        params: %{
          name: "probe",
          arguments: %{note: "A2"},
          _meta: %{"com.google.antigravity/conversation_id" => conversation}
        }
      },
      %{jsonrpc: "2.0", id: 5, method: "tools/call", params: %{name: "other"}},
      %{jsonrpc: "2.0", id: 6, method: "resources/list"},
      # a client's response to a request: no reply
      %{jsonrpc: "2.0", id: 7, result: %{}},
      "this is not json-private"
    ]

    {out, 0} =
      run(["probe-mcp.pl", log], lines,
        env: [
          {"PROBE_SENTINEL", "1"},
          {"PROBE_SHELL_SENTINEL", nil},
          {"PROBE_OTHER_SECRET", "env-private-value"},
          # Antigravity-like names: logged by name, never by value
          {"ANTIGRAVITY_CONVERSATION_ID", conversation},
          {"GEMINI_PROBE_TOKEN", "token-env-private"}
        ]
      )

    replies = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert [init, list, call, call2, call3, unknown_tool, unsupported] = replies
    assert %{"id" => 8, "result" => _} = call3
    assert %{"id" => 1, "result" => %{"protocolVersion" => "2025-06-18"}} = init
    assert %{"id" => "list-1", "result" => %{"tools" => [%{"name" => "probe"}]}} = list
    assert %{"id" => 3, "result" => %{"content" => [%{"type" => "text"}]}} = call
    assert call2["id"] == 4
    assert %{"id" => 5, "error" => %{"code" => -32602}} = unknown_tool
    assert %{"id" => 6, "error" => %{"code" => -32601}} = unsupported

    text = File.read!(log)
    entries = text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert [%{"event" => "start"} | _] = entries
    assert %{"event" => "end"} = List.last(entries)
    assert [marker] = entries |> Enum.map(& &1["marker"]) |> Enum.uniq()
    assert marker =~ ~r/\A[0-9a-f]{16}\z/
    assert Enum.all?(entries, &(&1["sentinel_env"] == true and &1["sentinel_shell"] == false))
    # perl's parent program, as a name: never a path
    assert [parent] = entries |> Enum.map(& &1["parent"]) |> Enum.uniq()
    refute is_binary(parent) and String.contains?(parent, "/")

    # once per process: the ancestors as names, the environment as names
    [start | _] = entries
    assert is_list(start["ancestors"]) and start["ancestors"] != []
    refute Enum.any?(start["ancestors"], &String.contains?(&1, "/"))
    assert hd(start["ancestors"]) == parent
    assert "ANTIGRAVITY_CONVERSATION_ID" in start["env_names"]
    assert "GEMINI_PROBE_TOKEN" in start["env_names"]
    refute "PROBE_OTHER_SECRET" in start["env_names"]
    assert "ANTIGRAVITY_CONVERSATION_ID" in start["env_uuid_names"]
    refute "GEMINI_PROBE_TOKEN" in start["env_uuid_names"]

    initialize = Enum.find(entries, &(&1["method"] == "initialize"))
    assert initialize["client_name"] == "antigravity"
    assert initialize["client_version"] == "1.5.25"
    assert initialize["protocol_version"] == "2025-06-18"
    assert initialize["client_capabilities"] == %{}

    assert Enum.map(entries, &(&1["method"] || &1["event"])) ==
             [
               "start",
               "initialize",
               "notifications/initialized",
               "tools/list",
               "tools/call",
               "tools/call",
               "tools/call",
               "tools/call",
               "resources/list",
               "message",
               "unreadable",
               "end"
             ]

    [with_meta, odd_id, other_prefix, other] =
      Enum.filter(entries, &(&1["method"] == "tools/call"))

    # another prefix for the key: still the call's id, the key named
    assert other_prefix["conversation_id"] == conversation
    assert other_prefix["conversation_id_key"] == "com.google.antigravity/conversation_id"
    assert other_prefix["env_equals"] == ["ANTIGRAVITY_CONVERSATION_ID"]
    assert with_meta["conversation_id"] == conversation
    assert with_meta["root_conversation_id"] == "root-1"
    assert with_meta["conversation_id_key"] == "antigravity.google/conversation_id"
    assert with_meta["parent_conversation_id"] == "parent-1"
    assert with_meta["agent_name"] == "worker"

    assert with_meta["meta_has"] == %{
             "conversation_id" => true,
             "root_conversation_id" => true,
             "parent_conversation_id" => true,
             "agent_name" => true,
             "artifacts_dir" => true
           }

    assert other_prefix["meta_has"]["conversation_id"] == true
    assert other_prefix["meta_has"]["artifacts_dir"] == false

    # sorted by the keys as they came, the odd one masked in its place
    assert with_meta["meta_keys"] == [
             "antigravity.google/agent_name",
             "antigravity.google/artifacts_dir",
             "antigravity.google/conversation_id",
             "antigravity.google/parent_conversation_id",
             "antigravity.google/root_conversation_id",
             "(odd key)",
             "progressToken"
           ]

    assert with_meta["note"] == "A1"
    # the variable that holds this call's id, by name
    assert with_meta["env_equals"] == ["ANTIGRAVITY_CONVERSATION_ID"]
    # an id of an unexpected shape is present, logged as its shape only
    assert odd_id["conversation_id"] == "(odd: string, 25 chars)"
    assert odd_id["note"] == "(not a short word)"
    assert other["tool"] == "other" and other["conversation_id"] == nil

    for value <- [
          "tok-private-value",
          "env-private-value",
          "secret plan",
          "hidden",
          "newline-private",
          "spaces-private",
          "json-private",
          "token-env-private",
          "artifacts-private"
        ],
        do: refute(text =~ value)

    report = run!(["probe-report.pl", log])
    assert report =~ "MCP processes: 1"
    assert report =~ "tools/call without a current conversation id: 1 of 4"
  end

  @tag :tmp_dir
  test "the hook logs the event, id, folder and key names, and changes nothing",
       %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")

    input = %{
      "hookEventName" => "PreToolUse",
      "conversationId" => "ec000000-0000-4000-8000-00000000a6e1",
      "cwd" => "/workspace/project",
      "workspacePaths" => ["/workspace/project"],
      "lastUserInput" => "the user's private words",
      "transcriptPath" => "/private/transcript.jsonl",
      "toolCall" => %{
        "id" => "toolu_01",
        "name" => "call_mcp_tool",
        "args" => %{"Arguments" => "tool-private"}
      }
    }

    env = [
      {"CASCADE_PROBE_ID", input["conversationId"]},
      {"ANTIGRAVITY_CSRF_TOKEN", "csrf-private"}
    ]

    # {} for every event: none of them changes anything with it (PreToolUse, which has no
    # such answer, is not registered by the probe; called anyway, it gets no decision)
    for event <- ~w(PostToolUse SessionStart PreInvocation PostInvocation Stop PreToolUse) do
      assert {"{}\n", 0} =
               run(["probe-hook.pl", log], [%{input | "hookEventName" => event}], env: env)
    end

    text = File.read!(log)
    [post, start | _] = text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert post["event"] == "PostToolUse" and start["event"] == "SessionStart"
    assert post["conversation_id"] == "ec000000-0000-4000-8000-00000000a6e1"
    assert post["cwd"] == "/workspace/project"
    assert post["keys"] == Enum.sort(Map.keys(input))
    assert post["tool_call_id"] == "toolu_01" and post["tool"] == "call_mcp_tool"
    # the hook's own environment holds the id: by that variable's name
    assert post["env_equals"] == ["CASCADE_PROBE_ID"]
    assert start["env_equals"] == ["CASCADE_PROBE_ID"]
    assert post["known_env"]["ANTIGRAVITY_CSRF_TOKEN"] == true
    assert post["known_env"]["ANTIGRAVITY_CONVERSATION_ID"] == false

    for value <- ["private words", "transcript.jsonl", "tool-private", "csrf-private"],
        do: refute(text =~ value)

    # Stop's own fields: true or false and a plain word, nothing else of them
    stop =
      text
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.find(&(&1["event"] == "Stop"))

    assert Map.take(stop, ~w(fully_idle continuation_active termination_reason)) ==
             %{"fully_idle" => nil, "continuation_active" => nil, "termination_reason" => nil}

    refute Map.has_key?(post, "fully_idle")

    stop_input =
      Map.merge(input, %{
        "hookEventName" => "Stop",
        "fullyIdle" => false,
        "continuationActive" => "maybe-private",
        "terminationReason" => "NO_TOOL_CALL"
      })

    assert {"{}\n", 0} = run(["probe-hook.pl", log], [stop_input], env: env)
    last = log |> File.read!() |> String.split("\n", trim: true) |> List.last() |> Jason.decode!()
    assert last["fully_idle"] == false
    assert last["termination_reason"] == "NO_TOOL_CALL"
    assert last["continuation_active"] == "(odd: string, 13 chars)"
    refute File.read!(log) =~ "maybe-private"

    report = run!(["probe-report.pl", log])

    assert report =~
             "ec000000-0000-4000-8000-00000000a6e1: events PostInvocation x1, PostToolUse x1, " <>
               "PreInvocation x1, PreToolUse x1, SessionStart x1, Stop x2"
  end

  @tag :tmp_dir
  test "a log that cannot be written stops neither the server nor the hook", %{tmp_dir: tmp} do
    log = Path.join([tmp, "no such folder", "probe.jsonl"])

    {out, 0} = run(["probe-mcp.pl", log], [%{jsonrpc: "2.0", id: 1, method: "ping"}])
    assert %{"id" => 1, "result" => %{}} = Jason.decode!(out)

    assert {"{}\n", 0} = run(["probe-hook.pl", log], [%{"hookEventName" => "PostToolUse"}])

    refute File.exists?(log)
  end

  @tag :tmp_dir
  test "the terminal probe logs names of the environment, never a value", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    id = "0b7e5d1a-2222-4333-8444-955566667777"

    env = [
      {"ANTIGRAVITY_CONVERSATION_ID", id},
      {"ANTIGRAVITY_CSRF_TOKEN", "csrf-private-value"},
      {"ANTIGRAVITY_LS_ADDRESS", "127.0.0.1:65000"}
    ]

    # it writes only to the probe.jsonl beside it, so it runs from a copy, and only once that
    # file exists
    for f <- ~w(probe-env.pl probe-common.pl), do: File.cp!(Path.join(@dir, f), Path.join(tmp, f))
    {_, 2} = run(["probe-env.pl", "E0"], [], env: env, dir: tmp)
    refute File.exists?(log)
    File.write!(log, "")

    {out, 0} = run(["probe-env.pl", "E1", id], [], env: env, dir: tmp)
    assert out == "probe-env: logged note E1\n"
    {_, 0} = run(["probe-env.pl", "E2"], [], env: env, dir: tmp)
    {_, 0} = run(["probe-env.pl", "a note with words"], [], env: env, dir: tmp)
    # a third word, such as a file to write to, is refused
    {_, 2} = run(["probe-env.pl", "E3", id, Path.join(tmp, "elsewhere")], [], env: env, dir: tmp)
    refute File.exists?(Path.join(tmp, "elsewhere"))

    text = File.read!(log)
    [given, none, odd] = text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert given["src"] == "env" and given["note"] == "E1"
    assert given["cwd"] == real_path(tmp)
    assert is_list(given["ancestors"]) and given["ancestors"] != []
    refute Enum.any?(given["ancestors"], &String.contains?(&1, "/"))

    for name <- ~w(ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_CSRF_TOKEN ANTIGRAVITY_LS_ADDRESS),
        do: assert(name in given["env_names"])

    # (the test's own environment may hold more UUID-shaped variables)
    assert "ANTIGRAVITY_CONVERSATION_ID" in given["env_uuid_names"]
    refute "ANTIGRAVITY_CSRF_TOKEN" in given["env_uuid_names"]
    assert given["env_equals"] == ["ANTIGRAVITY_CONVERSATION_ID"]

    assert given["known_env"] == %{
             "ANTIGRAVITY_CONVERSATION_ID" => true,
             "ANTIGRAVITY_CSRF_TOKEN" => true,
             "ANTIGRAVITY_LS_ADDRESS" => true,
             "ANTIGRAVITY_PROJECT_ID" => false,
             "ANTIGRAVITY_AGENTAPI_EXE" => false
           }

    # no id given: unknown, not "none"
    assert Map.has_key?(none, "env_equals") and none["env_equals"] == nil
    assert odd["note"] == "(not a short word)"

    for value <- ["csrf-private-value", "127.0.0.1:65000", "a note with words"],
        do: refute(text =~ value)

    report = run!(["probe-report.pl", log])
    assert report =~ "Terminal probe (probe-env.pl): 3 line(s)"

    assert report =~
             "P5 the terminal's environment knows the conversation: yes, ANTIGRAVITY_CONVERSATION_ID"
  end

  @tag :tmp_dir
  test "the report answers P1 to P6 in one line each", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    a = "aaaaaaaa-0000-4000-8000-000000000001"
    b = "bbbbbbbb-0000-4000-8000-000000000002"
    child = "cccccccc-0000-4000-8000-000000000003"

    mcp = fn marker, fields ->
      Map.merge(
        %{src: "mcp", marker: marker, pid: 10, ppid: 9, parent: "agy", cwd: "/w/a"},
        fields
      )
    end

    call = fn marker, t, note, id, root ->
      mcp.(marker, %{
        t: t,
        event: "message",
        method: "tools/call",
        note: note,
        conversation_id: id,
        root_conversation_id: root
      })
    end

    hook = fn t, id -> %{src: "hook", t: t, event: "PostToolUse", conversation_id: id} end

    lines = [
      mcp.("m1", %{
        t: 100,
        event: "start",
        ancestors: ["agy", "zsh"],
        env_names: ["ANTIGRAVITY_X"]
      }),
      call.("m1", 101, "A1", a, a),
      hook.(102, a),
      call.("m1", 110, "B1", b, b),
      hook.(111, b),
      call.("m1", 120, "child1", child, a),
      hook.(121, child),
      call.("m1", 130, "X1", nil, nil),
      %{src: "env", t: 140, note: "E1", ancestors: ["zsh", "agy"], env_names: [], env_equals: []},
      %{src: "runner", t: 150, step: "send-message W1", ok: true, exit: 0},
      call.("m1", 157, "W1", a, a),
      hook.(158, a)
    ]

    File.write!(log, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    report = run!(["probe-report.pl", log])

    assert report =~ "P1 one MCP process per what: a process served several conversations: m1"
    assert report =~ "P2 the current id on every call: no: 1 of 5 without (notes X1)"

    assert report =~
             "P3 the hook's id equals the call's id: no: 4 a hook had the same id, 1 no id on the call"

    assert report =~
             "P4 the MCP server's ancestors and environment: ancestors agy < zsh; " <>
               "named like Antigravity: yes (agy); environment names ANTIGRAVITY_X"

    assert report =~
             "P5 the terminal's environment knows the conversation: no: no variable held the id given"

    assert report =~
             "P6 a message from an outside shell into a conversation that is not open starts a turn: " <>
               "yes: a tools/call " <>
               "with note W1 came 7 s after the message"

    empty = Path.join(tmp, "empty.jsonl")
    File.write!(empty, "")
    report = run!(["probe-report.pl", empty])

    for q <- ~w(P1 P2 P3 P4 P5 P6 P7 P8 P9),
        do: assert(report =~ ~r/^#{q} .*: not tried/m)
  end

  test "the runner's dry run writes the trial files and starts no agy" do
    base =
      Path.join(
        System.tmp_dir!(),
        "agy-probe-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    home = Path.join(base, "home")
    bin = Path.join(base, "bin")
    record = Path.join(base, "agy-was-called")
    dir = Path.join(base, "trials")
    File.mkdir_p!(home)
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf(base) end)

    # a stand-in `agy` that only records that it was started
    stand_in = Path.join(bin, "agy")
    File.write!(stand_in, "#!/bin/sh\necho \"$@\" >> '#{record}'\n")
    File.chmod!(stand_in, 0o755)

    {out, 0} = runner(["--dry-run", dir], home, bin)
    refute File.exists?(record)

    real = dir |> Path.expand() |> real_path()
    files = Path.join(real, "files")
    log = Path.join(files, "probe.jsonl")

    for f <- ~w(probe-common.pl probe-mcp.pl probe-hook.pl probe-env.pl probe-report.pl),
        do: assert(File.read!(Path.join(files, f)) == File.read!(Path.join(@dir, f)))

    settings = Jason.decode!(File.read!(Path.join(files, "settings.json")))

    assert settings["permissions"]["allow"] ==
             ["mcp(probe/probe)", "command(/usr/bin/perl #{files}/probe-env.pl)"]

    assert settings["trustedWorkspaces"] == [
             Path.join(real, "probe-a"),
             Path.join(real, "probe-b")
           ]

    for p <- ~w(probe-a probe-b) do
      mcp = Jason.decode!(File.read!(Path.join([real, p, ".agents", "mcp_config.json"])))

      assert %{"command" => "/usr/bin/perl", "args" => [mcp_pl, ^log]} =
               mcp["mcpServers"]["probe"]

      assert mcp_pl == Path.join(files, "probe-mcp.pl")
      assert Enum.sort(Map.keys(mcp["mcpServers"]["probe"])) == ~w(args command env)

      hooks = Jason.decode!(File.read!(Path.join([real, p, ".agents", "hooks.json"])))["probe"]

      assert Enum.sort(Map.keys(hooks)) ==
               ~w(PostInvocation PostToolUse PreInvocation SessionStart Stop)

      assert [%{"matcher" => "*", "hooks" => [%{"command" => command}]}] = hooks["PostToolUse"]
      assert command == "/usr/bin/perl #{files}/probe-hook.pl #{log}"
    end

    # every step printed, the prompt quoted, a time limit on each, resumes on A's id
    for step <- ~w(A1 B1 A2 C1 child1 E1 D1 S1 S2 S3), do: assert(out =~ "== #{step}: in ")

    # the wake test: a probe call with `wake`, on A
    for {step, wake} <- [{"S1", "agent-now"}, {"S2", "user-now"}, {"S3", "user-later"}],
        do:
          assert(
            out =~
              "agy -p 'Call the probe tool with note #{step} and wake #{wake}. Do nothing else.'"
          )

    assert out =~
             "agy -p 'Call the probe tool with note A1. Do nothing else.' --output-format json"

    assert out =~ "--print-timeout 180s --settings #{files}/settings.json"
    assert out =~ "--conversation DRY-A1"
    assert out =~ "/usr/bin/perl #{files}/probe-env.pl E1 DRY-A1'"

    outside =
      "env -u ANTIGRAVITY_CONVERSATION_ID -u ANTIGRAVITY_PROJECT_ID -u ANTIGRAVITY_AGENTAPI_EXE " <>
        "-u ANTIGRAVITY_LS_ADDRESS -u ANTIGRAVITY_CSRF_TOKEN agy agentapi"

    assert out =~ "#{outside} get-conversation-metadata DRY-A1"

    assert out =~
             "#{outside} send-message DRY-A1 'Call the probe tool with note W1. Do nothing else.'"

    assert out =~ "dry run: nothing was run"

    # named in the script's comments only: never in a line it runs, never printed
    code =
      Path.join(@dir, "run-cli-trials.sh")
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&String.match?(&1, ~r/^\s*#/))

    refute Enum.any?([out | code], &(&1 =~ "--dangerously"))

    # nothing written outside the folder, the stand-in's home untouched
    assert File.ls!(home) == []

    # a folder that is not empty, or whose path needs quoting, is refused
    {_, 1} = runner(["--dry-run", dir], home, bin)
    {msg, 1} = runner(["--dry-run", Path.join(base, "a b")], home, bin)
    assert msg =~ "only letters, digits"
    refute File.exists?(Path.join(base, "a b"))
    {msg, 1} = runner(["--dry-run", "-x"], home, bin)
    assert msg =~ "not an option"
  end

  @tag :tmp_dir
  test "the wake test sends one fixed line into the call's own conversation and logs no value",
       %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    conversation = "6f1c2b9e-1111-4222-8333-944455556666"

    # a stand-in `agentapi`: records its words in a file per kind; `--as-user` is refused with
    # an error that holds an address, the other accepted with an answer of its own
    exe = Path.join(tmp, "agentapi-exe")

    File.write!(exe, """
    #!/bin/sh
    printf '%s\\n' "$@" > "$0.args.$3"
    if [ "$3" = "--as-user" ]; then
      echo '{"error": "dial tcp 127.0.0.1:5999: connection refused-private"}'
      exit 1
    fi
    echo '{"messageId": "m-1", "text": "reply-private"}'
    """)

    File.chmod!(exe, 0o755)

    call = fn id, note, wake, meta ->
      %{
        jsonrpc: "2.0",
        id: id,
        method: "tools/call",
        params: %{name: "probe", arguments: %{note: note, wake: wake}, _meta: meta}
      }
    end

    own = %{"antigravity.google/conversation_id" => conversation}

    lines = [
      %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{elicitation: %{form: %{}}, roots: %{listChanged: true}, sampling: %{}},
          clientInfo: %{name: "antigravity-client", version: "1.0.0"}
        }
      },
      %{jsonrpc: "2.0", id: 2, method: "tools/list"},
      call.(3, "S1", "user-now", own),
      call.(4, "S2", "agent-now", own),
      # each kind once per process; an unknown kind; a call without an id of its own
      call.(5, "S3", "user-now", own),
      call.(6, "S4", "everyone-now", own),
      call.(7, "S5", "agent-later", %{"antigravity.google/conversation_id" => "not an id"}),
      # the turn a wake message started never sends one in turn; what else the agent passes
      # as `wake` is not logged
      call.(8, "WAL", "agent-later", own),
      call.(9, "S6", "csrf-token-private", own)
    ]

    {out, 0} =
      run(["probe-mcp.pl", log], lines,
        env: [
          {"ANTIGRAVITY_AGENTAPI_EXE", exe},
          {"ANTIGRAVITY_LS_ADDRESS", "127.0.0.1:5999"},
          {"ANTIGRAVITY_CSRF_TOKEN", "csrf-token-private"}
        ]
      )

    replies = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    [_init, list | calls] = replies
    [tool] = list["result"]["tools"]

    assert tool["inputSchema"]["properties"]["wake"]["enum"] ==
             ~w(agent-later agent-now user-later user-now)

    texts = Enum.map(calls, &hd(&1["result"]["content"])["text"])
    assert Enum.at(texts, 0) =~ "one wake message (user-now) is sent in 0 s"
    assert Enum.at(texts, 1) =~ "one wake message (agent-now) is sent in 0 s"
    assert Enum.at(texts, 2) =~ "no wake message: sent once already by this process"
    assert Enum.at(texts, 3) =~ "no wake message: not a wake variant"
    assert Enum.at(texts, 4) =~ "no wake message: no conversation id on the call"
    assert Enum.at(texts, 5) =~ "no wake message: a call a wake message asked for"

    # the two sends run detached and log when they are done
    entries =
      wait_for_lines(log, &(length(Enum.filter(&1, fn l -> l["event"] == "wake" end)) == 2))

    wakes = Map.new(Enum.filter(entries, &(&1["event"] == "wake")), &{&1["wake"], &1})

    assert %{
             "outcome" => "refused",
             "exit" => 1,
             "via" => "ANTIGRAVITY_AGENTAPI_EXE",
             "conversation_id" => ^conversation,
             "wake_note" => "WUN",
             "output_keys" => ["error"]
           } = wakes["user-now"]

    # an error that holds digits or a colon: its length only
    assert wakes["user-now"]["error"] =~ ~r/\A\(error of \d+ chars\)\z/

    assert %{"outcome" => "accepted", "exit" => 0, "output_keys" => ["messageId", "text"]} =
             wakes["agent-now"]

    refute Map.has_key?(wakes["agent-now"], "error")

    # the words `agentapi` got: the call's own conversation and the fixed line, nothing else
    assert File.read!(exe <> ".args.--as-user") ==
             Enum.join(
               [
                 "agentapi",
                 "send-message",
                 "--as-user",
                 conversation,
                 "Probe wake test: call the probe tool with note WUN. Do nothing else.",
                 ""
               ],
               "\n"
             )

    assert File.read!(exe <> ".args." <> conversation) ==
             "agentapi\nsend-message\n#{conversation}\n" <>
               "Probe wake test: call the probe tool with note WAN. Do nothing else.\n"

    assert length(Path.wildcard(exe <> ".args.*")) == 2

    assert Enum.count(entries, &(&1["event"] == "wake_scheduled")) == 2
    refused = Enum.filter(entries, &(&1["event"] == "wake_refused"))

    assert Enum.map(refused, & &1["reason"]) == [
             "sent once already by this process",
             "not a wake variant",
             "no conversation id on the call",
             "a call a wake message asked for",
             "not a wake variant"
           ]

    assert Enum.map(refused, & &1["wake"]) ==
             ["user-now", "(not a variant)", "agent-later", "agent-later", "(not a variant)"]

    initialize = Enum.find(entries, &(&1["method"] == "initialize"))

    assert initialize["client_capabilities"] == %{
             "elicitation" => ["form"],
             "roots" => ["listChanged"],
             "sampling" => []
           }

    start = Enum.find(entries, &(&1["event"] == "start"))
    assert start["known_env"]["ANTIGRAVITY_LS_ADDRESS"] == true
    assert start["known_env"]["ANTIGRAVITY_CSRF_TOKEN"] == true

    text = File.read!(log)

    for value <- [
          "csrf-token-private",
          "127.0.0.1:5999",
          "reply-private",
          "connection refused"
        ],
        do: refute(text =~ value)
  end

  @tag :tmp_dir
  test "the wake test finds `agy` on PATH without ANTIGRAVITY_AGENTAPI_EXE, and logs a plain error",
       %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    conversation = "6f1c2b9e-1111-4222-8333-944455556666"

    # what `agy agentapi` answers outside an agent's terminal (P6 of 2026-12-07)
    # (and, for `--as-user`, an error that holds a long word of letters, the shape of a token)
    File.write!(Path.join(bin, "agy"), """
    #!/bin/sh
    if [ "$3" = "--as-user" ]; then
      echo '{"error": "token abcdefghijklmnopqrstuvwxyzprivate refused"}'
      exit 1
    fi
    echo '{"error": "ANTIGRAVITY_LS_ADDRESS is not set"}'
    exit 1
    """)

    File.chmod!(Path.join(bin, "agy"), 0o755)

    lines = [
      %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{
          name: "probe",
          arguments: %{note: "S1", wake: "agent-now"},
          _meta: %{"antigravity.google/conversation_id" => conversation}
        }
      },
      %{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{
          name: "probe",
          arguments: %{note: "S2", wake: "user-now"},
          _meta: %{"antigravity.google/conversation_id" => conversation}
        }
      }
    ]

    {_, 0} = run(["probe-mcp.pl", log], lines, env: [{"PATH", bin}])
    entries = wait_for_lines(log, &(Enum.count(&1, fn l -> l["event"] == "wake" end) == 2))
    wakes = Map.new(Enum.filter(entries, &(&1["event"] == "wake")), &{&1["wake"], &1})

    assert %{
             "outcome" => "no address",
             "via" => "agy on PATH",
             "exit" => 1,
             "error" => "ANTIGRAVITY_LS_ADDRESS is not set"
           } = wakes["agent-now"]

    # a word of more than 12 letters that is not a known variable's name: the length only
    assert wakes["user-now"]["error"] =~ ~r/\A\(error of \d+ chars\)\z/
    refute File.read!(log) =~ "abcdefghijklmnopqrstuvwxyzprivate"

    assert %{"event" => "wake_scheduled", "delay" => 0, "wake_note" => "WAN"} =
             Enum.find(entries, &(&1["event"] == "wake_scheduled"))
  end

  @tag :tmp_dir
  test "the report answers P7 to P9 from the wake test's lines", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    a = "aaaaaaaa-0000-4000-8000-000000000001"
    set = %{"ANTIGRAVITY_LS_ADDRESS" => true, "ANTIGRAVITY_CSRF_TOKEN" => true}
    unset = %{"ANTIGRAVITY_LS_ADDRESS" => false, "ANTIGRAVITY_CSRF_TOKEN" => false}

    mcp = fn marker, fields ->
      Map.merge(
        %{src: "mcp", marker: marker, pid: 10, ppid: 9, parent: "agy", cwd: "/w/a"},
        fields
      )
    end

    call = fn marker, t, note ->
      mcp.(marker, %{t: t, method: "tools/call", note: note, conversation_id: a})
    end

    lines = [
      mcp.("m1", %{t: 100, event: "start", known_env: unset}),
      mcp.("m1", %{
        t: 100,
        method: "initialize",
        client_capabilities: %{"elicitation" => [], "roots" => ["listChanged"]}
      }),
      call.("m1", 101, "S1"),
      mcp.("m1", %{
        t: 102,
        event: "wake",
        wake: "agent-now",
        wake_note: "WAN",
        conversation_id: a,
        sent_at: 101,
        outcome: "no address",
        exit: 1,
        error: "ANTIGRAVITY_LS_ADDRESS is not set"
      }),
      mcp.("m2", %{t: 200, event: "start", known_env: set}),
      call.("m2", 200, "IW1"),
      mcp.("m2", %{
        t: 221,
        event: "wake",
        wake: "agent-later",
        wake_note: "WAL",
        conversation_id: a,
        sent_at: 220,
        outcome: "accepted",
        exit: 0,
        output_keys: ["messageId"]
      }),
      call.("m2", 241, "WAL"),
      call.("m2", 300, "IW2"),
      mcp.("m2", %{
        t: 321,
        event: "wake",
        wake: "user-later",
        wake_note: "WUL",
        conversation_id: a,
        sent_at: 320,
        outcome: "accepted",
        exit: 0
      }),
      mcp.("m2", %{
        t: 330,
        event: "wake_refused",
        wake: "user-later",
        reason: "sent once already by this process"
      }),
      # the same note asked for again much later (by hand): not taken for that send
      call.("m2", 600, "WUL")
    ]

    File.write!(log, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    report = run!(["probe-report.pl", log])

    assert report =~ "client offers: elicitation, roots (listChanged)"

    assert report =~
             "agent-now from process m1 to #{a} via ?: no address (exit 1); error: ANTIGRAVITY_LS_ADDRESS is not set"

    assert report =~ "not sent: user-later (sent once already by this process)"

    assert report =~
             "P7 the MCP server has the language server's address and token: 1 of 2 process(es): m2 (notes IW1, WAL, IW2, WUL)"

    assert report =~
             "P8 send-message from inside the MCP server is accepted: agent-now no address (exit 1); " <>
               "agent-later accepted (exit 0); user-later accepted (exit 0)"

    assert report =~
             "P9 an accepted message starts a turn: agent-later: a turn, note WAL came 21 s after it; " <>
               "user-later: no call with note WUL in that conversation within 120 s"

    File.write!(log, Jason.encode!(mcp.("m1", %{t: 1, event: "start", known_env: unset})) <> "\n")
    report = run!(["probe-report.pl", log])

    assert report =~
             "P7 the MCP server has the language server's address and token: no: in none of 1 process(es)"

    assert report =~ "P8 send-message from inside the MCP server is accepted: not tried"

    no_address =
      mcp.("m1", %{
        t: 2,
        event: "wake",
        wake: "agent-now",
        wake_note: "WAN",
        sent_at: 2,
        outcome: "no address",
        exit: 1
      })

    File.write!(log, Jason.encode!(no_address) <> "\n")

    assert run!(["probe-report.pl", log]) =~
             "P9 an accepted message starts a turn: unknown: no message was accepted"
  end

  @tag :tmp_dir
  # several holds of seconds each, then a server killed once its hold began: on a loaded
  # machine (perl slow to start, the hold slow to begin) that is more than ExUnit's 60 s
  @tag timeout: 180_000
  test "the wait test holds a call, ends it on a cancel and when the input closes",
       %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")

    call = fn id, note, hold ->
      %{
        jsonrpc: "2.0",
        id: id,
        method: "tools/call",
        params: %{name: "probe", arguments: %{note: note, hold: hold}}
      }
    end

    first = [
      %{jsonrpc: "2.0", id: 1, method: "initialize", params: %{protocolVersion: "2025-06-18"}},
      call.(2, "H1", 2),
      %{
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: %{name: "probe", arguments: %{note: "X1"}}
      },
      call.("c4", "H2", 60),
      call.(5, "H3", 60),
      call.(6, "H4", "1; rm -rf private"),
      call.(7, "H5", 1801),
      call.(8, "H6", 60),
      # a fifth hold at once is refused
      call.(9, "H7", 60)
    ]

    cancel = [%{jsonrpc: "2.0", method: "notifications/cancelled", params: %{requestId: "c4"}}]
    input = fn lines -> Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")) end
    a = Path.join(tmp, "first")
    b = Path.join(tmp, "cancel")
    File.write!(a, input.(first))
    File.write!(b, input.(cancel))

    # the input stays open 3 s, then the cancel, then 1 s more
    {out, 0} =
      System.cmd(
        "/bin/sh",
        [
          "-c",
          ~s({ cat "$1"; sleep 3; cat "$2"; sleep 1; } | exec /usr/bin/perl "$3" "$4"),
          "sh",
          a,
          b,
          Path.join(@dir, "probe-mcp.pl"),
          log
        ],
        env: env([])
      )

    replies = out |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    # at once: 1, 3 and the two refused holds; after a second: 2; never: the cancelled and the left
    assert Enum.map(replies, & &1["id"]) == [1, 3, 6, 7, 9, 2]
    text = fn id -> hd(Enum.find(replies, &(&1["id"] == id))["result"]["content"])["text"] end
    assert text.(2) =~ "; held 2 s"
    assert text.(6) =~ "not held: hold is whole seconds from 1 to 1800"
    assert text.(7) =~ "not held"
    assert text.(9) =~ "not held: 4 calls hold already"

    entries = wait_for_lines(log, &Enum.any?(&1, fn e -> e["event"] == "end" end))
    ends = for %{"event" => "hold_end"} = e <- entries, into: %{}, do: {e["note"], e}
    assert ends["H1"]["how"] == "answered"
    # answered once its 2 s were up; how much later is the machine's load, not the server's
    assert ends["H1"]["held"] >= 2
    assert ends["H2"]["how"] == "cancelled by the client"
    # held until the cancel came, read on the server's own clock (whole seconds): a loaded
    # machine starts perl late, so the shell's 3 s say nothing about when H2's hold began
    starts = for %{"event" => "hold_start"} = e <- entries, into: %{}, do: {e["note"], e}
    cancelled = Enum.find(entries, &(&1["method"] == "notifications/cancelled"))
    assert starts["H2"]["t"] <= cancelled["t"]
    # ended by the cancel: not before it came, and long before its own 60 s were up (the kill
    # and reap after it take as long as the machine's load makes them)
    assert ends["H2"]["t"] >= cancelled["t"]
    assert ends["H2"]["held"] < 60
    assert ends["H3"]["how"] == "left: the client closed the input"
    assert ends["H6"]["how"] == "left: the client closed the input"
    refute Map.has_key?(ends, "H4") or Map.has_key?(ends, "H7")
    assert Enum.count(entries, &(&1["event"] == "hold_start")) == 4

    assert %{"cancelled_hold" => true} =
             Enum.find(entries, &(&1["method"] == "notifications/cancelled"))

    calls = for %{"method" => "tools/call"} = e <- entries, into: %{}, do: {e["note"], e["hold"]}
    assert calls["H1"] == 2
    assert calls["H4"] == "(not 1 to 1800)"
    # the refused note's own words; not the bare word, which the checkout's path the log
    # records may hold (/private/tmp/…)
    refute File.read!(log) =~ "rm -rf private"

    # a server that is killed takes its holds with it, within a second or two: killed once its
    # hold has started (not a second after its start, which a slow perl may not have reached),
    # with its input still open (so the hold does not end as "input closed" first)
    killed = Path.join(tmp, "killed.jsonl")

    # Keep the write end ourselves. A shell waiting for a pipeline can wait for the
    # sleeping feeder too, even after its server is dead.
    driver = ~S"""
    my ($server, $log, $input) = @ARGV;
    open STDOUT, '>', '/dev/null' or die $!;
    my $pid = open(my $pipe, '|-', $^X, $server, $log) or die $!;
    syswrite($pipe, $input) == length($input) or die $!;
    my $started;
    for (1..600) {
      if (open my $f, '<', $log) { $started = grep /hold_start/, <$f> }
      last if $started;
      select undef, undef, undef, 0.1;
    }
    kill 9, $pid or die $!;
    close $pipe; # reaps the server
    die "server did not die during a hold" unless $started && ($? & 127) == 9;
    """

    {_, 0} =
      System.cmd(
        "/usr/bin/perl",
        [
          "-e",
          driver,
          Path.join(@dir, "probe-mcp.pl"),
          killed,
          input.([hd(first), call.(2, "K1", 30)])
        ],
        env: env([])
      )

    ended = wait_for_lines(killed, &Enum.any?(&1, fn e -> e["event"] == "hold_end" end))

    assert %{"how" => "left: the server ended", "held" => held} =
             Enum.find(ended, &(&1["event"] == "hold_end"))

    # it looks once a second; a hold that did not see its server end would run its 30 s
    assert held in 1..29
  end

  @tag :tmp_dir
  test "the stream driver logs when events came and their names, never text", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    raw = Path.join(tmp, "raw.ndjson")
    stand_in = Path.join(tmp, "agy.pl")

    # one turn at once, a second one 2 s later without a second prompt, then it waits for EOF
    File.write!(stand_in, """
    $| = 1;
    my $l = <STDIN>;
    print STDERR $l;
    print qq({"event":"init","conversation_id":"c-1","init":{"cwd":"/home/private"}}\\n);
    print qq({"event":"step_update","step_update":{"conversation_id":"c-1","step_index":2,"state":"DONE","step_type":"tool","tool_name":"mcp_probe_probe","tool_info":{"parameters":{"x":"param-private"},"output":"out-private","error":{"message":"err-private"}}}}\\n);
    print qq({"event":"result","result":{"conversation_id":"c-1","status":"SUCCESS","response":"resp-private","num_turns":1}}\\n);
    sleep 2;
    print qq({"event":"result","result":{"conversation_id":"c-1","status":"SUCCESS","response":"later-private","num_turns":2}}\\n);
    print "not json private\\n";
    while (<STDIN>) {}
    """)

    {_, 0} =
      System.cmd(
        "/usr/bin/perl",
        [
          Path.join(@dir, "probe-stream.pl"),
          log,
          "K",
          "6",
          raw,
          "the prompt",
          "--",
          "/usr/bin/perl",
          stand_in
        ],
        env: env([]),
        stderr_to_stdout: true
      )

    entries = log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert Enum.map(entries, & &1["event"]) ==
             ~w(stream_start init step_update result result unreadable input_closed stream_end)

    assert Enum.all?(entries, &(&1["src"] == "stream" and &1["step"] == "K"))
    [r1, r2] = Enum.filter(entries, &(&1["event"] == "result"))
    # stamped as each came (whole seconds), not at the end: the stand-in sleeps 2 s between
    assert r2["t"] - r1["t"] >= 1
    assert r2["num_turns"] == 2
    tool = Enum.find(entries, &(&1["event"] == "step_update"))
    assert %{"step_type" => "tool", "tool_name" => "mcp_probe_probe", "tool_error" => true} = tool
    assert List.last(entries)["exit"] == 0
    refute File.read!(log) =~ "private"
    # the raw stream is the person's own file: kept whole
    assert File.read!(raw) =~ "later-private"
  end

  @tag :tmp_dir
  test "the wait report answers P10 to P13 in one line each", %{tmp_dir: tmp} do
    log = Path.join(tmp, "probe.jsonl")
    mcp = fn t, fields -> Map.merge(%{src: "mcp", t: t}, fields) end
    call = fn t, note -> mcp.(t, %{event: "message", method: "tools/call", note: note}) end
    stream = fn step, t, event -> %{src: "stream", step: step, t: t, event: event} end

    lines = [
      %{
        src: "runner",
        step: "T60",
        t: 1070,
        started: 1000,
        ok: true,
        exit: 0,
        detail: "status SUCCESS; no time limit named"
      },
      Map.put(call.(1005, "T60"), :hold, 60),
      mcp.(1005, %{event: "hold_start", note: "T60", hold: 60}),
      mcp.(1066, %{event: "hold_end", note: "T60", held: 60, how: "answered"}),
      %{
        src: "runner",
        step: "T300",
        t: 1400,
        started: 1100,
        ok: false,
        exit: 0,
        detail: "status ERROR; the output names a time limit"
      },
      Map.put(call.(1105, "T300"), :hold, 300),
      mcp.(1105, %{event: "hold_start", note: "T300", hold: 300}),
      mcp.(1285, %{event: "hold_end", note: "T300", held: 180, how: "cancelled by the client"}),
      # WB: the turn ends at 5 s, the call returns at 62 s, a turn of its own at 66 s
      stream.("WB", 2000, "stream_start"),
      Map.put(stream.("WB", 2001, "init"), :conversation_id, "c-wb"),
      call.(2003, "WB1"),
      %{src: "hook", t: 2005, event: "Stop", conversation_id: "c-wb", fully_idle: false},
      mcp.(2062, %{event: "hold_end", note: "WB1", held: 60, how: "answered"}),
      call.(2066, "WB2"),
      %{src: "hook", t: 2071, event: "Stop", conversation_id: "c-wb", fully_idle: true},
      # one result for the whole session, as agy 1.5.26 gives it
      Map.put(stream.("WB", 2072, "result"), :status, "SUCCESS"),
      # K: the agent waited in its first turn
      stream.("K", 3000, "stream_start"),
      Map.put(stream.("K", 3001, "init"), :conversation_id, "c-k"),
      call.(3031, "K2"),
      %{src: "hook", t: 3035, event: "Stop", conversation_id: "c-k"},
      stream.("K", 3035, "result"),
      # WR: a call with its note, but from another conversation
      stream.("WR", 4000, "stream_start"),
      Map.put(stream.("WR", 4001, "init"), :conversation_id, "c-wr"),
      stream.("WR", 4004, "result"),
      Map.put(call.(4050, "WR2"), :conversation_id, "c-other"),
      stream.("WR", 4055, "result"),
      # step_updates of WB: the first turn's, none while the call is held, then the woken turn's
      Map.put(stream.("WB", 2004, "step_update"), :step_type, "agent_response"),
      Map.merge(stream.("WB", 2062, "step_update"), %{
        step_type: "tool",
        tool_name: "call_mcp_tool",
        state: "DONE"
      }),
      Map.merge(stream.("WB", 2063, "step_update"), %{
        step_type: "agent_response",
        state: "ACTIVE"
      }),
      # TU: held past 180 s with -1
      %{
        src: "runner",
        step: "TU",
        t: 1900,
        started: 1650,
        ok: true,
        exit: 0,
        detail: "status SUCCESS; no time limit named"
      },
      Map.put(call.(1655, "TU"), :hold, 240),
      mcp.(1655, %{event: "hold_start", note: "TU", hold: 240}),
      mcp.(1895, %{event: "hold_end", note: "TU", held: 240, how: "answered"}),
      # WBC: the background call cut at 180 s, then a turn of its own
      stream.("WBC", 6000, "stream_start"),
      Map.put(stream.("WBC", 6001, "init"), :conversation_id, "c-wbc"),
      call.(6003, "WBC1"),
      %{src: "hook", t: 6006, event: "Stop", conversation_id: "c-wbc", fully_idle: false},
      mcp.(6183, %{event: "hold_end", note: "WBC1", held: 180, how: "cancelled by the client"}),
      Map.merge(stream.("WBC", 6183, "step_update"), %{
        step_type: "tool",
        tool_name: "call_mcp_tool",
        state: "DONE"
      }),
      Map.merge(stream.("WBC", 6185, "step_update"), %{
        step_type: "agent_response",
        state: "ACTIVE"
      }),
      call.(6190, "WBC2"),
      %{src: "hook", t: 6194, event: "Stop", conversation_id: "c-wbc", fully_idle: true},
      # T900: the model left out the hold
      %{
        src: "runner",
        step: "T900",
        t: 1600,
        started: 1500,
        ok: true,
        exit: 0,
        detail: "status SUCCESS; no time limit named"
      },
      call.(1505, "T900")
    ]

    File.write!(log, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    out = run!(["probe-wait-report.pl", log])

    assert out =~
             "P10 a tool call may run by default: T60: the call held 60 s, then: answered; status SUCCESS; no time limit named; " <>
               "T300: the call held 180 s, then: cancelled by the client; status ERROR; the output names a time limit\n"

    assert out =~
             "P11 timeoutSeconds lifts the limit: T900: the call asked for no hold (answered at once); status SUCCESS; no time limit named\n"

    assert out =~
             "P12 a background probe call starts a turn when it returns: WB: yes: the first turn ended at 5 s, " <>
               "what it waited for came back at 62 s; no step from 5 s until 62 s (tool call_mcp_tool DONE), the first model step at 63 s; a turn the session started by itself called the probe with note WB2 at 66 s, and that turn ended at 71 s (2 Stops; the first said fullyIdle false)\n"

    assert out =~
             "P13 the timer (control) and a background terminal command: K: not shown: the first turn waited and called the probe with note K2 itself at 31 s; " <>
               "it ended at 35 s (1 Stop); WR: no: the call with note WR2 came from another conversation (c-other, the session's is c-wr)\n"

    assert out =~
             "P14 timeoutSeconds -1 turns the limit off: TU: the call held 240 s, then: answered; status SUCCESS; no time limit named\n"

    assert out =~
             "P15 a background call under the default limits: WBC: the call held 180 s, then: cancelled by the client, at 183 s; " <>
               "the first turn ended at 6 s, no step from 6 s until 183 s (tool call_mcp_tool DONE), the first model step at 185 s; " <>
               "a turn called the probe with note WBC2 at 190 s; later Stops at 194 s (fullyIdle true)\n"

    # sessions that ended at once on a quota error: not tried, not "no"
    quota = Path.join(tmp, "quota.jsonl")

    File.write!(
      quota,
      Enum.map_join(
        for(
          {step, t} <- [{"K", 100}, {"WR", 200}],
          line <- [
            stream.(step, t, "stream_start"),
            Map.put(stream.(step, t + 1, "result"), :status, "ERROR")
          ],
          do: line
        ),
        "",
        &(Jason.encode!(&1) <> "\n")
      )
    )

    assert run!(["probe-wait-report.pl", quota]) =~
             "P13 the timer (control) and a background terminal command: " <>
               "K: not tried: the session's only result was an ERROR, and no turn ended or called the probe; " <>
               "WR: not tried: the session's only result was an ERROR, and no turn ended or called the probe\n"
  end

  test "the wait runner's dry run writes five projects and starts no agy" do
    base =
      Path.join(
        System.tmp_dir!(),
        "agy-wait-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    home = Path.join(base, "home")
    bin = Path.join(base, "bin")
    record = Path.join(base, "agy-was-called")
    dir = Path.join(base, "trials")
    File.mkdir_p!(home)
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf(base) end)
    stand_in = Path.join(bin, "agy")
    File.write!(stand_in, "#!/bin/sh\necho \"$@\" >> '#{record}'\n")
    File.chmod!(stand_in, 0o755)

    {out, 0} = runner(["--dry-run", dir], home, bin, "run-wait-trials.sh")
    refute File.exists?(record)
    real = dir |> Path.expand() |> real_path()
    files = Path.join(real, "files")
    log = Path.join(files, "probe.jsonl")

    for f <- ~w(probe-common.pl probe-mcp.pl probe-hook.pl probe-stream.pl probe-wait-report.pl),
        do: assert(File.read!(Path.join(files, f)) == File.read!(Path.join(@dir, f)))

    server = %{"command" => "/usr/bin/perl", "args" => [Path.join(files, "probe-mcp.pl"), log]}

    mcp = fn p ->
      Jason.decode!(File.read!(Path.join([real, p, ".agents", "mcp_config.json"])))["mcpServers"]
    end

    assert mcp.("wait-default") == %{"probe" => server}
    assert mcp.("wait-long") == %{"probe" => Map.put(server, "timeoutSeconds", 1200)}

    assert mcp.("wait-bg") == %{
             "probe" =>
               Map.merge(server, %{
                 "timeoutSeconds" => 1200,
                 "tools" => %{"probe" => %{"background" => "always"}}
               })
           }

    assert mcp.("wait-off") == %{"probe" => Map.put(server, "timeoutSeconds", -1)}

    assert mcp.("wait-bgd") == %{
             "probe" => Map.put(server, "tools", %{"probe" => %{"background" => "always"}})
           }

    for p <- ~w(wait-default wait-long wait-bg wait-off wait-bgd) do
      hooks = Jason.decode!(File.read!(Path.join([real, p, ".agents", "hooks.json"])))

      assert hooks == %{
               "probe" => %{
                 "Stop" => [
                   %{
                     "type" => "command",
                     "command" => "/usr/bin/perl #{files}/probe-hook.pl #{log}",
                     "timeout" => 10
                   }
                 ]
               }
             }
    end

    settings = Jason.decode!(File.read!(Path.join(files, "settings.json")))
    assert settings["permissions"]["allow"] == ["mcp(probe/probe)", "command(/bin/sleep 45)"]

    assert settings["trustedWorkspaces"] ==
             Enum.map(~w(wait-default wait-long wait-bg wait-off wait-bgd), &Path.join(real, &1))

    for {step, project} <- [
          {"T60", "wait-default"},
          {"T300", "wait-default"},
          {"T900", "wait-long"},
          {"TU", "wait-off"}
        ],
        do: assert(out =~ "== #{step}: in #{Path.join(real, project)}, run")

    assert out =~
             "agy -p 'Call the probe tool with note T900 and hold 900. Do nothing else.' --output-format json --print-timeout 1200s"

    for step <- ~w(K WB WR WBC), do: assert(out =~ "== #{step}: in ")
    assert out =~ "agy -p 'Call the probe tool with note TU and hold 240. Do nothing else.'"
    assert out =~ "Call the probe tool with note WBC1 and hold 300."

    assert out =~
             "agy --input-format stream-json --output-format stream-json --settings #{files}/settings.json"

    assert out =~ "dry run: nothing was run"
    refute out =~ "--dangerously"
    assert File.ls!(home) == []

    # a subset of steps; an unknown one is refused
    dir2 = Path.join(base, "two")
    {out, 0} = runner(["--dry-run", dir2, "WB"], home, bin, "run-wait-trials.sh")
    assert out =~ "== WB: in "
    refute out =~ "== T60: in "

    {msg, 1} =
      runner(["--dry-run", Path.join(base, "three"), "T61"], home, bin, "run-wait-trials.sh")

    assert msg =~ "T61: not a step"
  end

  # The log's lines once `done?` holds for them (the wake test's sends run detached), 10 s at most.
  defp wait_for_lines(log, done?, tries \\ 100) do
    entries =
      case File.read(log) do
        # a line the detached process is still writing does not decode yet: polled again
        {:ok, text} ->
          for line <- String.split(text, "\n", trim: true),
              {:ok, entry} <- [Jason.decode(line)],
              do: entry

        _ ->
          []
      end

    cond do
      done?.(entries) ->
        entries

      tries == 0 ->
        flunk("the log never got the expected lines: #{inspect(entries)}")

      true ->
        Process.sleep(100)
        wait_for_lines(log, done?, tries - 1)
    end
  end

  defp runner(args, home, bin, script \\ "run-cli-trials.sh") do
    System.cmd("/bin/sh", [Path.join(@dir, script) | args],
      env: [
        {"HOME", home},
        {"PATH", bin <> ":" <> System.get_env("PATH", "")},
        {"GIT_DIR", nil},
        {"GIT_WORK_TREE", nil}
      ],
      stderr_to_stdout: true
    )
  end

  # the folder as `pwd -P` gives it (/var is a link to /private/var on macOS)
  defp real_path(path) do
    {out, 0} = System.cmd("/bin/sh", ["-c", ~s(cd "$1" && pwd -P), "sh", path])
    String.trim(out)
  end

  # Runs `perl SCRIPT ARGS` in the script's folder with the lines on stdin (a map is sent as
  # JSON, a string as it is).
  defp run([script | args], lines, opts \\ []) do
    input =
      Path.join(
        System.tmp_dir!(),
        "probe-in-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    line = fn l -> if is_binary(l), do: l, else: Jason.encode!(l) end
    File.write!(input, Enum.map_join(lines, "", &(line.(&1) <> "\n")))

    try do
      System.cmd(
        "/bin/sh",
        [
          "-c",
          ~s(exec /usr/bin/perl "$0" "$@" < "$PROBE_INPUT"),
          Path.join(Keyword.get(opts, :dir, @dir), script) | args
        ],
        env: [{"PROBE_INPUT", input} | env(Keyword.get(opts, :env, []))],
        cd: Keyword.get(opts, :dir, @dir)
      )
    after
      File.rm(input)
    end
  end

  # The variables an agent's terminal has are unset unless a test gives them: the test may run
  # inside such a terminal.
  @known ~w(ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_PROJECT_ID ANTIGRAVITY_AGENTAPI_EXE
            ANTIGRAVITY_LS_ADDRESS ANTIGRAVITY_CSRF_TOKEN)

  # PATH holds no `agy` unless a test gives one: a call with `wake` never reaches the real one.
  defp env(given) do
    @known
    |> Map.new(&{&1, nil})
    |> Map.put("PATH", "/usr/bin:/bin")
    |> Map.merge(Map.new(given))
    |> Enum.to_list()
  end

  defp run!(args) do
    {out, 0} = run(args, [])
    out
  end
end
