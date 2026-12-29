defmodule Hub.FrontSessionsTest do
  # Two sessions under one name, each with a wait in the foreground beside its own hook
  # listener: a line goes to every session of the name, and to each once.
  use Hub.DataCase, async: false

  import Hub.Test.Helpers

  setup do
    :ets.delete_all_objects(Hub.Numbers)
    on_exit(&stop_connections/0)
    :ok
  end

  defp seen(n), do: [session: n, session_from: "hook"]

  defp wait(sock, ref, extra) do
    args = %{"wait_seconds" => 30}
    msg = %{"type" => "tool", "ref" => ref, "name" => "inbox", "args" => args}
    send_line(sock, Map.merge(msg, extra))
  end

  test "a line reaches each session's foreground wait once, and neither one's hook" do
    attach("asker")

    sessions =
      for n <- ["claude:pair-1", "claude:pair-2"] do
        hook = attach("box", seen(n))
        mine = attach("box", seen(n))
        wait(hook, "hook", %{})
        wait(mine, "mine", %{"front" => true})
        %{hook: hook, mine: mine}
      end

    eventually(fn -> length(Registry.lookup(Hub.Presence, {:waiting, "box"})) == 4 end)
    eventually(fn -> length(Registry.lookup(Hub.Presence, {:front, "box"})) == 2 end)

    {:ok, [line]} = Hub.say(%{from: %{name: "asker", kind: "session"}, body: "news"}, ["box"])
    Hub.show_lines([line])

    for %{mine: mine} <- sessions do
      assert {text, false} = await_result(mine, "mine")
      assert [%{"text" => "news"}] = JSON.decode!(text)["lines"]
    end

    await_dispatches()
    for %{mine: mine} <- sessions, do: assert({:error, :timeout} = recv(mine, 0))
    for %{hook: hook} <- sessions, do: assert({:error, :timeout} = recv(hook, 0))
  end
end
