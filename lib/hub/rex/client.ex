defmodule Hub.Rex.Client do
  @moduledoc """
  A Rex control API client (`/api/control`, subprotocol `rex.control.v1`).

  One process owns one WebSocket to one Rex server. It can:

    * declare actions (`client.keymap`) that other Rex clients call with
      `client.perform`; each `client_perform_requested` event runs the
      `:handler` in a task and is answered with `client.reply`
    * call actions of other clients on the same server with `perform/5`
    * send any control API request with `request/4`

  ## Options

    * `:endpoint` (required) - `"unix:///abs/path.sock"` (percent-encoding is
      decoded, as in `$REX_SERVER`), `"http://host:port"` or `"https://host"`
    * `:name` - GenServer name
    * `:label` - client label shown in Rex and used by `target.resolve`
    * `:client_name` - program name in the hello (default `"agent-hub"`)
    * `:actions` - list of `%{name: ..., title: ..., args: json_schema}`
    * `:handler` - `{module, function, extra_args}`, called as
      `apply(module, function, [action, args, requester | extra_args])`, returning
      `{:ok, map}` or `{:error, code, message}`. `nil` makes the client caller-only:
      it declares no actions and answers every perform with `not_supported`.
    * `:handler_timeout` - ms before a running handler is killed (default 30_000,
      the longest a Rex caller ever waits)

  ## Protocol facts that shape this module

    * Rex closes the sender's connection (1009) on a frame larger than the
      welcome's `max_message_bytes`, so every outgoing frame is capped at
      `#{900_000}` bytes and refused locally with code `too_large`.
    * Mint does not answer pings itself; this process sends the pongs.
    * The reconnect token is a secret: it is kept in state only and never logged.
      A client that only declared actions ends on the server as soon as its socket
      drops, so after a reconnect it usually gets a new client id. Callers should
      address hubs by label.
    * `client.perform` waits at most 30 s once the request reaches the front of the
      target's FIFO line; time spent waiting in line is not counted, so the local
      deadline adds a margin on top of `timeout_ms`.
  """

  use GenServer

  require Logger

  @api_revision 8
  @subprotocol "rex.control.v1"
  @control_path "/api/control"
  @max_frame_bytes 900_000
  # The least frame limit taken from a server's welcome: under it not even a short error reply
  # fits, and a reply that cannot be sent at all is only logged.
  @min_frame_bytes 4_096
  # A perform event's call id is echoed in every reply: a longer one is not answered.
  @max_call_id_bytes 256
  @hello_timeout 10_000
  @ping_interval 60_000
  @backoff_min 1_000
  @backoff_max 30_000
  @resolve_timeout 5_000
  @perform_max_ms 30_000
  @perform_margin_ms 5_000
  @version "0.1.11"

  @type endpoint ::
          {:unix, String.t()}
          | {:http, String.t(), :inet.port_number()}
          | {:https, String.t(), :inet.port_number()}
  @type rex_error :: %{
          required(:code) => String.t(),
          required(:message) => String.t(),
          optional(:status) => integer()
        }

  defmodule State do
    @moduledoc false
    defstruct [
      :endpoint,
      :label,
      :client_name,
      :handler,
      :handler_timeout,
      :task_sup,
      :conn,
      :ref,
      :websocket,
      :upgrade,
      :client_id,
      :reconnect_token,
      :hello_timer,
      :ping_timer,
      actions: [],
      status: :disconnected,
      max_bytes: 900_000,
      next_id: 1,
      pending: %{},
      tasks: %{},
      gen: 0,
      backoff: 1_000,
      failures: 0,
      unanswered_pings: 0
    ]
  end

  ## Public API

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__)),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  # The default 5 s timeout here and in `request/4` is safe with a busy database: this
  # process does no database work itself (request handlers run in their own tasks).
  @doc "True once the welcome has arrived on the current connection."
  @spec connected?(GenServer.server()) :: boolean()
  def connected?(server), do: GenServer.call(server, :connected?)

  @doc """
  Sends one control API request and waits for its response.

  Returns `{:ok, payload}`, `{:error, rex_error}` (Rex's own error, or a local
  `too_large`, `timeout` or `disconnected`) or `{:error, :not_connected}`.
  """
  @spec request(GenServer.server(), String.t(), map() | nil, non_neg_integer()) ::
          {:ok, term()} | {:error, rex_error() | :not_connected}
  def request(server, method, payload, timeout_ms) when is_binary(method) do
    GenServer.call(server, {:request, method, payload, timeout_ms}, timeout_ms + 1_000)
  end

  @doc """
  Performs `action` on another client of the same Rex server.

  `target` is a `"client:<uuid>"` id or a label; labels are resolved with
  `target.resolve` on every call, so a reconnected hub is found under its new id.
  Returns `{:ok, result}` where `result` is what the target replied (`nil` if it
  replied null), `{:error, rex_error}` or `{:error, :not_connected}`.
  """
  @spec perform(GenServer.server(), String.t(), String.t(), map() | nil, pos_integer()) ::
          {:ok, term()} | {:error, rex_error() | :not_connected}
  def perform(server, target, action, args, timeout_ms \\ 10_000)
      when is_binary(target) and is_binary(action) do
    server_timeout = min(timeout_ms, @perform_max_ms)

    payload =
      %{"client_id" => nil, "action" => action, "timeout_ms" => server_timeout}
      |> maybe_put("args", args)

    with {:ok, client_id} <- resolve_target(server, target),
         {:ok, response} <-
           request(
             server,
             "client.perform",
             %{payload | "client_id" => client_id},
             timeout_ms + @perform_margin_ms
           ) do
      {:ok, response_field(response, "result")}
    end
  end

  defp resolve_target(_server, "client:" <> _ = client_id), do: {:ok, client_id}

  defp resolve_target(server, label) do
    with {:ok, payload} <-
           request(
             server,
             "target.resolve",
             %{"kinds" => ["client"], "queries" => [label]},
             @resolve_timeout
           ) do
      resolution(payload, label)
    end
  end

  @doc false
  def resolution(%{"results" => [result | _]}, label) do
    case result do
      %{"status" => "resolved", "target" => %{"client_id" => client_id}}
      when is_binary(client_id) ->
        {:ok, client_id}

      %{"status" => "ambiguous"} ->
        {:error,
         %{code: "ambiguous", message: "more than one Rex client is labelled #{inspect(label)}"}}

      _ ->
        {:error, %{code: "not_found", message: "no Rex client is labelled #{inspect(label)}"}}
    end
  end

  def resolution(_payload, label),
    do: {:error, %{code: "not_found", message: "no Rex client is labelled #{inspect(label)}"}}

  ## Pure protocol helpers

  @doc """
  Parses an endpoint string.

      iex> Hub.Rex.Client.parse_endpoint("unix:///tmp/rex%20dir/server.sock")
      {:ok, {:unix, "/tmp/rex dir/server.sock"}}

      iex> Hub.Rex.Client.parse_endpoint("http://mini:7297")
      {:ok, {:http, "mini", 7297}}
  """
  @spec parse_endpoint(String.t()) :: {:ok, endpoint()} | {:error, :invalid_endpoint}
  def parse_endpoint(endpoint) when is_binary(endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: "unix", host: host, path: "/" <> _ = path} when host in [nil, ""] ->
        {:ok, {:unix, URI.decode(path)}}

      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, {String.to_existing_atom(scheme), host, port}}

      _ ->
        {:error, :invalid_endpoint}
    end
  end

  def parse_endpoint(_), do: {:error, :invalid_endpoint}

  @doc """
  Plain http (`ws://`) only to this machine: to another one it carries the reconnect token,
  requests and answers in the clear. `allow_plaintext` (the user's `rex:` setting) lifts that.
  """
  @spec check_transport(endpoint(), boolean()) :: :ok | {:error, :plaintext_remote}
  def check_transport({:http, host, _port}, false),
    do: if(loopback?(host), do: :ok, else: {:error, :plaintext_remote})

  def check_transport(_endpoint, _allow), do: :ok

  defp loopback?("localhost"), do: true

  defp loopback?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  @doc "Builds the hello frame. The token is included only when present."
  @spec hello_frame(String.t(), String.t() | nil, String.t() | nil) :: map()
  def hello_frame(client_name, label, reconnect_token) do
    client =
      %{"kind" => "agent", "name" => client_name, "version" => @version}
      |> maybe_put("label", label)

    %{"type" => "hello", "api_revision" => @api_revision, "client" => client}
    |> maybe_put("reconnect_token", reconnect_token)
  end

  @doc "Builds the `client.keymap` payload that declares `actions`."
  @spec keymap_payload([map()]) :: map()
  def keymap_payload(actions) do
    %{"server_actions" => "none", "actions" => Enum.map(actions, &normalize_action/1)}
  end

  @doc false
  def normalize_action(action) when is_map(action) do
    action
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.put_new("kind", "client")
  end

  @doc """
  JSON-encodes a frame, refusing anything over `max_bytes`.
  """
  @spec encode_frame(map(), pos_integer()) :: {:ok, String.t()} | {:error, rex_error()}
  def encode_frame(frame, max_bytes \\ @max_frame_bytes) do
    case Jason.encode(frame) do
      {:ok, json} when byte_size(json) <= max_bytes ->
        {:ok, json}

      {:ok, json} ->
        {:error,
         %{
           code: "too_large",
           message: "frame is #{byte_size(json)} bytes, the limit is #{max_bytes}"
         }}

      {:error, _} ->
        {:error, %{code: "bad_request", message: "payload is not JSON-encodable"}}
    end
  end

  @doc """
  Decodes one text frame from the server into a tagged tuple.
  """
  @spec decode_message(String.t()) ::
          {:welcome, map()}
          | {:response, String.t(), {:ok, term()} | {:error, rex_error()}}
          | {:event, String.t(), map()}
          | {:other, map()}
          | {:error, :invalid_json}
  def decode_message(text) do
    case Jason.decode(text) do
      {:ok, %{"type" => "welcome"} = welcome} ->
        {:welcome, welcome}

      {:ok, %{"type" => "response", "id" => id, "error" => error}} when is_map(error) ->
        {:response, id, {:error, normalize_error(error)}}

      {:ok, %{"type" => "response", "id" => id} = response} ->
        {:response, id, {:ok, Map.get(response, "payload")}}

      {:ok, %{"type" => "event", "payload" => %{"type" => type} = event}} ->
        {:event, type, Map.get(event, "payload") || %{}}

      {:ok, %{} = other} ->
        {:other, other}

      _ ->
        {:error, :invalid_json}
    end
  end

  @doc false
  def normalize_error(error) do
    base = %{
      code: error_text(Map.get(error, "code") || "internal"),
      message: error_text(Map.get(error, "message") || "")
    }

    case Map.get(error, "status") do
      status when is_integer(status) -> Map.put(base, :status, status)
      _ -> base
    end
  end

  # a server's code or message as text; any other JSON value (an object, a list) as inspected,
  # rather than a raise that drops the link
  defp error_text(v) when is_binary(v), do: v
  defp error_text(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp error_text(v), do: inspect(v, limit: 5, printable_limit: 200)

  @doc """
  Turns a handler's return value into a `client.reply` payload.
  """
  @spec reply_payload(String.t(), term()) :: map()
  def reply_payload(call_id, {:ok, result}) when is_map(result),
    do: %{"call_id" => call_id, "result" => result}

  def reply_payload(call_id, {:error, code, message}) when is_binary(code) and is_binary(message),
    do: %{"call_id" => call_id, "error" => %{"code" => code, "message" => message}}

  def reply_payload(call_id, _other),
    do: reply_payload(call_id, {:error, "internal", "action handler returned an invalid value"})

  ## GenServer

  @impl true
  def init(opts) do
    endpoint =
      case parse_endpoint(Keyword.fetch!(opts, :endpoint)) do
        {:ok, endpoint} -> endpoint
        {:error, _} -> raise ArgumentError, "invalid Rex endpoint: #{inspect(opts[:endpoint])}"
      end

    handler = Keyword.get(opts, :handler)

    actions =
      if handler, do: Enum.map(Keyword.get(opts, :actions, []), &normalize_action/1), else: []

    Process.flag(:trap_exit, true)
    {:ok, task_sup} = Task.Supervisor.start_link()

    state = %State{
      endpoint: endpoint,
      label: Keyword.get(opts, :label),
      client_name: Keyword.get(opts, :client_name, "agent-hub"),
      actions: actions,
      handler: handler,
      handler_timeout: Keyword.get(opts, :handler_timeout, 30_000),
      task_sup: task_sup
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: connect(state)

  @impl true
  def handle_call(:connected?, _from, state), do: {:reply, state.status == :connected, state}

  def handle_call({:request, _method, _payload, _timeout}, _from, %State{status: status} = state)
      when status != :connected do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call({:request, method, payload, timeout}, from, state) do
    case send_request(state, method, payload, from, timeout) do
      {:ok, state} -> {:noreply, state}
      {:error, error, state} -> {:reply, {:error, error}, state}
      {:disconnect, reason, state} -> disconnect(state, reason)
    end
  end

  @impl true
  def handle_info(:connect, state), do: connect(state)

  def handle_info(:hello_timeout, %State{status: status} = state)
      when status in [:upgrading, :hello_sent],
      do: disconnect(%{state | hello_timer: nil}, :hello_timeout)

  def handle_info(:hello_timeout, state), do: {:noreply, state}

  def handle_info(:ping, %State{status: :connected} = state) do
    if state.unanswered_pings >= 2 do
      disconnect(%{state | ping_timer: nil}, :keepalive_timeout)
    else
      state = %{state | unanswered_pings: state.unanswered_pings + 1, ping_timer: schedule_ping()}

      case send_frame(state, {:ping, ""}) do
        {:ok, state} -> {:noreply, state}
        {:error, state, reason} -> disconnect(state, reason)
      end
    end
  end

  def handle_info(:ping, state), do: {:noreply, state}

  def handle_info({:request_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {{from, method, _timer}, pending} ->
        reply_pending(
          from,
          method,
          {:error, %{code: "timeout", message: "no response from Rex in time"}}
        )

        {:noreply, %{state | pending: pending}}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({:handler_timeout, ref}, state) do
    case Map.pop(state.tasks, ref) do
      {{task, call_id, gen, _timer}, tasks} ->
        Process.demonitor(ref, [:flush])
        Task.Supervisor.terminate_child(state.task_sup, task.pid)
        Logger.warning("Rex action handler timed out (call #{log_text(call_id, 80)})")

        send_reply(
          %{state | tasks: tasks},
          gen,
          call_id,
          {:error, "internal", "action handler timed out"}
        )

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, %State{tasks: tasks} = state)
      when is_reference(ref) and is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {{_task, call_id, gen, timer}, tasks} = Map.pop(state.tasks, ref)
    cancel_timer(timer)
    send_reply(%{state | tasks: tasks}, gen, call_id, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %State{tasks: tasks} = state)
      when is_map_key(tasks, ref) do
    {{_task, call_id, gen, timer}, tasks} = Map.pop(state.tasks, ref)
    cancel_timer(timer)

    send_reply(
      %{state | tasks: tasks},
      gen,
      call_id,
      {:error, "internal", "action handler failed"}
    )
  end

  def handle_info({:EXIT, pid, reason}, %State{task_sup: pid} = state), do: {:stop, reason, state}
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, %State{conn: conn} = state) when conn != nil do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        handle_responses(%{state | conn: conn}, responses)

      {:error, conn, reason, _responses} ->
        disconnect(%{state | conn: conn}, reason)

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %State{conn: conn} = state) when conn != nil do
    if state.websocket do
      _ = send_frame(state, :close)
    end

    Mint.HTTP.close(conn)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  ## Connection lifecycle

  defp connect(state) do
    scheme = if match?({:https, _, _}, state.endpoint), do: :wss, else: :ws

    with {:ok, conn} <- open(state.endpoint),
         {:ok, conn, ref} <- upgrade(scheme, conn) do
      timer = Process.send_after(self(), :hello_timeout, @hello_timeout)

      {:noreply,
       %{state | conn: conn, ref: ref, status: :upgrading, upgrade: %{}, hello_timer: timer}}
    else
      {:error, reason} -> connect_failed(state, reason)
    end
  end

  defp open({:unix, path}),
    do: Mint.HTTP.connect(:http, {:local, path}, 0, hostname: "localhost", protocols: [:http1])

  defp open({scheme, host, port}), do: Mint.HTTP.connect(scheme, host, port, protocols: [:http1])

  defp upgrade(scheme, conn) do
    case Mint.WebSocket.upgrade(scheme, conn, @control_path, [
           {"sec-websocket-protocol", @subprotocol}
         ]) do
      {:ok, conn, ref} ->
        {:ok, conn, ref}

      {:error, conn, reason} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end

  defp connect_failed(state, reason) do
    if state.failures == 0 do
      Logger.warning(
        "Rex connect to #{describe(state.endpoint)} failed: #{format_reason(reason)}"
      )
    else
      Logger.debug("Rex connect to #{describe(state.endpoint)} failed: #{format_reason(reason)}")
    end

    {:noreply, schedule_reconnect(%{state | failures: state.failures + 1})}
  end

  defp disconnect(state, reason) do
    if state.status == :connected do
      Logger.info(
        "Rex client #{log_text(state.client_id, 80)} disconnected from #{describe(state.endpoint)}: #{format_reason(reason)}"
      )
    else
      Logger.info(
        "Rex connection to #{describe(state.endpoint)} closed before welcome: #{format_reason(reason)}"
      )
    end

    for {_id, {from, method, timer}} <- state.pending do
      cancel_timer(timer)

      reply_pending(
        from,
        method,
        {:error, %{code: "disconnected", message: "connection to Rex closed"}}
      )
    end

    if state.conn, do: Mint.HTTP.close(state.conn)
    cancel_timer(state.hello_timer)
    cancel_timer(state.ping_timer)

    state = %{
      state
      | conn: nil,
        ref: nil,
        websocket: nil,
        upgrade: nil,
        client_id: nil,
        status: :disconnected,
        pending: %{},
        hello_timer: nil,
        ping_timer: nil,
        unanswered_pings: 0,
        gen: state.gen + 1
    }

    {:noreply, schedule_reconnect(state)}
  end

  defp schedule_reconnect(state) do
    Process.send_after(self(), :connect, state.backoff)
    %{state | backoff: min(state.backoff * 2, @backoff_max)}
  end

  ## Incoming data

  defp handle_responses(state, responses) do
    Enum.reduce_while(responses, {:noreply, state}, fn response, {:noreply, state} ->
      case handle_response(state, response) do
        {:ok, state} -> {:cont, {:noreply, state}}
        {:disconnect, reason, state} -> {:halt, disconnect(state, reason)}
      end
    end)
  end

  defp handle_response(%State{ref: ref, status: :upgrading} = state, {:status, ref, status}),
    do: {:ok, put_in(state.upgrade[:status], status)}

  defp handle_response(%State{ref: ref, status: :upgrading} = state, {:headers, ref, headers}),
    do: {:ok, put_in(state.upgrade[:headers], headers)}

  defp handle_response(%State{ref: ref, status: :upgrading} = state, {:done, ref}) do
    %{status: status, headers: headers} = Map.merge(%{status: nil, headers: []}, state.upgrade)

    case Mint.WebSocket.new(state.conn, ref, status, headers) do
      {:ok, conn, websocket} ->
        state = %{state | conn: conn, websocket: websocket, upgrade: nil, status: :hello_sent}
        frame = hello_frame(state.client_name, state.label, state.reconnect_token)
        {:ok, json} = encode_frame(frame)

        case send_frame(state, {:text, json}) do
          {:ok, state} -> {:ok, state}
          {:error, state, reason} -> {:disconnect, reason, state}
        end

      {:error, conn, reason} ->
        {:disconnect, reason, %{state | conn: conn}}
    end
  end

  defp handle_response(%State{ref: ref, websocket: websocket} = state, {:data, ref, data})
       when websocket != nil do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        handle_frames(%{state | websocket: websocket}, frames)

      {:error, websocket, reason} ->
        {:disconnect, reason, %{state | websocket: websocket}}
    end
  end

  defp handle_response(state, {:error, _ref, reason}), do: {:disconnect, reason, state}
  defp handle_response(state, _other), do: {:ok, state}

  defp handle_frames(state, frames) do
    Enum.reduce_while(frames, {:ok, state}, fn frame, {:ok, state} ->
      case handle_frame(state, frame) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:disconnect, _reason, _state} = disconnect -> {:halt, disconnect}
      end
    end)
  end

  defp handle_frame(state, {:text, text}), do: handle_message(state, decode_message(text))

  defp handle_frame(state, {:ping, data}) do
    case send_frame(state, {:pong, data}) do
      {:ok, state} -> {:ok, state}
      {:error, state, reason} -> {:disconnect, reason, state}
    end
  end

  defp handle_frame(state, {:pong, _data}), do: {:ok, %{state | unanswered_pings: 0}}

  defp handle_frame(state, {:close, code, reason}),
    do: {:disconnect, {:closed, code, reason}, state}

  defp handle_frame(state, {:error, reason}), do: {:disconnect, reason, state}
  defp handle_frame(state, _binary), do: {:ok, state}

  defp handle_message(%State{status: :hello_sent} = state, {:welcome, welcome}) do
    case welcome do
      %{"protocol" => @subprotocol} -> welcomed(state, welcome)
      _ -> {:disconnect, :unexpected_protocol, state}
    end
  end

  defp handle_message(state, {:response, id, result}) do
    case Map.pop(state.pending, id) do
      {{from, method, timer}, pending} ->
        cancel_timer(timer)
        reply_pending(from, method, result)
        {:ok, %{state | pending: pending}}

      {nil, _} ->
        {:ok, state}
    end
  end

  defp handle_message(state, {:event, "client_perform_requested", payload}),
    do: dispatch_perform(state, payload)

  defp handle_message(state, {:error, :invalid_json}), do: {:disconnect, :invalid_json, state}
  defp handle_message(state, _other), do: {:ok, state}

  defp welcomed(state, welcome) do
    client = object(welcome["client"])
    max_bytes = object(welcome["limits"])["max_message_bytes"]
    cancel_timer(state.hello_timer)

    state = %{
      state
      | status: :connected,
        client_id: text_or_nil(client["id"]),
        reconnect_token: text_or_nil(client["reconnect_token"]),
        max_bytes: frame_limit(max_bytes),
        hello_timer: nil,
        ping_timer: schedule_ping(),
        backoff: @backoff_min,
        failures: 0
    }

    Logger.info(
      "Rex client #{log_text(state.client_id, 80)} connected to #{describe(state.endpoint)}" <>
        " (label #{inspect(state.label)}, resumed: #{log_text(Map.get(client, "resumed", false), 10)})"
    )

    if state.actions == [] do
      {:ok, state}
    else
      case send_request(state, "client.keymap", keymap_payload(state.actions), :internal, 10_000) do
        {:ok, state} ->
          {:ok, state}

        {:error, error, state} ->
          log_internal_error("client.keymap", error)
          {:ok, state}

        {:disconnect, _reason, _state} = disconnect ->
          disconnect
      end
    end
  end

  ## Perform requests from other clients

  defp dispatch_perform(state, %{"call_id" => call_id} = payload)
       when not is_binary(call_id) or byte_size(call_id) > @max_call_id_bytes do
    Logger.warning(
      "Rex perform request with a call id that is not a short text ignored (action #{log_text(payload["action"], 80)})"
    )

    {:ok, state}
  end

  defp dispatch_perform(state, %{"call_id" => call_id, "action" => action} = payload) do
    if state.handler && Enum.any?(state.actions, &(&1["name"] == action)) do
      {module, function, extra} = state.handler
      args = Map.get(payload, "args") || %{}
      requester = Map.get(payload, "requester") || %{}

      task =
        Task.Supervisor.async_nolink(state.task_sup, fn ->
          run_handler(module, function, [action, args, requester | extra])
        end)

      timer = Process.send_after(self(), {:handler_timeout, task.ref}, state.handler_timeout)
      {:ok, %{state | tasks: Map.put(state.tasks, task.ref, {task, call_id, state.gen, timer})}}
    else
      message = "#{inspect(state.label || state.client_name)} does not offer #{inspect(action)}"
      reply_now(state, call_id, {:error, "not_supported", message})
    end
  end

  defp dispatch_perform(state, _payload), do: {:ok, state}

  defp run_handler(module, function, args) do
    apply(module, function, args)
  rescue
    _ -> {:error, "internal", "action handler failed"}
  catch
    _kind, _value -> {:error, "internal", "action handler failed"}
  end

  defp send_reply(state, gen, call_id, result) do
    if gen == state.gen and state.status == :connected do
      case reply_now(state, call_id, result) do
        {:ok, state} -> {:noreply, state}
        {:disconnect, reason, state} -> disconnect(state, reason)
      end
    else
      {:noreply, state}
    end
  end

  defp reply_now(state, call_id, result) do
    case send_request(state, "client.reply", reply_payload(call_id, result), :internal, 10_000) do
      {:ok, state} ->
        {:ok, state}

      {:error, %{code: "too_large"} = error, state} ->
        log_internal_error("client.reply", error)

        case after_too_large(result) do
          {:retry, too_large} -> reply_now(state, call_id, too_large)
          :stop -> {:ok, state}
        end

      {:error, error, state} ->
        log_internal_error("client.reply", error)
        {:ok, state}

      {:disconnect, _reason, _state} = disconnect ->
        disconnect
    end
  end

  ## Outgoing frames

  defp send_request(state, method, payload, from, timeout) do
    id = Integer.to_string(state.next_id)
    frame = maybe_put(%{"type" => "request", "id" => id, "method" => method}, "payload", payload)

    with {:ok, json} <- encode_frame(frame, state.max_bytes),
         {:ok, state} <- send_frame(%{state | next_id: state.next_id + 1}, {:text, json}) do
      timer = Process.send_after(self(), {:request_timeout, id}, timeout)
      {:ok, %{state | pending: Map.put(state.pending, id, {from, method, timer})}}
    else
      {:error, %{code: _} = error} -> {:error, error, state}
      {:error, state, reason} -> {:disconnect, reason, state}
    end
  end

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         state = %{state | websocket: websocket},
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:ok, %{state | conn: conn}}
    else
      {:error, %Mint.WebSocket{} = websocket, reason} ->
        {:error, %{state | websocket: websocket}, reason}

      {:error, conn, reason} ->
        {:error, %{state | conn: conn}, reason}
    end
  end

  ## Helpers

  defp reply_pending(:internal, method, {:error, error}), do: log_internal_error(method, error)
  defp reply_pending(:internal, _method, _result), do: :ok
  defp reply_pending(from, _method, result), do: GenServer.reply(from, result)

  defp log_internal_error(method, error) do
    Logger.warning(
      "Rex #{method} failed: #{log_text(error.code, 40)} #{log_text(error.message, 200)}"
    )
  end

  @too_large {:error, "too_large", "the action's result is too large to send"}

  @doc false
  # After a reply was refused as too large: send the short `too_large` error once in its place,
  # and nothing more when that one was refused too (a server's tiny frame limit).
  def after_too_large(@too_large), do: :stop
  def after_too_large(_result), do: {:retry, @too_large}

  @doc false
  # The frame limit a server's welcome names, within this client's own bounds.
  def frame_limit(n) when is_integer(n), do: n |> max(@min_frame_bytes) |> min(@max_frame_bytes)
  def frame_limit(_), do: 65_536

  @doc false
  # A value from a server's frame, for the log: one line (control, format and separator
  # characters replaced), clipped to `max` characters.
  def log_text(value, max) when is_binary(value) do
    value
    |> String.replace_invalid("?")
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/u, " ")
    |> String.slice(0, max)
  end

  def log_text(value, max) when is_atom(value) or is_number(value),
    do: log_text(to_string(value), max)

  def log_text(value, max), do: log_text(inspect(value, limit: 5, printable_limit: max), max)

  defp schedule_ping, do: Process.send_after(self(), :ping, @ping_interval)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  # a JSON object from a server's frame, or an empty one in place of any other value
  defp object(%{} = map), do: map
  defp object(_), do: %{}

  defp text_or_nil(v) when is_binary(v), do: v
  defp text_or_nil(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp response_field(response, key) when is_map(response), do: Map.get(response, key)
  defp response_field(_response, _key), do: nil

  defp describe({:unix, path}), do: "unix:" <> path
  defp describe({scheme, host, port}), do: "#{scheme}://#{host}:#{port}"

  defp format_reason({:closed, code, reason}),
    do: "closed #{log_text(code, 10)} #{log_text(reason, 200)}"

  defp format_reason(%{__exception__: true} = error), do: Exception.message(error)
  defp format_reason(reason), do: inspect(reason)
end
