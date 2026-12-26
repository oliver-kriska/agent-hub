defmodule Hub.ProgramsTest do
  # What the hub finds on its own PATH for the thread endpoints it runs. Not async: the
  # programs are the application's settings.
  use Hub.DataCase, async: false
  import Hub.Test.Helpers
  alias Hub.Programs

  @moduletag :tmp_dir
  @amp "T-01a2b3c4-0000-4000-8000-000000000001"
  @codex "01a2b3c4-0000-7000-8000-000000000002"

  setup %{tmp_dir: tmp} do
    old = for key <- [:amp_bin, :codex_bin], do: {key, Application.get_env(:hub, key)}

    # set in a shell under a hub that `brew services` runs
    label = System.get_env("XPC_SERVICE_NAME")
    System.delete_env("XPC_SERVICE_NAME")

    on_exit(fn ->
      if label, do: System.put_env("XPC_SERVICE_NAME", label)

      for {key, value} <- old do
        if value,
          do: Application.put_env(:hub, key, value),
          else: Application.delete_env(:hub, key)
      end

      stop_connections()
    end)

    there = Path.join(tmp, "amp")
    File.write!(there, "#!/bin/sh\n")
    File.chmod!(there, 0o755)
    # one there, by its path; one nowhere, by its name
    Application.put_env(:hub, :amp_bin, there)
    Application.put_env(:hub, :codex_bin, "no-such-codex")
    %{there: there}
  end

  defp thread!(name, kind, address, tmp),
    do: {:ok, _} = Hub.register(%{name: name, kind: kind, address: address, cwd: tmp})

  defp row(rows, env), do: Enum.find(rows, &(&1["env"] == env))

  test "each program as a turn would look it up, with the endpoints that need it", ctx do
    thread!("p-codex", "codex_thread", @codex, ctx.tmp_dir)
    {:ok, _} = Hub.register(%{name: "p-session", kind: "session"})

    assert [amp, codex] = rows = Programs.seen()
    assert %{"program" => "amp", "by_path" => true, "found" => true, "endpoints" => []} = amp

    assert codex == %{
             "program" => "no-such-codex",
             "env" => "HUB_CODEX_BIN",
             "by_path" => false,
             "found" => false,
             "endpoints" => ["p-codex"]
           }

    assert Programs.missing(rows) == [codex]
    # a missing program that no endpoint needs is not one to act on
    File.rm!(ctx.there)
    assert %{"found" => false} = row(Programs.seen(), "HUB_AMP_BIN")
    assert Programs.missing(Programs.seen()) == [codex]
    # named by its path, no PATH is looked at: the warning names the variable
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    assert [{"the file HUB_AMP_BIN names is not there, " <> _, _}, _] = Programs.warnings()
    # by its name: from the PATH
    Application.put_env(:hub, :amp_bin, "sh")
    assert %{"found" => true, "by_path" => false} = row(Programs.seen(), "HUB_AMP_BIN")
  end

  test "the hub's `held` answer carries them, without a path", ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    socket = {:local, Hub.Socket.socket_path()}
    {:ok, sock} = :gen_tcp.connect(socket, 0, [:binary, packet: :line, active: false])
    send_line(sock, %{"type" => "held"})
    assert %{"type" => "held_list", "programs" => rows} = reply = recv(sock)
    assert Map.has_key?(reply, "service")
    assert %{"found" => true, "endpoints" => ["p-amp"]} = row(rows, "HUB_AMP_BIN")
    assert %{"found" => false, "endpoints" => []} = row(rows, "HUB_CODEX_BIN")
    refute inspect(rows) =~ ctx.tmp_dir
  end

  test "at the start: one warning for each program an endpoint misses, whole in hub.log", ctx do
    assert Programs.warnings() == []
    for i <- 1..7, do: thread!("p-codex-#{i}", "codex_thread", codex_id(i), ctx.tmp_dir)
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)

    dir = Path.join(ctx.tmp_dir, "logs")
    Hub.LogFile.attach(dir: dir, enabled: true)
    on_exit(fn -> :logger.remove_handler(:agent_hub_log) end)

    ExUnit.CaptureLog.capture_log(fn ->
      {:noreply, _} = Hub.LogFile.handle_info(:session, %{})
      :logger_std_h.filesync(:agent_hub_log)
    end)

    assert [line] =
             Hub.LogFile.path(dir)
             |> File.read!()
             |> String.split("\n")
             |> Enum.filter(&(&1 =~ "own PATH"))

    assert line =~ "[warning] hub: `no-such-codex` is not found on the hub's own PATH, "
    assert line =~ "for p-codex-1, p-codex-2, p-codex-3, p-codex-4, p-codex-5 and 2 more; "
    assert line =~ "set HUB_CODEX_BIN to its full path, and restart the hub"
  end

  defp codex_id(i), do: String.replace_suffix(@codex, "2", "#{i}")

  test "what to do names how this hub is run" do
    row = %{"program" => "amp", "env" => "HUB_AMP_BIN", "by_path" => false}

    assert Programs.fix(row, Programs.service("sh.brew.agent-hub")) =~
             "then run `brew services restart agent-hub`"

    assert Programs.service("homebrew.mxcl.agent-hub") == "homebrew"
    # a terminal's own, another job's, none
    for label <- ["0", "application.com.example.Terminal.1", nil],
        do: assert(Programs.service(label) == nil)

    assert Programs.fix(row, nil) =~ "start the hub where `amp` runs, or set HUB_AMP_BIN"

    assert Programs.fix(%{row | "by_path" => true}, "homebrew") =~
             "set HUB_AMP_BIN to the full path of `amp`, or take it out"
  end
end
