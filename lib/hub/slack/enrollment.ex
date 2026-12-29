defmodule Hub.Slack.Enrollment do
  @moduledoc false
  import Ecto.Query
  alias Hub.{Endpoint, Event, PersonBridge}
  alias Hub.Slack.{Store, Threads}

  # Only the supervisor's single owner creates, restores or removes this pair.
  # The ledger anchor is written last. Neither a partial write nor a stale copy
  # of one file can authorize a connection on startup.
  def create(dir, msg, route, transport) do
    with %Endpoint{kind: "session", harness: "person", secret_hash: hash} = person <-
           Hub.repo().get_by(Endpoint, name: msg["person"]),
         secret when is_binary(secret) and byte_size(secret) == 43 <- msg["secret"],
         true <-
           :crypto.hash_equals(hash, Base.encode16(:crypto.hash(:sha256, secret), case: :lower)),
         :ok <- ensure_directory(dir),
         true <-
           Enum.all?(
             ~w(tokens enrollment),
             &(File.lstat(Path.join(dir, &1)) == {:error, :enoent})
           ) do
      generation = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      expires = if days = msg["days"], do: System.system_time(:millisecond) + days * 86_400_000

      grant = %{
        person: person.name,
        reader_id: person.id,
        reader_hash: hash,
        callers: msg["callers"],
        floor: Hub.repo().aggregate(Event, :max, :id) || 0,
        generation: generation,
        expires: expires,
        digest: :crypto.hash(:sha256, token)
      }

      credentials = %{bot_token: msg["bot_token"], app_token: msg["app_token"], token: token}
      saved = :erlang.term_to_binary({grant, route})
      tokens = :erlang.term_to_binary(credentials)
      Store.create(Path.join(dir, generation), Threads.binding(token, route))
      private_write(Path.join(dir, "enrollment"), saved)
      private_write(Path.join(dir, "tokens"), tokens)
      Hub.log(nil, "bridge_enrolled", actor(), fingerprint(saved, tokens))
      restore(dir, transport)
    else
      _ -> {:error, :registration_or_files}
    end
  end

  def restore(dir, transport) do
    # Load the code declaring the route keys before decoding on a fresh VM.
    Code.ensure_loaded!(Hub.Slack.Chat)

    with :ok <- private(dir, :directory, 0o700),
         {:ok, saved} <- read(dir, "enrollment"),
         {:ok, tokens} <- read(dir, "tokens"),
         %{kind: "bridge_enrolled", body: expected} <- latest(),
         true <- expected == fingerprint(saved, tokens),
         {grant, route} <- :erlang.binary_to_term(saved, [:safe]),
         true <- PersonBridge.registered?(grant),
         true <- is_nil(grant.expires) or grant.expires > System.system_time(:millisecond),
         credentials = :erlang.binary_to_term(tokens, [:safe]),
         folder = Path.join(dir, grant.generation),
         :ok <- private(folder, :directory, 0o700),
         path = Path.join(folder, "bridge.db"),
         :ok <- private(path, :regular, 0o600),
         :ok <- Store.own(path, Threads.binding(credentials.token, route), fn _ -> :ok end) do
      config =
        Map.merge(credentials, %{
          route: route,
          path: path,
          transport: transport,
          adapter: Hub.Slack.Chat
        })

      {:ok, Map.put(grant, :clock, &DateTime.utc_now/0), config}
    else
      {:error, :busy} -> {:error, :store_busy}
      _ -> {:error, :invalid_enrollment}
    end
  end

  def present?(dir) do
    File.lstat(dir) != {:error, :enoent} and
      (private(dir, :directory, 0o700) != :ok or
         Enum.any?(~w(tokens enrollment), &(File.lstat(Path.join(dir, &1)) != {:error, :enoent})))
  end

  def revoke(dir) do
    if present?(dir) do
      with :ok <- private(dir, :directory, 0o700),
           :ok <- remove(Path.join(dir, "tokens")) do
        Hub.log(nil, "bridge_revoked", actor(), nil)
        remove(Path.join(dir, "enrollment"))
      end
    else
      :ok
    end
  end

  defp remove(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      _ -> {:error, :files}
    end
  end

  defp ensure_directory(dir) do
    case File.mkdir(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, :eexist} -> private(dir, :directory, 0o700)
      error -> error
    end
  end

  defp private(path, type, permissions) do
    case File.lstat(path) do
      {:ok, %{type: ^type, mode: mode, links: n}}
      when Bitwise.band(mode, 0o7777) == permissions and (type == :directory or n == 1) ->
        :ok

      _ ->
        {:error, :files}
    end
  end

  defp read(dir, name) do
    path = Path.join(dir, name)
    with :ok <- private(path, :regular, 0o600), do: File.read(path)
  end

  defp private_write(path, bytes) do
    File.open!(path, [:write, :binary, :exclusive], fn file ->
      File.chmod!(path, 0o600)
      :ok = IO.binwrite(file, bytes)
      :ok = :file.sync(file)
    end)
  end

  defp actor, do: %{kind: "hub", principal: "slack"}
  defp fingerprint(saved, tokens), do: Base.encode16(:crypto.hash(:sha256, [saved, tokens]))

  defp latest do
    Hub.repo().one(
      from e in Event,
        where: e.kind in ["bridge_enrolled", "bridge_revoked"],
        order_by: [desc: e.id],
        limit: 1
    )
  end
end
