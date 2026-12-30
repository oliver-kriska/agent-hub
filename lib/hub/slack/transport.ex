defmodule Hub.Slack.Transport do
  @moduledoc """
  One-shot Slack Web API calls and one linked process per Socket Mode connection.

  The owner receives `{:slack, pid, {:hello, app_id} | {:event, envelope} | {:error, reason}}`.
  It decides when to send `{:ack, envelope_id}`, when to send `:stop` and when to reconnect.
  """

  alias Mint.{HTTP, WebSocket}
  require Mint.HTTP

  @get ~w(conversations.info conversations.members conversations.history conversations.replies)
  @json ~w(chat.postMessage chat.update reactions.add)
  @form ~w(apps.connections.open auth.test)
  @hosts ~w(wss.slack.com wss-primary.slack.com wss-backup.slack.com wss-mobile.slack.com)
  @request_ms 10_000
  @hello_ms 10_000
  @idle_ms 60_000
  @body_limit 4 * 1024 * 1024
  @message_limit 1024 * 1024
  @pending_limit 1024

  @type reason :: atom() | {:rate_limit, pos_integer()}

  @spec api(String.t(), String.t(), map()) :: {:ok, map()} | {:error, reason()}
  def api(token, method, params) do
    protected(fn -> request(token, method, params, connector(), nil) end)
  end

  @spec start_link(pid(), String.t()) :: {:ok, pid()}
  def start_link(owner, token) when is_pid(owner) do
    connect = connector()

    pid =
      spawn_link(fn ->
        # No OTP crash report containing the last message, socket state or credentials.
        :erlang.process_flag(:sensitive, true)
        monitor = Process.monitor(owner)

        case protected(fn -> session(owner, monitor, token, connect) end) do
          {:error, _} = error -> notify(owner, error)
          :stop -> :ok
        end
      end)

    {:ok, pid}
  end

  # Neither Mint errors (which may include a request target) nor exceptions from
  # TLS, URI or JSON handling may cross this boundary.
  defp protected(fun) do
    fun.()
  catch
    _, _ -> {:error, :transport}
  end

  if Application.compile_env(:hub, :slack_network, true) do
    @websocket_mode :active

    defp connector do
      fn host, mode ->
        HTTP.connect(:https, host, 443,
          protocols: [:http1],
          mode: mode,
          log: false,
          max_header_list_size: 65_536,
          transport_opts: [
            timeout: 5_000,
            send_timeout: 5_000,
            send_timeout_close: true,
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            server_name_indication: String.to_charlist(host),
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ],
            log_level: :none
          ]
        )
      end
    end

    defp write(conn, ref, data), do: WebSocket.stream_request_body(conn, ref, data)
  else
    # A process-local stand-in feeds Mint HTTP/1 bytes. After the upgrade Mint
    # normally calls :ssl directly to rearm and send; neither belongs in tests.
    @websocket_mode :passive

    defp connector do
      Process.get({__MODULE__, :connect}, fn _, _ -> {:error, :network_disabled} end)
    end

    defp write(conn, _ref, data) do
      send(HTTP.get_socket(conn), {:written, self(), data})
      {:ok, conn}
    end
  end

  defp connection(connect, host, monitor, fun) do
    deadline = now() + @request_ms
    mode = if monitor, do: :active, else: :passive

    case connect.(host, mode) do
      {:ok, conn} ->
        try do
          fun.(conn, deadline)
        after
          HTTP.close(conn)
        end

      {:error, :network_disabled} ->
        {:error, :network_disabled}

      _ ->
        {:error, :connect}
    end
  end

  defp request(token, method, params, connect, monitor)
       when is_binary(token) and token != "" and is_map(params) do
    with false <- String.contains?(token, ["\r", "\n"]),
         true <- Enum.all?(Map.keys(params), &is_binary/1),
         false <- Map.has_key?(params, "token"),
         {:ok, verb, target, headers, body} <- encode(method, params),
         false <- String.contains?(body || "", [token, URI.encode_www_form(token)]),
         false <- verb == "GET" and String.contains?(target, URI.encode_www_form(token)) do
      headers = [{"authorization", "Bearer " <> token} | headers]

      connection(connect, "slack.com", monitor, fn conn, deadline ->
        with {:ok, conn, ref} <- HTTP.request(conn, verb, target, headers, body),
             {:ok, _, response} <- response(conn, ref, deadline, monitor) do
          decode(response, method)
        else
          {:error, _, _} -> {:error, :request}
          result -> result
        end
      end)
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp request(_, _, _, _, _), do: {:error, :invalid_request}

  defp encode(method, params) when method in @get do
    query = URI.encode_query(params)
    path = "/api/" <> method
    {:ok, "GET", if(query == "", do: path, else: path <> "?" <> query), [], nil}
  end

  defp encode(method, params) when method in @json do
    with {:ok, json} <- Jason.encode(params) do
      {:ok, "POST", "/api/" <> method, [{"content-type", "application/json; charset=utf-8"}],
       json}
    end
  end

  defp encode(method, params) when method in @form do
    {:ok, "POST", "/api/" <> method, [{"content-type", "application/x-www-form-urlencoded"}],
     URI.encode_query(params)}
  end

  defp encode(_, _), do: {:error, :invalid_request}

  # A single deadline across all chunks, including the upgrade. A 101 response
  # can carry the first WebSocket bytes *before* Mint returns :done.
  defp response(conn, ref, deadline, monitor) do
    read(conn, ref, deadline, monitor, %{status: nil, headers: [], body: ""})
  end

  defp read(conn, ref, deadline, monitor, acc) do
    remaining = deadline - now()

    with true <- remaining > 0,
         {:ok, conn, parts} <- receive_http(conn, monitor, remaining) do
      case Enum.reduce_while(parts, {:more, acc}, &part(&1, &2, ref)) do
        {:more, acc} -> read(conn, ref, deadline, monitor, acc)
        {:done, acc} -> {:ok, conn, acc}
        error -> error
      end
    else
      false -> {:error, :timeout}
      :stop -> :stop
      {:error, _, %Mint.TransportError{reason: :timeout}, _} -> {:error, :timeout}
      _ -> {:error, :transport}
    end
  end

  # Ordinary API calls don't touch their caller's mailbox. During Socket Mode
  # setup a stop or a normal owner exit can interrupt either HTTP response.
  defp receive_http(conn, nil, timeout), do: HTTP.recv(conn, 0, timeout)

  defp receive_http(conn, monitor, timeout) do
    receive do
      :stop -> :stop
      {:DOWN, ^monitor, :process, _, _} -> :stop
      msg when HTTP.is_connection_message(conn, msg) -> HTTP.stream(conn, msg)
    after
      timeout -> {:error, conn, %Mint.TransportError{reason: :timeout}, []}
    end
  end

  defp part({:status, ref, status}, {:more, acc}, ref),
    do: {:cont, {:more, %{acc | status: status}}}

  defp part({:headers, ref, headers}, {:more, %{status: 429}}, ref),
    do: {:halt, rate_limit(headers)}

  defp part({:headers, ref, headers}, {:more, acc}, ref),
    do: {:cont, {:more, %{acc | headers: headers}}}

  defp part({:data, ref, data}, {:more, acc}, ref) do
    if byte_size(acc.body) + byte_size(data) <= @body_limit do
      {:cont, {:more, %{acc | body: acc.body <> data}}}
    else
      {:halt, {:error, :too_large}}
    end
  end

  defp part({:done, ref}, {:more, acc}, ref), do: {:halt, {:done, acc}}
  defp part(_, _, _), do: {:halt, {:error, :invalid_response}}

  defp decode(%{status: status, headers: headers, body: body}, method) when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{"ok" => true} = result} when method == "conversations.info" ->
        # Use the token's granted scopes, not the scopes the method accepts.
        scopes = :proplists.get_value("x-oauth-scopes", headers, "")
        reactions = Enum.any?(String.split(scopes, ","), &(String.trim(&1) == "reactions:write"))
        {:ok, Map.put(result, :reactions, reactions)}

      {:ok, %{"ok" => true} = result} ->
        {:ok, result}

      {:ok, %{"ok" => false, "error" => "already_reacted"}} when method == "reactions.add" ->
        {:error, :already_reacted}

      {:ok, %{"ok" => false, "error" => "missing_scope"}} when method == "reactions.add" ->
        {:error, :missing_scope}

      {:ok, %{"ok" => false, "error" => e}}
      when method in ["chat.postMessage", "chat.update"] and
             e in ["invalid_blocks", "invalid_blocks_format", "msg_blocks_too_long"] ->
        {:error, :blocks_refused}

      {:ok, %{"ok" => false, "error" => e}} when e in ["ratelimited", "rate_limited"] ->
        rate_limit(headers)

      {:ok, %{"ok" => false}} ->
        {:error, :slack_error}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp decode(_, _), do: {:error, :http_error}

  defp rate_limit(headers) do
    seconds =
      with {_, value} when byte_size(value) <= 10 <- List.keyfind(headers, "retry-after", 0),
           {n, ""} when n > 0 <- Integer.parse(value) do
        min(n, 86_400)
      else
        _ -> 60
      end

    {:error, {:rate_limit, seconds}}
  end

  defp session(owner, monitor, token, connect) do
    with {:ok, result} <- request(token, "apps.connections.open", %{}, connect, monitor),
         {:ok, host, target} <- endpoint(result["url"], token) do
      connection(connect, host, monitor, fn conn, deadline ->
        with {:ok, conn, ref} <- WebSocket.upgrade(:wss, conn, target, []),
             {:ok, conn, reply} <- response(conn, ref, deadline, monitor),
             {:ok, conn, ws} <-
               WebSocket.new(conn, ref, reply.status, reply.headers, mode: @websocket_mode) do
          state = %{
            owner: owner,
            monitor: monitor,
            conn: conn,
            ref: ref,
            ws: ws,
            ready: false,
            pending: MapSet.new(),
            deadline: now() + @hello_ms,
            buffered: 0
          }

          loop(incoming(state, reply.body))
        else
          {:error, _, _} -> {:error, :upgrade}
          result -> result
        end
      end)
    end
  end

  defp endpoint(url, token) when is_binary(url) do
    with {:ok, %URI{scheme: "wss", host: host, port: port, userinfo: nil, fragment: nil} = uri}
         when host in @hosts and port in [nil, 443] <- URI.new(url),
         "/" <> _ = path <- uri.path || "/",
         false <- String.starts_with?(path, "//"),
         target = if(uri.query, do: path <> "?" <> uri.query, else: path),
         false <- String.contains?(URI.decode(target), token) do
      {:ok, host, target}
    else
      _ -> {:error, :invalid_endpoint}
    end
  end

  defp endpoint(_, _), do: {:error, :invalid_endpoint}

  defp loop({:error, _} = error), do: error

  defp loop({:ok, %{monitor: monitor} = state}) do
    remaining = state.deadline - now()

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        :stop -> stop(state)
        {:DOWN, ^monitor, :process, _, _} -> stop(state)
        {:ack, id} -> loop(ack(state, id))
        msg -> loop(stream(state, msg))
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp stop(state) do
    _ = send_frame(state, :close)
    :stop
  end

  defp stream(%{ref: ref} = state, msg) do
    case WebSocket.stream(state.conn, msg) do
      {:ok, conn, [{:data, ^ref, data}]} -> incoming(%{state | conn: conn}, data)
      :unknown -> {:ok, state}
      _ -> {:error, :disconnected}
    end
  end

  # Mint retains partial frames and fragments. Debit incoming bytes before
  # decoding; a complete text leaves at most this chunk's tail unconsumed.
  defp incoming(state, data) do
    size = state.buffered + byte_size(data)

    with true <- size <= @message_limit,
         {:ok, ws, frames} <- WebSocket.decode(state.ws, data) do
      state = %{state | ws: ws, buffered: size}

      Enum.reduce_while(frames, {:ok, state}, fn frame, {:ok, state} ->
        case frame(state, frame) do
          {:ok, next} ->
            {kind, payload} = frame
            left = next.buffered - byte_size(payload) - 2
            buffered = if kind == :text, do: min(left, byte_size(data)), else: left
            deadline = if next.ready, do: now() + @idle_ms, else: next.deadline
            {:cont, {:ok, %{next | deadline: deadline, buffered: buffered}}}

          error ->
            {:halt, error}
        end
      end)
    else
      false -> {:error, :too_large}
      _ -> {:error, :invalid_frame}
    end
  end

  defp frame(state, {:ping, data}), do: send_frame(state, {:pong, data})
  defp frame(state, {:pong, _}), do: {:ok, state}

  defp frame(state, {:close, _, _}) do
    _ = send_frame(state, :close)
    {:error, :disconnected}
  end

  defp frame(state, {:text, text}) do
    case Jason.decode(text) do
      {:ok, %{"type" => "disconnect"}} ->
        {:error, :disconnected}

      {:ok, %{"type" => "hello", "connection_info" => %{"app_id" => id}}}
      when not state.ready and is_binary(id) and byte_size(id) in 1..256 ->
        notify(state.owner, {:hello, id})
        {:ok, %{state | ready: true}}

      {:ok, %{"type" => type, "envelope_id" => id} = envelope}
      when state.ready and is_binary(type) and type != "hello" and is_binary(id) and
             byte_size(id) in 1..256 ->
        cond do
          MapSet.member?(state.pending, id) ->
            {:ok, state}

          MapSet.size(state.pending) >= @pending_limit ->
            {:error, :too_many_pending}

          true ->
            notify(state.owner, {:event, envelope})
            {:ok, %{state | pending: MapSet.put(state.pending, :binary.copy(id))}}
        end

      _ ->
        {:error, :invalid_frame}
    end
  end

  defp frame(_, _), do: {:error, :invalid_frame}

  defp ack(state, id) do
    if MapSet.member?(state.pending, id) do
      state = %{state | pending: MapSet.delete(state.pending, id)}
      send_frame(state, {:text, Jason.encode!(%{"envelope_id" => id})})
    else
      {:ok, state}
    end
  end

  defp send_frame(state, frame) do
    with {:ok, ws, data} <- WebSocket.encode(state.ws, frame),
         {:ok, conn} <- write(state.conn, state.ref, data) do
      {:ok, %{state | conn: conn, ws: ws}}
    else
      _ -> {:error, :send}
    end
  end

  defp notify(owner, message), do: send(owner, {:slack, self(), message})
  defp now, do: System.monotonic_time(:millisecond)
end
