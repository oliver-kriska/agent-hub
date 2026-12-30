defmodule Hub.SlackTransportTest do
  use ExUnit.Case, async: true

  alias Hub.Slack.Transport

  if Application.compile_env(:hub, :slack_network, true) do
    raise "Slack transport tests require networking compiled out"
  end

  @token "invented-bearer"
  @url "wss://wss-primary.slack.com/link/?ticket=invented%2Bticket&v=1"
  @hello %{"type" => "hello", "connection_info" => %{"app_id" => "A123"}}
  @event %{"type" => "events_api", "envelope_id" => "env-1", "payload" => %{"test" => true}}

  # The socket is just the test PID. Mint still serializes the requests,
  # parses raw HTTP responses, verifies the upgrade nonce and frames messages.
  defmodule Peer do
    import Kernel, except: [send: 2]

    def getopts(_, _), do: {:ok, [buffer: 1024, sndbuf: 1024, recbuf: 1024]}
    def setopts(_, _), do: :ok
    def wrap_error(reason), do: %Mint.TransportError{reason: reason}

    def send(peer, data) do
      Kernel.send(peer, {:request, self(), IO.iodata_to_binary(data)})
      :ok
    end

    def recv(_, 0, timeout) when timeout in 1..10_000 do
      receive do
        {:chunk, data} -> {:ok, data}
      after
        0 -> {:error, wrap_error(:timeout)}
      end
    end

    def close(peer) do
      Kernel.send(peer, {:closed, self()})
      :ok
    end
  end

  defp stand_in do
    peer = self()

    Process.put({Transport, :connect}, fn host, mode ->
      send(peer, {:connect, self(), host, mode})
      Mint.HTTP1.initiate(Peer, peer, host, 443, mode: mode)
    end)
  end

  test "the default test build cannot open API or Socket Mode connections" do
    assert {:error, :network_disabled} = Transport.api(@token, "auth.test", %{})
    assert {:ok, pid} = Transport.start_link(self(), @token)
    assert_receive {:slack, ^pid, {:error, :network_disabled}}, 1000
  end

  test "only allowed methods, string keys and header-only authentication" do
    stand_in()

    for {token, method, params} <- [
          {@token, "../auth.test", %{}},
          {@token, "conversations.info", %{channel: "C1"}},
          {@token, "conversations.info", %{"token" => "other"}},
          {@token, "conversations.info", %{"cursor" => @token}},
          {@token, "chat.postMessage", %{"blocks" => [%{"text" => "unexpected #{@token}"}]}},
          {"fake+encoded", "auth.test", %{"value" => "fake+encoded"}},
          {"injected\r\nheader", "auth.test", %{}}
        ] do
      assert {:error, :invalid_request} = Transport.api(token, method, params)
    end

    refute_received {:connect, _, _, _}
  end

  test "GET queries, form posts and JSON posts travel as distinct HTTP requests" do
    stand_in()

    for method <-
          ~w(conversations.info conversations.members conversations.history conversations.replies) do
      params = %{"channel" => "C1", "cursor" => "a+&=b"}
      {line, _, ""} = request(method, params)
      ["GET", target, "HTTP/1.1"] = String.split(line)
      assert ["/api/" <> ^method, query] = String.split(target, "?")
      assert URI.decode_query(query) == params
    end

    for method <- ~w(chat.postMessage chat.update reactions.add) do
      params = %{"text" => "hello & bye", "unfurl_links" => false}
      {line, headers, body} = request(method, params)
      assert line == "POST /api/#{method} HTTP/1.1"
      assert headers =~ "content-type: application/json"
      assert Jason.decode!(body) == params
    end

    for method <- ~w(apps.connections.open auth.test) do
      {line, headers, body} = request(method, %{"value" => "a+b"})
      assert line == "POST /api/#{method} HTTP/1.1"
      assert headers =~ "content-type: application/x-www-form-urlencoded"
      assert body == "value=a%2Bb"
    end
  end

  defp request(method, params) do
    send(self(), {:chunk, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":"})
    send(self(), {:chunk, "true}"})
    assert {:ok, %{"ok" => true}} = Transport.api(@token, method, params)
    assert_received {:connect, _, "slack.com", :passive}
    assert_received {:request, _, bytes}
    assert_received {:closed, _}
    [head, body] = String.split(bytes, "\r\n\r\n", parts: 2)
    [line, headers] = String.split(head, "\r\n", parts: 2)
    assert headers =~ "authorization: Bearer #{@token}"
    refute line =~ @token
    refute body =~ @token
    {line, headers, body}
  end

  test "reaction permission comes from the granted scope header, never the response body" do
    stand_in()

    for {scopes, enabled} <- [
          {"chat:write, reactions:write,groups:read", true},
          {"reactions:read,reactions:write.other", false}
        ] do
      send(
        self(),
        {:chunk, http(200, ~s({"ok":true,"reactions":true}), "X-OAuth-Scopes: #{scopes}\r\n")}
      )

      assert {:ok, %{reactions: ^enabled}} = Transport.api(@token, "conversations.info", %{})
    end

    for error <- [:already_reacted, :missing_scope] do
      send(self(), {:chunk, http(200, Jason.encode!(%{ok: false, error: error}))})
      assert {:error, ^error} = Transport.api(@token, "reactions.add", %{})
    end
  end

  test "only explicit block refusals on message writes allow a plain retry" do
    stand_in()

    for method <- ~w(chat.postMessage chat.update conversations.info),
        error <- ~w(invalid_blocks invalid_blocks_format msg_blocks_too_long block_mismatch) do
      send(self(), {:chunk, http(200, Jason.encode!(%{ok: false, error: error}))})

      expected =
        if method == "conversations.info" or error == "block_mismatch",
          do: :slack_error,
          else: :blocks_refused

      assert {:error, ^expected} = Transport.api(@token, method, %{})
    end
  end

  test "non-successes are fixed errors; redirects never get a second request" do
    stand_in()

    for {resp, reason} <- [
          {http(302, ~s({"ok":true}), "Location: https://invalid.example/\r\n"), :http_error},
          {http(503, "private body"), :http_error},
          {http(200, ~s({"ok":false,"error":"private"})), :slack_error},
          {http(200, ~s({"ok":"true"})), :invalid_response},
          {http(200, "private body"), :invalid_response},
          {http(429, "", "Retry-After: 37\r\n"), {:rate_limit, 37}},
          {http(429, "", "Retry-After: -10\r\n"), {:rate_limit, 60}},
          {http(200, ~s({"ok":false,"error":"ratelimited"})), {:rate_limit, 60}}
        ] do
      send(self(), {:chunk, resp})
      assert {:error, ^reason} = Transport.api(@token, "auth.test", %{})
      assert_received {:request, _, _}
      assert_received {:closed, _}
      refute_received {:request, _, _}
    end
  end

  test "timeout, oversized chunked inputs and exceptions don't escape or retain connections" do
    stand_in()
    assert {:error, :timeout} = Transport.api(@token, "auth.test", %{})
    assert_received {:closed, _}

    send(self(), {:chunk, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n400001\r\n"})
    send(self(), {:chunk, :binary.copy("x", 4 * 1024 * 1024)})
    send(self(), {:chunk, "y\r\n0\r\n\r\n"})
    assert {:error, :too_large} = Transport.api(@token, "auth.test", %{})
    assert_received {:closed, _}

    Process.put({Transport, :connect}, fn _, _ -> raise "private #{@url}" end)
    assert {:error, :transport} = Transport.api(@token, "auth.test", %{})
    assert {:ok, pid} = Transport.start_link(self(), @token)
    assert_receive {:slack, ^pid, {:error, :transport}}, 1000
  end

  test "rejects unsafe connection URLs before a second connect" do
    stand_in()

    for url <- [
          nil,
          "ws://wss-primary.slack.com/link/",
          "wss://wss-primary.slack.com.example/link/",
          "wss://example.com@wss-primary.slack.com/link/",
          "wss://wss-primary.slack.com:8443/link/",
          "wss://wss-primary.slack.com/link/?ticket=#{@token}",
          "wss://wss-primary.slack.com/link/#fragment",
          "wss://other.slack.com/link/"
        ] do
      {pid, ref} = opening()
      reply_url(pid, url)
      assert_receive {:slack, ^pid, {:error, :invalid_endpoint}}, 1000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
      refute_received {:connect, ^pid, _, _}
    end
  end

  test "a bad upgrade never enters the frame loop or reports the URL" do
    stand_in()
    {pid, ref, _} = upgrading()
    deliver(pid, http(101, "", "Sec-WebSocket-Accept: wrong\r\n"))
    assert_receive {:slack, ^pid, {:error, :upgrade}}, 1000
    assert_receive {:closed, ^pid}, 1000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
  end

  test "Socket Mode propagates a rate limit to the owner and never retries" do
    stand_in()
    {pid, ref} = opening()
    deliver(pid, http(429, "private", "Retry-After: 90\r\n"))
    assert_receive {:slack, ^pid, {:error, {:rate_limit, 90}}}, 1000
    assert_receive {:closed, ^pid}, 1000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    refute_received {:connect, ^pid, _, _}
  end

  test "coalesced hello, split envelope, pong and only an explicitly requested ACK" do
    stand_in()
    {pid, ref} = upgraded(text(@hello))
    assert_receive {:slack, ^pid, {:hello, "A123"}}, 1000

    <<first, rest::binary>> = text(@event)
    deliver(pid, <<first>>)
    deliver(pid, rest)
    assert_receive {:slack, ^pid, {:event, @event}}, 1000
    deliver(pid, text(@event))
    send(pid, {:ack, "not-delivered"})
    deliver(pid, <<0x89, 2, "hi">>)
    assert read_frame(pid) == {:pong, "hi"}
    refute_received {:slack, ^pid, {:event, @event}}
    send(pid, {:ack, "env-1"})
    assert {:text, ack} = read_frame(pid)
    assert Jason.decode!(ack) == %{"envelope_id" => "env-1"}
    send(pid, {:ack, "env-1"})
    deliver(pid, <<0x8A, 0>>)
    send(pid, :stop)
    assert {:close, _, _} = read_frame(pid)
    assert_receive {:closed, ^pid}, 1000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    refute_received {:slack, ^pid, {:error, _}}
  end

  test "protocol failures and disconnects close once, without forwarding private details" do
    stand_in()

    for {bytes, reason} <- [
          {text(@event), :invalid_frame},
          {text(%{"type" => "hello", "app_id" => "wrong-field"}), :invalid_frame},
          {<<0x81, 3, "bad">>, :invalid_frame},
          {text(%{"type" => "disconnect", "reason" => "private"}), :disconnected},
          {<<0x88, 9, 1000::16, "private">>, :disconnected},
          {<<0x81, 127, 2_000_000::64>> <> :binary.copy("a", 1024 * 1024), :too_large}
        ] do
      {pid, ref} = upgraded("")
      deliver(pid, bytes)
      assert_receive {:slack, ^pid, {:error, ^reason}}, 1000
      assert_receive {:closed, ^pid}, 1000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
      refute_received {:slack, ^pid, _}
      refute_received {:connect, ^pid, _, _}
    end
  end

  test "stop interrupts the HTTP handshake and normal owner death closes an upgraded socket" do
    stand_in()
    {pid, ref} = opening()
    send(pid, :stop)
    assert_receive {:closed, ^pid}, 1000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    refute_received {:slack, ^pid, _}

    test = self()

    owner =
      spawn_link(fn ->
        receive do
          {:slack, pid, {:hello, "A123"}} -> send(test, {:welcomed, pid})
        end
      end)

    {pid, ref} = upgraded(text(@hello), owner)
    assert_receive {:welcomed, ^pid}, 1000
    assert {:close, _, _} = read_frame(pid)
    assert_receive {:closed, ^pid}, 1000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
  end

  defp http(status, body, headers \\ "") do
    "HTTP/1.1 #{status} Test\r\n#{headers}Content-Length: #{byte_size(body)}\r\n\r\n" <> body
  end

  defp opening(owner \\ self()) do
    assert {:ok, pid} = Transport.start_link(owner, @token)
    monitor = Process.monitor(pid)
    assert_receive {:connect, ^pid, "slack.com", :active}, 1000
    assert_receive {:request, ^pid, request}, 1000
    assert request =~ "POST /api/apps.connections.open HTTP/1.1"
    assert request =~ "authorization: Bearer #{@token}"
    {pid, monitor}
  end

  defp reply_url(pid, url) do
    deliver(pid, http(200, Jason.encode!(%{"ok" => true, "url" => url})))
    assert_receive {:closed, ^pid}, 1000
  end

  defp upgrading(owner \\ self()) do
    {pid, ref} = opening(owner)
    reply_url(pid, @url)
    assert_receive {:connect, ^pid, "wss-primary.slack.com", :active}, 1000
    assert_receive {:request, ^pid, request}, 1000
    assert request =~ "GET /link/?ticket=invented%2Bticket&v=1 HTTP/1.1"
    refute request =~ @token
    [_, key] = Regex.run(~r/sec-websocket-key: (.+)\r\n/i, request)
    {pid, ref, key}
  end

  defp upgraded(data, owner \\ self()) do
    {pid, ref, key} = upgrading(owner)
    accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

    deliver(
      pid,
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Accept: #{accept}\r\n\r\n" <> data
    )

    {pid, ref}
  end

  defp deliver(pid, bytes), do: send(pid, {:ssl, self(), bytes})

  defp text(map) do
    json = Jason.encode!(map)
    assert byte_size(json) <= 125
    <<0x81, byte_size(json), json::binary>>
  end

  defp read_frame(pid) do
    assert_receive {:written, ^pid, bytes}, 1000
    assert {:ok, _, [frame]} = Mint.WebSocket.decode(%Mint.WebSocket{}, bytes)
    frame
  end
end
