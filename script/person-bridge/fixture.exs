defmodule PersonBridge.Fixture do
  @moduledoc false
  # Test owner, separate from the live enrollment and its Slack credentials.
  alias Hub.{Endpoint, PersonBridge}

  def enroll(person, caller, session, questions, ttl_ms \\ 60_000, clock \\ &DateTime.utc_now/0)
      when is_binary(session) and (is_nil(ttl_ms) or (is_integer(ttl_ms) and ttl_ms >= 0)) do
    %{kind: "session", harness: "person"} = reader = Hub.repo().get_by!(Endpoint, name: person)
    %{kind: "session"} = writer = Hub.repo().get_by!(Endpoint, name: caller)
    true = session in Hub.Presence.numbers(caller)
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    scope = %{
      digest: :crypto.hash(:sha256, token),
      generation: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
      floor: Hub.repo().aggregate(Hub.Event, :max, :id) || 0,
      clock: clock,
      expires: if(ttl_ms, do: System.system_time(:millisecond) + ttl_ms),
      person: person,
      reader_id: reader.id,
      reader_hash: reader.secret_hash,
      caller: caller,
      writer_id: writer.id,
      writer_hash: writer.secret_hash,
      session: session
    }

    scope =
      case questions do
        {:callers, names} -> Map.put(scope, :callers, names)
        texts -> Map.put(scope, :questions, Enum.map(texts, &:crypto.hash(:sha256, &1)))
      end

    with {:ok, _} <- locked(fn -> start(scope) end), do: {:ok, token}
  end

  # Keep the latest-anchor check and installation in one critical section with
  # revocation. This test fixture has exactly one owner per VM.
  defp locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  # The anchor binds the exact file, including its absolute expiry and both
  # registration hashes, to this ledger. Neither side stores the bearer.
  def save(dir), do: locked(fn -> save_locked(dir) end)

  defp save_locked(dir) do
    [{:grant, scope}] = :ets.lookup(PersonBridge, :grant)
    file = Path.join(dir, "enrollment")
    data = :erlang.term_to_binary(Map.delete(scope, :clock))
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    File.write!(file, data, [:exclusive])
    File.chmod!(file, 0o600)
    Hub.log(nil, "bridge_enrolled", %{kind: "hub", principal: "fixture"}, fingerprint(data))
    file
  end

  def restore(file), do: locked(fn -> restore_locked(file) end)

  defp restore_locked(file) do
    with {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o777) == 0o600 <-
           File.lstat(file),
         {:ok, data} <- File.read(file),
         %{kind: "bridge_enrolled", body: hash} <- latest(),
         true <- fingerprint(data) == hash,
         scope = :erlang.binary_to_term(data, [:safe]),
         true <- is_nil(scope.expires) or scope.expires > System.system_time(:millisecond),
         true <- Hub.PersonBridge.registered?(scope) do
      start(Map.put(scope, :clock, &DateTime.utc_now/0))
    else
      _ -> {:error, :invalid_enrollment}
    end
  end

  def revoke do
    locked(fn ->
      Supervisor.terminate_child(Hub.Supervisor, PersonBridge)
      Hub.log(nil, "bridge_revoked", %{kind: "hub", principal: "fixture"}, nil)
    end)
  end

  defp fingerprint(data), do: Base.encode16(:crypto.hash(:sha256, data))

  defp latest do
    import Ecto.Query

    Hub.repo().one(
      from e in Hub.Event,
        where: e.kind in ["bridge_enrolled", "bridge_revoked"],
        order_by: [desc: e.id],
        limit: 1
    )
  end

  defp start(scope) do
    init = fn ->
      :ets.new(PersonBridge, [:named_table, :protected])
      :ets.insert(PersonBridge, [{scope.person, scope}, {:grant, scope}])
      :ok
    end

    child = Supervisor.child_spec({Agent, init}, id: PersonBridge, restart: :temporary)

    Supervisor.start_child(Hub.Supervisor, child)
  end

  # No attach, retry or fallback, even on an older daemon's rejection.
  def page(token, overrides \\ %{}) do
    request(token, Map.merge(%{"op" => "list", "after" => 0, "limit" => 2}, overrides))
  end

  def request(token, fields) do
    frame = %{"type" => "person_bridge", "version" => 1, "grant" => token}

    {:ok, socket} =
      :gen_tcp.connect(
        {:local, Hub.Socket.socket_path()},
        0,
        [:binary, active: false, packet: :line, buffer: 2_000_000],
        5_000
      )

    try do
      :ok = :gen_tcp.send(socket, [JSON.encode!(Map.merge(frame, fields)), "\n"])
      {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
      {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)
      JSON.decode!(line)
    after
      :gen_tcp.close(socket)
    end
  end
end
