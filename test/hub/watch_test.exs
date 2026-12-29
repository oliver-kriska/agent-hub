defmodule Hub.WatchTest do
  use Hub.DataCase, async: false

  import Hub.Test.Helpers
  alias Hub.{Call, Endpoint, Event, Presence}
  @compile {:no_warn_undefined, HubWatch}

  setup_all do
    Hub.Test.Helpers.compile_client!(Path.expand("../../priv/hub/hub.exs", __DIR__))
  end

  defp ledger do
    for table <- [Call, Event, Endpoint], do: Repo.all(from r in table, order_by: r.id)
  end

  defp cli(args) do
    System.cmd("elixir", [client(), "--socket", Hub.Socket.socket_path(), "watch" | args],
      env: [{"HUB_NAME", "spectator"}, {"NO_COLOR", "1"}],
      stderr_to_stdout: true
    )
  end

  test "watch takes no name, delivers no mail and shows only open calls and short previews" do
    lead = attach("lead")

    build =
      attach("builder",
        push: true,
        harness: "claude",
        session: "claude:build-1111",
        session_from: "hook"
      )

    attach("builder", harness: "codex", session: "codex:build-2222", session_from: "hook")
    attach("reader")

    {_, false} = call_tool(lead, "ask", %{"to" => "builder", "request" => "Check\nhidden"})
    assert %{"meta" => %{"call_id" => number}} = await_event(build)
    id = String.to_integer(to_string(number))
    eventually(fn -> Repo.get!(Call, id).status == "delivered" end)

    for text <- ["obsolete", "Testing " <> String.duplicate("x", 100) <> "hidden"],
        do: {_, false} = call_tool(build, "progress", %{"call_id" => id, "text" => text})

    {_, false} = call_tool(build, "hold", %{"call_id" => id, "text" => "hidden?"})
    preview = String.duplicate("a", 96)
    {_, false} = call_tool(build, "ask", %{"to" => "reader", "request" => preview <> "hidden"})
    {_, false} = call_tool(lead, "say", %{"to" => "reader", "text" => "hidden"})
    eventually(fn -> Task.Supervisor.children(Hub.TaskSup) == [] end)
    before = ledger()
    online = Enum.sort(Presence.online_names())

    {:ok, sock} =
      :gen_tcp.connect({:local, Hub.Socket.socket_path()}, 0, [
        :binary,
        packet: :line,
        active: false
      ])

    send_line(sock, %{"type" => "watch"})
    reply = recv(sock)
    assert {:error, :closed} = :gen_tcp.recv(sock, 0, 2_000)

    assert [
             %{
               "call_id" => ^id,
               "state" => "held",
               "request" => "Check",
               "progress" => %{"text" => "Testing " <> _, "age_s" => age}
             },
             %{
               "from" => "builder",
               "to" => "reader",
               "state" => "pending",
               "request" => ^preview,
               "progress" => nil
             }
           ] = reply["calls"]

    assert is_integer(age) and age >= 0
    refute String.contains?(JSON.encode!(reply), ["hidden", "obsolete", "claude:build-"])

    assert %{"short" => "1111", "harness" => "claude", "listening" => "push"} =
             Enum.find(reply["sessions"], &(&1["short"] == "1111"))

    for args <- [[], ~w(--once --interval 3)] do
      assert {page, 0} = cli(args)
      assert page =~ "Open calls: 2"
      assert page =~ "Testing"
      assert page =~ "builder/2222"
      refute String.contains?(page, ["spectator", "hidden", "\e"])
    end

    assert ledger() == before
    assert Enum.sort(Presence.online_names()) == online
    assert {:error, :timeout} = recv(build, 300)
  end

  test "a short screen counts omitted rows, fits wide characters and flags quiet calls" do
    calls =
      for id <- 1..7 do
        %{
          "call_id" => id,
          "from" => "lead",
          "to" => "builder",
          "state" => "delivered",
          "age_s" => 7200,
          "progress" => %{
            "age_s" => 1798 + id,
            "text" => "\e[2Jdone\n" <> String.duplicate("界", 60)
          }
        }
      end

    data = %{"build" => "hub", "calls" => calls, "sessions" => []}
    page = HubWatch.frame(data, 64, 12, "quit")
    lines = String.split(page, "\n")
    assert length(lines) == 12
    assert Enum.all?(lines, &(:shell.prompt_width(&1, :unicode) <= 64))
    assert page =~ "+4 more"
    assert page =~ "!30m"
    refute page =~ "!29m"
    assert page =~ "done 界"
    refute page =~ "\e"
    refute HubWatch.frame(data, 20, 1, "quit") =~ "\n"
  end

  test "the interval must fit a positive timer" do
    for invalid <- ["0", "-1", "1.5", "4294968"],
        do: assert({_, 2} = cli(["--interval", invalid]))
  end
end
