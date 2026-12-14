defmodule Hub.CodexArgvWordsTest do
  # Which Codex the hook arms is read from the codex process's arguments (priv/hub/client/:
  # CodexHook.agent/1, CodexHook.shared_server/1 in codex.exs, HubProcs.words/2 in names.exs). ps prints them joined with
  # spaces, so an option's value with a space in it read as two words, the second taken for
  # a subcommand. A copy of perl started with argv[0] `codex` stands for the Codex process:
  # `-esleep(30) --` keep it alive and read, to the hook's check, as two options.
  # not async: the script is compiled into this VM once (setup_all), as other hub tests do
  use ExUnit.Case, async: false

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [CodexHook, HubProcs]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  # a running process whose argv is [arg0, "-esleep(30)", "--" | words]; its pid
  defp stand_in(words, arg0 \\ "codex") do
    port =
      Port.open({:spawn_executable, System.find_executable("perl")}, [
        {:arg0, arg0},
        {:args, ["-esleep(30)", "--" | words]},
        :binary
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("/bin/kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
    line = Enum.join([arg0, "-esleep(30)", "--" | words], " ")
    # until it has exec'd: ps shows the line
    wait(fn -> ps_args(pid) == line end, 200)
    assert ps_args(pid) == line
    pid
  end

  defp wait(_check, 0), do: :ok

  defp wait(check, n) do
    unless check.() do
      Process.sleep(50)
      wait(check, n - 1)
    end
  end

  # what HubProcs.chain/0 keeps of ps's line for a process
  defp ps_args(pid) do
    {out, _} =
      System.cmd("/bin/ps", ["-ww", "-o", "args=", "-p", Integer.to_string(pid)],
        env: [{"LC_ALL", "C"}]
      )

    String.trim(out)
  end

  defp start_of(pid) do
    {out, 0} =
      System.cmd("/bin/ps", ["-o", "lstart=", "-p", to_string(pid)],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    out |> String.split() |> Enum.join(" ")
  end

  defp chain(pid),
    do: {:ok, [{pid + 100_000, "zsh", "x", "zsh"}, {pid, "codex", start_of(pid), ps_args(pid)}]}

  describe "an option's value with a space in it" do
    for {option, value} <- [
          {"-c", "k=/home/someone/Library/Application Support/y"},
          {"--config", "k=\"/home/someone/Library/Application Support/y\""},
          {"--cd", "/home/someone/My Projects/x"},
          {"-C", "/home/someone/My Projects/x"},
          {"--add-dir", "/home/someone/a b"},
          {"-i", "/home/someone/shot 1.png"}
        ] do
      test "#{option} #{value}: one word, the session is armed" do
        pid = stand_in([unquote(option), unquote(value)])

        assert {:ok, %{pid: ^pid, exe: nil}} = CodexHook.agent(chain(pid))
        assert CodexHook.shared_server(chain(pid)) == nil

        # ps's line split at spaces has one word more than the process's own
        assert length(String.split(ps_args(pid))) == 6

        assert HubProcs.words(pid, ps_args(pid)) == [
                 "codex",
                 "-esleep(30)",
                 "--",
                 unquote(option),
                 unquote(value)
               ]
      end
    end

    test "a split value no longer arms `codex exec`" do
      # split: -c takes `k=a`, then `-m` takes `exec` for its value, and no subcommand is left
      pid = stand_in(["-c", "k=a -m", "exec"])
      assert {:skip, why} = CodexHook.agent(chain(pid))
      assert why == "codex (pid #{pid}) is not an interactive session"
    end

    test "the word app-server inside a value is not Codex's shared app server" do
      pid = stand_in(["--cd", "/home/someone/my app-server"])
      assert CodexHook.shared_server(chain(pid)) == nil
      assert {:ok, %{pid: ^pid}} = CodexHook.agent(chain(pid))

      # the server itself still is one, its binary's path with a space or not
      server = stand_in(["app-server", "--listen", "unix://"], "/home/someone/a b/codex")
      assert CodexHook.shared_server(chain(server)) == server
    end

    test "--remote with a value that has a space: still not armed" do
      pid = stand_in(["--remote", "ws://a b"])
      assert {:skip, _} = CodexHook.agent(chain(pid))
    end

    test "a binary path with a space: armed, its executable whole" do
      pid = stand_in([], "/home/someone/a b/codex")
      assert {:ok, %{pid: ^pid, exe: "/home/someone/a b/codex"}} = CodexHook.agent(chain(pid))
    end
  end

  describe "a prompt in the arguments" do
    test "one argument with a space in it, alone: a prompt, armed" do
      for words <- [
            ["fix the build"],
            ["resume the work"],
            ["-m", "gpt-x", "fix the build"],
            ["fix the build", "-c", "k=/home/someone/Application Support/y"]
          ] do
        pid = stand_in(words)
        assert {:ok, %{pid: ^pid}} = CodexHook.agent(chain(pid)), inspect(words)
      end
    end

    test "a one-word prompt, a subcommand with a prompt, or two words: not armed" do
      for words <- [
            ["hello"],
            ["exec", "fix the build"],
            ["e", "fix the build"],
            ["review", "look at this"],
            ["--option-from-a-later-codex", "a value", "fix the build"],
            ["--remote", "ws://x", "fix the build"]
          ] do
        pid = stand_in(words)
        assert {:skip, _} = CodexHook.agent(chain(pid)), inspect(words)
      end
    end

    test "from ps's line alone (the words not read): not armed" do
      me = String.to_integer(System.pid())
      chain = {:ok, [{me, "codex", start_of(me), "codex fix the build"}]}
      assert {:skip, _} = CodexHook.agent(chain)
    end
  end

  describe "HubProcs.words/2" do
    test "ps's line split at spaces when the real words are not that line" do
      pid = stand_in(["-c", "k=a b"])
      assert HubProcs.words(pid, "codex -c k=a b") == ["codex", "-c", "k=a", "b"]

      assert HubProcs.words(pid, "codex -esleep(30) -- -c k=a b") == [
               "codex",
               "-esleep(30)",
               "--",
               "-c",
               "k=a b"
             ]

      # no such process
      assert HubProcs.words(99_999_999, "codex -c k=a b") == ["codex", "-c", "k=a", "b"]
    end
  end
end
