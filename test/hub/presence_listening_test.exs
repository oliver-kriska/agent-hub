defmodule Hub.PresenceListeningTest do
  # `Hub.Presence.listening_numbers/1`: the session numbers of a name's connections that listen
  # for requests now, each once (the count behind an unbound ask's "NAME has N sessions
  # listening").
  use ExUnit.Case, async: true

  alias Hub.Presence

  # a connection of `name`: registered as the socket registers it, waiting when asked to
  defp conn(name, opts) do
    me = self()

    pid =
      spawn_link(fn ->
        {:ok, _} =
          Presence.register(
            name,
            opts[:push] || false,
            opts[:kinds] || [],
            %{number: opts[:number]},
            %{holder: opts[:holder]}
          )

        if opts[:waiting], do: {:ok, _} = Presence.waiting(name, make_ref())
        send(me, {:ready, self()})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:ready, ^pid}
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  test "push connections that take requests and connections with a wait count, each number once" do
    name = "pl#{System.unique_integer([:positive])}"
    conn(name, push: true, kinds: ["request"], number: "claude:s-a")
    conn(name, waiting: true, number: "claude:s-a")
    conn(name, waiting: true, number: "claude:s-b")
    assert Enum.sort(Presence.listening_numbers(name)) == ["claude:s-a", "claude:s-b"]
  end

  test "a connection that neither waits nor takes pushed requests, or has no number, does not count" do
    name = "pl#{System.unique_integer([:positive])}"
    conn(name, number: "claude:s-a")
    conn(name, push: true, kinds: ["line"], number: "claude:s-b")
    conn(name, waiting: true, number: nil)
    assert Presence.listening_numbers(name) == []
    conn(name, waiting: true, number: "claude:s-c")
    assert Presence.listening_numbers(name) == ["claude:s-c"]
  end

  test "a holder's wait and a child session's count for neither the numbers nor listening" do
    name = "pl#{System.unique_integer([:positive])}"
    child = "claude:pl-kid-#{System.unique_integer([:positive])}"
    :ets.insert(Hub.Numbers, {{:child, child}, true, nil, System.system_time(:millisecond)})
    on_exit(fn -> :ets.delete(Hub.Numbers, {:child, child}) end)

    conn(name, waiting: true, holder: true)
    conn(name, waiting: true, number: child)
    assert Presence.listening_numbers(name) == []
    assert Presence.listening(name) == "none"
    # what is bound to the child reaches its wait
    assert Presence.listening_in(name, child) == "waiting"

    conn(name, waiting: true, number: "claude:s-d")
    assert Presence.listening_numbers(name) == ["claude:s-d"]
    assert Presence.listening(name) == "waiting"
  end
end
