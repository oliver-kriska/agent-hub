defmodule Hub.Setup.CodexConfig do
  @moduledoc """
  The hub's MCP entry in Codex's `config.toml` (`hub.setup --codex`): one table,

      [mcp_servers.hub]
      command = "<client>"
      args = ["mcp", "--harness", "codex"]
      env_vars = ["HUB_NAME", "HUB_SOCKET", "HUB_HOME", "XDG_DATA_HOME", "REX_BLOCK", "CODEX_HOME"]
      tool_timeout_sec = 630

  It is the table `codex mcp add hub -- <client> mcp --harness codex` writes, plus two keys
  that command cannot write:

  - `env_vars`: Codex hands an MCP server only a few variables, and these are the ones the
    client reads (its name, the hub's socket and data folder, the Rex pane, and the CODEX_HOME that
    `codex queue` must use);
  - `tool_timeout_sec`: a number of seconds. Without it Codex ends a tool call after 300 s
    (its source since 0.141.0; 120 s from 0.105, 60 s before, which its configuration
    reference still says), and an `ask`, `inbox` or `status` may wait up to 600 s
    (`wait_seconds`); 630 leaves the hub's answer time to arrive. Any whole number there is
    the user's choice and counts as the same table; a table of an earlier setup, with the
    first three keys only, gets the line added after its last key.

  The file is the user's, and there is no TOML library here, so it is never rewritten or
  reformatted. A small reader below finds the file's statements (table headers and keys, with
  strings, arrays and inline tables skipped over whole) and where each starts and ends.

  - No `mcp_servers.hub` anywhere: the table is appended after one blank line, and every
    other byte stays.
  - That table, holding exactly these keys with these values: nothing to do. On macOS
    the same table without `XDG_DATA_HOME` also counts: the client ignores it there.
  - Codex's own records about the server count with it: answering "Always allow" for one of
    the hub's tools makes Codex write

        [mcp_servers.hub.tools.<tool>]
        approval_mode = "approve"

    A sub-table `[mcp_servers.hub.tools.<tool>]` whose one key is `approval_mode` with a
    one-line string is such a record, wherever it is in the file.
  - An older table of the hub's: this install's `command`, a whole number or nothing as
    `tool_timeout_sec`, and otherwise exactly the keys and values of an earlier build's table
    (`@earlier`). It is replaced by this build's, from its header to its last key (its
    comments go with it, and the line saying what changed says so), keeping a whole number of
    the user's as `tool_timeout_sec`; Codex's tool approvals for it stay where they are. Only
    what a build wrote counts: a value the user edited, a key the user added, or another
    install's `command` makes it someone else's table, as below.
  - Anything else that defines `mcp_servers.hub` (other values, other keys, another
    sub-table, a tool's table with any other key, dotted keys, an inline table, an inline
    `mcp_servers`): refused, and nothing is written.
  - A file the reader cannot follow is refused the same way.

  Removal takes out the table only when it is the hub's: its `command` is a client named
  `hub` (any path, as `Hub.Setup.Hooks.ours?/2` counts a hook), `args` holds `mcp`, and it has
  no key besides `command`, `args`, `env_vars` and `tool_timeout_sec` (a key added by hand, such as an `env` with a
  token in it, is the user's: the table is left). It goes from its header to its last key,
  with the blank line before it, and so do Codex's tool approvals for it, wherever they are:

  - left behind, they would still define `mcp_servers.hub`: a server with no command, on
    which Codex 0.171 does not start ("invalid transport in `mcp_servers.hub`"), and which
    this command then counts as someone else's;
  - they are a standing "approve" for the tools of whatever is later named hub.

  So a new `--codex` starts clean, and Codex asks about the tools again. A comment between a
  removed block's header and its last key goes with it; one after its last key stays. When the table is
  not the hub's, nothing is removed, approvals included. After an install and a removal, a
  file that ended in a newline is as it was, byte for byte, apart from what Codex itself
  wrote in between (its trust records and notices, which stay).

  What is there is printed rebuilt from what was read, never as its source lines: a key's
  value only when it is the value this command writes (for `approval_mode`: one of Codex's
  own four), `key = …` otherwise, and no comments.
  An MCP table can hold tokens, in `args` and `command` too.
  """

  @env_vars ~w(HUB_NAME HUB_SOCKET HUB_HOME XDG_DATA_HOME REX_BLOCK CODEX_HOME)
  @args ["mcp", "--harness", "codex"]
  # Each earlier build's table but its command and timeout, oldest first, as key => value
  # (%{"args" => [...], "env_vars" => [...]}: exactly the keys that build wrote): a table that
  # is one of them is an older table of the hub's, which `add/3` replaces. Before changing
  # what `table/2` writes (a value, a key added or dropped), add the old one here; a test pins
  # the table. Its command must still be a client named hub run as `mcp` (`ours?/1`).
  # (The old install's table is the ledger import's to remove, not this module's to know.)
  @earlier [
    %{
      "args" => ["mcp", "--harness", "codex"],
      "env_vars" => ~w(HUB_NAME HUB_SOCKET HUB_HOME REX_BLOCK CODEX_HOME)
    }
  ]
  @path ["mcp_servers", "hub"]
  # the keys of the table this command writes; another key's value is never printed
  @keys ~w(command args env_vars tool_timeout_sec)
  # seconds: the hub's longest wait (600) and time for its answer to arrive
  @tool_timeout_sec 630
  # the values Codex 0.171 has for a tool's approval_mode (`AppToolApproval`)
  @modes ~w(auto prompt writes approve)

  def env_vars, do: @env_vars
  @doc "The args the table gives the client."
  def args, do: @args
  @doc "Earlier builds' tables, but their command and timeout (see the moduledoc)."
  def earlier, do: @earlier

  @doc "The line that gives the hub's tools the time of the hub's longest wait."
  def timeout_line, do: "tool_timeout_sec = #{@tool_timeout_sec}\n"

  @doc "The table this command writes for `client` (`timeout`: a whole number of the user's)."
  def table(client, timeout \\ @tool_timeout_sec) do
    """
    [mcp_servers.hub]
    command = #{string(client)}
    args = #{array(@args)}
    env_vars = #{array(@env_vars)}
    tool_timeout_sec = #{timeout}
    """
  end

  @doc """
  What `text` (nil: no file) holds:
  `{:ok, :absent | :same | :no_timeout | {:older, what} | {:other, found}}` or `{:error, why}`;
  `:no_timeout` is the table of an earlier setup (no `tool_timeout_sec`), `{:older, what}` an
  older table of the hub's (`what`: one line naming what `add/2` changes), `found` the text
  of every statement that defines `mcp_servers.hub`. `earlier`: `earlier/0` (tests).
  """
  def status(text, client, earlier \\ @earlier)
  def status(nil, _client, _earlier), do: {:ok, :absent}

  def status(text, client, earlier) do
    with {:ok, stmts} <- scan(text) do
      case find(stmts) do
        :absent ->
          {:ok, :absent}

        {:table, block, approvals} ->
          values = values(block)

          source = slice(text, block.from, block.to)

          case {compare(values, client), older(values, client, earlier, source)} do
            {:other, nil} -> {:ok, {:other, shown_all([block | approvals], expected(client))}}
            {:other, what} -> {:ok, {:older, what}}
            {same_or_old, _} -> {:ok, same_or_old}
          end

        {:other, list} ->
          {:ok, {:other, shown_all(list, expected(client))}}
      end
    end
  end

  @doc "How many tool approvals Codex holds for the hub's table in `text` (0: none, or no table)."
  def approvals(text) do
    case scan(text || "") do
      {:ok, stmts} ->
        case find(stmts) do
          {:table, _block, approvals} -> length(approvals)
          _ -> 0
        end

      {:error, _} ->
        0
    end
  end

  @doc """
  The tool approvals Codex holds for the hub's table in `text` (nil: no file), by tool:
  `{:ok, %{tool => approval_mode}}` (empty: none, or no table of the hub's) or `{:error, why}`.
  """
  def approval_modes(text) do
    with {:ok, stmts} <- scan(text || "") do
      case find(stmts) do
        {:table, _block, approvals} ->
          {:ok, modes(approvals)}

        {:other, list} ->
          case foreign_tool(list) do
            nil -> {:ok, modes(Enum.filter(list, &Map.get(&1, :approval)))}
            why -> {:error, why}
          end

        :absent ->
          {:ok, %{}}
      end
    end
  end

  defp modes(approvals) do
    for block <- approvals,
        tool = approval_tool(block),
        mode = approval_mode(block),
        into: %{},
        do: {tool, mode}
  end

  defp approval_tool(%{header: %{path: [_, _, _, tool]}}), do: tool
  defp approval_tool(_block), do: nil
  defp approval_mode(%{keys: [%{value: {:str, mode}}]}), do: mode
  defp approval_mode(_block), do: nil

  # a `[mcp_servers.hub.tools.<tool>]` that is not Codex's record of an approval (another key
  # beside `approval_mode`, or the table twice): setup neither reads nor edits it
  defp foreign_tool(list) do
    Enum.find_value(list, fn
      %{header: %{path: ["mcp_servers", "hub", "tools", tool]}} = block ->
        if not Map.get(block, :approval, false),
          do:
            "its [#{name(["mcp_servers", "hub", "tools", tool])}] is not one approval_mode " <>
              "setup can read (another key, or the table twice); left alone, nothing written"

      _ ->
        nil
    end)
  end

  @doc """
  `text` with `[mcp_servers.hub.tools.<tool>] approval_mode = "approve"` for each of `tools`
  that has no table of its own there yet (a table with another mode is the person's, and
  stays), each after a blank line, right after the hub's table: what Codex writes when a
  person answers "Always allow". `{:ok, new_text, added_tools}`, or `{:error, why}` (no table
  of the hub's there, a file the reader cannot follow). Every other byte stays.
  """
  def add_approvals(text, tools) do
    with {:ok, stmts} <- scan(text || "") do
      case find(stmts) do
        {:table, block, approvals} ->
          have = modes(approvals)
          missing = tools |> Enum.uniq() |> Enum.reject(&Map.has_key?(have, &1))

          if missing == [] do
            {:ok, text, []}
          else
            # in the file's own line ending (`insert_line/3`)
            tables = Enum.map_join(missing, "", &("\n" <> approval_table(&1)))
            new = insert_line(text, block.to, tables)
            want = Map.merge(have, Map.new(missing, &{&1, "approve"}))
            checked(new, block, want, missing)
          end

        {:other, list} ->
          {:error,
           foreign_tool(list) ||
             "its [mcp_servers.hub] is not this command's; nothing written"}

        :absent ->
          {:error, "it holds no [mcp_servers.hub] of this command's; nothing written"}
      end
    end
  end

  @doc """
  `text` without the approval of each of `tools` whose `approval_mode` is "approve" (with the
  blank line before it); one with another mode is the person's and stays:
  `{:ok, new_text, removed_tools}` or `{:error, why}`.
  """
  def remove_approvals(nil, _tools), do: {:ok, nil, []}

  def remove_approvals(text, tools) do
    with {:ok, stmts} <- scan(text) do
      case find(stmts) do
        {:table, block, approvals} ->
          gone =
            approvals
            |> Enum.filter(&(approval_tool(&1) in tools and approval_mode(&1) == "approve"))
            |> Enum.sort_by(& &1.from)

          if gone == [] do
            {:ok, text, []}
          else
            new = cut(text, Enum.map(gone, &{blank_before(text, &1.from), &1.to}))
            removed = Enum.map(gone, &approval_tool/1)
            checked(new, block, Map.drop(modes(approvals), removed), removed)
          end

        {:other, list} ->
          case foreign_tool(list) do
            nil -> {:ok, text, []}
            why -> {:error, why}
          end

        :absent ->
          {:ok, text, []}
      end
    end
  end

  @doc "One tool's approval table, as Codex writes it."
  def approval_table(tool),
    do: "[#{name(["mcp_servers", "hub", "tools", tool])}]\napproval_mode = \"approve\"\n"

  # the edit made exactly that: the hub's table as it was, these approvals and no other change
  defp checked(new, block, want, changed) do
    with {:ok, after_stmts} <- scan(new),
         {:table, after_block, approvals} <- find(after_stmts),
         true <- values(after_block) == values(block),
         true <- modes(approvals) == want do
      {:ok, new, changed}
    else
      _ -> {:error, "the edit did not come out as intended; nothing written"}
    end
  end

  # :same, :no_timeout (the first three keys only) or :other
  defp compare(values, client) do
    timeout = Map.fetch(values, "tool_timeout_sec")
    base = Map.delete(expected(client), "tool_timeout_sec")
    found = Map.delete(values, "tool_timeout_sec")

    # No setup change or doctor warning for a macOS installation on upgrade.
    mac_default? =
      :os.type() == {:unix, :darwin} and
        found == Map.put(base, "env_vars", {:arr, @env_vars -- ["XDG_DATA_HOME"]})

    cond do
      found != base and not mac_default? -> :other
      match?({:ok, {:int, _}}, timeout) -> :same
      timeout == :error -> :no_timeout
      true -> :other
    end
  end

  # An older table of the hub's (the moduledoc): what replacing it changes, in one line; else nil.
  # `source` is the table's own text, for its comments. The old values named are an earlier
  # build's own, never the user's.
  defp older(values, client, earlier, source) do
    timeout = values["tool_timeout_sec"]
    rest = Map.drop(values, ["command", "tool_timeout_sec"])
    was = Enum.find(earlier, &(rest == read_form(&1)))

    if was != nil and ours?(values) and values["command"] == {:str, client} and
         (timeout == nil or match?({:int, _}, timeout)) do
      now = Map.drop(expected(client), ["command", "tool_timeout_sec"])

      keys =
        (Map.keys(now) ++ Map.keys(rest))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(&change(&1, was[&1]))

      (keys ++
         [
           if(timeout == nil, do: "tool_timeout_sec = #{@tool_timeout_sec} is added"),
           # comments in the table go with it (a # in this install's command counts too)
           if(String.contains?(source, "#"), do: "the comments in the table go with it")
         ])
      |> Enum.reject(&is_nil/1)
      |> Enum.join("; ")
    end
  end

  # an earlier build's table as the reader gives it
  defp read_form(table) do
    Map.new(table, fn
      {k, v} when is_list(v) -> {k, {:arr, v}}
      {k, v} when is_binary(v) -> {k, {:str, v}}
      {k, v} when is_integer(v) -> {k, {:int, v}}
    end)
  end

  # one key's change, from an earlier build's value (nil: that build wrote no such key)
  defp change("env_vars", env) when is_list(env) do
    case {@env_vars -- env, env -- @env_vars} do
      _ when env == @env_vars -> nil
      {[], []} -> "env_vars in this build's order"
      {new, []} -> "env_vars gains #{Enum.join(new, ", ")}"
      {[], gone} -> "env_vars loses #{Enum.join(gone, ", ")}"
      {new, gone} -> "env_vars gains #{Enum.join(new, ", ")} and loses #{Enum.join(gone, ", ")}"
    end
  end

  defp change(key, old) do
    new = this_build(key)

    cond do
      old == new -> nil
      new == nil -> "#{key} is dropped"
      old == nil -> "#{key} = #{shown_value(new)} is added"
      true -> "#{key} #{shown_value(old)} becomes #{shown_value(new)}"
    end
  end

  defp this_build("args"), do: @args
  defp this_build("env_vars"), do: @env_vars
  defp this_build(_key), do: nil

  defp shown_value(v) when is_list(v), do: array(v)
  defp shown_value(v) when is_binary(v), do: string(v)
  defp shown_value(v), do: to_string(v)

  @doc """
  `text` with the table: `{:ok, new_text, added}`, `added` true (the table appended), false
  (nothing to do), `:timeout` (`timeout_line/0` added to an earlier setup's table) or
  `{:updated, what}` (an older table of the hub's replaced, `status/3`); or `{:error, why}`
  when something else defines it (what is there, and what this would write).
  """
  def add(text, client, earlier \\ @earlier) do
    case status(text, client, earlier) do
      {:ok, :same} ->
        {:ok, text, false}

      {:ok, :no_timeout} ->
        {:ok, stmts} = scan(text)
        {:table, block, _approvals} = find(stmts)
        new = insert_line(text, block.to, timeout_line())

        if status(new, client) == {:ok, :same},
          do: {:ok, new, :timeout},
          else: {:error, "the edit did not come out as intended; nothing written"}

      {:ok, {:older, what}} ->
        {:ok, stmts} = scan(text)
        {:table, block, approvals} = find(stmts)

        timeout =
          with {:int, n} <- values(block)["tool_timeout_sec"],
               do: n,
               else: (_ -> @tool_timeout_sec)

        new = replaced(text, block, table(client, timeout))
        before = binary_part(text, 0, block.from)
        rest = slice(text, block.to, byte_size(text))

        # this build's table with the timeout kept, the same approvals, the bytes around it as
        # they were
        with {:ok, after_stmts} <- scan(new),
             {:table, after_block, after_approvals} <- find(after_stmts),
             true <-
               values(after_block) ==
                 Map.put(expected(client), "tool_timeout_sec", {:int, timeout}),
             {:ok, :same} <- status(new, client, earlier),
             true <- modes(after_approvals) == modes(approvals),
             true <- binary_part(new, 0, block.from) == before,
             true <- String.ends_with?(new, rest) do
          {:ok, new, {:updated, what}}
        else
          _ -> {:error, "the edit did not come out as intended; nothing written"}
        end

      {:ok, :absent} ->
        new = appended(text, table(client))

        if status(new, client) == {:ok, :same},
          do: {:ok, new, true},
          else: {:error, "the edit did not come out as intended; nothing written"}

      {:ok, {:other, found}} ->
        {:error,
         "it defines mcp_servers.hub already, not as this command would:\n" <>
           indent(found) <>
           "\n  this command would write:\n" <>
           indent(table(client)) <>
           "\n  Change it by hand, or take it out (#{remove_hint(text)}) and run this again" <>
           approvals_hint(found)}

      {:error, _} = error ->
        error
    end
  end

  defp remove_hint(text) do
    case remove(text) do
      {:ok, _, removed} when is_binary(removed) -> "--remove-codex does that"
      {:left, "only Codex's tool approvals" <> _} -> "--remove-codex does not: there is no table"
      _ -> "--remove-codex does not: it is not a table this command writes"
    end
  end

  # what Codex approved was approved for that server: rewritten by hand into the hub's, its
  # approvals would carry over
  defp approvals_hint(found) do
    if found =~ ~r/^\[mcp_servers\.hub\.tools\./m,
      do:
        "\n  Its tool approvals ([mcp_servers.hub.tools.…]) were given to that server: take them out with it.",
      else: ""
  end

  # `line` at `at` (the end of a statement), in the file's own line ending; the statement
  # gets one when the file ended without it
  defp insert_line(text, at, line) do
    nl = if String.contains?(text, "\r\n"), do: "\r\n", else: "\n"
    before = binary_part(text, 0, at)
    before = if String.ends_with?(before, "\n"), do: before, else: before <> nl
    before <> String.replace(line, "\n", nl) <> slice(text, at, byte_size(text))
  end

  # the block's bytes (header to last key) replaced by `table`, in the file's own line ending;
  # a file that ended without a newline still does
  defp replaced(text, block, table) do
    # the table's own line ending (a file may mix them)
    nl = if String.contains?(slice(text, block.from, block.to), "\r\n"), do: "\r\n", else: "\n"
    table = String.replace(table, "\n", nl)
    rest = slice(text, block.to, byte_size(text))

    table =
      if rest == "" and not String.ends_with?(text, "\n"),
        do: String.trim_trailing(table, nl),
        else: table

    binary_part(text, 0, block.from) <> table <> rest
  end

  defp appended(nil, table), do: table
  defp appended("", table), do: table

  # in the file's own line ending
  defp appended(text, table) do
    nl = if String.contains?(text, "\r\n"), do: "\r\n", else: "\n"
    text = if String.ends_with?(text, "\n"), do: text, else: text <> nl
    text <> nl <> String.replace(table, "\n", nl)
  end

  @doc """
  `text` without the hub's table: `{:ok, new_text, removed_text | nil}`, `{:left, why}` when
  what defines `mcp_servers.hub` there is not the hub's table (it is left), or `{:error, why}`.
  """
  def remove(nil), do: {:ok, nil, nil}

  def remove(text) do
    with {:ok, stmts} <- scan(text) do
      case find(stmts) do
        :absent ->
          {:ok, text, nil}

        {:other, list} ->
          if Enum.all?(list, &Map.get(&1, :approval)),
            do: {:left, orphans()},
            else: {:left, "mcp_servers.hub there is not a table this command writes; left alone"}

        {:table, block, approvals} ->
          values = values(block)
          extra = Map.keys(values) -- @keys

          if ours?(values) and extra == [] do
            blocks = Enum.sort_by([block | approvals], & &1.from)
            new = cut(text, Enum.map(blocks, &{blank_before(text, &1.from), &1.to}))

            # the whole of mcp_servers.hub must be gone, or nothing is written
            with {:ok, after_stmts} <- scan(new),
                 :absent <- find(after_stmts) do
              # `ours?` holds, so the command is a string
              {:ok, new, shown_all(blocks, expected(elem(values["command"], 1)))}
            else
              _ -> {:error, "the edit did not come out as intended; nothing written"}
            end
          else
            {:left, left(values, extra)}
          end
      end
    end
  end

  # `text` without the byte ranges (in order, not overlapping)
  defp cut(text, ranges) do
    {parts, at} =
      Enum.reduce(ranges, {[], 0}, fn {from, to}, {parts, at} ->
        {[slice(text, at, from) | parts], to}
      end)

    IO.iodata_to_binary(Enum.reverse([slice(text, at, byte_size(text)) | parts]))
  end

  # a key's name as TOML has it (quoted, escaped), so no byte of it reaches the terminal raw
  defp left(values, extra) do
    if extra != [] and ours?(values),
      do:
        "[mcp_servers.hub] there has keys this command does not write " <>
          "(#{Enum.map_join(extra, ", ", &name([&1]))}); left alone: take it out by hand",
      else: not_ours()
  end

  defp orphans,
    do:
      "only Codex's tool approvals for mcp_servers.hub are there, without the table (Codex " <>
        "does not start on that: \"invalid transport\"); left alone: take them out by hand"

  defp not_ours,
    do:
      "[mcp_servers.hub] there does not run a hub client (`command` named hub, `mcp` " <>
        "in `args`); left alone"

  # The hub's: its command is a client named `hub`, run as an MCP server.
  defp ours?(%{"command" => {:str, command}, "args" => {:arr, args}}),
    do: command =~ ~r{(\A|/)hub\z} and "mcp" in args

  defp ours?(_), do: false

  defp expected(client),
    do: %{
      "command" => {:str, client},
      "args" => {:arr, @args},
      "env_vars" => {:arr, @env_vars},
      "tool_timeout_sec" => {:int, @tool_timeout_sec}
    }

  defp values(block), do: Map.new(block.keys, fn k -> {k.key, k.value} end)

  # The start of a blank line right before `at`, else `at`.
  defp blank_before(text, at) do
    before = binary_part(text, 0, at)

    case Regex.run(~r/\n([ \t]*\r?\n)\z/, before, return: :index) do
      [_, {start, _}] -> start
      nil -> if Regex.match?(~r/\A[ \t]*\r?\n\z/, before), do: 0, else: at
    end
  end

  # -- finding the table --------------------------------------------------------------------

  # :absent, {:table, block, [approval]} or {:other, [statement or block]}; a block is
  # %{from, to, header, keys}, its `to` the end of its last key (or of its header), and an
  # approval is a block marked `approval: true`.
  #
  # `ours` is the hub's table (nil until its header), `tools` the `[mcp_servers.hub.tools.<tool>]`
  # blocks, last first, and `in` says where a key goes: :ours, :tool (the head of `tools`) or nil.
  defp find(stmts) do
    acc = %{ours: nil, tools: [], others: [], current: [], in: nil}

    %{ours: ours, tools: tools, others: others} =
      Enum.reduce(stmts, acc, fn stmt, acc ->
        case stmt do
          %{kind: :table, path: @path} when acc.ours == nil ->
            %{acc | ours: block(stmt), current: @path, in: :ours}

          %{kind: :table, path: ["mcp_servers", "hub", "tools", _tool] = path} ->
            %{acc | tools: [block(stmt) | acc.tools], current: path, in: :tool}

          %{kind: kind, path: path} when kind in [:table, :array] ->
            hub? = hub?(path) or (path == ["mcp_servers"] and kind == :array)

            %{
              acc
              | others: if(hub?, do: [stmt | acc.others], else: acc.others),
                current: path,
                in: nil
            }

          # `tools.<tool>…` or `tools = {…}` in the hub's table: tool settings setup cannot
          # edit beside tables of its own
          %{kind: :key, path: ["tools" | _]} when acc.in == :ours ->
            %{acc | others: [%{stmt | path: @path ++ stmt.path} | acc.others]}

          %{kind: :key} when acc.in == :ours ->
            %{acc | ours: with_key(acc.ours, stmt)}

          %{kind: :key} when acc.in == :tool ->
            [open | rest] = acc.tools
            %{acc | tools: [with_key(open, stmt) | rest]}

          # kept with its full path, so that it is shown as such without its table
          %{kind: :key, path: path} ->
            full = acc.current ++ path

            if hub?(full) or full == ["mcp_servers"],
              do: %{acc | others: [%{stmt | path: full} | acc.others]},
              else: acc
        end
      end)

    {approvals, foreign} = Enum.split_with(tools, &approval?(&1, tools))
    # in any order: what uses them sorts them by place
    approvals = Enum.map(approvals, &Map.put(&1, :approval, true))

    # approvals without the hub's table are no table of ours: someone else's, and named
    case {ours, approvals, foreign ++ others} do
      {nil, [], []} ->
        :absent

      {%{} = block, approvals, []} ->
        {:table, block, approvals}

      {ours, approvals, rest} ->
        {:other, Enum.sort_by(List.wrap(ours) ++ approvals ++ rest, & &1.from)}
    end
  end

  defp block(header), do: %{from: header.from, to: header.to, header: header, keys: []}
  defp with_key(block, key), do: %{block | to: key.to, keys: block.keys ++ [key]}

  # Codex's record of a tool's approval: one key, `approval_mode`, a one-line string; and the
  # one table for that tool (two would be no TOML Codex reads)
  defp approval?(%{header: header, keys: keys}, tools) do
    match?([%{path: ["approval_mode"], value: {:str, _}}], keys) and
      Enum.count(tools, &(&1.header.path == header.path)) == 1
  end

  defp hub?(path), do: List.starts_with?(path, @path)

  # -- writing values -----------------------------------------------------------------------

  # JSON's string escapes are TOML's, but for DEL, which TOML does not allow bare
  defp string(s), do: s |> Jason.encode!() |> String.replace("\x7F", "\\u007F")
  defp array(list), do: "[" <> Enum.map_join(list, ", ", &string/1) <> "]"

  defp indent(text),
    do:
      text |> String.trim_trailing() |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))

  defp slice(text, from, to), do: binary_part(text, from, to - from)

  # A table or statement rebuilt from what was read (no source text, so no comment): a key's
  # value only when it is the one this command writes there (`want`), `name = …` otherwise.
  defp shown_all(list, want), do: Enum.map_join(list, "", &shown(&1, want))

  # a tool's table: only `approval_mode` has a value to show, when it is one of Codex's
  defp shown(%{header: %{path: ["mcp_servers", "hub", "tools", _]} = header, keys: keys}, _want),
    do: shown(header, %{}) <> Enum.map_join(keys, "", &shown(&1, mode(&1)))

  defp shown(%{header: header, keys: keys}, want),
    do: shown(header, want) <> Enum.map_join(keys, "", &shown(&1, want))

  defp shown(%{kind: :table, path: path}, _want), do: "[#{name(path)}]\n"
  defp shown(%{kind: :array, path: path}, _want), do: "[[#{name(path)}]]\n"

  defp shown(%{kind: :key, path: path, value: value}, want) do
    case {value, Map.fetch(want, List.last(path))} do
      {{:str, s}, {:ok, {:str, s}}} -> "#{name(path)} = #{string(s)}\n"
      {{:arr, a}, {:ok, {:arr, a}}} -> "#{name(path)} = #{array(a)}\n"
      {{:int, n}, {:ok, {:int, n}}} -> "#{name(path)} = #{n}\n"
      _ -> "#{name(path)} = …\n"
    end
  end

  defp mode(%{path: ["approval_mode"], value: {:str, s}}) when s in @modes,
    do: %{"approval_mode" => {:str, s}}

  defp mode(_key), do: %{}

  defp name(path),
    do: Enum.map_join(path, ".", &if(&1 =~ ~r/\A[A-Za-z0-9_-]+\z/, do: &1, else: string(&1)))

  # -- a TOML reader that keeps byte offsets ------------------------------------------------
  #
  # Statements, in order: %{kind: :table | :array | :key, path, from, to, value}; `from` is
  # the start of the line, `to` the offset after its line end (comment and newline included).
  # A key's `value` is {:str, s} for a one-line string, {:arr, [s]} for an array of those,
  # {:int, n} for a whole number in plain decimal digits, {:bool, b} for `true` or `false`, else :other. It follows what TOML allows where the shape of the file depends on it
  # (strings of every kind, arrays and inline tables over several lines, comments) and is
  # lenient elsewhere: a value it cannot read, it refuses.

  @doc false
  def scan(text) do
    {:ok, statements(text, 0, [])}
  catch
    {:toml, at, what} ->
      {:error, "it could not be read as TOML here (#{what} at byte #{at}); nothing written"}
  end

  defp statements(t, i, acc) do
    j = ws(t, i)

    cond do
      j >= byte_size(t) ->
        Enum.reverse(acc)

      at?(t, j, "\n") or at?(t, j, "\r\n") ->
        statements(t, line_end(t, j), acc)

      at?(t, j, "#") ->
        statements(t, line_end(t, j), acc)

      at?(t, j, "[[") ->
        {path, k} = key(t, ws(t, j + 2))
        k = expect(t, ws(t, k), "]]")
        to = rest_of_line(t, k)
        statements(t, to, [%{kind: :array, path: path, from: i, to: to} | acc])

      at?(t, j, "[") ->
        {path, k} = key(t, ws(t, j + 1))
        k = expect(t, ws(t, k), "]")
        to = rest_of_line(t, k)
        statements(t, to, [%{kind: :table, path: path, from: i, to: to} | acc])

      true ->
        {path, k} = key(t, j)
        k = expect(t, ws(t, k), "=")
        {value, k} = value(t, ws(t, k))
        to = rest_of_line(t, k)

        statements(t, to, [
          %{kind: :key, path: path, key: Enum.join(path, "."), value: value, from: i, to: to}
          | acc
        ])
    end
  end

  defp at?(t, i, s), do: i + byte_size(s) <= byte_size(t) and binary_part(t, i, byte_size(s)) == s

  defp char(t, i), do: if(i < byte_size(t), do: binary_part(t, i, 1), else: :eof)

  defp ws(t, i), do: if(char(t, i) in [" ", "\t"], do: ws(t, i + 1), else: i)

  # spaces, tabs, newlines and comments (inside arrays and inline tables)
  defp ws_nl(t, i) do
    case char(t, i) do
      c when c in [" ", "\t", "\n", "\r"] -> ws_nl(t, i + 1)
      "#" -> ws_nl(t, line_end(t, i))
      _ -> i
    end
  end

  # the offset after the newline that ends the line holding `i` (or the end of the text)
  defp line_end(t, i) do
    case :binary.match(t, "\n", scope: {i, byte_size(t) - i}) do
      {at, 1} -> at + 1
      :nomatch -> byte_size(t)
    end
  end

  defp rest_of_line(t, i) do
    j = ws(t, i)

    cond do
      j >= byte_size(t) -> j
      at?(t, j, "\n") -> j + 1
      at?(t, j, "\r\n") -> j + 2
      at?(t, j, "#") -> line_end(t, j)
      true -> throw({:toml, j, "more after a statement"})
    end
  end

  defp expect(t, i, s),
    do: if(at?(t, i, s), do: i + byte_size(s), else: throw({:toml, i, "no #{s}"}))

  # a dotted key: [part], the offset after it
  defp key(t, i) do
    {part, j} =
      case char(t, i) do
        "\"" -> basic(t, i + 1, [])
        "'" -> literal(t, i + 1)
        _ -> bare(t, i, i)
      end

    k = ws(t, j)

    if char(t, k) == "." do
      {rest, k} = key(t, ws(t, k + 1))
      {[part | rest], k}
    else
      {[part], j}
    end
  end

  defp bare(t, s, i) do
    c = char(t, i)

    if is_binary(c) and c =~ ~r/[A-Za-z0-9_-]/ do
      bare(t, s, i + 1)
    else
      if i == s, do: throw({:toml, i, "no key"}), else: {binary_part(t, s, i - s), i}
    end
  end

  # a basic string from after its opening quote: {value, offset after the closing quote}
  defp basic(t, i, acc) do
    case char(t, i) do
      "\"" ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), i + 1}

      "\\" ->
        {s, j} = escape(t, i + 1)
        basic(t, j, [s | acc])

      c when c in [:eof, "\n"] ->
        throw({:toml, i, "an unterminated string"})

      c ->
        basic(t, i + 1, [c | acc])
    end
  end

  defp escape(t, i) do
    simple = %{
      "b" => "\b",
      "t" => "\t",
      "n" => "\n",
      "f" => "\f",
      "r" => "\r",
      "e" => "\e",
      "\"" => "\"",
      "\\" => "\\"
    }

    case char(t, i) do
      c when is_map_key(simple, c) -> {simple[c], i + 1}
      "u" -> codepoint(t, i + 1, 4)
      "U" -> codepoint(t, i + 1, 8)
      "x" -> codepoint(t, i + 1, 2)
      _ -> throw({:toml, i, "an escape"})
    end
  end

  defp codepoint(t, i, n) do
    with true <- i + n <= byte_size(t),
         digits = binary_part(t, i, n),
         true <- digits =~ ~r/\A[0-9A-Fa-f]+\z/,
         code = String.to_integer(digits, 16),
         true <- code in 0..0xD7FF or code in 0xE000..0x10FFFF do
      {<<code::utf8>>, i + n}
    else
      _ -> throw({:toml, i, "an escape"})
    end
  end

  defp literal(t, i) do
    case :binary.match(t, "'", scope: {i, byte_size(t) - i}) do
      {at, 1} ->
        s = binary_part(t, i, at - i)

        if String.contains?(s, "\n"),
          do: throw({:toml, i, "an unterminated string"}),
          else: {s, at + 1}

      :nomatch ->
        throw({:toml, i, "an unterminated string"})
    end
  end

  # {value, offset after it}
  defp value(t, i) do
    cond do
      at?(t, i, "\"\"\"") -> {:other, multiline(t, i + 3, "\"\"\"")}
      at?(t, i, "'''") -> {:other, multiline(t, i + 3, "'''")}
      at?(t, i, "\"") -> with({s, j} <- basic(t, i + 1, []), do: {{:str, s}, j})
      at?(t, i, "'") -> with({s, j} <- literal(t, i + 1), do: {{:str, s}, j})
      at?(t, i, "[") -> array_items(t, ws_nl(t, i + 1), [])
      at?(t, i, "{") -> {:other, inline_table(t, ws_nl(t, i + 1))}
      true -> number(t, i, scalar(t, i, i))
    end
  end

  # the offset after the closing delimiter (and up to two more quotes, which belong to the text)
  defp multiline(t, i, close) do
    q = binary_part(close, 0, 1)

    cond do
      i >= byte_size(t) -> throw({:toml, i, "an unterminated string"})
      q == "\"" and char(t, i) == "\\" -> multiline(t, i + 2, close)
      at?(t, i, close) -> extra_quotes(t, i + 3, q, 2)
      true -> multiline(t, i + 1, close)
    end
  end

  defp extra_quotes(t, i, q, n) when n > 0,
    do: if(char(t, i) == q, do: extra_quotes(t, i + 1, q, n - 1), else: i)

  defp extra_quotes(_t, i, _q, _n), do: i

  defp array_items(t, i, acc) do
    if char(t, i) == "]" do
      {array_value(Enum.reverse(acc)), i + 1}
    else
      {v, j} = value(t, i)
      j = ws_nl(t, j)

      case char(t, j) do
        "," -> array_items(t, ws_nl(t, j + 1), [v | acc])
        "]" -> {array_value(Enum.reverse([v | acc])), j + 1}
        _ -> throw({:toml, j, "an array"})
      end
    end
  end

  defp array_value(items) do
    if Enum.all?(items, &match?({:str, _}, &1)),
      do: {:arr, Enum.map(items, fn {:str, s} -> s end)},
      else: :other
  end

  defp inline_table(t, i) do
    if char(t, i) == "}" do
      i + 1
    else
      {_path, j} = key(t, i)
      j = expect(t, ws(t, j), "=")
      {_v, j} = value(t, ws_nl(t, j))
      j = ws_nl(t, j)

      case char(t, j) do
        "," -> inline_table(t, ws_nl(t, j + 1))
        "}" -> j + 1
        _ -> throw({:toml, j, "an inline table"})
      end
    end
  end

  defp number(t, i, j) do
    text = binary_part(t, i, j - i)

    cond do
      text =~ ~r/\A(0|[1-9][0-9]*)\z/ -> {{:int, String.to_integer(text)}, j}
      text in ["true", "false"] -> {{:bool, text == "true"}, j}
      true -> {:other, j}
    end
  end

  # numbers, booleans, dates and times (a date and a time may be joined by one space)
  defp scalar(t, s, i) do
    c = char(t, i)

    cond do
      c == " " and Regex.match?(~r/\A\d{4}-\d{2}-\d{2}\z/, binary_part(t, s, i - s)) and
          char(t, i + 1) in ~w(0 1 2 3 4 5 6 7 8 9) ->
        scalar(t, s, i + 1)

      is_binary(c) and c =~ ~r/[A-Za-z0-9_+\-.:]/ ->
        scalar(t, s, i + 1)

      i == s ->
        throw({:toml, i, "a value"})

      true ->
        i
    end
  end
end
