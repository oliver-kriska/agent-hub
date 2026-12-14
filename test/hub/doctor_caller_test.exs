defmodule Hub.DoctorCallerTest do
  # `hub doctor`'s line on the name a `hub` command from the caller's place would get
  # (priv/hub/client/doctor.exs: HubDoctor.caller_name/5), handed to the install's checks as
  # HUB_DOCTOR_CALLER. Process chains are made up here, the hub's read-only question is a
  # stand-in, and REX_BLOCK is cleared, so no rex-agents file is read.
  use ExUnit.Case, async: false

  @compile {:no_warn_undefined, [HubDoctor, HubCli]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  @claude {100, "claude", "Sat Nov 21 03:00:00 2026", "claude"}
  @zsh {4000, "zsh", "x", "-zsh"}
  @beam {1, "beam.smp", "x", "x"}
  @server {4242, "codex", "x", "codex app-server --listen unix://"}

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  setup do
    for var <-
          ~w(REX_BLOCK REX_AGENTS_STATE XDG_STATE_HOME HUB_NAME HUB_HEADLESS_TURN ANTIGRAVITY_CONVERSATION_ID) do
      old = System.get_env(var)
      System.delete_env(var)
      on_exit(fn -> if old, do: System.put_env(var, old), else: System.delete_env(var) end)
    end

    :ok
  end

  # the hub's read-only questions are stand-ins that say they were asked (a flunk in one would
  # be caught by caller_name/5's rescue)
  defp line(opts, chain, held \\ nil, agy \\ nil, socket \\ "/nowhere/hub.sock") do
    test = self()

    held =
      held ||
        fn _, _ ->
          send(test, :hub_asked)
          :down
        end

    agy =
      agy ||
        fn _, _ ->
          send(test, :agy_asked)
          :no
        end

    HubDoctor.caller_name(socket, opts, chain_of(chain), held, agy)
  end

  defp chain_of(:error), do: :error
  defp chain_of(list), do: {:ok, list}

  test "--as, then HUB_NAME: the name, from where; the hub is not asked" do
    assert %{
             "id" => "caller.name",
             "status" => "ok",
             "found" => "a command here with --as is typed"
           } =
             line([as: "typed"], [@beam, @zsh, @claude])

    System.put_env("HUB_NAME", "from-env")

    assert %{
             "status" => "ok",
             "found" => "a command here is from-env (from HUB_NAME)",
             "fix" => nil
           } =
             line([], [@beam, @zsh])

    refute_received :hub_asked
  end

  test "HUB_NAME inside an agent started by another, or under Codex's shared server: no name, --as" do
    System.put_env("HUB_NAME", "outer")
    nested = [@beam, @zsh, {300, "codex", "x", "codex exec x"}, @zsh, @claude]

    assert %{"status" => "warn", "found" => found, "fix" => fix} = line([], nested)

    assert found =~
             "HUB_NAME (outer) is not used here: this runs inside another agent (claude, pid 100)"

    assert fix =~ "--as NAME"

    System.delete_env("HUB_NAME")

    assert %{"status" => "warn", "found" => found, "fix" => fix} =
             line([], [@beam, @zsh, @server])

    assert found =~ "has no name: this shell runs under Codex's shared app server (pid 4242)"
    assert fix =~ "--as NAME"
  end

  test "an agent's shell: the name the hub holds for it, or the one it would choose, read-only" do
    chain = [@beam, @zsh, @claude]
    test = self()

    held = fn _socket, plan ->
      send(test, {:asked, plan})
      {:ok, "work-claude"}
    end

    assert %{"status" => "ok", "found" => found} = line([], chain, held)

    assert found =~
             "a command here is work-claude: the name the hub holds for this claude session (pid 100)"

    assert_received {:asked,
                     %{name: nil, source: "folder", agent: %{pid: 100, harness: "claude"}}}

    assert %{"found" => found} = line([], chain, fn _, _ -> :none end)

    assert found =~
             "no name yet for this claude session (pid 100): at its first hub command the hub chooses one"

    assert %{"found" => found} = line([], chain, fn _, _ -> :down end)
    assert found =~ "which one is not known while the hub does not answer"
  end

  test "a name that is not a hub name, or no process list: said so; the hub is not asked" do
    assert %{"status" => "warn", "found" => found} = line([as: "bad name!"], [@beam, @zsh])
    assert found =~ "--as is not a hub name"

    System.put_env("HUB_NAME", "x/y")
    assert %{"status" => "warn", "found" => found} = line([], [@beam, @zsh])
    assert found =~ "HUB_NAME is not a hub name"

    System.delete_env("HUB_NAME")
    assert %{"status" => "ok", "found" => found} = line([], :error)
    assert found =~ "not known: the process list could not be read"
    refute_received :hub_asked
  end

  test "no agent above, no pane, no HUB_NAME: the user's name" do
    assert %{"status" => "ok", "found" => found} = line([], [@beam, @zsh])

    assert found ==
             "a command here is #{HubCli.user_name()} (no HUB_NAME, pane name or agent above this shell)"
  end

  describe "an agy terminal (the conversation's variable, no agent above)" do
    @conversation "1a2b3c4d-0000-4000-8000-00000000abcd"

    @tag :tmp_dir
    test "the name the hub holds for the conversation, over HUB_NAME; else why, and the rest",
         %{tmp_dir: dir} do
      socket = Path.join(dir, "hub.sock")
      names = Path.join([dir, "hub", "names"])
      File.mkdir_p!(names)
      File.chmod!(Path.join(dir, "hub"), 0o700)
      File.chmod!(names, 0o700)
      File.write!(Path.join(names, "work-agy-1a2b"), "s3cret")
      File.chmod!(Path.join(names, "work-agy-1a2b"), 0o600)

      System.put_env("ANTIGRAVITY_CONVERSATION_ID", @conversation)
      System.put_env("HUB_NAME", "from-env")
      test = self()

      agy = fn answer ->
        fn _socket, number ->
          send(test, {:agy, number})
          answer
        end
      end

      ask = fn answer -> line([], [@beam, @zsh], nil, agy.(answer), socket) end

      assert %{
               "status" => "ok",
               "found" =>
                 "a command here is work-agy-1a2b: the name the hub holds for this agy conversation",
               "fix" => nil
             } = ask.({:ok, "work-agy-1a2b"})

      assert_received {:agy, "antigravity:" <> @conversation}

      assert %{"status" => "warn", "found" => found, "fix" => fix} = ask.({:ok, "work-agy-other"})

      assert found ==
               "this agy conversation's hub name is work-agy-other, but its secret is not in this " <>
                 "user's store, so a command here is from-env (from HUB_NAME)"

      assert fix =~ "--as NAME"

      assert %{"status" => "ok", "found" => found} = ask.({:ok, nil})

      assert found ==
               "the hub knows no name for this agy conversation yet (its hub server has not " <>
                 "connected for it), so a command here is from-env (from HUB_NAME)"

      assert %{"found" => found} = ask.({:ok, "bad\e[2J name"})

      assert found =~
               "the hub gave no valid name for this agy conversation, so a command here is from-env"

      refute found =~ "\e"

      # no hub, one that does not know the question: as a command, the rest says nothing of it
      assert %{"found" => "a command here is from-env (from HUB_NAME)"} = ask.(:no)
    end

    test "with --as, or an agent above: the conversation is not asked" do
      System.put_env("ANTIGRAVITY_CONVERSATION_ID", @conversation)

      assert %{"found" => "a command here with --as is typed"} =
               line([as: "typed"], [@beam, @zsh])

      assert %{"found" => found} = line([], [@beam, @zsh, @claude], fn _, _ -> :none end)
      assert found =~ "no name yet for this claude session"
      refute_received :agy_asked
    end
  end

  test "HUB_NAME that is no name inside another agent: not printed, the warning kept" do
    System.put_env("HUB_NAME", "x\e[2Jy")
    nested = [@beam, @zsh, {300, "codex", "x", "codex exec x"}, @zsh, @claude]

    assert %{"status" => "warn", "found" => found} = line([], nested)
    assert found =~ "HUB_NAME is not used here: this runs inside another agent (claude, pid 100)"
    refute found =~ "\e"
  end

  test "a hub that refuses the question (a socket not trusted, a hub too old): not \"no name yet\"" do
    assert %{"status" => "ok", "found" => found} =
             line([], [@beam, @zsh, @claude], fn _, _ -> :refused end)

    assert found =~
             "which name the hub holds for this claude session (pid 100) is not known: the hub refused"

    refute found =~ "no name yet"
  end

  describe "this pane's name (rex-agents)" do
    @block "block:01aa0000-0000-7000-8000-0000000doctor"

    setup %{tmp_dir: dir} do
      doc = %{
        "version" => 1,
        "server" => "test",
        "saved_at" => System.os_time(:second) - 30,
        "blocks" => %{
          @block => %{
            "hub_name" => "pane-agent",
            "kind" => "claude",
            "session" => "S",
            "session_id" => "session:x",
            "pids" => [100]
          }
        }
      }

      path = Path.join(dir, "names.json")
      File.write!(path, JSON.encode!(doc))
      File.chmod!(path, 0o600)
      System.put_env("REX_AGENTS_STATE", dir)
      System.put_env("REX_BLOCK", @block)
      :ok
    end

    @tag :tmp_dir
    test "the pane's name, unless the hub holds another for its agent: then that one" do
      chain = [@beam, @zsh, @claude]

      assert %{"found" => "a command here is pane-agent (this pane's name from rex-agents)"} =
               line([], chain, fn _, _ -> :none end)

      assert %{"found" => "a command here is pane-agent (this pane's name from rex-agents)"} =
               line([], chain, fn _, _ -> {:ok, "pane-agent"} end)

      assert %{"status" => "ok", "found" => found} =
               line([], chain, fn _, _ -> {:ok, "work-claude"} end)

      assert found ==
               "a command here is work-claude: the hub holds it for this claude session (pid 100) " <>
                 "already, so this pane's name pane-agent is not taken while that session runs"
    end
  end
end
