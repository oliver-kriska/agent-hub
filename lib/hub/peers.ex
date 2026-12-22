defmodule Hub.Peers do
  @moduledoc """
  Hub-to-hub links between machines, carried by Rex (`client.perform`). Internal network only:
  each hub connects to its own Rex server (unix socket) and declares the action
  `agent_hub`; to reach another machine it opens a caller-only connection to that machine's
  Rex server (Rex's built-in Tailscale, owner-only by default). No port of our own is opened.

  Config (`config :hub, :hub`):

      rex: [enabled: true, endpoint: "unix:///…/rex/server.sock", label: "agent-hub@mini",
            allow: [%{"transport" => "unix", "uid" => 501}, %{"login" => "me@…"}]],
      peers: [%{host: "air", rex: "https://air-rex.<tailnet>.ts.net", label: "agent-hub@air",
                allow: %{"node" => "air"}}]

  Incoming actions are accepted only from principals matching `allow` (server-stamped by
  Rex, so they cannot be forged; default: this OS user over the local socket). A `request`
  or `answer` claiming to come from host H is accepted only if H is a configured peer AND
  the Rex-stamped principal matches that peer's own `allow` rule: the host is bound to a
  principal, never taken from the payload alone. A peer without `allow` can be called but
  cannot send to us. Messages: `directory`, `request` (open a call here, for a local
  endpoint only: hubs do not relay), `answer` (close a call we sent). Requests are
  idempotent per (host, call id); retries are ours.

  Fails closed: a peer with an invalid `rex` URL is refused at boot (logged) and its calls
  fail; peering configured but not enabled fails calls instead of retrying for a day.
  """
  use GenServer
  import Ecto.Query
  require Logger

  @action "agent_hub"
  @timeout 15_000

  # ---------------------------------------------------------------- config

  def peers do
    for p <- Hub.config()[:peers] || [] do
      p = Map.new(p, fn {k, v} -> {to_string(k), v} end)
      Map.put_new(p, "label", "agent-hub@#{p["host"]}")
    end
  end

  def peer(host), do: Enum.find(peers(), &(&1["host"] == host))
  defp rex_config, do: Hub.config()[:rex] || []
  def enabled?, do: Keyword.get(rex_config(), :enabled, false)
  def label, do: Keyword.get(rex_config(), :label) || "agent-hub@#{Hub.host()}"

  defp transport, do: Hub.config()[:peer_transport] || __MODULE__

  def resolve(name, host) do
    cond do
      peer(host) == nil ->
        known = peers() |> Enum.map(& &1["host"]) |> Enum.join(", ")

        {:error,
         "unknown host #{inspect(host)} (known peers: #{if known == "", do: "none", else: known})"}

      not Regex.match?(Hub.name_format(), name) ->
        {:error, "invalid endpoint name #{inspect(name)}"}

      true ->
        {:ok, %{kind: "peer", name: "#{name}@#{host}"}}
    end
  end

  @doc "Remote endpoints (`name@host`), asked live with a short timeout; unreachable peers are listed as such."
  def directory do
    peers()
    |> Task.async_stream(
      fn p ->
        case transport().perform(p["host"], %{"op" => "directory"}) do
          {:ok, %{"endpoints" => list}} when is_list(list) ->
            # Another machine's text ends up in agent prompts: names must be endpoint names,
            # everything else is short plain text.
            for e <- list,
                is_map(e),
                is_binary(e["name"]),
                Regex.match?(Hub.name_format(), e["name"]) do
              %{
                name: "#{e["name"]}@#{p["host"]}",
                kind: "peer",
                remote_kind: clip(e["kind"], 20),
                description: clip(e["description"], 200),
                harness: clip(e["harness"], 40),
                host: p["host"],
                online: e["online"] == true
              }
            end

          other ->
            [
              %{
                name: "*@#{p["host"]}",
                kind: "peer",
                host: p["host"],
                online: false,
                description: "peer hub unreachable: #{short(other)}"
              }
            ]
        end
      end,
      timeout: 5_000,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, list} -> list
      _ -> []
    end)
  end

  defp clip(text, max) when is_binary(text),
    do: text |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/u, " ") |> String.slice(0, max)

  defp clip(_, _), do: nil

  # a peer's own error text: one clipped line, as its other fields
  defp short({:error, %{message: m}}), do: clip(m, 200)
  defp short({:error, %{"message" => m}}), do: clip(m, 200)
  defp short(other), do: inspect(other) |> String.slice(0, 120)

  # ---------------------------------------------------------------- outgoing

  @doc "Send one message to a peer hub. Transport behaviour: `{:ok, map} | {:error, term}`."
  def perform(host, payload) do
    case peer(host) do
      nil ->
        {:error, %{code: "unknown_peer", message: "no peer #{host}"}}

      p ->
        case GenServer.whereis(__MODULE__) do
          nil ->
            {:error, %{code: "disabled", message: "Rex peering is not enabled on this hub"}}

          _ ->
            # Peers looks up or starts a Rex client here and does no database work, so a busy
            # database does not slow this call.
            with {:ok, client} <- GenServer.call(__MODULE__, {:client, p}, @timeout) do
              Hub.Rex.Client.perform(client, p["label"], @action, payload, @timeout)
            end
        end
    end
  end

  def send_request(call) do
    [name, host] = String.split(call.to_name, "@", parts: 2)

    transport().perform(host, %{
      "op" => "request",
      "call_id" => call.id,
      "from" => call.from_name,
      "from_kind" => call.from_kind,
      "from_host" => Hub.host(),
      "to" => name,
      "body" => call.body,
      "hop" => call.hop
    })
  end

  def send_answer(call) do
    transport().perform(call.origin_host, %{
      "op" => "answer",
      "call_id" => call.origin_call_id,
      "status" => call.status,
      "answer" => call.answer,
      "answer_from" => call.answer_from,
      "from_host" => Hub.host()
    })
  end

  # ---------------------------------------------------------------- incoming

  @doc "Rex action handler (also called directly by tests and the fake transport)."
  def handle_action(@action, args, requester) do
    with :ok <- authorize(requester),
         {:ok, result} <- handle_op(args, requester["principal"]) do
      {:ok, result}
    else
      {:error, code, message} -> {:error, code, message}
    end
  end

  def handle_action(action, _args, _requester),
    do: {:error, "not_supported", "unknown action #{action}"}

  # An endpoint's description (it can be a person's words, as an Amp thread's title is), a
  # session's folder and what waits for it (`agents`) stay on this machine: not in this list.
  defp handle_op(%{"op" => "directory"}, _principal) do
    endpoints =
      for e <- elem(Hub.listing(local_only: true), 0),
          do: Map.take(e, [:name, :kind, :harness, :online])

    {:ok, %{"endpoints" => endpoints, "host" => Hub.host()}}
  end

  defp handle_op(%{"op" => "request", "from_host" => host} = a, principal) do
    with :ok <- known(host, principal),
         :ok <- valid_request(a) do
      # one request of a host at a time, from the look-up to the insert: Rex runs each request
      # in a task of its own, and a host's concurrent requests would otherwise all count the
      # same open calls and pass the quota together (a repeated `call_id` then also gets the
      # first one's call back, not the unique index's error)
      per_host(host, fn -> peer_request(a, host) end)
    end
  end

  defp handle_op(%{"op" => "answer", "from_host" => host, "call_id" => id} = a, principal)
       when is_integer(id) do
    with :ok <- known(host, principal) do
      repo = Hub.repo()

      case Hub.call_id?(id) && repo.get(Hub.Call, id) do
        %Hub.Call{to_kind: "peer", to_name: to} = call ->
          if String.ends_with?(to, "@" <> host) do
            text =
              case Hub.check_body(a["answer"] || "(no text)", "the answer") do
                {:ok, text} -> text
                {:error, reason} -> "#{host}'s answer was refused: #{reason}"
              end

            answer = %{
              text: text,
              from: "#{answerer(a["answer_from"])}@#{host}",
              via: "rex:#{host}",
              status:
                if(a["status"] in Hub.Call.closed_statuses(), do: a["status"], else: "answered")
            }

            # Idempotent: a retried answer to a call that is already closed is accepted, but
            # only a close that happened now is handed back.
            case Ecto.Multi.new()
                 |> Hub.answer_multi(:answer, call.id, answer)
                 |> repo.transaction() do
              {:ok, _} ->
                Hub.dispatch_async(call.id)
                {:ok, %{"accepted" => true}}

              {:error, :answer, {:not_open, status}, _} ->
                {:ok, %{"accepted" => true, "already" => status}}
            end
          else
            {:error, "refused", "call #{id} was not sent to #{host}"}
          end

        _ ->
          {:error, "not_found", "no call #{id} sent to #{host}"}
      end
    end
  end

  defp handle_op(_, _), do: {:error, "bad_request", "unknown or malformed op"}

  defp peer_request(a, host) do
    repo = Hub.repo()

    case repo.get_by(Hub.Call, origin_host: host, origin_call_id: a["call_id"]) do
      %Hub.Call{} = existing ->
        {:ok, %{"accepted" => true, "call_id" => existing.id}}

      nil ->
        open_from_host(repo, host)
        |> Kernel.>=(Hub.max_open_calls())
        |> if(do: refuse_busy(host), else: open_peer_call(a, host))
    end
  end

  # `fun` while no other request of `host` runs it, on this node only
  defp per_host(host, fun),
    do: :global.trans({{__MODULE__, :request, host}, self()}, fun, [node()])

  # Reaches prompts ("Answer from agent NAME") and event meta: an endpoint name or "hub".
  defp answerer(name) when is_binary(name) do
    if Regex.match?(Hub.name_format(), name), do: name, else: "hub"
  end

  defp answerer(_), do: "hub"

  defp refuse_busy(host),
    do:
      {:ok,
       %{
         "accepted" => false,
         "error" => "too many open calls from #{host} (#{Hub.max_open_calls()}); wait for answers"
       }}

  defp open_from_host(repo, host) do
    repo.aggregate(
      from(c in Hub.Call,
        where: c.origin_host == ^host and c.status in ^Hub.Call.open_statuses()
      ),
      :count
    )
  end

  defp open_peer_call(a, host) do
    attrs = %{
      from: %{name: "#{a["from"]}@#{host}", kind: "peer", via: "rex:#{host}"},
      to: a["to"],
      body: a["body"],
      hop: a["hop"],
      origin_host: host,
      origin_call_id: a["call_id"]
    }

    case Hub.call(attrs, dispatch: :async) do
      {:ok, call} -> {:ok, %{"accepted" => true, "call_id" => call.id}}
      {:error, reason} -> {:ok, %{"accepted" => false, "error" => reason}}
    end
  end

  # The claimed host must be a configured peer whose own `allow` rule matches the principal
  # Rex stamped on this message: otherwise any allowed client could speak as any host.
  defp known(host, principal) do
    case peer(host) do
      nil ->
        {:error, "refused", "#{host} is not a configured peer"}

      %{"allow" => rule} when is_map(rule) and map_size(rule) > 0 ->
        if matches?(rule, principal),
          do: :ok,
          else: {:error, "refused", "principal is not #{host}'s (peer allow rule)"}

      _ ->
        {:error, "refused",
         "peer #{host} has no allow rule binding it to a Rex principal; it cannot send to us"}
    end
  end

  defp valid_request(a) do
    to = a["to"]

    cond do
      # the peer's own call id, kept as `origin_call_id`: one the database can hold
      not Hub.call_id?(a["call_id"]) ->
        {:error, "bad_request", "call_id must be a positive integer"}

      not (is_integer(a["hop"]) and a["hop"] >= 1) ->
        {:error, "bad_request", "hop must be a positive integer"}

      not (is_binary(a["from"]) and Regex.match?(Hub.name_format(), a["from"])) ->
        {:error, "bad_request", "from must be an endpoint name"}

      is_binary(to) and String.contains?(to, "@") and
          not String.ends_with?(to, "@" <> Hub.host()) ->
        {:error, "refused", "this hub does not relay to other hosts"}

      true ->
        :ok
    end
  end

  defp matches?(rule, principal) when is_map(rule) and map_size(rule) > 0 and is_map(principal),
    do: Enum.all?(rule, fn {k, v} -> v != nil and Map.get(principal, to_string(k)) == v end)

  defp matches?(_, _), do: false

  @doc "Is this Rex-stamped principal allowed to talk to us?"
  def authorize(%{"principal" => principal}) when is_map(principal) do
    allow = Keyword.get(rex_config(), :allow) || default_allow()

    if Enum.any?(allow, &matches?(&1, principal)),
      do: :ok,
      else: {:error, "refused", "principal not allowed"}
  end

  def authorize(_), do: {:error, "refused", "no principal"}

  # Without a configured `allow`: this machine's own user over the unix socket. If the uid
  # cannot be read, nobody matches and the action is refused instead of crashing.
  defp default_allow do
    uid_rule(System.cmd("/usr/bin/id", ["-u"]))
  rescue
    e in ErlangError -> uid_rule({:error, e})
  end

  @doc false
  def uid_rule({out, 0}) when is_binary(out) do
    case Integer.parse(String.trim(out)) do
      {uid, ""} -> [%{"transport" => "unix", "uid" => uid}]
      _ -> uid_rule({:error, "unexpected output #{inspect(out)}"})
    end
  end

  def uid_rule(failure) do
    Logger.warning("hub peering: cannot read this user's uid (#{inspect(failure)}); refusing")
    []
  end

  # ---------------------------------------------------------------- process

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Peers whose `rex` URL cannot be used, with the reason (checked at boot)."
  def invalid_peers do
    for p <- peers(), reason = invalid(p), do: {p["host"], reason}
  end

  defp invalid(%{"rex" => rex}) when is_binary(rex) do
    case Hub.Rex.Client.parse_endpoint(rex) do
      {:ok, endpoint} -> plaintext(endpoint, rex)
      {:error, _} -> "invalid rex endpoint #{inspect(rex)}"
    end
  end

  defp invalid(_), do: "no rex endpoint"

  defp plaintext(endpoint, rex) do
    case Hub.Rex.Client.check_transport(
           endpoint,
           Keyword.get(rex_config(), :allow_plaintext) == true
         ) do
      :ok ->
        nil

      {:error, _} ->
        "plain http to another machine (#{rex}): use https, or set rex: [allow_plaintext: true]"
    end
  end

  @impl true
  def init(_opts) do
    # A client that dies (or fails to start) must not take the peering process with it.
    Process.flag(:trap_exit, true)

    for {host, reason} <- invalid_peers(),
        do: Logger.error("hub peer #{host} disabled: #{reason}")

    endpoint = Keyword.get(rex_config(), :endpoint)
    {:ok, %{endpoint: endpoint, local: start_local(endpoint), clients: %{}}}
  end

  @reconnect_ms 30_000

  defp start_local(endpoint) do
    parsed = endpoint && Hub.Rex.Client.parse_endpoint(endpoint)
    plain = with {:ok, p} <- parsed, do: plaintext(p, endpoint)

    case parsed do
      {:ok, _} when is_binary(plain) ->
        Logger.error("hub peering: local rex endpoint refused: #{plain}")
        {:error, plain}

      {:ok, _} ->
        start_client(
          endpoint: endpoint,
          label: label(),
          actions: [
            %{
              name: @action,
              title: "Agent hub",
              args: %{"type" => "object", "properties" => %{"op" => %{"type" => "string"}}}
            }
          ],
          handler: {__MODULE__, :handle_action, []}
        )

      _ ->
        Logger.error("hub peering: invalid local rex endpoint #{inspect(endpoint)}")
        {:error, "invalid local rex endpoint"}
    end
  end

  defp start_client(opts) do
    case Hub.Rex.Client.start_link(opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, inspect(reason)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @impl true
  def handle_call({:client, %{"rex" => rex}}, _from, %{endpoint: rex} = state),
    do: {:reply, bad_config(state.local), state}

  def handle_call({:client, p}, _from, state) do
    with nil <- invalid(p),
         nil <- Map.get(state.clients, p["rex"]) do
      case start_client(endpoint: p["rex"], label: "#{label()}-caller") do
        {:ok, pid} -> {:reply, {:ok, pid}, put_in(state.clients[p["rex"]], pid)}
        {:error, reason} -> {:reply, bad_config({:error, reason}), state}
      end
    else
      pid when is_pid(pid) -> {:reply, {:ok, pid}, state}
      reason -> {:reply, bad_config({:error, "peer #{p["host"]}: #{reason}"}), state}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, state) do
    clients = Map.reject(state.clients, fn {_, p} -> p == pid end)

    local =
      if state.local == {:ok, pid} do
        Logger.warning("hub peering: local Rex client exited (#{inspect(reason)}); reconnecting")
        Process.send_after(self(), :reconnect_local, @reconnect_ms)
        {:error, "local Rex client exited: #{inspect(reason)}"}
      else
        state.local
      end

    {:noreply, %{state | clients: clients, local: local}}
  end

  def handle_info(:reconnect_local, state) do
    local = start_local(state.endpoint)

    if match?({:error, _}, local) and state.endpoint,
      do: Process.send_after(self(), :reconnect_local, @reconnect_ms)

    {:noreply, %{state | local: local}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp bad_config({:ok, pid}), do: {:ok, pid}
  defp bad_config({:error, reason}), do: {:error, %{code: "bad_config", message: reason}}
end

defmodule Hub.Adapter.Peer do
  @moduledoc "Endpoints on another machine's hub (`name@host`), through `Hub.Peers`."
  @behaviour Hub.Adapter

  @impl true
  def deliver_request(call) do
    case Hub.Peers.send_request(call) do
      {:ok, %{"accepted" => true}} ->
        :ok

      {:ok, %{"accepted" => false, "error" => e}} ->
        {:error, "refused by #{host(call.to_name)}: #{e}"}

      {:error, %{code: code} = e}
      when code in ["refused", "unknown_peer", "disabled", "bad_config"] ->
        {:error, e[:message]}

      other ->
        {:retry, other}
    end
  end

  @impl true
  def deliver_answer(call) do
    case Hub.Peers.send_answer(call) do
      {:ok, %{"accepted" => true}} ->
        :ok

      {:error, %{code: code} = e}
      when code in ["refused", "not_found", "unknown_peer", "disabled", "bad_config"] ->
        {:error, e[:message]}

      other ->
        {:retry, other}
    end
  end

  defp host(name), do: name |> String.split("@") |> List.last()
end
