defmodule HubControl do
  @moduledoc false
  # This install's control command and the tasks of it this client runs: the one place their
  # names are written. `hub doctor` hands over to it (`HubDoctor`); `hub setup`, `hub stop` and
  # `hub import-ledger` are forwarded to it as typed (`forward/4`).
  #
  # Which one: in a release, the one beside the path this client was invoked by when it runs
  # this release (Homebrew's wrapper passes the version-free root as HUB_STABLE_ROOT, which
  # the checks judge the links by), else the release's own; from a checkout, `mix` on PATH in
  # the checkout (doctor runs it; the forwards print the line to run there and run nothing).

  @name "hubctl"
  @tasks %{
    "doctor" => "hub.doctor",
    "setup" => "hub.setup",
    "stop" => "hub.stop",
    "import-ledger" => "hub.import_ledger"
  }
  @forwards ["setup", "stop", "import-ledger"]

  @wrapper_max 4_096
  # Homebrew's `write_env_script`: the whole script is a shebang and this one line, variables
  # set as plain quoted values, then `exec "TARGET" "$@"`
  @wrapper_line ~r/\A(?:[A-Za-z_][A-Za-z0-9_]*="[^"$\x60\\]*"\s+)*exec "([^"$\x60\\]+)"\s+"\$@"\s*\z/

  @doc "The control command's name, in bin/ of a release."
  def name, do: @name

  @doc "The control command's task for one of this client's commands (doctor and the forwards)."
  def task(command), do: Map.fetch!(@tasks, command)

  @doc "Whether `command` is one this client forwards as typed."
  def forward?(command), do: command in @forwards

  @doc """
  What to run: `{:ok, exe, leading_args, folder}`, or `{:none, paths_looked_at}`. `root`:
  the release this client runs in (nil from a checkout); `invoked`: the path it was invoked
  by; `mix`: mix on PATH (a checkout's).
  """
  def find(root, invoked, mix, checkout \\ checkout())

  def find(root, invoked, _mix, _checkout) when is_binary(root) do
    own = Path.join([root, "bin", @name])
    beside = if is_binary(invoked) and invoked != "", do: Path.join(Path.dirname(invoked), @name)

    cond do
      beside && runs?(beside, own) -> {:ok, beside, [], nil}
      File.regular?(own) -> {:ok, own, [], nil}
      true -> {:none, Enum.uniq(Enum.reject([beside, own], &is_nil/1))}
    end
  end

  def find(nil, _invoked, mix, checkout) do
    if is_binary(mix) and File.regular?(Path.join(checkout, "mix.exs")),
      do: {:ok, mix, [], checkout},
      else: {:none, [if(is_binary(mix), do: Path.join(checkout, "mix.exs"), else: "mix on PATH")]}
  end

  @doc "The checkout this client is in, when it runs from one."
  def checkout, do: Path.expand("../..", HubCli.dir())

  @doc """
  Whether `path` runs the release's own control command (`own`): the same file (a link to
  it), or Homebrew's wrapper script, whose `exec` line names it. Anything else beside the
  client (another install's) is not run.
  """
  def runs?(path, own) do
    same?(path, own) or wrapper_of?(path, own)
  end

  defp same?(a, b) do
    with {:ok, %{type: :regular} = x} <- File.stat(a),
         {:ok, y} <- File.stat(b) do
      {x.major_device, x.inode} == {y.major_device, y.inode}
    else
      _ -> false
    end
  end

  defp wrapper_of?(path, own) do
    # Homebrew links bin/<name> to the keg's bin/<name>, the wrapper: links followed
    with {:ok, %{type: :regular, size: size}} when size <= @wrapper_max <- File.stat(path),
         {:ok, text} <- File.read(path),
         [shebang, line] <- text |> String.split("\n") |> Enum.reject(&(String.trim(&1) == "")),
         true <- String.starts_with?(shebang, "#!"),
         [_, target] <- Regex.run(@wrapper_line, line) do
      same?(target, own)
    else
      _ -> false
    end
  end

  @doc false
  def executable?(path) do
    match?({:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0, File.stat(path))
  end

  @doc """
  `hub setup|stop|import-ledger ARGS`: this install's task with ARGS as typed, on this
  terminal's stdin, stdout and stderr; its exit status. No hub name, no running hub: nothing
  is sent to the hub. `stop` stops the hub of `socket` (this client's): the task finds a
  hub by its data folder's hub.sock, so it is given the socket's folder as HUB_HOME, and a
  socket by another name is refused. From a checkout: the `mix` line to run there, exit 1.
  In a terminal this VM's reader shares stdin with the child: what the task asks for once it
  runs reaches it, while a line typed before the task starts may be read by this VM instead.
  `place`: `{release_root, invoked_as, checkout}`.
  """
  def forward(command, args, socket, place \\ nil) do
    {root, invoked, checkout} =
      place || {HubCli.release_root(), System.get_env("HUB_INVOKED_AS"), checkout()}

    task = task(command)

    with {:ok, env} <- forward_env(command, socket) do
      cond do
        root == nil ->
          line = Enum.map_join(env, "", fn {k, v} -> "#{k}=#{sh_word(v)} " end) <> Enum.map_join(["mix", task | args], " ", &sh_word/1)
          HubCli.warn("#{command}: this client runs from a checkout, which has no #{@name}; run " <>
                        "`cd #{sh_word(checkout)} && #{line}` there")
          1

        true ->
          case find(root, invoked, nil, checkout) do
            {:ok, exe, _, _} -> run(command, exe, [task | args], env ++ unset())

            {:none, looked} ->
              HubCli.warn("#{command}: no #{@name} beside this client (looked at #{Enum.join(looked, ", ")}); " <>
                            "run `#{@name} #{task}` from the install you use")
              1
          end
      end
    else
      {:error, why} ->
        HubCli.warn("#{command}: #{why}")
        1
    end
  end

  defp forward_env("stop", socket) do
    if Path.basename(socket) == "hub.sock",
      do: {:ok, [{"HUB_HOME", Path.dirname(Path.expand(socket))}]},
      else: {:error, "this client's socket #{socket} is not a data folder's hub.sock, and #{@name} " <>
                       "#{task("stop")} finds a hub by its data folder: stop that hub where it was started"}
  end

  defp forward_env(_command, _socket), do: {:ok, []}

  @doc """
  What a child of this client must not inherit: bin/hub's HUB_INVOKED_AS, and RELEASE_*, which
  the child's own launcher sets again from its path.
  """
  def unset do
    for {k, _} <- System.get_env(), k == "HUB_INVOKED_AS" or String.starts_with?(k, "RELEASE_"), do: {k, nil}
  end

  # Its exit status, or 1 with a line when it cannot start.
  defp run(command, exe, args, env) do
    if executable?(exe) do
      attached(exe, args, env)
    else
      HubCli.warn("#{command}: could not run #{exe} (not there, or not a program)")
      1
    end
  rescue
    e in [ErlangError, ArgumentError, UnicodeConversionError] ->
      why = if is_struct(e, ErlangError) and is_atom(e.original), do: :file.format_error(e.original), else: Exception.message(e)
      HubCli.warn("#{command}: could not run #{exe} (#{why})")
      1
  end

  @doc """
  Runs `exe args` with `env` (in `cd`, else here) on this process's own stdin, stdout and
  stderr (`:nouse_stdio`: the port talks over other descriptors): a question it asks reaches the
  terminal, and its output is not copied, so nothing here has to put characters together from
  the bytes it comes in. Its exit status; raises when it cannot start.
  """
  def attached(exe, args, env, cd \\ nil) do
    env = for {k, v} <- env, do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)}
    opts = [:nouse_stdio, :exit_status, args: args, env: env] ++ if(cd, do: [cd: cd], else: [])
    port = Port.open({:spawn_executable, exe}, opts)

    receive do
      {^port, {:exit_status, status}} -> status
    end
  end

  # one word for a sh or zsh line, quoted unless plainly safe (a leading = is zsh's path lookup)
  defp sh_word(word) do
    if word =~ ~r{\A[A-Za-z0-9_./:@%+-][A-Za-z0-9_./=:@%+-]*\z}, do: word, else: "'" <> String.replace(word, "'", ~S('\'')) <> "'"
  end
end

defmodule HubDoctor do
  @moduledoc false
  # `hub doctor [--json]`: the checks are the release's (`hubctl hub.doctor`, `mix hub.doctor`
  # in a checkout), which know each harness's setup; this hands over to the one of this
  # client's own install, for the caller's folder (`--dir`), and passes its stdout, its stderr
  # and its exit status through. It sends nothing to the hub itself. With none to run, it says
  # so and checks what it can alone (its build, whether the socket answers), exit 1.
  #
  # Which one: `HubControl.find/4`.

  @allowed_opts [:json, :socket, :as]

  @doc false
  def allowed_opts, do: @allowed_opts

  def run(socket, opts) do
    if other = Enum.find(Keyword.keys(opts), &(&1 not in @allowed_opts)) do
      HubCli.warn("doctor takes --json (and --socket, --as) only, not --#{String.replace(to_string(other), "_", "-")} " <>
                    "(`hub --help` lists the commands)")
      System.halt(2)
    end

    json? = opts[:json] == true

    here =
      case File.cwd() do
        {:ok, here} ->
          here

        {:error, reason} ->
          HubCli.warn("doctor: cannot read the working folder (#{:file.format_error(reason)}); run it from a folder that exists")
          System.halt(1)
      end

    args = [HubControl.task("doctor")] ++ if(json?, do: ["--json"], else: []) ++ ["--dir", here]
    # the name a `hub` command from here would get, for the install's `caller.name` line
    # (asked once: the hub's questions, and a checkout's git, are not repeated without hubctl)
    caller = caller_name(socket, opts)
    env = env(opts[:socket])
    env = if line = caller_json(caller), do: [{"HUB_DOCTOR_CALLER", line} | env], else: env

    case HubControl.find(HubCli.release_root(), System.get_env("HUB_INVOKED_AS"), System.find_executable("mix")) do
      {:ok, exe, pre, cd} -> System.halt(hand_over(exe, pre ++ args, cd, env))
      {:none, looked} -> System.halt(alone(socket, looked, json?, caller: caller))
    end
  end

  @doc "What `hub doctor` runs: `HubControl.find/4`."
  def command(root, invoked, mix, checkout \\ HubControl.checkout()),
    do: HubControl.find(root, invoked, mix, checkout)

  @doc "Whether `path` runs the release's own control command (`HubControl.runs?/2`)."
  def runs?(path, own), do: HubControl.runs?(path, own)

  # The caller's environment, less what this client's launcher added (bin/hub's
  # HUB_INVOKED_AS, and RELEASE_*, which the child's own launcher sets again from its path);
  # --socket goes on as HUB_SOCKET.
  defp env(socket) do
    unset = HubControl.unset()
    if s = present(socket), do: [{"HUB_SOCKET", s} | List.keydelete(unset, "HUB_SOCKET", 0)], else: unset
  end

  defp present(v) when v in [nil, ""], do: nil
  defp present(v), do: v

  @doc """
  Runs `exe args` in `cd` (nil: here) with `env` on this process's own stdout and stderr
  (`HubControl.attached/4`); its exit status. Its stdin is empty: the checks ask nothing, and a
  question asked anyway (mix offering to install Hex in a checkout) must not wait forever on
  a pipe nobody writes to.
  """
  def hand_over(exe, args, cd, env) do
    cond do
      # through sh, a program that is gone would exit 126 or 127 with sh's words
      not HubControl.executable?(exe) ->
        HubCli.warn("doctor: could not run #{exe} (not there, or not a program)")
        1

      # a port with a folder that is gone exits 2 (a usage error's status) without a word
      cd && not File.dir?(cd) ->
        HubCli.warn("doctor: could not run #{exe} (its folder #{cd} is not there)")
        1

      true ->
        HubControl.attached("/bin/sh", ["-c", ~S(exec "$0" "$@" </dev/null), exe | args], env, cd)
    end
  rescue
    e in [ErlangError, ArgumentError, UnicodeConversionError] ->
      HubCli.warn("doctor: could not run #{exe} (#{Exception.message(e)})")
      1
  end

  # No checks to hand over to: one line on stderr, what this client can say alone, exit 1.
  # `opts`: the caller.name line as `caller:` when made already, else the options it is made from
  @doc false
  def alone(socket, looked, json?, opts \\ []) do
    {name, task} = {HubControl.name(), HubControl.task("doctor")}

    HubCli.warn("doctor: no #{name} beside this client (looked at #{Enum.join(looked, ", ")}); run " <>
                  "`#{name} #{task}` from the install you use, or `mix #{task}` in a checkout")

    checks = checks(socket) ++ [opts[:caller] || caller_name(socket, opts)]

    if json? do
      IO.puts(JSON.encode!(%{"ok" => false, "checks" => checks}))
    else
      for c <- checks do
        IO.puts("#{c["status"]}  #{c["id"]}  #{HubCli.terminal(c["found"])}")
        if c["fix"], do: IO.puts("      fix: #{HubCli.terminal(c["fix"])}")
      end

      IO.puts("#{Enum.count(checks, &(&1["status"] == "ok"))} ok, #{Enum.count(checks, &(&1["status"] == "fail"))} failed; " <>
                "the install's own checks did not run")
    end

    1
  end

  @doc """
  The name a `hub` command run here would get, and from where, as a check
  (`%{"status", "found", "fix"}`): --as; in an `agy` terminal, the name the hub holds for its
  conversation; HUB_NAME; this pane's name from rex-agents; the name the hub holds for the
  agent whose shell this is (or would choose from its folder); or the user's. The same rules
  as a command (`HubCli.main/1`, `AgyTerminal.explicit/2`, `HubName.plan/3` and `settle/2`),
  without their waits and stops. The hub is asked only read-only questions: which name it
  holds for this agent (nothing claimed, nothing written), and in an `agy` terminal which
  name its conversation has. `chain` stands for the process chain, `held` and `agy` for those
  two questions (tests).
  """
  def caller_name(socket, opts, chain \\ HubProcs.chain(), held \\ &HubName.held/2, agy \\ &AgyTerminal.ask/2) do
    as = present(opts[:as])

    cond do
      as && not valid_name?(as) -> bad_name("--as")
      as -> caller_line("ok", "a command here with --as is #{as}", nil)
      number = agy_number(chain) -> agy_name(agy.(socket, number), socket, chain, held)
      true -> named(socket, chain, held)
    end
  rescue
    _ -> caller_line("ok", "not known (the process list could not be read)", nil)
  end

  @as_fix "give the command --as NAME (in an agent, the name its hub `whoami` tool gives)"

  defp caller_line(status, found, fix), do: %{"id" => "caller.name", "status" => status, "found" => found, "fix" => fix}

  defp bad_name(what),
    do: caller_line("warn", "#{what} is not a hub name (a letter or digit, then letters, digits, `.`, `_` or `-`, at most 64)", nil)

  # an `agy` terminal: the conversation's variable and no agent above (`AgyTerminal.explicit/2`)
  defp agy_number(chain) do
    with number when is_binary(number) <- HubNumber.antigravity_env(),
         true <- HubNumber.agentless?(chain) do
      number
    else
      _ -> nil
    end
  end

  # What `AgyTerminal.explicit/2` makes of the hub's answer: the conversation's name with its
  # secret in this user's store; else the rest of the rules, with why
  defp agy_name(answer, socket, chain, held) do
    this = "this agy conversation"

    case answer do
      {:ok, name} when is_binary(name) ->
        cond do
          not valid_name?(name) ->
            after_agy("the hub gave no valid name for #{this}", socket, chain, held)

          HubCli.read_secret(socket, name) ->
            caller_line("ok", "a command here is #{name}: the name the hub holds for #{this}", nil)

          true ->
            %{after_agy("#{this}'s hub name is #{name}, but its secret is not in this user's store",
                        socket, chain, held) | "status" => "warn", "fix" => @as_fix}
        end

      {:ok, nil} ->
        after_agy("the hub knows no name for #{this} yet (its hub server has not connected for it)",
                  socket, chain, held)

      # no hub, one that does not know the question, a socket not trusted: as a command, the rest
      _ ->
        named(socket, chain, held)
    end
  end

  defp after_agy(why, socket, chain, held) do
    line = named(socket, chain, held)
    %{line | "found" => "#{why}, so " <> line["found"]}
  end

  # Without --as and an `agy` conversation's name
  defp named(socket, chain, held) do
    env = present(System.get_env("HUB_NAME"))
    outer = env && HubName.nested(chain)

    cond do
      server = CodexHook.shared_server(chain) ->
        caller_line("warn", "a `hub` command here has no name: this shell runs under Codex's shared app server " <>
                              "(pid #{server}), whose environment is another session's", @as_fix)

      outer ->
        {pid, comm} = outer
        # its value only when it is a name: anything else reaches no terminal
        shown = if valid_name?(env), do: "HUB_NAME (#{env})", else: "HUB_NAME"

        caller_line("warn", "#{shown} is not used here: this runs inside another agent (#{comm}, pid #{pid}), " <>
                              "so it is most likely that agent's", @as_fix)

      env && not valid_name?(env) ->
        bad_name("HUB_NAME")

      env ->
        caller_line("ok", "a command here is #{env} (from HUB_NAME)", nil)

      not match?({:ok, _}, chain) ->
        caller_line("ok", "not known: the process list could not be read (ps)", nil)

      true ->
        agent = HubName.agent(chain, :cli, [])

        case HubRexName.lookup(chain: chain) do
          {:ok, name, _block} ->
            pane_name(name, agent, socket, held)

          _ when is_nil(agent) ->
            caller_line("ok", "a command here is #{HubCli.user_name()} (no HUB_NAME, pane name or agent above this shell)", nil)

          _ ->
            agent_name(agent, socket, held)
        end
    end
  end

  defp agent_name(agent, socket, held) do
    case held.(socket, %{name: nil, source: "folder", agent: agent}) do
      {:ok, name} ->
        if valid_name?(name),
          do: caller_line("ok", "a command here is #{name}: the name the hub holds for this #{agent.harness} " <>
                                  "session (pid #{agent.pid})", nil),
          else: bad_name("the name the hub holds for this #{agent.harness} session")

      :none ->
        caller_line("ok", "no name yet for this #{agent.harness} session (pid #{agent.pid}): at its first hub " <>
                            "command the hub chooses one from its folder #{agent.folder}, #{agent.base} " <>
                            "(#{agent.base}-2 beside a live session)", nil)

      :down ->
        caller_line("ok", "this #{agent.harness} session (pid #{agent.pid}) takes a name from its folder " <>
                            "#{agent.folder}; which one is not known while the hub does not answer", nil)

      :refused ->
        caller_line("ok", "which name the hub holds for this #{agent.harness} session (pid #{agent.pid}) is not " <>
                            "known: the hub refused the question (the socket lines above say why)", nil)
    end
  end

  # This pane's name, unless the hub holds another name for its agent already: then a command
  # takes that one (`HubName.settle/2`, `kept?`)
  defp pane_name(name, agent, socket, held) do
    pane = caller_line("ok", "a command here is #{name} (this pane's name from rex-agents)", nil)

    cond do
      not valid_name?(name) ->
        bad_name("this pane's name from rex-agents")

      is_nil(agent) ->
        pane

      true ->
        case held.(socket, %{name: nil, source: "folder", agent: agent}) do
          {:ok, other} when other != name ->
            if valid_name?(other),
              do: caller_line("ok", "a command here is #{other}: the hub holds it for this #{agent.harness} session " <>
                                      "(pid #{agent.pid}) already, so this pane's name #{name} is not taken while " <>
                                      "that session runs", nil),
              else: pane

          _ ->
            pane
        end
    end
  end

  defp valid_name?(name), do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, name)

  # the line as JSON for HUB_DOCTOR_CALLER, or nil when it cannot be made (text that is not
  # UTF-8): the checks run without it
  defp caller_json(line) do
    JSON.encode!(line)
  rescue
    _ -> nil
  end

  @doc "What the client checks alone: its build, and whether the hub's socket takes a connection (nothing is sent)."
  def checks(socket) do
    build = %{"id" => "client.build", "status" => "ok", "found" => HubCli.client_build(), "fix" => nil}

    hub =
      with nil <- HubCli.socket_path_error(socket),
           {:ok, sock} <- :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], 2_000) do
        :gen_tcp.close(sock)
        %{"id" => "client.socket", "status" => "ok", "found" => "the hub answers at #{socket}", "fix" => nil}
      else
        why when is_binary(why) ->
          %{"id" => "client.socket", "status" => "fail", "found" => why, "fix" => nil}

        {:error, reason} ->
          %{"id" => "client.socket", "status" => "fail", "found" => "#{HubCli.down_why(reason)} at #{socket}",
            "fix" => "start it: " <> HubCli.start_command()}
      end

    [build, hub]
  end
end
