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
    assert %{"file" => "amp", "needs_by_path" => false} = amp

    assert codex == %{
             "program" => "no-such-codex",
             "file" => nil,
             "env" => "HUB_CODEX_BIN",
             "by_path" => false,
             "found" => false,
             "needs" => nil,
             "needs_by_path" => false,
             "endpoints" => ["p-codex"]
           }

    assert Programs.missing(rows) == [codex]
    # a missing program that no endpoint needs is not one to act on
    File.rm!(ctx.there)
    assert %{"found" => false} = row(Programs.seen(), "HUB_AMP_BIN")
    assert Programs.missing(Programs.seen()) == [codex]
    # named by its path, no PATH is looked at: the warning names the variable
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)

    assert [{"what HUB_AMP_BIN names is not there or cannot be run, " <> _, _}, _] =
             Programs.warnings()

    # the file there can have any name: the row says whose program it is, and the file's name
    other = Path.join(ctx.tmp_dir, "amp-2.sh")
    File.write!(other, "#!/bin/sh\n")
    File.chmod!(other, 0o755)
    Application.put_env(:hub, :amp_bin, other)

    assert %{"program" => "amp", "file" => "amp-2.sh", "found" => true} =
             row(Programs.seen(), "HUB_AMP_BIN")

    # by its name: from the PATH
    Application.put_env(:hub, :amp_bin, "sh")
    assert %{"found" => true, "by_path" => false} = row(Programs.seen(), "HUB_AMP_BIN")
  end

  test "a path that no turn could run is not found, by a turn either", ctx do
    plain = Path.join(ctx.tmp_dir, "plain")
    File.write!(plain, "#!/bin/sh\n")
    # a program by a path from the hub's own folder: a turn starts in another
    from_here = "script/test-lock.sh"
    assert {:ok, _} = Hub.Proc.find(Path.expand(from_here))

    for bin <- [ctx.tmp_dir, plain, from_here] do
      Application.put_env(:hub, :amp_bin, bin)
      assert %{"found" => false, "by_path" => true} = row(Programs.seen(), "HUB_AMP_BIN"), bin

      assert {:error, "runtime executable not found: " <> _} =
               Hub.Proc.spawn(bin, [],
                 cd: ctx.tmp_dir,
                 stderr_path: Path.join(ctx.tmp_dir, "err")
               )
    end

    # nor by an empty or `.` entry of PATH, which gives a path from the hub's own folder
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)

    for entry <- ["", "."] do
      System.put_env("PATH", entry <> ":" <> path)
      assert {:error, _} = Hub.Proc.find(from_here)
      assert {:ok, "/" <> _} = Hub.Proc.find("sh")
    end

    # a link to a program is one
    link = Path.join(ctx.tmp_dir, "link")
    File.ln_s!(ctx.there, link)
    assert Hub.Proc.find(link) == {:ok, link}
  end

  test "a turn whose program is named by a path says that path, and the thread is not runnable",
       ctx do
    File.chmod!(ctx.there, 0o644)
    {:error, why} = Hub.Proc.find(ctx.there)
    assert {:error, text} = Hub.ThreadTurn.missing_cli({:error, why}, ctx.there, "HUB_AMP_BIN")

    assert text ==
             "#{ctx.there} (HUB_AMP_BIN) is not a program the hub can run; set HUB_AMP_BIN to " <>
               "the full path of one, or take it out, and restart the hub"

    refute text =~ "PATH"

    {:ok, endpoint} = thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    assert Hub.ThreadTurn.unrunnable(endpoint) == nil

    {:ok, call} =
      Hub.call(
        %{
          from: %{name: "p-me", kind: "session", via: "session", session: nil},
          to: "p-amp",
          body: "x",
          deadline_s: 600
        },
        dispatch: :none
      )

    call
    |> Ecto.Changeset.change(
      status: "failed",
      answer: "the Amp turn failed: " <> text,
      answer_via: "amp",
      answered_at: DateTime.utc_now()
    )
    |> Hub.repo().update!()

    assert Hub.ThreadTurn.unrunnable(endpoint) ==
             "Amp's CLI was not a program the hub could run at the last turn (call #{call.id})"
  end

  test "a script whose own program the hub does not find cannot run a turn", ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)

    needs = fn line ->
      File.write!(ctx.there, line <> "\nrest\n")
      row(Programs.seen(), "HUB_AMP_BIN")["needs"]
    end

    for line <- ["#!/usr/bin/env no-such-node", "#!/usr/bin/env -S no-such-node --flag"] do
      assert needs.(line) == "no-such-node"
      assert [%{"program" => "amp", "found" => true}] = Programs.missing(Programs.seen())

      assert [
               {"`amp` (where HUB_AMP_BIN names it) needs `no-such-node`, " <>
                  "which is not found on the hub's own PATH, " <> _, fix}
             ] =
               Programs.warnings()

      assert fix =~ "with the folder of `no-such-node` on its PATH"
    end

    # the file's name, where it is not the program's
    other = Path.join(ctx.tmp_dir, "amp-2.sh")
    File.write!(other, "#!/usr/bin/env no-such-node\n")
    File.chmod!(other, 0o755)
    Application.put_env(:hub, :amp_bin, other)

    assert [{"`amp` (where HUB_AMP_BIN names it, the file `amp-2.sh`) needs " <> _, _}] =
             Programs.warnings()

    Application.put_env(:hub, :amp_bin, ctx.there)

    # one it finds; a program by its path; an option it does not know; no script
    for line <- ["#!/usr/bin/env sh", "#!/bin/sh", "#!/usr/bin/env -i no-such-node", "\x7fELF"],
        do: assert(needs.(line) == nil, line)
  end

  test "nor can a script whose first line names a program by a path where none can be run",
       ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    # a short path, wherever the checkout is: only the start of the file is read
    dir = Path.join(System.tmp_dir!(), "hub-programs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    plain = Path.join(dir, "node")
    File.write!(plain, "")

    for {line, name} <- [
          {"#!/no/such/node", "node"},
          {"#! /no/such/node --flag", "node"},
          # there, but not one to run
          {"#!#{plain}", "node"},
          {"#!#{dir}", Path.basename(dir)}
        ] do
      File.write!(ctx.there, line <> "\nrest\n")
      assert [%{"needs" => ^name, "needs_by_path" => true}] = Programs.missing(Programs.seen())
      assert [{why, fix}] = Programs.warnings()

      assert why =~
               "`amp` (where HUB_AMP_BIN names it) cannot start: the `#{name}` its first line " <>
                 "names by its path is not there or cannot be run"

      # another PATH would not help, and the hub looks again at every turn
      refute fix =~ "PATH"
      refute fix =~ "restart"
      assert fix =~ "install `amp` again"
      refute why <> fix =~ ctx.tmp_dir
      refute why <> fix =~ dir
      # and so it is: the system does not start it
      assert {_, code} = System.cmd("/bin/sh", ["-c", ctx.there], stderr_to_stdout: true)
      assert code in [126, 127]
    end

    File.chmod!(plain, 0o755)
    File.write!(ctx.there, "#!#{plain}\n")
    assert Programs.missing(Programs.seen()) == []
  end

  defp held! do
    socket = {:local, Hub.Socket.socket_path()}
    {:ok, sock} = :gen_tcp.connect(socket, 0, [:binary, packet: :line, active: false])
    send_line(sock, %{"type" => "held"})
    recv(sock)
  end

  test "a first line with any bytes costs the hub's `held` answer nothing", ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)

    for {line, needs} <- [
          # not UTF-8: nothing is said of it
          {"#!/no/such/\xFF/node", nil},
          {"#!/no/such/nod\xE9", nil},
          {"#!/usr/bin/env nod\xE9", nil},
          # letters whose UTF-8 holds the bytes A0 and 85, white space in Latin-1
          {"#!/no/such/\u{E0}/node", "node"},
          {"#!/no/such/\u{C5}/node", "node"},
          {"#!/no/such/nod\u{160}", "nod\u{160}"}
        ] do
      File.write!(ctx.there, line <> "\nrest\n")
      assert %{"type" => "held_list", "programs" => rows} = held!(), inspect(line)
      assert %{"found" => true, "needs" => ^needs} = row(rows, "HUB_AMP_BIN")
    end
  end

  test "a lookup that fails is left out of the `held` answer, which comes all the same", ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    Application.put_env(:hub, :amp_bin, "/no/such/\xFF")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"type" => "held_list", "calls" => []} = reply = held!()
        # not left out: that is the answer of a hub that does not know the question
        assert Map.fetch!(reply, "programs") == nil
      end)

    assert log =~ "hub held: the thread endpoints' programs were not read"
  end

  test "the hub's `held` answer carries them, without a path", ctx do
    thread!("p-amp", "amp_thread", @amp, ctx.tmp_dir)
    assert %{"type" => "held_list", "programs" => rows} = reply = held!()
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

    assert line =~
             "set HUB_CODEX_BIN to its full path, and restart the hub when no turn is running"
  end

  defp codex_id(i), do: String.replace_suffix(@codex, "2", "#{i}")

  test "what to do names how this hub is run" do
    row = %{"program" => "amp", "env" => "HUB_AMP_BIN", "by_path" => false, "found" => false}

    assert Programs.fix(row, Programs.service("sh.brew.agent-hub")) =~
             "and run `brew services restart agent-hub` when no turn is running"

    assert Programs.service("homebrew.mxcl.agent-hub") == "homebrew"
    # a terminal's own, another job's, none
    for label <- ["0", "application.com.example.Terminal.1", nil],
        do: assert(Programs.service(label) == nil)

    assert Programs.fix(row, nil) =~ "start the hub where `amp` runs, or set HUB_AMP_BIN"

    # the variable is where Homebrew reads it, with and without XDG_CONFIG_HOME
    assert Programs.fix(%{row | "by_path" => true}, "homebrew") =~
             ~r"\Aset HUB_AMP_BIN in ~/.homebrew/.+XDG_CONFIG_HOME.+ to the full path of a program"

    assert Programs.fix(%{row | "by_path" => true}, nil) =~
             "set HUB_AMP_BIN to the full path of a program that can be run, or take it out"

    # found by its path, without its `node`: the PATH, not the variable
    node = Map.merge(row, %{"by_path" => true, "found" => true, "needs" => "node"})
    assert Programs.fix(node, "homebrew") =~ "prints in a shell where `node` runs"
  end
end
