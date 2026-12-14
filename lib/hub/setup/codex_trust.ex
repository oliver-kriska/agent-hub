defmodule Hub.Setup.CodexTrust do
  @moduledoc """
  Whether Codex trusts the hub's hooks, read from Codex's own record without running Codex
  (`hub.doctor`). Read only.

  Codex runs a hook from `hooks.json` only when its `config.toml` holds a table
  `[hooks.state."<hooks.json path>:<event>:<group>:<hook>"]` whose `trusted_hash` is the
  hook's hash now; `enabled = false` there turns it off. A hook with no table, or one changed
  since it was trusted, is skipped without a word. The key is the hook's place in the file
  (the event in snake case, the matcher group's index in that event's list, the hook's
  index in the group), so a hook put before ours moves ours and asks for trust again.

  The hash, as Codex 0.175.0 computes it (`hook_hash`, `version_for_toml`): SHA-256 over the
  compact JSON, keys sorted, of `{"event_name": <event>, "matcher": <only for events that
  use one>, "hooks": [<the one hook>]}`, the hook as Codex normalises it: `type`, `command`,
  `timeout` (600 when not set), `async` (false when not set), and `statusMessage`,
  `onFailure`, `additionalContextLimit` (not 2500) when set; `commandWindows` is not part of
  it outside Windows. Checked against the hashes Codex 0.175.0 wrote for ten hooks.
  """

  @limit 2_500
  # events whose matcher Codex ignores, and leaves out of the hash
  @no_matcher ~w(UserPromptSubmit Stop PreModelRequest PostModelRequest Interrupt)

  @doc """
  The trust of each hub hook in `hooks_path` (text `hooks_text`), by `config_text` (nil: no
  file): `{:ok, [{event, :trusted | :untrusted | :changed | :disabled | :unknown}]}` or
  `{:error, why}` when Codex's record cannot be read.
  """
  def status(hooks_path, hooks_text, config_text) do
    with {:ok, hooks} <- hub_hooks(hooks_text),
         {:ok, states} <- states(config_text) do
      keys = key_prefixes(hooks_path)

      found =
        for {event, gi, hi, group, hook} <- hooks do
          state = Enum.find_value(keys, &states["#{&1}:#{snake(event)}:#{gi}:#{hi}"])
          {event, judge(state, hash(event, group, hook))}
        end

      {:ok, found}
    end
  end

  defp judge(_state, :unknown), do: :unknown
  defp judge(nil, _hash), do: :untrusted
  defp judge(%{enabled: false}, _hash), do: :disabled
  defp judge(%{trusted_hash: nil}, _hash), do: :untrusted
  defp judge(%{trusted_hash: hash}, hash), do: :trusted
  defp judge(%{trusted_hash: _other}, _hash), do: :changed

  # Codex names the file by its folder as given (`CODEX_HOME`), which it may resolve: the
  # path as written and with every link on the way resolved are both looked up
  defp key_prefixes(path) do
    expanded = Path.expand(path)
    Enum.uniq([expanded, Hub.Endpoint.real_path(expanded)])
  end

  # the hub's hooks with their place: {event, group index, hook index, group, hook}
  defp hub_hooks(nil), do: {:ok, []}

  defp hub_hooks(text) do
    case Jason.decode(text) do
      {:ok, %{"hooks" => %{} = hooks}} ->
        found =
          for event <- Hub.Setup.Hooks.events(:codex),
              {group, gi} <- Enum.with_index(list(hooks[event])),
              is_map(group),
              {hook, hi} <- Enum.with_index(list(group["hooks"])),
              Hub.Setup.Hooks.ours?(hook, :codex),
              do: {event, gi, hi, group, hook}

        {:ok, found}

      {:ok, _} ->
        {:ok, []}

      _ ->
        {:error, "hooks.json is not JSON"}
    end
  end

  # Codex reads a list there, nothing else
  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  @doc "A hook's hash as Codex computes it, or `:unknown` for a hook it would read otherwise."
  def hash(event, group, %{"type" => "command", "command" => command} = hook)
      when is_binary(command) do
    with {:ok, timeout} <- whole(Map.get(hook, "timeout", 600)),
         {:ok, async} <- bool(Map.get(hook, "async", false)),
         {:ok, extra} <- extra(hook) do
      handler =
        Map.merge(
          %{"type" => "command", "command" => command, "timeout" => timeout, "async" => async},
          extra
        )

      identity = %{"event_name" => snake(event), "hooks" => [handler]}

      identity =
        case group["matcher"] do
          m when is_binary(m) and event not in @no_matcher -> Map.put(identity, "matcher", m)
          _ -> identity
        end

      "sha256:" <> Base.encode16(:crypto.hash(:sha256, sorted_json(identity)), case: :lower)
    else
      _ -> :unknown
    end
  end

  def hash(_event, _group, _hook), do: :unknown

  defp whole(n) when is_integer(n) and n >= 0, do: {:ok, n}
  defp whole(_), do: :error
  defp bool(b) when is_boolean(b), do: {:ok, b}
  defp bool(_), do: :error

  defp extra(hook) do
    status = hook["statusMessage"]
    failure = hook["onFailure"]
    limit = hook["additionalContextLimit"]

    cond do
      status not in [nil] and not is_binary(status) ->
        :error

      failure not in [nil, "continue", "block"] ->
        :error

      limit not in [nil] and not is_integer(limit) ->
        :error

      true ->
        {:ok,
         %{
           "statusMessage" => status,
           "onFailure" => failure,
           "additionalContextLimit" => if(limit != @limit, do: limit)
         }
         |> Map.reject(fn {_, v} -> is_nil(v) end)}
    end
  end

  # JSON with every object's keys in byte order and no spaces, as serde_json writes it
  defp sorted_json(%{} = map) do
    "{" <>
      (map
       |> Enum.sort_by(&elem(&1, 0))
       |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> sorted_json(v) end)) <>
      "}"
  end

  defp sorted_json(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &sorted_json/1) <> "]"

  defp sorted_json(value), do: Jason.encode!(value)

  defp snake(event), do: event |> String.replace(~r/(?<!^)([A-Z])/, "_\\1") |> String.downcase()

  # `[hooks.state."<key>"]` tables: key => %{trusted_hash, enabled}. Any other way of writing
  # them (dotted keys, an inline table) is a record this reads no further: an error.
  defp states(nil), do: {:ok, %{}}

  defp states(text) do
    with {:ok, stmts} <- Hub.Setup.CodexConfig.scan(text) do
      {states, odd?, _current} =
        Enum.reduce(stmts, {%{}, false, :top}, fn stmt, {acc, odd?, current} ->
          case stmt do
            # the same table twice is no TOML Codex reads
            %{kind: :table, path: ["hooks", "state", key]} ->
              {Map.put_new(acc, key, %{trusted_hash: nil, enabled: nil}),
               odd? or Map.has_key?(acc, key), key}

            # `[[hooks…]]`: an array of tables where Codex writes tables
            %{kind: :array, path: ["hooks" | _]} ->
              {acc, true, :other}

            # a table below one hook's (`[hooks.state."k".x]`)
            %{kind: :table, path: ["hooks", "state", _, _ | _]} ->
              {acc, true, :other}

            %{kind: kind} when kind in [:table, :array] ->
              {acc, odd?, path_key(stmt)}

            %{kind: :key, path: path, value: value} when is_binary(current) ->
              {put_value(acc, current, path, value), odd?, current}

            %{kind: :key, path: path} ->
              {acc, odd? or hooks_state_key?(current, path), current}
          end
        end)

      if odd?,
        do: {:error, "its [hooks.state] is not written as Codex writes it"},
        else: {:ok, states}
    else
      {:error, _} -> {:error, "it could not be read as TOML"}
    end
  end

  # the table a key below belongs to, as a marker: :hooks for [hooks], :hooks_state for
  # [hooks.state], :other for any other table (:top before the first)
  defp path_key(%{path: ["hooks"]}), do: :hooks
  defp path_key(%{path: ["hooks", "state"]}), do: :hooks_state
  defp path_key(_), do: :other

  # a key that writes hook state another way: `state…` under [hooks], anything under
  # [hooks.state], `hooks = {…}` or `hooks.state…` at the top
  defp hooks_state_key?(:hooks, ["state" | _]), do: true
  defp hooks_state_key?(:hooks_state, _), do: true
  defp hooks_state_key?(:top, ["hooks"]), do: true
  defp hooks_state_key?(:top, ["hooks", "state" | _]), do: true
  defp hooks_state_key?(_, _), do: false

  defp put_value(acc, key, ["trusted_hash"], {:str, s}), do: put_in(acc[key].trusted_hash, s)
  defp put_value(acc, key, ["enabled"], {:bool, b}), do: put_in(acc[key].enabled, b)
  defp put_value(acc, _key, _path, _value), do: acc
end
