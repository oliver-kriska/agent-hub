defmodule Hub.ListenOff do
  @moduledoc """
  What this user chose with `hub listen`, in files beside the hub's socket (`hub/listen-off/`):
  read here as the client reads them (`ListenOff` in priv/hub/client/claude_code.exs), for the
  doctor and for the hub's own say about reminders.
  """

  @doc "The folder of those files, beside `socket`."
  def dir(socket), do: Path.join([Path.dirname(socket), "hub", "listen-off"])

  @doc """
  Whether idle sessions are reminded of requests they left open (`Hub.still_open/3`): as chosen
  with `hub listen reminders on|off`, else as the hub is set (`Hub.idle_reminders/0`). Asked by
  the hub before each reminder, whatever a listener sends. A file that is not trusted counts as
  off.
  """
  def reminders_on? do
    socket = Hub.Socket.socket_path()

    with default when default != nil <- Hub.idle_reminders(),
         # the hub made its socket: that file's owner is this user
         {:ok, %File.Stat{uid: uid}} <- File.lstat(socket),
         nil <- reminders(socket, uid) do
      default
    else
      chosen -> chosen == true
    end
  end

  @doc "What was chosen for reminders: true, false, nil (nothing), or `{:refused, why}`: not read."
  def reminders(socket, uid) do
    folder = dir(socket)

    case text(folder, Path.join(folder, "reminders"), uid) do
      {:ok, text} -> String.trim(text) == "on"
      {:error, :enoent} -> nil
      refused -> refused
    end
  end

  @doc """
  The text of one of those files, `{:error, :enoent}`, or `{:refused, why}`: the file and its
  folder must be this user's (`uid`) and not writable by group or others, the file a regular one.
  """
  def text(folder, file, uid) do
    with :ok <- private_dir(folder, uid),
         {:ok, %File.Stat{type: :regular, uid: ^uid, mode: mode}} <- File.lstat(file),
         0 <- Bitwise.band(mode, 0o022),
         {:ok, text} <- File.read(file) do
      {:ok, text}
    else
      {:error, :enoent} -> {:error, :enoent}
      {:refused, why} -> {:refused, why}
      {:error, reason} -> {:refused, "#{file}: cannot be read (#{:file.format_error(reason)})"}
      {:ok, %File.Stat{type: :regular}} -> {:refused, "#{file} is owned by another user"}
      {:ok, %File.Stat{}} -> {:refused, "#{file} is not a regular file"}
      _mode -> {:refused, "#{file} is writable by group or others"}
    end
  end

  defp private_dir(folder, uid) do
    case File.stat(folder) do
      {:error, :enoent} ->
        {:error, :enoent}

      {:ok, %File.Stat{type: :directory, uid: owner, mode: mode}} ->
        cond do
          owner not in [uid, 0] -> {:refused, "#{folder} is owned by another user"}
          Bitwise.band(mode, 0o022) != 0 -> {:refused, "#{folder} is writable by group or others"}
          true -> :ok
        end

      {:ok, _} ->
        {:refused, "#{folder} is not a folder"}

      {:error, reason} ->
        {:refused, "#{folder}: cannot be checked (#{:file.format_error(reason)})"}
    end
  end
end
