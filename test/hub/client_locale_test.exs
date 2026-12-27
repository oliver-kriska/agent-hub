defmodule Hub.ClientLocaleTest do
  # The client without a UTF-8 locale: a bare Linux machine, or a harness started outside a
  # terminal (launchd, cron, a desktop app). OTP then takes stdin, stdout and stderr for
  # latin1: a character beyond it is printed as \x{2026}, which no JSON reader takes, and every
  # byte of UTF-8 read is taken for a character of its own. `HubCli.run_or_gone/1` sets them.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  @client Hub.Test.Helpers.client()
  @moduletag :tmp_dir
  @moduletag timeout: 6 * Hub.Test.Helpers.child_wait_ms()

  # within latin1 (é), beyond it (č, …), and beyond 16 bits
  @text "é č … 🙂"

  # We start elixir directly. Keep bin/hub's +fnui so Linux does not warn on stderr
  # about latin1 file names. The client still has to set the encoding of its streams.
  @no_locale [{"LANG", nil}, {"LC_ALL", nil}, {"LC_CTYPE", nil}, {"ELIXIR_ERL_OPTIONS", "+fnui"}]
  @locales [{"no locale", @no_locale}, {"LANG=C", [{"LANG", "C"} | tl(@no_locale)]}]

  # nothing from the surroundings picks a name or turns listening off
  @clean for k <-
               ~w(HUB_NAME HUB_LISTEN HUB_HOME HUB_HEADLESS_TURN REX_BLOCK REX_SESSION REX_SERVER),
             do: {k, nil}

  setup do
    on_exit(&stop_connections/0)
    for name <- ~w(boss w), do: {:ok, _} = Hub.register(%{name: name, kind: "session"})
    :ok
  end

  # `hub ARGS < input`: {stdout, exit code}
  defp hub(args, input, locale, tmp) do
    file = Path.join(tmp, "in")
    File.write!(file, input)

    System.cmd(
      "sh",
      ["-c", ~S(exec elixir "$@" < "$IN" 2> "$ERR"), "sh", @client] ++
        ["--socket", Hub.Socket.socket_path() | args],
      env: [{"IN", file}, {"ERR", Path.join(tmp, "err")}] ++ @clean ++ locale
    )
  end

  defp call_id(sent) do
    [_, id] = Regex.run(~r/call (\d+)/, sent)
    String.to_integer(id)
  end

  defp call!(id), do: Hub.repo().get!(Hub.Call, id)

  test "ask and answer reject invalid UTF-8 on stdin before writing anything", %{tmp_dir: tmp} do
    {:ok, %{id: id}} =
      Hub.call(%{from: %{name: "boss", kind: "session"}, to: "w", body: @text}, dispatch: :none)

    results =
      for {args, bad} <- [
            {["--as", "boss", "ask", "w", "-"], <<255>>},
            {["--as", "w", "answer", "#{id}", "-"], <<0xE2, 0x82>>}
          ] do
        {out, code} = hub(args, @text <> bad, @no_locale, tmp)
        {out, code, File.read!(Path.join(tmp, "err"))}
      end

    assert {results, Hub.repo().aggregate(Hub.Call, :count), call!(id).answer} ==
             {List.duplicate({"", 1, "hub: stdin is not valid UTF-8; nothing was sent\n"}, 2), 1,
              nil}
  end

  # one Claude Code session (perl under the name `claude`, as wait_hook_test.exs has it) that runs
  # `hub --as w wait-hook` once: what the hook printed, and its exit status
  defp wait_hook(locale, tmp) do
    dir = Path.join(tmp, "s#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    claude = Path.join(dir, "claude")
    File.ln_s!(System.find_executable("perl"), claude)
    script = Path.join(dir, "session.pl")
    File.write!(script, ~S[exit(system("/bin/sh", "-c", $ENV{HOOK_RUN}) >> 8);])

    {_, port} =
      detached_port([claude, script],
        cd: dir,
        env:
          [
            {"HOOK_RUN",
             ~S(printf '%s' "$HOOK_INPUT" | elixir "$CLIENT" --socket "$SOCK" --as w wait-hook > out 2>&1)},
            {"HOOK_INPUT",
             ~s({"session_id":"s-1","hook_event_name":"Stop","stop_hook_active":false})},
            {"CLIENT", @client},
            {"SOCK", Hub.Socket.socket_path()},
            {"CLAUDE_CODE_ENTRYPOINT", "cli"}
          ] ++ @clean ++ locale
      )

    assert_receive {^port, {:exit_status, _}}, child_wait_ms()
    {File.read!(Path.join(dir, "out")), detached_status(port)}
  end

  defp rpc(port, id, method, params) do
    line = JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    Port.command(port, line <> "\n")
    assert_receive {^port, {:data, {:eol, reply}}}, child_wait_ms()
    assert {:ok, %{"id" => ^id, "result" => result}} = JSON.decode(reply)
    result
  end

  for {label, locale} <- @locales do
    @locale locale

    test "#{label}: the help holds no escaped character", %{tmp_dir: tmp} do
      {help, 0} = hub(["--help"], "", @locale, tmp)
      refute help =~ "\\x{"
      assert help =~ "…"
    end

    test "#{label}: a request and its answer, read from stdin, reach the ledger unchanged",
         %{tmp_dir: tmp} do
      {sent, 0} = hub(["--as", "boss", "ask", "w", "-"], @text, @locale, tmp)
      id = call_id(sent)
      assert call!(id).body == @text

      {_, 0} = hub(["--as", "w", "answer", "#{id}", "-"], @text, @locale, tmp)
      assert call!(id).answer == @text

      {box, 0} = hub(["--as", "boss", "inbox"], "", @locale, tmp)
      assert %{"answers" => [%{"answer" => @text}]} = JSON.decode!(box)
    end

    test "#{label}: what Claude Code's listener hands over on stderr is JSON, the text unchanged",
         %{tmp_dir: tmp} do
      {:ok, %{id: id}} =
        Hub.call(%{from: %{name: "boss", kind: "session"}, to: "w", body: @text}, dispatch: :none)

      assert {out, 2} = wait_hook(@locale, tmp)
      [_, json] = String.split(out, "\n{", parts: 2)
      assert {:ok, %{"requests" => [request]}} = JSON.decode("{" <> json)
      assert %{"call_id" => ^id, "request" => @text} = request
    end

    test "#{label}: the MCP server's replies are JSON, and a tool's text arrives unchanged" do
      env = for {k, v} <- @clean ++ @locale, do: {~c"#{k}", if(v, do: ~c"#{v}", else: false)}

      port =
        Port.open({:spawn_executable, System.find_executable("elixir")}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: [@client, "mcp", "--as", "boss", "--socket", Hub.Socket.socket_path()],
          env: env
        ])

      on_exit(fn -> if Port.info(port), do: Port.close(port) end)

      # both hold a character beyond latin1, which broke the line's JSON
      assert %{"instructions" => text} =
               rpc(port, 1, "initialize", %{"protocolVersion" => "2025-06-18"})

      assert text =~ "…"
      assert %{"tools" => [_ | _] = tools} = rpc(port, 2, "tools/list", %{})
      assert inspect(tools, limit: :infinity, printable_limit: :infinity) =~ "…"

      ask = %{"name" => "ask", "arguments" => %{"to" => "w", "request" => @text}}
      assert %{"content" => [%{"text" => sent}]} = rpc(port, 3, "tools/call", ask)
      assert call!(call_id(sent)).body == @text
    end
  end
end
