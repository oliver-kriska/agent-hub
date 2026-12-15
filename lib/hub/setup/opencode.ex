defmodule Hub.Setup.OpenCode do
  @moduledoc """
  OpenCode 1.x global config. Plan the local server and the exact tool permissions as
  one edit, so there is one backup and one checked rename. Never run OpenCode or edit a
  project config. The plugin and skill go through `Hub.Setup`'s normal link checks.
  """

  alias Hub.Setup.{Allow, Hooks}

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
      "enabled" => true
    }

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
          mcp["hub"] == server(opts.client) -> {:ok, path, old, config, :same}
          true -> {:error, "#{path}: mcp.hub is different; edit it by hand"}
        end
      else
        {:error, why} -> {:error, "#{path}: #{why}"}
      end
    end
  end

  def plan(opts, prior) do
    with {:ok, path, old, config, state} <- status(opts) do
      {record, note} = Allow.trusted(:opencode, prior, path)
      choice = if opts.opencode == :remove, do: :off, else: opts.opencode_allow

      mcp =
        case {opts.opencode, state} do
          {:add, :absent} -> [{"mcp", "hub", server(opts.client)}]
          {:remove, :same} -> [{"mcp", "hub", nil}]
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
           skipped: skipped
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

  # Last match wins. Never append past a matching denial (including a granular rule or
  # legacy tools: false), replace an exact ask, or rewrite a global scalar into an object.
  defp protected?(name, permissions, legacy) do
    Map.has_key?(permissions, name) or
      Enum.any?(permissions, fn {pattern, value} ->
        value not in ["ask", "allow"] and matches?(pattern, name)
      end) or
      Enum.any?(legacy, fn {pattern, value} -> value == false and matches?(pattern, name) end)
  end

  defp matches?(pattern, name) do
    glob = pattern |> Regex.escape() |> String.replace("\\*", ".*") |> String.replace("\\?", ".")
    Regex.match?(~r/\A#{glob}\z/, name)
  end

  def report({:ok, plan}, opts) do
    where = Hub.CLI.home(plan.path)
    verb = fn done, future -> if opts.dry_run, do: "would " <> future, else: done end

    server =
      case plan.mcp do
        [{_, _, nil}] -> "#{verb.("removed", "remove")} mcp.hub"
        [{_, _, entry}] -> "#{verb.("added", "add")} mcp.hub: #{Jason.encode!(entry)}"
        [] when opts.opencode == :remove -> "no mcp.hub to remove"
        [] -> "mcp.hub already there"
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
      if(not opts.dry_run, do: "Restart OpenCode to pick up changes.")
    ]
    |> Enum.reject(&is_nil/1)
  end

  def report(_, _), do: []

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
    for ["/" <> _ = comment] <- Regex.scan(@tokens, slice), into: "", do: comment <> "\n"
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
      Enum.reduce(edits, {old || "{}\n", config}, fn {group, key, value}, {text, map} ->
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
