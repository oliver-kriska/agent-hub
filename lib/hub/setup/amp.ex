defmodule Hub.Setup.Amp do
  @moduledoc """
  Amp's MCP entry for the hub, read only: whether `amp mcp add hub -- <client> mcp --harness amp`
  has been run with this install's client, so that `hub.setup` prints that line only when it
  is still to do. Setup never runs `amp` and never writes Amp's file.

  Amp keeps its MCP servers in its settings file (`~/.config/amp/settings.json`, or the file
  `AMP_SETTINGS_FILE` names) under the key `amp.mcpServers`. Of an entry only the command's
  path is ever printed, without control characters: an entry can hold tokens in its
  arguments and environment.
  """

  @args ["mcp", "--harness", "amp"]

  @doc "Amp's settings file: `AMP_SETTINGS_FILE`, else `.config/amp/settings.json` in `home`."
  def settings_path(home, file \\ System.get_env("AMP_SETTINGS_FILE")) do
    case file do
      f when f in [nil, ""] -> Path.join(home, ".config/amp/settings.json")
      f -> Path.expand(f)
    end
  end

  def add_line(client),
    do: Enum.map_join(["amp", "mcp", "add", "hub", "--", client | @args], " ", &sh_quote/1)

  def remove_line, do: "amp mcp remove hub"

  @doc """
  What `path` holds under `amp.mcpServers.hub`: `{:ok, :absent | :same | {:ours, command} |
  {:other, command}}` or `{:error, why}`. `:same` is a server that runs `client` with the
  arguments setup prints, whatever else the user added to it; `:ours` one that runs a `hub`
  at another path with those arguments (another install's client).
  """
  def status(path, client) do
    with {:ok, text} <- Hub.Setup.Hooks.read(path),
         {:ok, json} <- decode(text || "{}") do
      case json do
        %{"amp.mcpServers" => %{"hub" => %{"command" => command} = entry}}
        when is_binary(command) ->
          {:ok, compare(command, entry["args"], client)}

        %{"amp.mcpServers" => %{"hub" => _}} ->
          {:ok, {:other, "no command"}}

        _ ->
          {:ok, :absent}
      end
    end
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, %{} = json} -> {:ok, json}
      _ -> {:error, "it is not plain JSON"}
    end
  end

  defp compare(command, args, client) do
    cond do
      args == @args and command == client -> :same
      args == @args and command =~ ~r{(\A|/)hub\z} -> {:ours, command}
      true -> {:other, command}
    end
  end

  @doc """
  A command from Claude Code's or Amp's file as it may be printed: its first word only, split
  at any space or control character before anything is shown, `…` after it when more follows
  (the rest of a line such as `env TOKEN=… hub` or `sh -c '…'` can carry a token), `…` alone
  when that word sets a variable (`TOKEN=… hub`), at most 120 characters. A path with a space
  in it shows up to the space.
  """
  def printable(command) do
    words =
      command
      |> String.replace_invalid("?")
      |> String.split(~r/[\s\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/u, trim: true)

    case words do
      [] -> "(empty)"
      [first | more] -> shown(first, more != [])
    end
  end

  defp shown(first, more?) do
    cond do
      String.contains?(first, "=") -> "…"
      String.length(first) > 120 -> String.slice(first, 0, 120) <> "…"
      more? -> first <> " …"
      true -> first
    end
  end

  defp sh_quote(s) do
    if s =~ ~r{\A[A-Za-z0-9_./@%+:=-]+\z},
      do: s,
      else: "'" <> String.replace(s, "'", ~S('\'')) <> "'"
  end
end
