defmodule Hub.PrivateData do
  @moduledoc """
  What the hub keeps is its user's alone: the database (with its `-wal` and `-shm`) holds
  call bodies and answers; the hub's log names calls and sessions. A release keeps them in a
  0700 folder of its own; a checkout keeps them under `var/` and `priv/`, made with the umask
  (0644 and 0755), where other accounts that can enter the home could read them.

  At every start these are made private: the database files 0600, the log folder 0700 (made
  so when missing; the hub's log files themselves are made 0600 by `Hub.LogFile`). Nothing
  else is changed: not `var/` or any other folder around them, and not a mode the user set on
  anything outside these. A folder or file the hub cannot change (another owner) is
  logged and left as it is; the start goes on.
  """

  require Logger

  @doc "Make the hub's own data private (see the moduledoc); `:ok` whatever it could change."
  def make_private do
    Enum.each(dirs(), &dir/1)
    Enum.each(files(), &file/1)
    :ok
  end

  defp dirs do
    case Application.get_env(:hub, :log_dir) do
      dir when is_binary(dir) -> [dir]
      _ -> []
    end
  end

  defp files do
    case Application.get_env(:hub, Hub.Repo, [])[:database] do
      db when is_binary(db) and db != ":memory:" -> [db, db <> "-wal", db <> "-shm"]
      _ -> []
    end
  end

  # a missing folder is made, its missing parents with the umask (they are not the hub's alone)
  defp dir(dir) do
    with :ok <- File.mkdir_p(dir),
         {:ok, %File.Stat{type: :directory, mode: mode}} <- File.stat(dir) do
      private(dir, mode, 0o700)
    else
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("hubd: cannot make #{dir} private: #{inspect(reason)}")
    end
  end

  # a file not there yet is left to whoever makes it (the database's next start fixes it)
  defp file(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> private(path, mode, 0o600)
      _ -> :ok
    end
  end

  defp private(path, mode, want) do
    if Bitwise.band(mode, 0o077) == 0 do
      :ok
    else
      case File.chmod(path, Bitwise.band(mode, 0o7700) |> Bitwise.bor(want)) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("hubd: cannot make #{path} private: #{inspect(reason)}")
      end
    end
  end
end
