defmodule Hub.DoctorHeldTest do
  # `hub doctor`'s question to the hub for an agent's name (priv/hub/client/names.exs: HubName.held/2)
  # against the test hub itself: read-only on the wire and in the hub. With no name bound to
  # the agent it claims none (no endpoint row, no secret file), and with one bound it changes
  # neither the row nor who is online.
  use Hub.DataCase, async: false

  import Ecto.Query

  alias Hub.Endpoint

  @compile {:no_warn_undefined, [HubName, HubProcs]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  @tag :tmp_dir
  test "no name bound: :none, nothing claimed or written; a bound name: it, nothing changed",
       %{tmp_dir: dir} do
    socket = Hub.Socket.socket_path()
    names = Path.join([Path.dirname(socket), "hub", "names"])
    # this test's own process stands for the agent: the hub keys an agent by pid and start
    {:ok, [{pid, _, started, _} | _]} = HubProcs.chain()

    agent = %{
      pid: pid,
      started: started,
      base: "dheld-claude",
      session: nil,
      harness: "claude",
      folder: dir,
      dir: dir
    }

    plan = %{name: nil, source: "folder", agent: agent}
    files = fn -> if File.dir?(names), do: File.ls!(names) |> Enum.sort(), else: [] end
    rows = fn -> Hub.repo().aggregate(Endpoint, :count) end
    files_before = files.()
    rows_before = rows.()

    assert HubName.held(socket, plan) == :none
    assert Hub.repo().get_by(Endpoint, name: "dheld-claude") == nil
    assert rows.() == rows_before
    assert files.() == files_before
    refute Hub.Presence.online?("dheld-claude")

    # bound as a command from that agent's shell binds it (it claims: not read-only)
    assert %{name: "dheld-claude"} = HubName.claim(plan, socket)
    bound = Hub.repo().one!(from e in Endpoint, where: e.name == "dheld-claude")
    online = Hub.Presence.online?("dheld-claude")

    assert HubName.held(socket, plan) == {:ok, "dheld-claude"}
    again = Hub.repo().one!(from e in Endpoint, where: e.name == "dheld-claude")
    assert again.updated_at == bound.updated_at
    assert again.last_seen_at == bound.last_seen_at
    assert Hub.Presence.online?("dheld-claude") == online
  end
end
