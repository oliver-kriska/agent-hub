defmodule HubNumber do
  @moduledoc """
  This client's session number (`<harness>:<session id>`), sent at every attach whatever
  the name's source, with where it came from and the agent process it belongs to (the hub
  keeps one current number per agent process: `Hub.Numbers`). In this order:

  - Claude Code: a hook's input `session_id` (`hook`), else CLAUDE_CODE_SESSION_ID: current
    in a command's environment (`env`), the session's first one in a long-lived MCP server's
    (`start`: it stays the same after `/clear`).
  - Codex: the thread of the latest user message, as its UserPromptSubmit hook wrote it
    (`hub/codex/PID`, `prompt_thread`, `hook`), else CODEX_THREAD_ID (`start`: the thread
    the process started with). None under Codex's shared app server, which serves several
    threads.

  - Amp desktop (its runner serves every thread in one process): a thread's own client, whose
    key at the hub is the process and the thread (`PID@START#T-…`). Its listener, which the hub
    plugin starts for the thread with the thread's AMP_CURRENT_THREAD_ID (`plugin`), and its
    shell's commands, which Amp gives the same variable (`env`). None for the runner's own MCP
    server (one per folder, shared by every thread) or a listener the plugin started for the
    folder (no thread): they are reached by their names, as before.
  - Terminal Amp (an `amp` with no mark of the desktop runner): the listener of the thread the
    plugin bound it to (HUB_AMP_THREAD, `plugin`), and a shell command's thread
    (AMP_CURRENT_THREAD_ID, `env`). Every Amp number is keyed by its thread (`PID@START#T-…`,
    the process's name unchanged), so a thread's number never moves and is no other thread's.
  - Antigravity's CLI (`agy`): one process serves every conversation, so each conversation is
    its own number, keyed by the process and the conversation (`PID@START#<id>`, as an Amp
    thread). The MCP server takes it from each tool call's `_meta` (`call`, `HubMcpRouted`:
    a connection per conversation); a command in the agent's terminal from
    ANTIGRAVITY_CONVERSATION_ID (`env`), with the `agy` process above it as its agent when ps
    finds one there, else with no agent (the hub then keys it by nothing: the number alone).
  - A person's shell (cli): none.

  The hub counts a fresh number (`hook`, `env`, `plugin`) always; a `start` one is
  provisional there: its process's number while nothing fresher is known (`Hub.Numbers`),
  else its connection is reached by its name.

  An older hub ignores these keys.
  """

  @doc """
  The attach keys (`session`, `session_from`, `session_agent`) for a client in `mode`
  (`:mcp`, `:cli`), or `%{}`. `hook`: a hook's input `session_id` and the agent process
  the hook runs under (`%{pid, started, comm, args}`).
  """
  def wire(mode, socket, hook \\ nil), do: wire(find(mode, socket, hook))

  @doc """
  The attach keys as this process sends them: an environment's number (`env`) is fresh at
  the process's first attach only. A process that lives on (`hub next`, a hook listener
  falling back to the environment) keeps the id it started with, which `/clear` leaves
  behind, so every later attach sends it as `start` (provisional at the hub). A hook's own
  number (`hook`) is the hook's input, not the environment, and stays as it is.
  """
  def once(%{session_from: "env"} = keys) do
    if :persistent_term.get({__MODULE__, :env_sent}, false),
      do: %{keys | session_from: "start"},
      else: keys
  end

  def once(keys), do: keys

  @doc "An attach that sent `keys` succeeded: an environment's number is fresh no more."
  def sent(%{session_from: "env"}), do: :persistent_term.put({__MODULE__, :env_sent}, true)
  def sent(_), do: :ok

  @doc "The attach keys for what `find/3` gave."
  def wire(found) do
    case found do
      # a command in an `agy` terminal where ps found no agent: the number alone
      %{number: number, from: from, pid: nil} ->
        %{session: number, session_from: from}

      %{number: number, from: from, pid: pid, started: started} ->
        # an Amp thread's (desktop or terminal) or an Antigravity conversation's: its key at
        # the hub is the thread's, whatever the name
        agent = %{"pid" => pid, "started" => started, "thread" => found[:thread]}
        %{session: number, session_from: from, session_agent: Map.reject(agent, fn {_, v} -> is_nil(v) end)}

      nil ->
        %{}
    end
  end

  @doc "`%{number, from, pid, started, harness}` or nil."
  def find(mode, socket, hook \\ nil)

  def find(_mode, _socket, %{id: id, pid: pid, started: started, comm: comm, args: args}) do
    harness = HubName.harness_of(comm, args)

    with h when h in ["claude", "codex"] <- harness,
         number when is_binary(number) <- id(h, id) do
      # what the environment says, for the hook's one line when the two differ
      %{number: number, from: "hook", pid: pid, started: started, harness: h, env: env(h)}
    else
      _ -> nil
    end
  end

  def find(mode, socket, nil) do
    case agent(mode) do
      %{pid: pid, started: started, harness: h} = agent ->
        with {number, from} <- number(h, mode, socket, agent),
             do: %{number: number, from: from, pid: pid, started: started, harness: h, thread: thread(h, number)}

      # no agent above a command (the terminal of Antigravity's agent shows none to ps), but
      # the conversation's variable, which only `agy` gives its terminal: the number alone.
      # Only when ps itself shows no agent: not a turn the hub runs, nor under Codex's shared
      # server, nor when ps failed (each has no agent for another reason, and may have
      # inherited the variable from an `agy` terminal the hub or the server was started in)
      nil when mode == :cli ->
        with number when is_binary(number) <- antigravity_env(),
             true <- agentless?(),
             do: %{number: number, from: "env", pid: nil, started: nil, harness: "antigravity"}

      _ ->
        nil
    end
  end

  # An Amp number's thread (`amp:T-…`) or an Antigravity conversation (`antigravity:<id>`),
  # for its key: each has a key of its own
  defp thread("amp", "amp:" <> thread), do: thread
  defp thread("antigravity", "antigravity:" <> id), do: id
  defp thread(_harness, _number), do: nil

  @doc """
  An Antigravity conversation id as the hub takes it (a UUID, in lower case), or nil: from a
  tool call's `_meta`, ANTIGRAVITY_CONVERSATION_ID or a hook's input (`AntigravityHook`).
  The one rule for all of them, so a conversation has one number whatever case it came in.
  """
  def antigravity_id(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z/, value),
      do: String.downcase(value)
  end

  def antigravity_id(_), do: nil

  @doc """
  Whether ps shows no agent above this process (and ps ran, outside a hub turn and Codex's
  server). Read once per client process as `agent/1` is (two `ps` runs): an attach made again
  must follow its connect at once. Not kept when ps failed: that is no answer.
  """
  def agentless?, do: agentless_status() == true

  @doc "Like `agentless?/0`, but distinguishes a failed ps (`:error`) from an agent."
  def agentless_status do
    key = {__MODULE__, :agentless}

    with :unread <- :persistent_term.get(key, :unread),
         {:ok, _} = chain <- HubProcs.chain() do
      found = agentless?(chain)
      :persistent_term.put(key, found)
      found
    end
  end

  @doc "`agentless?/0` for a chain already read (`HubProcs.chain/0`), not kept."
  def agentless?(chain) do
    with false <- System.get_env("HUB_HEADLESS_TURN") == "1",
         {:ok, list} <- chain,
         nil <- CodexHook.shared_server(chain) do
      not Enum.any?(list, fn {_, comm, _, args} -> HubName.harness_of(comm, args) end)
    else
      _ -> false
    end
  end

  @doc "The conversation of the `agy` terminal a command runs in, as a number, or nil."
  def antigravity_env do
    if id = antigravity_id(System.get_env("ANTIGRAVITY_CONVERSATION_ID")), do: "antigravity:" <> id
  end

  # The agent process this client runs under (claude, codex, amp), or nil: read once per client
  # process (two `ps` runs), as its ancestors stay the same while it lives. An MCP server
  # attaches again after every lost connection; only the number itself is read anew.
  defp agent(mode) do
    key = {__MODULE__, :agent, mode}

    case :persistent_term.get(key, :unread) do
      :unread ->
        found = read_agent(mode)
        :persistent_term.put(key, found)
        found

      found ->
        found
    end
  end

  defp read_agent(mode) do
    chain = HubProcs.chain()
    # A named CLI attach also needs to know whether it can use a person's name.
    # Reuse this snapshot, including harnesses which do not supply a session number.
    if mode == :cli and match?({:ok, _}, chain),
      do: :persistent_term.put({__MODULE__, :agentless}, agentless?(chain))

    with false <- System.get_env("HUB_HEADLESS_TURN") == "1",
         false <- match?({:ok, _}, chain) and CodexHook.shared_server(chain) != nil,
         %{harness: h} = a when h in ["claude", "codex", "amp", "antigravity"] <- HubName.agent(chain, mode, []) do
      Map.take(a, [:pid, :started, :harness, :thread, :in_runner, :runtime])
    else
      _ -> nil
    end
  end

  # A long-lived MCP server: the session its hook last saw (`ClaudeNumber`, after `/clear`
  # too), else the environment's, which stays the first session's; either as `start`
  # (provisional at the hub): a fresh report always wins over it
  defp number("claude", :mcp, socket, agent), do: ClaudeNumber.stated(socket, agent, env("claude"))

  defp number("claude", _mode, _socket, _agent) do
    if number = env("claude"), do: {number, "env"}
  end

  # Only the thread of the latest user message (UserPromptSubmit): a SessionStart may be a
  # sub-agent's thread, under the same process. Before one, the start-up thread
  # (CODEX_THREAD_ID), which the hub takes as provisional.
  defp number("codex", _mode, socket, agent) do
    case CodexHook.read(socket, agent) do
      %{prompt_thread: thread} when is_binary(thread) ->
        if(number = id("codex", thread), do: {number, "hook"})

      _ ->
        if(number = env("codex"), do: {number, "start"})
    end
  end

  # A desktop thread's own client (`HubName.agent/3` found its thread): its listener, or its
  # shell's command. Nothing else under the runner: its own MCP server serves every thread of
  # a folder, and a listener the plugin started without a thread is the folder's.
  defp number("amp", mode, _socket, %{thread: thread}) when is_binary(thread),
    do: {"amp:" <> thread, if(mode == :mcp, do: "plugin", else: "env")}

  defp number("amp", _mode, _socket, %{in_runner: true}), do: nil

  # Terminal Amp (an `amp` with no mark of the runner): the listener the plugin started (under
  # its runtime) for the thread it gave, an MCP server Amp started for the process none; a shell
  # command, the thread Amp gives it. There the plugin's own commands state none: the runtime
  # has no thread variable of its own, so one there is inherited and stale. (Under the desktop
  # app a thread's plugin commands do state its thread, by the clause above: the thread's own
  # key and number.)
  defp number("amp", :mcp, _socket, %{in_runner: false, runtime: true}) do
    if thread = HubName.thread_id(System.get_env("HUB_AMP_THREAD")), do: {"amp:" <> thread, "plugin"}
  end

  defp number("amp", :cli, _socket, %{in_runner: false, runtime: false}) do
    if thread = HubName.desktop_thread(), do: {"amp:" <> thread, "env"}
  end

  defp number("amp", _mode, _socket, _agent), do: nil

  # A command in the agent's terminal: the conversation Antigravity gives it. The MCP server
  # serves every conversation of the process: `HubMcpRouted` gives each call's its own.
  defp number("antigravity", :cli, _socket, _agent) do
    if number = antigravity_env(), do: {number, "env"}
  end

  defp number("antigravity", _mode, _socket, _agent), do: nil

  defp env("claude"), do: id("claude", System.get_env("CLAUDE_CODE_SESSION_ID"))
  defp env("codex"), do: id("codex", System.get_env("CODEX_THREAD_ID"))

  defp id(harness, value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,128}\z/, value), do: harness <> ":" <> value
  end

  defp id(_, _), do: nil
end

defmodule HubName do
  @moduledoc """
  The name a client uses when it was given none (no --as, no HUB_NAME), in this order:

    1. the name rex-agents published for this Rex pane, when this client runs inside the
       pane's agent (`HubRexName`); while that agent is new and not saved yet, waited for up
       to `@pane_wait_ms`, unless the hub already holds a name for this agent;
    2. a name the hub chooses for the agent this client runs in: `<folder>-<harness>`
       (`myapp-claude`), `-2`, `-3`, … when a live session holds it. The hub keeps
       it for that agent process, so its MCP server after a reconnect and every CLI command
       from its shell get the same one, and for the harness's session id where there is one
       (Claude Code's CLAUDE_CODE_SESSION_ID, Codex's CODEX_THREAD_ID), so a restarted
       session gets it back when nobody took it meanwhile;
    3. a CLI command with no agent above it (a person's shell): `cli-$USER`, as before.

  The agent is the nearest process above this client that is not a shell or launcher; the
  harness's own process directly under it counts as it (`HubProcs.own_child?/2`: Amp's
  plugin runtime, a Claude Code respawn with the same arguments). Any other same-named child
  is an agent of its own and gets its own name. A turn the hub runs headless (HUB_HEADLESS_TURN=1) has no agent of
  its own here.

  An MCP server under Codex's shared app server (`CodexHook.shared_server/1`: the daemon a
  plain `codex` runs its threads in) takes neither HUB_NAME nor the pane's name: Codex starts
  it with the server's environment, from whoever started the server, so both name another
  session. It is its own agent instead (one per loaded thread, in the thread's folder): a
  folder name for each thread, with the rules above (no push, `-2` beside a live one), and
  `shared_note/1` says why to the model and the person. `--as` stays: someone put it in the
  server's arguments on purpose. A `hub` command in a thread's shell (its environment is the
  server's too) without `--as` stops (`cli_check/2`): neither HUB_NAME nor a folder name
  bound to the server is that thread's.

  An agent started inside another (`codex exec` or `claude -p` from an agent's shell, a
  harness above this client's own agent: `nested/1`) has that agent's environment, so its
  HUB_NAME is most likely the outer agent's: `hub mcp` does not use it, and the nested agent
  takes a folder name (rule 2), named after the nearest program that is not a shell or
  launcher: its harness, or for an MCP entry under `mise exec` or `op run` that wrapper; it
  gets no push and is told why (`nested_note/1`). A `hub`
  command with HUB_NAME from a nested agent's shell stops (`cli_check/2`). Kept: `--as`, a
  turn the hub runs headless, the session's own MCP server and the CLI in its own shell (no
  agent above it), and ps failing (no chain: HUB_NAME is used, as before). A HUB_NAME set on
  purpose for the nested agent cannot be told from an inherited one without reading the outer
  process's environment: it is not used either; `--as` names it. Not seen: an agent moved out
  of the outer one's process tree (nohup, setsid, a tmux server first started from an agent's
  shell) keeps the outer HUB_NAME; and HUB_HEADLESS_TURN=1 is inherited too, which turns the
  check off, harmless while the hub runs without HUB_NAME, so its turns have none to pass on.
  """

  # How long a new agent's pane name may take to appear in rex-agents' file. rex-agents saves
  # right after it starts an agent: measured 0.5-3.5 s, it gives up at about 9 s, hard cap
  # 10 s. Past that a wait cannot help.
  @pane_wait_ms 12_000
  @known ~w(claude amp codex opencode)
  @runtimes ~w(node bun deno)
  @packages [{"@anthropic-ai/claude-code", "claude"}, {"@sourcegraph/amp", "amp"}, {"@openai/codex", "codex"}]

  @doc """
  What to attach as: `%{name: name | nil, source: …, agent: agent | nil}`, with `shared:` the
  app server's pid for an MCP server under Codex's shared app server, and `block:` the Rex
  pane's block (`HubBlock.env/0`) for an MCP server that is its session's own (`pane_block/2`).
  `opts[:chain]` stands for the process chain (tests).
  """
  # `mcp --harness claude` or `amp` (as the setup registers them) is never under Codex's server
  def plan({name, "env"}, :mcp, opts) do
    chain = Keyword.get_lazy(opts, :chain, &HubProcs.chain/0)

    cond do
      server = server(opts, fn -> chain end) -> shared(server, opts, "HUB_NAME (#{name})")
      outer = nested(chain) -> inside(outer, chain, opts, name)
      true -> pane_block(%{name: name, source: "env", agent: nil}, :mcp, chain)
    end
  end

  # `--as` names the server whatever runs it; the chain is read (in a Rex pane only) for the
  # pane's block alone, sent under HUB_NAME's rule: not under Codex's shared app server, not
  # inside another agent, not under a terminal multiplexer
  def plan({name, "as"}, :mcp, opts) do
    plan = %{name: name, source: "as", agent: nil}

    if HubBlock.env() do
      chain = Keyword.get_lazy(opts, :chain, &HubProcs.chain/0)
      if server(opts, fn -> chain end) || nested(chain), do: plan, else: pane_block(plan, :mcp, chain)
    else
      plan
    end
  end

  def plan({name, source}, _mode, _opts), do: %{name: name, source: source, agent: nil}

  def plan(nil, mode, opts) do
    chain = Keyword.get_lazy(opts, :chain, &HubProcs.chain/0)

    if server = mode == :mcp && server(opts, fn -> chain end),
      do: shared(server, opts, if(present?(System.get_env("REX_BLOCK")), do: "the Rex pane's name")),
      else: chain |> unshared(mode, opts) |> desktop(mode) |> inner(chain, mode) |> pane_block(mode, chain)
  end

  # The Rex pane's block (REX_BLOCK, `HubBlock.env/0`), sent at attach as a key to look the
  # name up by: for an MCP server that is its session's own only. Not under Codex's shared app
  # server, not inside another agent, not the Amp desktop app's (each has another's, or no
  # one pane), not under a terminal multiplexer (`multiplexed?/2`), and not for a CLI command
  # (no chain read for HUB_NAME there).
  defp pane_block(plan, :mcp, chain)
       when not is_map_key(plan, :shared) and not is_map_key(plan, :nested) and not is_map_key(plan, :desktop) do
    with block when is_binary(block) <- HubBlock.env(),
         false <- multiplexed?(chain) do
      Map.put(plan, :block, block)
    else
      _ -> plan
    end
  end

  defp pane_block(plan, _mode, _chain), do: plan

  @multiplexers ~w(tmux screen zellij)

  @doc """
  Whether this client runs under a terminal multiplexer (tmux, screen, zellij): its variable is
  set, or one is in the process chain. Its panes keep the environment of the terminal its
  server was started in, so REX_BLOCK there is that pane's, shared by all of the server's panes
  and kept after a reattach elsewhere: no key to this session's own pane. A Rex pane's name
  is not given there either (rex-agents lists the pane's agent, not one under tmux).
  """
  def multiplexed?(chain, env \\ System.get_env()) do
    Enum.any?(~w(TMUX STY ZELLIJ), &present?(env[&1])) or
      case chain do
        {:ok, list} -> Enum.any?(list, fn {_, comm, _, _} -> multiplexer?(comm) end)
        _ -> false
      end
  end

  # the program's own name, or tmux's server title ("tmux: server"), or a versioned screen
  # ("screen-4.0.3"); not a program whose name only starts with one (screencapture, tmuxinator)
  defp multiplexer?(comm) when is_binary(comm) do
    name = comm |> Path.basename() |> String.downcase()
    Enum.any?(@multiplexers, &(name == &1 or String.starts_with?(name, &1 <> ":") or Regex.match?(~r/\A#{&1}-[0-9][0-9.]*\z/, name)))
  end

  defp multiplexer?(_), do: false

  # An MCP server named from its folder whose agent runs inside another agent (`nested/1`): that
  # name, without push (`nested:`), as when it drops an inherited HUB_NAME (`inside/4`). An
  # agent started inside another gets no turn it did not ask for, whatever its name's source.
  # Not the Amp desktop app's server (`desktop:`, no push already).
  defp inner(%{source: "folder", agent: %{}} = plan, chain, :mcp) when not is_map_key(plan, :desktop) do
    if outer = nested(chain), do: Map.put(plan, :nested, outer), else: plan
  end

  defp inner(plan, _chain, _mode), do: plan

  @doc """
  Whether an MCP server started with `--push` (`asked`) pushes: not inside another agent's
  environment (`nested:`), and not as the Amp desktop app's server, shared by its threads.
  """
  def push?(plan, asked), do: asked and not Map.has_key?(plan, :nested) and not Map.has_key?(plan, :desktop)

  # The Amp desktop app's MCP server: one for every thread in a folder, so no thread's own
  # (`desktop:` no push, and the threads are told to ask and answer from the shell)
  defp desktop(%{agent: %{runner: true}} = plan, :mcp), do: Map.put(plan, :desktop, true)
  defp desktop(plan, _mode), do: plan

  # Codex's shared app server this runs under (its pid), or nil. `mcp --harness claude` or
  # `amp`, as the setup registers them, is never under it: its chain is not read for this.
  defp server(opts, chain), do: if(opts[:harness] in [nil, "codex"], do: CodexHook.shared_server(chain.()))

  @doc """
  Before a CLI command that needs a name: under Codex's shared app server, without `--as`,
  it stops with `cli_note/1`. HUB_NAME there is whoever started the server's, and the process
  above is the server, so a folder name would be every thread's one. Gives `opts` with the
  chain it read (`plan/3` reuses it). Not for the hooks: they never run under the server.
  """
  def cli_check({_name, "as"}, opts), do: opts

  def cli_check(explicit, opts) do
    chain = Keyword.get_lazy(opts, :chain, &HubProcs.chain/0)
    if server = CodexHook.shared_server(chain), do: HubCli.die(cli_note(server))

    with {:ok, list} <- chain,
         {_, _, {_, "opencode", _, _}, _} <- subject(list) do
      HubCli.die("use OpenCode's hub MCP tools: only the plugin can identify this conversation")
    end

    if match?({_, "env"}, explicit) do
      if outer = nested(chain), do: HubCli.die(nested_cli_note(outer))
    end

    Keyword.put(opts, :chain, chain)
  end

  @doc "Why a CLI command with HUB_NAME stops in the shell of an agent started inside another."
  def nested_cli_note({pid, comm}),
    do: "no name: this runs inside another agent (#{comm}, pid #{pid}), so HUB_NAME here is most " <>
          "likely that agent's, inherited: use the hub MCP tools, or --as with the name their " <>
          "`whoami` gives this session"

  @doc """
  The agent above this client's own agent, `{pid, harness}`, or nil: none, a turn the hub
  runs headless, or no chain (ps failed). This client's own agent is the nearest known harness
  (`harness_of/2`): for the CLI that is the agent whose shell runs it, for `mcp` the harness
  that started it, through any wrapper (`mise exec`, `op run`). A process of the same harness
  right above it is part of it (`skip_own/4`), not an outer agent.
  """
  def nested(chain) do
    with false <- System.get_env("HUB_HEADLESS_TURN") == "1",
         {:ok, list} <- chain,
         i when is_integer(i) <- Enum.find_index(list, fn {_, comm, _, args} -> known(comm, args) end) do
      {_, comm, _, args} = own = Enum.at(list, i)
      harness = known(comm, args)

      list
      |> Enum.drop(i + 1)
      |> skip_own(own, harness)
      |> Enum.find_value(fn {pid, comm, _, args} -> if h = known(comm, args), do: {pid, h} end)
    else
      _ -> nil
    end
  end

  defp skip_own(list, own, harness, wrapped \\ false)

  defp skip_own([{_, comm, _, args} = parent | rest] = list, own, harness, wrapped) do
    cond do
      known(comm, args) != harness -> list
      not wrapped and wrapper?(own, parent) -> skip_own(rest, parent, harness, true)
      same?(own, parent) -> skip_own(rest, parent, harness, wrapped)
      true -> list
    end
  end

  defp skip_own([], _own, _harness, _wrapped), do: []

  # The same harness directly above (no shell between) is part of this agent:
  #   * once, the wrapper it is installed under: node, bun or deno running the package above
  #     the native program (codex's npm shim), or Claude Code's launcher above its versioned
  #     file;
  #   * the same command (a harness known by its name: a runtime without arguments is not
  #     known) where ps showed no arguments for either, or the harness's own process
  #     (`HubProcs.own_child?/2`: a respawn, Amp's plugin runtime).
  # Anything else, the same program with other arguments or a second wrapper, is an agent
  # started inside it. Not told apart: a native harness exec'd (no shell) right under an
  # outer one's npm wrapper counts as installed under it, and is not seen as nested.
  defp wrapper?({_, comm, _, _}, {_, parent_comm, _, _}),
    do: (parent_comm in @runtimes and comm not in @runtimes) or
          (parent_comm == "claude" and Regex.match?(~r/\A\d+\.\d+/, comm))

  defp same?({_, comm, _, args} = own, {_, comm, _, parent_args} = parent),
    do: args == "" or parent_args == "" or HubProcs.own_child?(own, parent)

  defp same?(_own, _parent), do: false

  # An MCP server of an agent started inside another: that agent's HUB_NAME is not used, this
  # one's folder names it (rule 2); `nested:` the outer agent turns push off and is told.
  defp inside({pid, comm} = outer, chain, opts, name) do
    if agent = agent(chain, :mcp, opts) do
      HubCli.warn("HUB_NAME (#{name}) is not used: this runs inside another agent (#{comm}, pid #{pid}), " <>
                    "whose environment it most likely inherited")
      %{name: nil, source: "folder", agent: agent, nested: outer, inherited: name}
    else
      # Only `hub mcp` without --harness whose nearest program other than a shell has no
      # usable name (over 20 characters): nothing to bind a folder name to.
      HubCli.warn("HUB_NAME (#{name}) is used although this runs inside another agent (#{comm}, " <>
                    "pid #{pid}): no agent of its own to name it after; give this MCP server " <>
                    "--harness or --as")
      %{name: name, source: "env", agent: nil}
    end
  end

  @doc """
  What an agent started inside another (`outer`, `{pid, comm}`) is told, once in the MCP
  server's instructions and with each `whoami`.
  """
  def nested_note({pid, comm}),
    do: "This session runs inside another agent (#{comm}, pid #{pid}) and inherited its environment, " <>
          "so the HUB_NAME it sees is most likely that agent's and is not used: the hub names this " <>
          "session from its folder, without push (`whoami` shows the name). A name on purpose is " <>
          "`--as NAME` in this MCP server's arguments, set by whoever configured it."

  @doc """
  What an agent started inside another (`outer`, `{pid, comm}`) with no HUB_NAME is told, once
  in the MCP server's instructions and with each `whoami`.
  """
  def nested_folder_note({pid, comm}),
    do: "This session runs inside another agent (#{comm}, pid #{pid}), so the hub names it from " <>
          "its folder, without push: it gets no turn it did not ask for (`whoami` shows the " <>
          "name). A name on purpose is `--as NAME` in this MCP server's arguments, set by " <>
          "whoever configured it."

  @doc "Why a CLI command under Codex's shared app server (pid `server`) stops."
  def cli_note(server),
    do: "no name: under Codex's shared app server (pid #{server}) the hub CLI has no name of its own " <>
          "(its environment is whoever started the server's): use the hub MCP tools, or --as with " <>
          "the name their `whoami` gives this thread"

  @doc """
  What a session under Codex's shared app server is told, once in the MCP server's
  instructions and with each `whoami`: `name` is its name here, nil while the hub has not
  answered yet.
  """
  def shared_note(name) do
    named =
      if name,
        do: "its name here is `#{name}`, chosen from the thread's folder, without push",
        else: "its name here is chosen from the thread's folder once the hub answers (`whoami` shows it), without push"

    "This Codex runs under its shared background server (`codex app-server`), so the hub " <>
      "cannot tell which pane it is: HUB_NAME and the pane's name are not used, the `hub` " <>
      "command has no name here, and " <> named <> ". " <> no_daemon()
  end

  @doc """
  What the Amp desktop app's MCP server says, once in its instructions and with each `whoami`:
  `name` is its name here, nil while the hub has not answered yet.
  """
  def desktop_note(name) do
    named = if name, do: "`#{name}`", else: "chosen from the folder once the hub answers (`whoami` shows it)"

    "This MCP server is the Amp desktop app's one for this folder, shared by every thread open " <>
      "in it, so its name here, " <> named <> ", is no thread's own and has no push. Each thread " <>
      "has its own hub name, which its hub inbox listens under: ask and answer from this " <>
      "thread's shell (`hub ask`, `hub answer`, `hub inbox`), which knows the thread."
  end

  @doc "What an `ask` through the Amp desktop app's MCP server says: where its answer arrives."
  def desktop_ask_note(name) do
    "The answer arrives in the inbox of #{name || "this folder's hub name"} (the `inbox` tool reads it): this MCP server is shared " <>
      "by every thread of the folder and does not push, so no thread is woken for it. Asked from " <>
      "this thread's shell (`hub ask`), the answer comes to this thread."
  end

  defp no_daemon,
    do: "Start Codex as `codex --no-daemon` for a name of its own (its folder name, or the HUB_NAME " <>
          "rex-agents or the user set) and, once its hooks are trusted, push."

  # Under the shared app server: this MCP server is the agent (its pid and start; Codex runs
  # one per loaded thread, in the thread's folder), with no session id (CODEX_THREAD_ID would
  # be the server's too). Its start unknown (ps failed): no agent, so no folder name either.
  # `opts[:started]` stands for that start (tests).
  defp shared(server, opts, dropped) do
    me = String.to_integer(System.pid())
    started = Keyword.get_lazy(opts, :started, fn -> HubListen.started(me) end)

    agent =
      if is_binary(started) do
        harness = harness(:mcp, opts, "codex", "")
        folder = folder(File.cwd!())
        %{pid: me, comm: "codex", started: started, harness: harness, folder: folder, dir: File.cwd!(), base: base(folder, harness), session: nil}
      end

    if dropped,
      do: HubCli.warn("#{dropped} is not used: this runs under Codex's shared app server (pid #{server}), " <>
                        "which gives every thread the environment of whoever started it")

    unless agent,
      do: HubCli.die("no name: this Codex runs under its shared background server (`codex app-server`, " <>
                       "pid #{server}), where the hub names each thread by its MCP server's start, and " <>
                       "the start of this one (pid #{me}) could not be read (ps). " <> no_daemon())

    %{name: nil, source: "folder", agent: agent, shared: server}
  end

  defp present?(value), do: value not in [nil, ""]

  # A client run in the pane's own shell: going up, it meets the pane's `login` before any
  # program that is not a launcher, so no agent sits between (a pane's agent always runs below
  # its `login`). Such a client never takes the pane's name, whatever the names file says, so a
  # refused file (rex-agents stopped, say) is not its concern and is not printed on every
  # command. Without a `login` in the chain (another terminal, tmux) nothing is assumed.
  @doc false
  def pane_shell?({:ok, list}) do
    match?({_, "login", _, _}, Enum.find(list, fn {_, comm, _, _} -> comm == "login" or not HubProcs.launcher?(comm) end))
  end

  def pane_shell?(_chain), do: false

  defp unshared(chain, mode, opts) do
    agent = agent(chain, mode, opts)

    case HubRexName.lookup(chain: chain) do
      {:ok, name, block} ->
        HubCli.warn("name #{name} from rex-agents (pane #{block})")
        # an agent named before its pane's name showed up keeps that name (`settle/2`)
        %{name: name, source: "pane", agent: agent, kept?: agent != nil}

      {:no, :pending, why} when agent != nil ->
        %{name: nil, source: "folder", agent: agent, pending: why, chain: chain}

      {:no, kind, why} ->
        cond do
          agent ->
            if kind == :refused, do: HubCli.warn("no name from rex-agents: #{why}; the hub chooses one from the folder")
            %{name: nil, source: "folder", agent: agent}

          mode == :mcp ->
            HubCli.warn("mcp needs --as NAME (or HUB_NAME)")
            HubCli.die("no name from rex-agents: #{why}; nor a folder name: #{no_agent(chain)}")

          true ->
            if kind == :refused and not pane_shell?(chain),
              do: HubCli.warn("no name from rex-agents: #{why}; using #{HubCli.user_name()}")
            if hint = kind != :refused && System.get_env("HUB_HEADLESS_TURN") != "1" && runtime_hint(chain),
              do: HubCli.warn(hint)
            %{name: HubCli.user_name(), source: "user", agent: nil}
        end
    end
  end

  @doc """
  A plan still waiting for its pane's name: the hub's name for this agent if it holds one
  already (then no wait), else the pane's name once rex-agents lists the agent, else after
  `@pane_wait_ms` a name from the folder, with a warning that names both.
  """
  def settle(%{pending: why} = plan, socket) do
    plan = Map.drop(plan, [:pending])

    if match?({:ok, _}, bound(socket, plan)),
      do: Map.delete(plan, :chain),
      else: wait_pane(plan, why, System.monotonic_time(:millisecond) + wait_ms())
  end

  # A pane's name for an agent the hub already named (its MCP server's pane wait ran out, so
  # it took a folder name): that name stays the agent's until its process ends; one agent
  # never answers to two names.
  def settle(%{kept?: true} = plan, socket) do
    plan = Map.delete(plan, :kept?)

    case bound(socket, %{plan | name: nil, source: "folder"}) do
      {:ok, held} when held != plan.name ->
        HubCli.warn("this agent is #{held} already; the pane's name #{plan.name} is not taken while it runs")
        %{plan | name: nil, source: "folder"}

      _ ->
        plan
    end
  end

  def settle(plan, _socket), do: plan

  defp wait_ms do
    case Integer.parse(System.get_env("HUB_PANE_WAIT_MS") || "") do
      {ms, ""} when ms >= 0 -> ms
      _ -> @pane_wait_ms
    end
  end

  defp wait_pane(plan, why, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      HubCli.warn("rex-agents gave this pane no name within #{div(wait_ms(), 1000)} s (#{why}); " <>
                    "the hub chooses one from the folder (#{plan.agent.base})")
      Map.delete(plan, :chain)
    else
      Process.sleep(500)

      case HubRexName.lookup(chain: plan.chain) do
        {:ok, name, block} ->
          HubCli.warn("name #{name} from rex-agents (pane #{block})")
          Map.merge(Map.take(plan, [:block]), %{name: name, source: "pane", agent: plan.agent})

        {:no, :pending, why} ->
          wait_pane(plan, why, deadline)

        {:no, _, why} ->
          HubCli.warn("no name from rex-agents: #{why}; the hub chooses one from the folder")
          Map.delete(plan, :chain)
      end
    end
  end

  # The name the hub already holds for this agent, `{:ok, name}`: asked read-only, nothing
  # claimed. `:none` when it holds none or cannot be asked.
  @doc """
  A plan for the name the hub chooses from the folder, given no name yet: with the name the
  hub holds for this agent, or chooses now and keeps for it (`<folder>-<harness>`, `-2`, …
  beside a live session), as a command from the agent's shell gets it. Unchanged when the hub
  cannot be asked, and for any other plan.
  """
  # {:down, plan}: the hub could not be reached, nothing chosen (the caller may ask again)
  def claim(%{name: nil, source: "folder", agent: agent} = plan, socket) when agent != nil do
    case bound(socket, plan, false) do
      {:ok, name} -> %{plan | name: name}
      :down -> {:down, plan}
      :none -> plan
    end
  end

  def claim(plan, _socket), do: plan

  @doc """
  The name the hub holds for `plan`'s agent, read-only (`hub doctor`): `{:ok, name}`, `:none`
  (the hub holds none), `:down`, or `:refused` (any other refusal: a socket not trusted, a hub
  too old for the question).
  """
  def held(socket, plan), do: bound(socket, plan, true, 2_000, :refused)

  # `only`: the name the hub holds for this agent, none chosen; :down, no hub to ask, or one
  # too busy to answer now (its database), or a welcome that did not come: asked again
  # `attach_ms`: how long the hub's welcome may take (a command waits as an attach does; the
  # doctor's look at the name, `held/2`, not)
  # `refused`: what any refusal but the hub's "no name is bound" gives (a command goes on as
  # with none: its own attach then says what is wrong)
  #
  # Retry a close before the welcome. A failed first connect, a busy hub or closes
  # beyond the retry window still give :down: settle/2 may then use the pane's name.
  defp bound(socket, plan, only \\ true, attach_ms \\ 60_000, refused \\ :none) do
    with nil <- HubCli.socket_path_error(socket),
         {:ok, sock} <- :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false], min(5_000, attach_ms)) do
      a = %{harness: "cli", register: false, bound_only: only, quiet: true, attach_ms: attach_ms}
      result = HubCli.retry_closed(socket, sock, fn sock ->
        reply = HubCli.attach_plan(sock, socket, plan, a)
        :gen_tcp.close(sock)
        reply
      end)

      case result do
        {:ok, name, _} -> {:ok, name}
        {:error, why} when is_binary(why) ->
          cond do
            HubCli.retry_attach?(why) -> :down
            String.contains?(why, "no name is bound") -> :none
            true -> refused
          end
      end
    else
      _ -> :down
    end
  end

  @doc "The one line said when the hub chose the name."
  def chosen(name, "pane", _plan), do: "name #{name}: this agent's pane name from rex-agents, kept by the hub"

  def chosen(name, _source, %{shared: server, agent: a}),
    do: "name #{name} from the thread's folder #{a.folder} (this MCP server, pid #{a.pid}, under Codex's " <>
          "shared app server, pid #{server}); the hub keeps it while this server runs"

  def chosen(name, _source, %{agent: a}),
    do: "name #{name} from the folder #{a.folder} (#{a.harness}, pid #{a.pid}); the hub keeps it for this agent"

  @doc "The agent as the attach line carries it."
  def wire(a) do
    %{"pid" => a.pid, "started" => a.started, "base" => a.base, "session" => a.session, "thread" => a[:thread]}
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  # The Amp desktop runner's option (`runner?/2`)
  @runner_option ~r/(\A|\s)--runner-id(=|\s|\z)/

  # The agent this client runs in, or nil.
  @doc false
  def agent(chain, mode, opts) do
    with false <- System.get_env("HUB_HEADLESS_TURN") == "1",
         {:ok, list} <- chain,
         {own?, cand, {pid, comm, started, args}, above} <- subject(list) do
      if harness = harness(mode, opts, comm, args) do
        # The Amp desktop app's runner runs every desktop thread: a thread's own client (its
        # shell's commands, its plugin's listener) names the thread, which is then the session.
        # The runner's own MCP server serves every thread of a folder, so it names none, even
        # if Amp ever starts it with a thread's variable.
        runner = harness == "amp" and runner?(args, above)
        runtime? = own? and HubProcs.plugin_runtime?(cand)
        thread = if runner and (mode != :mcp or runtime?), do: desktop_thread()

        # The session's folder: this client's, except under Amp's plugin runtime, which runs in
        # Amp's plugins folder: there the Amp process's own (nil when it cannot be read, so
        # neither the name nor the folder the hub records is ever the plugins folder). A
        # desktop thread's listener is started in the thread's folder (the runner's is home).
        dir =
          if runtime? and is_nil(thread),
            do: Keyword.get_lazy(opts, :agent_cwd, fn -> HubProcs.cwd(pid) end),
            else: File.cwd!()

        folder = folder(dir || "")

        # `in_runner`, `runtime`: where the session number comes from (`HubNumber`). Under the
        # runner is any of its marks, recognised or not: its variable (which it gives what it
        # starts) or its option on the process this client is named for. Only a thread's own
        # client states a number there; terminal Amp is an `amp` with neither mark.
        if thread do
          %{pid: pid, comm: comm, started: started, harness: harness, folder: folder, dir: dir,
            base: base(folder, "amp-" <> short_thread(thread)), session: "amp:" <> thread, thread: thread,
            in_runner: true, runtime: runtime?}
        else
          %{pid: pid, comm: comm, started: started, harness: harness, folder: folder, dir: dir,
            base: base(folder, harness), session: session(harness), runner: runner and not runtime?,
            in_runner: runner or under_runner?(args), runtime: runtime?}
        end
      end
    else
      _ -> nil
    end
  end

  # The process a client is named for, in its parent chain: the first that is not a launcher,
  # or that one's parent when it is the parent's own child (a plugin runtime, an MCP wrapper);
  # with whether it was, the first one, and the process above it. nil when all are launchers.
  defp subject(list) do
    with i when is_integer(i) <- Enum.find_index(list, fn {_, comm, _, _} -> not HubProcs.launcher?(comm) end) do
      cand = Enum.at(list, i)
      parent = Enum.at(list, i + 1)
      own? = HubProcs.own_child?(cand, parent)
      {own?, cand, if(own?, do: parent, else: cand), Enum.at(list, if(own?, do: i + 2, else: i + 1))}
    end
  end

  # The desktop app's runner (`amp --no-tui … --runner-id …`): that option in its arguments in
  # the process table, which nothing below it can inherit, and started by the app itself (`Amp`),
  # so a terminal Amp whose prompt mentions the option is none. (`runner:` on a client without a
  # thread: the runner's own MCP server, not a plugin's client, which keeps today's name and push
  # without a thread.) The arguments are never printed or logged.
  defp runner?(args, {_, "Amp", _, _}), do: Regex.match?(@runner_option, args)
  defp runner?(_args, _above), do: false

  # Any mark of the desktop runner, whether or not `runner?/2` recognises it
  defp under_runner?(args),
    do: present?(System.get_env("AMP_RUNNER_SUPERVISOR_PID")) or Regex.match?(@runner_option, args)

  @doc """
  `whoami`'s JSON (`said`), with `no_thread` added when this client runs under the Amp desktop
  app's runner (its environment has AMP_RUNNER_SUPERVISOR_PID, which the runner gives what it
  starts) and the hub named no thread: why, for the hub plugin to say. One of
  - `"name"`: a name was given (HUB_NAME, a Rex pane, `--as`), which every thread then shares;
  - `"hub"`: this client gave the thread, the hub took none: it predates names per thread, or
    was not restarted after the upgrade;
  - `"headless"`: HUB_HEADLESS_TURN=1, which names no thread;
  - `"processes"`: the client's parent processes could not be listed (ps);
  - `"runner"`: the process this client is named for (as `agent/3` finds it: past known
    launchers, a plugin runtime's parent) is not an `amp` with the runner's option: another
    program in between (an agent, a launcher this client does not know), or re-parented;
  - `"app"`: it is, but not the Amp app above it (the app under another program name, or the
    runner started through something else);
  - `"thread_id"`: the runner, but no thread id the hub takes (none, or not `T-` and at most 40
    letters, digits and dashes).
  A code, no arguments or paths. A client older than this says nothing.
  """
  def no_thread(said, plan, chain) do
    with true <- present?(System.get_env("AMP_RUNNER_SUPERVISOR_PID")),
         {:ok, %{} = who} <- JSON.decode(said),
         false <- Map.has_key?(who, "thread") do
      JSON.encode!(Map.put(who, "no_thread", no_thread_why(plan, fn -> chain || HubProcs.chain() end)))
    else
      _ -> said
    end
  end

  # The same process `agent/3` names a client for, so the reason is the step where it stopped.
  defp no_thread_why(%{source: source}, _chain) when source in ~w(env pane as), do: "name"
  defp no_thread_why(%{agent: %{thread: _}}, _chain), do: "hub"

  defp no_thread_why(_plan, chain) do
    with false <- System.get_env("HUB_HEADLESS_TURN") == "1",
         {:ok, list} <- chain.(),
         {_own?, _cand, {_, comm, _, args}, above} <- subject(list) do
      cond do
        harness_of(comm, args) != "amp" or not Regex.match?(@runner_option, args) -> "runner"
        not runner?(args, above) -> "app"
        true -> "thread_id"
      end
    else
      true -> "headless"
      nil -> "runner"
      _ -> "processes"
    end
  end

  # The desktop thread this runs for (its shell's AMP_CURRENT_THREAD_ID, set by Amp, or by the
  # hub plugin for the client it starts per thread), or nil. Terminal Amp gives its shell's
  # commands the same variables.
  @doc false
  def desktop_thread do
    thread_id(Enum.find([System.get_env("AMP_CURRENT_THREAD_ID"), System.get_env("AGENT_THREAD_ID")], &present?/1))
  end

  @doc "`value` when it is an Amp thread id (`T-…`), else nil."
  def thread_id(value) when is_binary(value),
    do: if(Regex.match?(~r/\AT-[A-Za-z0-9-]{1,40}\z/, value), do: value)

  def thread_id(_), do: nil

  # The end of a thread id: its random part (the start of a time-ordered id is its time, the
  # same for threads opened in the same minute).
  @doc false
  def short_thread(thread) do
    id = thread |> String.replace("-", "") |> String.downcase()
    String.slice(id, max(String.length(id) - 8, 0), 8)
  end

  defp no_agent(:error), do: "this client's parent processes could not be listed (ps)"

  defp no_agent(_) do
    if System.get_env("HUB_HEADLESS_TURN") == "1",
      do: "a turn the hub runs headless has no agent of its own (HUB_HEADLESS_TURN)",
      else: "no agent above this server, only shells and launchers"
  end

  # An MCP server's parent is its harness whatever its name; a CLI command takes the name of
  # a known harness only (a person's shell is no agent). Both name a known harness alike, so
  # the MCP server and the commands from the agent's shell get the same name.
  defp harness(:mcp, opts, comm, args), do: valid(opts[:harness]) || known(comm, args) || valid(clean(comm))
  defp harness(_cli, _opts, comm, args), do: known(comm, args)

  @doc "The harness (claude, amp, codex, opencode, antigravity) a process is, by its command name and arguments, or nil."
  def harness_of(comm, args), do: known(comm, args)

  # Antigravity's CLI: the process is `agy`, the harness's word `antigravity`
  defp known("agy", _args), do: "antigravity"
  defp known(comm, _args) when comm in @known, do: comm

  # Installed with npm, a harness runs as node (or bun): known by its package's path in the
  # arguments, which a person's own script does not have.
  defp known(comm, args) when comm in @runtimes do
    Enum.find_value(@packages, fn {package, harness} ->
      if String.contains?(args, "/node_modules/" <> package <> "/"), do: harness
    end)
  end

  # Claude Code's installer can run it as a versioned file (…/claude/versions/2.1.0): known by
  # that path in its arguments (an outer agent's, whatever this process's environment), or by
  # CLAUDECODE=1, which Claude Code sets for what it starts.
  defp known(comm, args) do
    if Regex.match?(~r/\A\d+\.\d+/, comm) and
         (String.contains?(args, "/claude/versions/") or System.get_env("CLAUDECODE") == "1"),
       do: "claude"
  end

  @doc """
  Why a CLI command in a script runtime (node, bun, deno) is not named after it: one line, or
  nil. A person's own shell says nothing.
  """
  def runtime_hint({:ok, list}) do
    case Enum.find(list, fn {_, comm, _, _} -> not HubProcs.launcher?(comm) end) do
      {pid, comm, _, _} when comm in @runtimes ->
        "#{comm} (pid #{pid}) runs this, but not as an installed Claude Code, Amp or Codex " <>
          "package; using #{HubCli.user_name()} (set HUB_NAME or --as for a name of its own)"

      _ ->
        nil
    end
  end

  def runtime_hint(_), do: nil

  defp valid(h) when is_binary(h) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,19}\z/, h), do: h
  end

  defp valid(_), do: nil

  defp session("claude"), do: id("claude", System.get_env("CLAUDE_CODE_SESSION_ID"))
  defp session("codex"), do: id("codex", System.get_env("CODEX_THREAD_ID"))
  defp session(_), do: nil

  defp id(harness, value) when is_binary(value) and value != "" and byte_size(value) <= 128,
    do: harness <> ":" <> value

  defp id(_, _), do: nil

  # The home directory's own name is the user's: a session there is `home-<harness>`, so no
  # person's name goes out on the wire (and on to other machines as name@host).
  @doc false
  def folder(cwd) do
    case if(home?(cwd), do: "home", else: cwd |> Path.basename() |> clean()) do
      "" -> "session"
      folder -> folder
    end
  end

  # The same directory by any path to it (`/tmp` is `/private/tmp` on macOS). An inode of 0
  # (a file system that has none) proves nothing.
  defp home?(cwd) do
    home = System.get_env("HOME")

    with true <- is_binary(home) and home != "" and Path.expand(home) != "/",
         {:ok, %{inode: i, major_device: d, minor_device: m}} when i > 0 <- File.stat(home),
         {:ok, %{inode: ^i, major_device: ^d, minor_device: ^m}} <- File.stat(cwd) do
      true
    else
      _ -> false
    end
  end

  @doc false
  def base(folder, harness) do
    suffix = "-" <> harness
    String.slice(folder, 0, 60 - byte_size(suffix)) |> String.trim_trailing("-") |> Kernel.<>(suffix)
  end

  # Letters, digits, dot, dash, underscore; starting with a letter or digit.
  defp clean(text) do
    text
    |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
    |> String.replace(~r/\A[^A-Za-z0-9]+/, "")
    |> String.slice(0, 60)
  end
end

defmodule HubProcs do
  @moduledoc false
  # What a client is started through. Anything else between it and an agent is a program of
  # its own (a nested claude, amp, codex, …). (sandbox-exec: a harness's sandboxed shell tool
  # on macOS. op, uv, uvx: `op run`, `uv run` stay the parent of what they start. npm and npx
  # run as node, which cannot be one: Amp is node too; bun likewise (`bun agent.ts` is a program
  # of its own). `mise exec` and `direnv exec` replace themselves with what they start, so they
  # are never a parent here.)
  # `npm exec` is npm exec and npx: they stay the parent of what they start and set their own
  # title (ps shows that as the command name, the arguments blanked). Amp, node too, never has
  # it, so a nested Amp still ends the walk. Every reader of the chain takes this one check.
  @launchers ~w(sh bash zsh dash fish ksh tcsh csh env login nohup nice timeout caffeinate
                sandbox-exec beam.smp beam erlexec erl erl_child_setup elixir hubd hub op uv uvx) ++
               ["npm exec"]

  def launcher?(comm), do: comm in @launchers

  @doc """
  This process's ancestors, nearest first, as `{pid, command name, start, arguments}` (start:
  `ps -o lstart` in the C locale and UTC, spaces single, as the hub reads it too): two `ps`
  for all, run at once. `:error` when ps fails.
  """
  def chain do
    env = [{"LC_ALL", "C"}, {"TZ", "UTC"}]

    # Both lists at once: each walks every process (about 60 ms with 1,500 of them on macOS),
    # neither needs the other, and every command and the Codex hook wait for both. (`ps -p`
    # with several pids is no shortcut there: it took 300 ms, one pid 2 ms.)
    [table, argv] =
      [["-A", "-o", "pid=,ppid=,lstart=,comm="],
       # -ww: whole command lines, whatever COLUMNS says (the option checks read them)
       ["-A", "-ww", "-o", "pid=,args="]]
      |> Enum.map(fn args -> Task.async(HubCli.child(fn -> ps_out(args, env) end)) end)
      |> Enum.map(&Task.await(&1, :infinity))

    with {out, 0} <- table,
         {argv, 0} <- argv do
      args =
        for line <- String.split(argv, "\n", trim: true),
            [pid | rest] <- [String.split(String.trim(line), ~r/\s+/, parts: 2)],
            {pid, ""} <- [Integer.parse(pid)],
            into: %{},
            do: {pid, Enum.join(rest)}

      table =
        for line <- String.split(out, "\n", trim: true),
            [pid, ppid, w, mon, day, time, year, comm] <- [String.split(String.trim(line), ~r/\s+/, parts: 8)],
            {pid, ""} <- [Integer.parse(pid)],
            {ppid, ""} <- [Integer.parse(ppid)],
            into: %{},
            do: {pid, {ppid, comm |> Path.basename() |> String.trim_leading("-"), Enum.join([w, mon, day, time, year], " "), Map.get(args, pid, "")}}

      {:ok, walk(table, String.to_integer(System.pid()), [], 0)}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # one `ps` (linked to the caller: it never raises, a ps that cannot run is :error)
  defp ps_out(args, env) do
    System.cmd(ps(), args, env: env, stderr_to_stdout: true)
  rescue
    _ -> :error
  end

  @doc """
  The words process PID was started with (its argv) when they can be read and, joined with
  spaces, are `args`, the line ps showed for it (the same process, not one that took its pid
  or exec'd since; ps reads the same kernel copy, so this is agreement, not proof). Else ps's
  line split at whitespace, as before: a word with a space in it then counts as two, which
  the readers of these words take for an unknown word (fail closed).
  """
  def words(pid, args) when is_integer(pid) and is_binary(args) do
    case argv(pid) do
      [_ | _] = words -> if Enum.join(words, " ") == args, do: words, else: String.split(args)
      _ -> String.split(args)
    end
  end

  # Linux: /proc/PID/cmdline. macOS: the kernel's copy (sysctl KERN_PROCARGS2, this user's
  # processes only), read by the system's perl, the one reader of it macOS ships (no compiler,
  # no root). nil when neither works.
  defp argv(pid) do
    case File.read("/proc/#{pid}/cmdline") do
      {:ok, raw} -> raw |> String.replace_suffix(<<0>>, "") |> String.split(<<0>>)
      _ -> procargs(pid)
    end
  end

  # mib {CTL_KERN, KERN_PROCARGS2, pid}; 202 is SYS___sysctl on arm64 and x86_64 alike. The
  # buffer: argc (int32), the executable's path, NUL padding, then argv and the environment.
  # An empty argv[0] (or empty first words) is eaten with the padding: the words come back
  # shifted and the join check in `words/2` turns them down (fail closed).
  @procargs ~S"""
  binmode(STDOUT); my $mib = pack("i3", 1, 49, $ARGV[0]); my $buf = "\0" x 1048576; my $len = pack("Q", length $buf);
  syscall(202, $mib, 3, $buf, $len, 0, 0) == 0 or exit 1;
  my ($argc, $rest) = unpack("i a*", substr($buf, 0, unpack("Q", $len)));
  $rest =~ s/\A[^\0]*\0+// or exit 1;
  my @w = split /\0/, $rest, $argc + 1; $argc > 0 and @w > $argc or exit 1;
  print join("\0", @w[0 .. $argc - 1]);
  """
  # none of the user's perl settings: nothing but the script runs, bytes out as they are
  # (and no locale warning on stderr, which would end up in the output)
  @perl_env [{"LC_ALL", "C"}, {"PERL_BADLANG", "0"} | Enum.map(~w(PERL5OPT PERL5LIB PERLLIB PERL5DB PERL_UNICODE PERLIO), &{&1, nil})]

  defp procargs(pid) do
    with {:unix, :darwin} <- :os.type(),
         true <- File.regular?("/usr/bin/perl"),
         {out, 0} <- System.cmd("/usr/bin/perl", ["-e", @procargs, Integer.to_string(pid)], env: @perl_env, stderr_to_stdout: true) do
      String.split(out, <<0>>)
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Whether `child`, directly under `parent` with the same command name, is the harness's own
  process rather than an agent started inside it: Amp runs each plugin as `amp run
  …/amp-plugin-runtime-*/plugin-runtime.ts …` (as node, bun or deno running its package
  when installed with npm; the temporary folder may have spaces, the program's path not: `run`
  must be its first argument, so a prompt that mentions such a path is no runtime), and Claude
  Code respawns itself with the very same arguments. Any other same-named child (`sh -c 'codex exec …'` that exec'd, a `claude
  -p` started by a tool), or one whose arguments ps did not show, is an agent of its own.
  """
  def own_child?({_, comm, _, child_args} = child, {_, comm, _, parent_args}) when child_args != "" do
    child_args == parent_args or plugin_runtime?(child)
  end

  def own_child?(_, _), do: false

  @doc "Whether the process is Amp's plugin runtime (see `own_child?/2`)."
  def plugin_runtime?({_, comm, _, args}) when is_binary(args) do
    HubName.harness_of(comm, args) == "amp" and
      Regex.match?(~r{\A\S+(?: \S*/node_modules/\S+)? run /.*/amp-plugin-runtime-[^/]+/plugin-runtime\.ts(\s|\z)}, args)
  end

  def plugin_runtime?(_), do: false

  @doc """
  The working folder of process PID (another of this user's), or nil: /proc where there is one,
  else lsof (macOS), at most 2 s. For the Amp plugin's client, whose own folder is Amp's plugins
  folder: its session's folder is the one the Amp process above it runs in.
  """
  def cwd(pid) do
    case File.read_link("/proc/#{pid}/cwd") do
      # a folder removed while the process sits in it is no folder
      {:ok, dir} -> dir
      _ -> lsof_cwd(pid)
    end
    # only a folder that is there: not a removed one (/proc's "… (deleted)"), nor one whose
    # name lsof gives in a way `unescaped/1` cannot undo (`^A`, a control character); nor one
    # that is not UTF-8 (Linux), which no JSON can carry
    |> then(&if(is_binary(&1) and String.valid?(&1) and File.dir?(&1), do: HubCli.otp_path(&1)))
  end

  defp lsof_cwd(pid) do
    with bin when is_binary(bin) <- Enum.find(["/usr/sbin/lsof", "/usr/bin/lsof"], &File.regular?/1) do
      # linked: a raise in the task must not take this process down
      task =
        Task.async(HubCli.child(fn ->
          try do
            System.cmd(bin, ["-b", "-w", "-a", "-p", to_string(pid), "-d", "cwd", "-Fn"],
              env: [{"LC_ALL", "C"}],
              stderr_to_stdout: true
            )
          rescue
            _ -> :error
          catch
            :exit, _ -> :error
          end
        end))

      case Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill) do
        {:ok, {out, 0}} ->
          out
          |> String.split("\n", trim: true)
          |> Enum.find_value(fn
            "n" <> dir -> if Path.type(dir) == :absolute, do: unescaped(dir)
            _ -> nil
          end)

        _ ->
          nil
      end
    end
  end

  # lsof writes a name for a terminal: `\xNN` for each byte of a character that its locale does
  # not take for printable, `\t` and the like, and `\\` for a backslash. In a UTF-8 locale that
  # still hits some names (a joiner, an emoji newer than the system), and which locale the caller
  # has is chance: so it runs in the C locale, every byte beyond ASCII escaped, and this undoes it.
  @escaped %{"t" => "\t", "n" => "\n", "r" => "\r", "b" => "\b", "f" => "\f"}
  defp unescaped(name) do
    Regex.replace(~r/\\(?:x([0-9a-f]{2})|(.))/s, name, fn
      _, "", char -> Map.get(@escaped, char, char)
      _, hex, _ -> Base.decode16!(hex, case: :lower)
    end)
  end

  # Prefer the system ps in either location before consulting PATH.
  @doc false
  def ps, do: system_tool("ps") || HubCli.on_absolute_path("ps") || "/bin/ps"

  @doc false
  def kill, do: system_tool("kill") || "/bin/kill"

  defp system_tool(name), do: Enum.find(["/bin/#{name}", "/usr/bin/#{name}"], &File.regular?/1)

  defp walk(table, pid, acc, depth) do
    case table[pid] do
      {ppid, _, _, _} when ppid > 1 and depth < 64 ->
        {_, comm, started, args} = Map.get(table, ppid, {0, "?", "", ""})
        walk(table, ppid, [{ppid, comm, started, args} | acc], depth + 1)

      _ ->
        Enum.reverse(acc)
    end
  end
end

defmodule HubRexName do
  @moduledoc """
  The hub name rex-agents published for this Rex pane, for a client started with neither
  `--as` nor `HUB_NAME` (a session started by hand or by /restart, which rex-agents did not
  start and so could not give HUB_NAME). rex-agents writes names.json in its state directory
  (version 1, mode 600) on every save, `names_path/0`: `blocks[$REX_BLOCK]` holds the pane
  agent's `hub_name` and `pids`.

  The name is taken only when the file is this user's, readable by nobody else, version 1,
  saved within 10 minutes, and when this client runs inside that agent: one of `pids` is an
  ancestor, and only shells and launchers sit between (a nested agent started inside the
  pane, itself a descendant, does not take the pane's name). No Rex or rex-agents call is
  made; without the file nothing changes.
  """

  @max_age 600
  @max_bytes 1_000_000
  # how many times a names file that keeps being replaced while it is read is read in one
  # lookup; past that the lookup is `:pending` (the next poll reads it again)
  @attempts 5

  @doc """
  `{:ok, name, block}`, or `{:no, kind, why}`: `kind` is `:absent` when nothing was published
  for this pane to use (not in Rex, under a terminal multiplexer, no file), `:pending` when the file is good but does not
  list this pane or this client's agent yet (a new agent, before rex-agents' next save) or
  is being replaced on every read, `:refused` otherwise; `why` is one line.
  """
  def lookup(opts \\ []) do
    chain = Keyword.get_lazy(opts, :chain, &HubProcs.chain/0)
    block = System.get_env("REX_BLOCK")

    cond do
      block in [nil, ""] -> {:no, :absent, "not in a Rex pane (REX_BLOCK is not set)"}
      # under tmux, screen or zellij the pane's agent is never an ancestor (the multiplexer's
      # server is the panes' parent), so the answer is known now: no wait for a name that
      # cannot come (`HubName.settle/2` waited `@pane_wait_ms` for it). The process chain
      # alone decides: a variable such as TMUX may be inherited from the shell Rex was started
      # in, where the pane's agent is an ancestor all the same.
      HubName.multiplexed?(chain, %{}) ->
        {:no, :absent, "under a terminal multiplexer, where no Rex pane's name is given"}
      opts[:path] -> look(opts[:path], block, chain, @attempts)
      true -> with {:ok, path} <- names_path(), do: look(path, block, chain, @attempts)
    end
  end

  @doc """
  Every name rex-agents publishes now, with its agent's pids (`%{name => pids}`), from a file
  `lookup/1` would read; `%{}` without one. Sent when the hub chooses a name (`published`): it
  gives a session its earlier pane name back only while no other live agent is listed with it.
  """
  def published do
    with {:ok, path} <- names_path(),
         {:ok, stat} <- stat(path),
         :ok <- private(stat, path),
         {:ok, doc} <- read(path, stat),
         :ok <- version(doc, home(path)),
         :ok <- fresh(doc, home(path)),
         %{"blocks" => %{} = blocks} <- doc do
      for {_, %{"hub_name" => name, "pids" => [_ | _] = pids}} <- blocks, is_binary(name), reduce: %{} do
        names -> Map.update(names, name, pids, &(&1 ++ pids))
      end
    else
      _ -> %{}
    end
  end

  @doc """
  Where rex-agents keeps names.json, found the way rex-agents finds its state directory:
  `$REX_AGENTS_STATE`, else `$XDG_STATE_HOME/rex-agents`, else `~/.local/state/rex-agents`
  (an empty value is unset). `{:ok, path}`; `{:no, :refused, why}` when the variable that
  decides is a relative path: rex-agents and this client would resolve it against different
  folders, so no pane name is taken (nor the next source tried).
  """
  def names_path do
    case {env("REX_AGENTS_STATE"), env("XDG_STATE_HOME")} do
      {nil, nil} -> default_path(env("HOME"))
      {nil, xdg} -> absolute("XDG_STATE_HOME", xdg, Path.join([xdg, "rex-agents", "names.json"]))
      {dir, _} -> absolute("REX_AGENTS_STATE", dir, Path.join(dir, "names.json"))
    end
  end

  defp env(var) do
    case System.get_env(var) do
      v when v in [nil, ""] -> nil
      v -> v
    end
  end

  defp default_path(nil), do: {:no, :absent, "HOME is not set, so there is no ~/.local/state/rex-agents"}
  defp default_path(home), do: {:ok, Path.join(home, ".local/state/rex-agents/names.json")}

  defp absolute(var, value, path) do
    if Path.type(value) == :absolute,
      do: {:ok, path},
      else: refused("#{var} is a relative path (#{inspect(value)}): rex-agents and this client would " <>
                      "look for names.json in different folders; not used")
  end

  # rex-agents saves by renaming a new file over the old one: a file replaced while it was read
  # is read again (every check again, on the new file), not refused. Messages name the file by
  # the path used (`f`).
  defp look(path, block, chain, tries) do
    with {:ok, stat} <- stat(path),
         :ok <- private(stat, path),
         {:ok, doc} <- read(path, stat),
         :ok <- version(doc, home(path)),
         :ok <- fresh(doc, home(path)),
         {:ok, entry} <- entry(doc, block, home(path)),
         {:ok, name} <- name(entry, home(path)),
         :ok <- inside(entry, block, chain, home(path)) do
      {:ok, name, block}
    else
      {:no, :replaced} when tries > 1 ->
        Process.sleep(20)
        look(path, block, chain, tries - 1)

      # still being replaced is not wrong: the pane wait's next poll reads it again
      {:no, :replaced} ->
        {:no, :pending, "#{home(path)} was replaced each time it was read (#{@attempts} times)"}

      {:no, _, _} = no ->
        no
    end
  end

  defp stat(path) do
    case File.lstat(path) do
      {:ok, stat} -> {:ok, stat}
      {:error, :enoent} -> {:no, :absent, "rex-agents has published no names (no #{home(path)})"}
      {:error, why} -> refused("#{home(path)} cannot be read (#{:file.format_error(why)})")
    end
  end

  defp private(%File.Stat{type: type, uid: uid, mode: mode}, path) do
    cond do
      type != :regular -> refused("#{home(path)} is not a plain file; not used")
      HubCli.my_uid() == nil -> refused("this user's id could not be read (id -u); not used")
      uid != HubCli.my_uid() -> refused("#{home(path)} is owned by another user; not used")
      Bitwise.band(mode, 0o077) != 0 ->
        refused("#{home(path)} is readable or writable by group or others; not used")
      true -> :ok
    end
  end

  # Read, then looked at again: the checks above are about the file that was read. One
  # swapped in between (rex-agents' next save, or anyone who can write the directory) is
  # `:replaced`, read again by `look/4`; a file that stays put and is no names file is refused.
  defp read(path, %File.Stat{} = before) do
    with true <- before.size <= @max_bytes,
         {:ok, text} <- File.read(path),
         {:ok, after_} <- File.lstat(path) do
      if same?(before, after_), do: decode(text, path), else: {:no, :replaced}
    else
      _ -> refused("#{home(path)} is not a names file rex-agents wrote, or cannot be read; not used")
    end
  end

  defp same?(a, b), do: {a.inode, a.size, a.mtime} == {b.inode, b.size, b.mtime}

  defp decode(text, path) do
    case JSON.decode(text) do
      {:ok, %{} = doc} -> {:ok, doc}
      _ -> refused("#{home(path)} is not a names file rex-agents wrote; not used")
    end
  end

  defp version(%{"version" => 1}, _f), do: :ok
  defp version(doc, f), do: refused("#{f} is version #{inspect(doc["version"])}; this client reads version 1")

  defp fresh(%{"saved_at" => at}, f) when is_integer(at) do
    age = System.os_time(:second) - at

    cond do
      age > @max_age ->
        refused("#{f} was saved #{div(age, 60)} min ago (rex-agents saves every 2 min: is it running?); not used")

      # a file from the future would never grow old: a minute of clock leeway, no more
      age < -60 ->
        refused("#{f} says it was saved #{div(-age, 60)} min from now; not used")

      true ->
        :ok
    end
  end

  defp fresh(_, f), do: refused("#{f} has no saved_at; not used")

  defp entry(%{"blocks" => %{} = blocks}, block, f) do
    case blocks[block] do
      %{} = entry -> {:ok, entry}
      _ -> {:no, :pending, "#{f} lists no agent for this pane (#{block}) yet"}
    end
  end

  defp entry(_, _, f), do: refused("#{f} has no blocks; not used")

  defp name(%{"hub_name" => name}, f) when is_binary(name) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, name),
      do: {:ok, name},
      else: refused("#{f} names this pane #{inspect(name)}, not a valid hub name")
  end

  defp name(_, f), do: refused("#{f} has no hub_name for this pane")

  # Inside the agent: one of `pids` is an ancestor and only shells and launchers sit between,
  # or one process directly under it with the agent's own command name (Amp runs its plugins
  # as `amp` children of the listed `amp`). A program started through a shell inside the
  # agent (a nested agent) is not inside.
  defp inside(%{"pids" => pids}, block, {:ok, chain}, _f) when is_list(pids) do
    {before, found} = Enum.split_while(chain, fn {pid, _, _, _} -> pid not in pids end)
    under = List.last(before)

    case {found, Enum.reject(before, fn {_, comm, _, _} -> HubProcs.launcher?(comm) end)} do
      {[], _} ->
        {:no, :pending,
         "the agent of #{block} that runs this client is not listed yet (pids #{Enum.join(pids, ", ")})"}

      {_, []} ->
        :ok

      # the harness's own process directly under the listed one (Amp's plugin runtime, a
      # Claude Code respawn): the agent itself
      {[agent | _], [child]} when child == under ->
        if HubProcs.own_child?(child, agent), do: :ok, else: nested(child, block)

      {_, [child | _]} ->
        nested(child, block)
    end
  end

  defp inside(%{"pids" => pids}, _block, :error, _f) when is_list(pids),
    do: refused("this client's parent processes could not be listed (ps)")

  defp inside(_, _, _, f), do: refused("#{f} has no pids for this pane")

  defp nested({pid, comm, _, _}, block),
    do: refused("#{comm} (pid #{pid}) runs between this client and the agent of #{block}: " <>
                  "a program started inside an agent does not take the pane's name")

  defp refused(why), do: {:no, :refused, why}
  # ~ for $HOME, only as a whole leading part of the path (HOME=/Users/al leaves /Users/alice)
  defp home(path) do
    h = String.trim_trailing(env("HOME") || "", "/")

    case h != "" && String.split_at(path, String.length(h)) do
      {^h, rest} when rest == "" or binary_part(rest, 0, 1) == "/" -> "~" <> rest
      _ -> path
    end
  end
end
