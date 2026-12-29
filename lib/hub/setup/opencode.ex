defmodule Hub.Setup.OpenCode do
  @moduledoc """
  OpenCode 1.17 and 2.x global config. Plan the local server and the exact tool permissions as
  one edit, so there is one backup and one checked rename. Never run OpenCode or edit a
  project config. The plugin and skill go through `Hub.Setup`'s normal link checks.

  The server's `timeout` (ms) is there because a hub wait lasts up to 600 s and OpenCode 1.17
  ends a tool call after 60 s without it; 630 s leaves the answer time to arrive. It has to be
  a number: that is the only form this flat `mcp.NAME` entry takes (read in OpenCode's source
  at 1.0.0, 1.4.0, 1.17.0, 1.17.20, 2.0.13, 2.0.25 and 2.6.7), and OpenCode 2.x drops a
  server whose flat entry holds an object there. OpenCode 2.x allows 12 hours by itself; the
  number lowers that to 630 s. It also limits connecting and listing the tools.
  An entry of an earlier setup has none: `--opencode` adds it. Another whole number is the
  user's choice and stays.
  """

  alias Hub.Setup.{Allow, Hooks}

  @timeout_ms 630_000

  def config_dir(home, xdg \\ System.get_env("XDG_CONFIG_HOME")) do
    case xdg do
      "/" <> _ -> Path.join(xdg, "opencode")
      _ -> Path.join(home, ".config/opencode")
    end
  end

  defp server(client),
    do: %{
      "type" => "local",
      "command" => [client, "mcp", "--harness", "opencode"],
      "enabled" => true,
      "timeout" => @timeout_ms
    }

  # `:no_timeout` is the entry an earlier setup wrote; `:bad_timeout` is ours with a timeout
  # OpenCode does not take in this place.
  # On explicit removal accept another install's path, but only the exact server shape.
  defp state(%{"command" => [client | _]} = entry, opts) when is_binary(client) do
    {ms, rest} = Map.pop(entry, "timeout")

    cond do
      rest != Map.delete(server(client), "timeout") -> :other
      client != opts.client and Path.basename(client) != "hub" -> :other
      opts[:opencode] == :remove -> :same
      client != opts.client -> :moved
      Map.has_key?(entry, "timeout") and not (is_integer(ms) and ms > 0) -> :bad_timeout
      is_integer(ms) -> :same
      true -> :no_timeout
    end
  end

  defp state(_, _), do: :other

  # Two config layers could disagree about a server or a denial. Don't write either.
  defp path(dir) do
    json = Path.join(dir, "opencode.json")
    jsonc = json <> "c"

    case {File.lstat(json), File.lstat(jsonc)} do
      {_, {:error, :enoent}} ->
        {:ok, json}

      {{:error, :enoent}, _} ->
        {:ok, jsonc}

      _ ->
        {:error, "#{dir}: cannot choose between opencode.json and opencode.jsonc; keep just one"}
    end
  end

  def status(opts) do
    with {:ok, path} <- path(opts.opencode_config) do
      with nil <- Hooks.link_problem(path),
           {:ok, old} <- Hooks.read(path),
           {:ok, config} <- decode(old) do
        mcp = Map.get(config, "mcp", %{})

        cond do
          not is_map(mcp) -> {:error, "#{path}: mcp is not an object"}
          not Map.has_key?(mcp, "hub") -> {:ok, path, old, config, :absent}
          true -> server_status(path, old, config, state(mcp["hub"], opts))
        end
      else
        {:error, why} -> {:error, "#{path}: #{why}"}
      end
    end
  end

  defp server_status(path, _old, _config, :other),
    do: {:error, "#{path}: mcp.hub is different; edit it by hand"}

  defp server_status(path, _old, _config, :moved),
    do: {:error, "#{path}: mcp.hub names another install; run --remove-opencode, then --opencode"}

  defp server_status(path, _old, _config, :bad_timeout),
    do:
      {:error,
       "#{path}: the timeout of mcp.hub is not a whole number above 0; write it as " <>
         "\"timeout\": #{@timeout_ms} (milliseconds, a plain number and not an object), or " <>
         "take that line out"}

  defp server_status(path, old, config, state), do: {:ok, path, old, config, state}

  @doc "Whether `status/1` found this install's server, of this setup or an earlier one."
  def installed?({:ok, _, _, _, state}), do: state in [:same, :no_timeout]
  def installed?(_), do: false

  def plan(opts, prior) do
    with {:ok, path, old, config, state} <- status(opts) do
      {record, note} = Allow.trusted(:opencode, prior, path)
      choice = if opts.opencode == :remove, do: :off, else: opts.opencode_allow

      mcp =
        case {opts.opencode, state} do
          {:add, :absent} -> [{"mcp", "hub", server(opts.client)}]
          {:add, :no_timeout} -> [{["mcp", "hub"], "timeout", @timeout_ms}]
          {:remove, state} when state != :absent -> [{"mcp", "hub", nil}]
          _ -> []
        end

      wanted = if choice in [nil, :off], do: [], else: Allow.opencode_rules(choice)
      present = present(config)
      wrote = (record && record["wrote"]) || []
      owned = Enum.filter(present, &(&1 in wrote))
      removed = if choice, do: owned -- wanted, else: []

      with {:ok, skipped} <- protected(config, wanted -- present),
           added = wanted -- (present ++ skipped),
           edits =
             mcp ++
               Enum.map(removed, &{"permission", &1, nil}) ++
               Enum.map(added, &{"permission", &1, "allow"}),
           {:ok, new} <- edit(old, config, edits),
           nil <- if(new != old, do: Hooks.unwritable(path)) do
        after_write =
          case choice do
            nil ->
              prior

            :off ->
              nil

            tier ->
              %{
                "file" => path,
                "tier" => Allow.tier_name(tier),
                "tools" => Allow.tools(tier),
                "wrote" => (owned -- removed) ++ added
              }
          end

        before = if added == [], do: prior, else: %{after_write | "wrote" => owned ++ added}

        backup =
          if old != nil and old != new,
            do: path <> ".hub-" <> Base.url_encode64(:crypto.strong_rand_bytes(9)) <> ".bak"

        {:ok,
         %{
           harness: :opencode,
           choice: choice,
           path: path,
           old: old,
           new: new,
           action: if(new == old, do: :none, else: :write),
           backup: backup,
           record: after_write,
           prior: prior,
           before: before,
           note: note,
           mcp: mcp,
           added: added,
           removed: removed,
           skipped: skipped,
           asks: matching_asks(config, skipped)
         }}
      else
        {:error, why} -> {:error, "#{path}: #{why}"}
      end
    end
  end

  def present(%{"permission" => %{} = permissions}),
    do: Enum.filter(Allow.opencode_rules(:all), &(permissions[&1] == "allow"))

  def present(_), do: []

  def protected(_, []), do: {:ok, []}

  def protected(config, names) do
    permissions = Map.get(config, "permission", %{})
    legacy = Map.get(config, "tools", %{})

    cond do
      not is_map(legacy) -> {:error, "tools is not an object"}
      permissions in ["allow", "ask", "deny"] -> {:ok, names}
      not is_map(permissions) -> {:error, "permission is not an object or an action"}
      true -> {:ok, Enum.filter(names, &protected?(&1, permissions, legacy))}
    end
  end

  # Last match wins. The global "*": "ask" permits exact exceptions; a more specific
  # ask, a denial (including a granular rule or legacy tools: false) or an exact rule stays.
  defp protected?(name, permissions, legacy) do
    Map.has_key?(permissions, name) or
      Enum.any?(permissions, fn {pattern, value} ->
        value != "allow" and {pattern, value} != {"*", "ask"} and matches?(pattern, name)
      end) or
      Enum.any?(legacy, fn {pattern, value} -> value == false and matches?(pattern, name) end)
  end

  defp matching_asks(%{"permission" => rules}, skipped) when is_map(rules) do
    for {pattern, "ask"} when pattern != "*" <- rules,
        Enum.any?(skipped, &matches?(pattern, &1)),
        do: Jason.encode!(pattern) <> ": \"ask\""
  end

  defp matching_asks(_, _), do: []

  defp matches?(pattern, name) do
    glob = pattern |> Regex.escape() |> String.replace("\\*", ".*") |> String.replace("\\?", ".")
    Regex.match?(~r/\A#{glob}\z/, name)
  end

  @doc """
  The lines that say what was (or would be) done. `relinked?`: this run changed a link of the
  hub's in OpenCode's folder. A run that changed nothing asks for no restart.
  """
  def report(plan, opts, relinked? \\ false)

  def report({:ok, plan}, opts, relinked?) do
    where = Hub.CLI.home(plan.path)
    verb = fn done, future -> if opts.dry_run, do: "would " <> future, else: done end

    server =
      case plan.mcp do
        [{_, "timeout", ms}] ->
          "#{verb.("added", "add")} to mcp.hub (from an earlier setup) the tool timeout, so a " <>
            "wait up to 600 s is not cut at OpenCode 1.17's default 60 s: \"timeout\": #{ms}"

        [{_, _, nil}] ->
          "#{verb.("removed", "remove")} mcp.hub"

        [{_, _, entry}] ->
          "#{verb.("added", "add")} mcp.hub: #{Jason.encode!(entry)}"

        [] when opts.opencode == :remove ->
          "no mcp.hub to remove"

        [] ->
          "mcp.hub already there"
      end

    [
      "opencode: #{where}: #{server}",
      if(plan.backup,
        do: "opencode: #{verb.("backed up", "back up")} #{where} to #{Hub.CLI.home(plan.backup)}"
      ),
      if(plan.choice && plan.note,
        do: "allow:  " <> Allow.note_text(:opencode, plan.note, opts, true)
      ),
      if(plan.added != [],
        do:
          "allow:  #{verb.("added", "add")} to permission: #{Enum.join(plan.added, ", ")} = allow"
      ),
      if(plan.removed != [],
        do:
          "allow:  #{verb.("removed", "remove")} recorded allows: #{Enum.join(plan.removed, ", ")}"
      ),
      if(plan.skipped != [],
        do: "allow:  existing OpenCode rules left alone: #{Enum.join(plan.skipped, ", ")}"
      ),
      if(plan.asks != [],
        do:
          "allow:  kept #{Enum.join(plan.asks, ", ")}. Without those rules, a later --allow-tools " <>
            "could allow matching tools without asking, unless another rule protects them."
      ),
      if(not opts.dry_run and (plan.action == :write or relinked?),
        do: "Restart OpenCode to pick up changes."
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  def report(_, _, _), do: []

  # JSONC: replace comments and trailing commas with exactly as many bytes of whitespace.
  # Strings are consumed whole in both passes (URLs, escaped quotes, literal `,}` etc.).
  @tokens ~r{"(?:[^"\\]++|\\.)*+"|//[^\r\n]*|/\*.*?\*/}s
  @commas ~r/"(?:[^"\\]++|\\.)*+"|[\[{][ \r\n\t]*,|,(?=[ \t\r\n]*[}\]])/s

  defp json(text) do
    text
    |> String.replace(@tokens, fn
      "/" <> _ = comment -> :binary.copy(" ", byte_size(comment))
      string -> string
    end)
    |> String.replace(@commas, fn
      "," -> " "
      other -> other
    end)
  end

  defp comments(slice) do
    for ["/" <> _ = comment] <- Regex.scan(@tokens, slice), do: comment
  end

  defp decode(nil), do: {:ok, %{}}

  defp decode(text) do
    case Jason.decode(json(text), objects: :ordered_objects) do
      {:ok, %Jason.OrderedObject{} = root} -> {:ok, plain(root)}
      {:ok, _} -> {:error, "not a JSON object"}
      {:error, _} -> {:error, "not valid JSON or JSONC"}
    end
  catch
    :duplicate -> {:error, "duplicate JSON key"}
  end

  defp plain(%Jason.OrderedObject{values: pairs}) do
    map = Map.new(pairs, fn {k, v} -> {k, plain(v)} end)
    if map_size(map) != length(pairs), do: throw(:duplicate)
    map
  end

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp edit(old, _config, []), do: {:ok, old}

  defp edit(old, config, edits) do
    {new, expected} =
      Enum.reduce(edits, {old || "{}\n", config}, fn
        {path, key, value}, {text, map} when is_list(path) ->
          {Hooks.add_member(text, json(text), path, key, value),
           put_in(map, path ++ [key], value)}

        {group, key, value}, {text, map} ->
          text = Hooks.edit_member(text, json(text), group, key, value, &comments/1)
          items = Map.get(map, group, %{})
          items = if value == nil, do: Map.delete(items, key), else: Map.put(items, key, value)
          {text, if(items == %{}, do: Map.delete(map, group), else: Map.put(map, group, items))}
      end)

    if decode(new) == {:ok, expected},
      do: {:ok, new},
      else: {:error, "the edit did not come out as intended"}
  end
end
