defmodule Hub.GarbledHome do
  @moduledoc """
  What an older hub left in a data folder with a garbled name.

  On Linux before 0.1.13 a hub without a UTF-8 locale took the path of its data folder
  (`HUB_HOME`, `XDG_DATA_HOME`) for Latin-1: each byte of a character beyond ASCII became a
  character of its own, in every folder of the path. For `/srv/dáta` its ledger, name secrets
  and socket went to `/srv/dÃ¡ta`. From 0.1.13 the hub reads the path as UTF-8 whatever the
  locale, so it starts in the right folder, where that ledger is not. macOS always took paths
  as UTF-8.

  The hub moves nothing. As long as such a folder holds a ledger, each start says so in one
  line (`say/2`) and `hub doctor` has a warning, both with the command that brings it back.
  """

  require Logger

  @doc """
  The garbled folder of the data folder `dir` when it holds a ledger, else nil. Only one with
  the owner of `dir` (in a shared place anybody can make a folder of that name), and not
  `dir` itself by another name (a link). nil on macOS. `:os` and `:stat` are for tests.
  """
  @spec find(Path.t(), keyword()) :: Path.t() | nil
  def find(dir, opts \\ []) do
    stat = opts[:stat] || (&File.stat/1)
    garbled = for <<byte <- dir>>, into: "", do: <<byte::utf8>>

    with true <- garbled != dir and (opts[:os] || :os.type()) != {:unix, :darwin},
         {:ok, ours} <- stat.(dir),
         {:ok, %File.Stat{type: :directory} = theirs} <- stat.(garbled),
         true <- theirs.uid == ours.uid and place(theirs) != place(ours),
         {:ok, %File.Stat{type: :regular}} <- stat.(Path.join(garbled, "hub.db")) do
      garbled
    else
      _ -> nil
    end
  end

  defp place(stat), do: {stat.major_device, stat.inode}

  @doc "Logs one warning when `find/2` finds a folder: Hub.Application calls it once the hub is up."
  def say(dir \\ Hub.Setup.data_dir(), opts \\ []) do
    if garbled = find(dir, opts) do
      {found, fix} = words(dir, garbled)
      Logger.warning("hubd: #{found}; #{fix}")
    end

    :ok
  end

  @doc """
  What was found and what to do about it. The command renames both folders, so everything in
  them stays together (the ledger's `-wal`, the name secrets, setup's record). Paths under
  `home` are written `~/…` in it.
  """
  @spec words(Path.t(), Path.t(), Path.t() | nil) :: {String.t(), String.t()}
  def words(dir, garbled, home \\ nil) do
    # where `dir` is a link, the folder it leads to is renamed and the link stays
    link? = match?({:ok, _}, File.read_link(dir))
    real = if link?, do: Hub.Endpoint.real_path(dir), else: dir
    aside = real <> ".aside"

    {"an older hub kept its calls and names in #{shown(garbled)}: without a UTF-8 locale it read " <>
       "the name of #{shown(dir)} wrongly; this hub does not use them",
     "to go on with them, stop the hub, run `mv #{sh(real, home)} #{sh(aside, home)} && " <>
       "mv #{sh(garbled, home)} #{sh(real, home)}`, then start it again " <>
       "(what this hub wrote is then in #{shown(aside)}); if you do not need them, rename or " <>
       "remove #{shown(garbled)}"}
  end

  # one printable line, whatever the folder is called
  defp shown(path) do
    path
    |> String.replace_invalid("?")
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "?")
  end

  defp sh(path, home) when home in [nil, "", "/"], do: word(path)

  defp sh(path, home) do
    case Path.relative_to(path, home) do
      ^path -> word(path)
      rest -> "~/" <> word(rest)
    end
  end

  # One word for any POSIX shell. A garbled name often has characters that cannot be seen or
  # copied ("č" gives U+008D, "í" a soft hyphen, "à" a no-break space): printf spells those.
  defp word(text) do
    cond do
      text =~ ~r{\A[A-Za-z0-9_./@%+:=-]+\z} ->
        text

      String.valid?(text) and not (text =~ ~r/\p{C}|[^\P{Z} ]/u) ->
        "'" <> String.replace(text, "'", ~S('\'')) <> "'"

      true ->
        ~s|"$(printf '#{for <<byte <- text>>, into: "", do: spelled(byte)}')"|
    end
  end

  defp spelled(byte) when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"/._- ",
    do: <<byte>>

  defp spelled(byte),
    do: "\\" <> (byte |> Integer.to_string(8) |> String.pad_leading(3, "0"))
end
