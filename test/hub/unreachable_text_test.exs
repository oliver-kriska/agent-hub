defmodule Hub.UnreachableTextTest do
  # What a client says when it cannot reach the hub (priv/hub/hub.exs), its pure parts called
  # in this VM: the script's modules are compiled here once, without its last line (which runs
  # the CLI), as Hub.SessionNumbersClientTest does.
  use ExUnit.Case, async: false

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubCli, HubMcp]}
  @moduletag :tmp_dir

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)
  # the checkout as the client quotes it for a shell
  @root Path.expand("../..", __DIR__)
  @cd "cd #{if @root =~ ~r{\A[A-Za-z0-9_./-]+\z}, do: @root, else: "'" <> String.replace(@root, "'", ~S('\'')) <> "'"} && "
  # the start as a person types it
  @start "`#{@cd}mix run --no-halt`"

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  defp with_env(vars, fun) do
    old = Map.new(vars, fn {k, _} -> {k, System.get_env(k)} end)
    Enum.each(vars, fn {k, v} -> System.put_env(k, v) end)

    try do
      fun.()
    after
      Enum.each(old, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  describe "why a connect failed, in words" do
    test "no socket and a socket nothing listens on both say no hub is running; no atom" do
      assert HubCli.down_why(:enoent) == "no hub is running (there is no socket there)"

      assert HubCli.down_why(:econnrefused) ==
               "no hub is running (a socket is there, but nothing listens on it)"

      # another reason: Erlang's own words for it, and the question
      assert HubCli.down_why(:eacces) == "permission denied (is the hub running?)"
      assert HubCli.down_why(:timeout) == "timed out (is the hub running?)"
    end

    test "the CLI keeps the unsent prefix and gives the start command to the user" do
      text = HubCli.unreachable("/s/hub.sock", :enoent)

      assert text ==
               "cannot reach the hub at /s/hub.sock: no hub is running (there is no socket " <>
                 "there). The user should start the hub in a separate terminal: #{@start}. " <>
                 "A hub started in an agent's shell can stop when that session ends."
    end
  end

  describe "the command that starts the hub" do
    test "from a checkout: mix run in the checkout this client is in" do
      assert HubCli.start_command() == @start
    end

    test "from a release: the hubd beside the path the client was run by, else the release's",
         %{tmp_dir: dir} do
      root = to_string(:code.root_dir())
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      hub = Path.join(bin, "hub")
      File.write!(hub, "")

      # a link folder with no hubd in it (a hand-made ~/bin/hub): the release's own bin/hubd
      with_env([{"RELEASE_ROOT", root}, {"HUB_INVOKED_AS", hub}], fn ->
        hubd = Path.join([root, "bin", "hubd"])

        assert HubCli.start_command() == "`#{hubd} start`"
      end)

      # Homebrew's: /opt/homebrew/bin/hub beside /opt/homebrew/bin/hubd, a path that outlives
      # an upgrade; this test's folder name has a quote and a comma in it, so it is quoted
      assert Path.join(bin, "hubd") =~ "'"
      File.write!(Path.join(bin, "hubd"), "")
      quoted = "'" <> String.replace(Path.join(bin, "hubd"), "'", ~S('\'')) <> "'"

      with_env([{"RELEASE_ROOT", root}, {"HUB_INVOKED_AS", hub}], fn ->
        assert HubCli.start_command() == "`#{quoted} start`"
        assert HubCli.unreachable("/s/hub.sock", :econnrefused) =~ "terminal: `#{quoted} start`."
      end)
    end
  end

  describe "the MCP server's text: restarting or not running" do
    @state %{socket: "/s/hub.sock", down: :enoent, lost_at: nil}

    test "never attached, or the hub lost over a minute ago: not running, and how to start it" do
      for state <- [@state, %{@state | lost_at: 0}] do
        text = HubMcp.unreachable(state, 61_000)

        assert text ==
                 "the hub is not reachable at /s/hub.sock: no hub is running (there is no " <>
                   "socket there); this call was not sent. Ask your user to start it as they " <>
                   "did before: " <>
                   "#{@start}; this server connects by itself once it is up."
      end

      assert HubMcp.unreachable(%{@state | down: :econnrefused}, 0) =~
               ": no hub is running (a socket is there, but nothing listens on it); this call was not sent."

      # before its first connect attempt has an answer
      assert HubMcp.unreachable(%{@state | down: nil}, 0) =~
               ": not connected yet; this call was not sent. Ask your user to start it as they did before:"
    end

    test "a hub that gave no welcome is there: try again, nothing to start" do
      closed = %{@state | down: "no welcome from the hub (:closed)"}

      assert HubMcp.unreachable(closed, 0) ==
               "the hub is not reachable at /s/hub.sock: no welcome from the hub (:closed); this " <>
                 "call was not sent. The hub is restarting, or the machine is very busy: try " <>
                 "again in a few seconds (this server connects again by itself)."
    end

    test "a busy hub says itself when to try again, also just after a loss: one advice, no start" do
      busy = %{@state | down: "hub busy: hub error attaching; retry in a minute", lost_at: 0}

      assert HubMcp.unreachable(busy, 5_000) ==
               "the hub is not reachable at /s/hub.sock: hub busy: hub error attaching; retry in a " <>
                 "minute. This call was not sent; this server connects again by itself."
    end

    test "within a minute of losing an attached hub: most likely restarting, try again" do
      text = HubMcp.unreachable(%{@state | lost_at: 1_000}, 6_500)

      assert text ==
               "the hub is not reachable at /s/hub.sock: its connection dropped 5 s ago, so it " <>
                 "is most likely restarting; this call was not sent. Try again in a few seconds " <>
                 "(this server connects again by itself). If it was stopped, ask your user to " <>
                 "start it as they did before: #{@start}."
    end
  end
end
