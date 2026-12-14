defmodule Hub.PeersLiveTest do
  # Live: Hub.Peers on the real local Rex server (REX_LIVE=1). The hub asks itself for its
  # directory through Rex, which exercises keymap, perform, the server-stamped principal and
  # authorization end to end. No panes, hosts or Rex settings are touched.
  use Hub.DataCase, async: false

  @moduletag skip: System.get_env("REX_LIVE") != "1" && "set REX_LIVE=1 to run against Rex"

  setup do
    label = "agent-hub-livetest-#{System.unique_integer([:positive])}"
    old = Application.get_env(:hub, :hub)

    Application.put_env(
      :hub,
      :hub,
      Keyword.merge(old,
        rex: [enabled: true, endpoint: System.fetch_env!("REX_SERVER"), label: label],
        peers: [%{host: "self", rex: System.fetch_env!("REX_SERVER"), label: label}]
      )
    )

    on_exit(fn -> Application.put_env(:hub, :hub, old) end)
    start_supervised!(Hub.Peers)
    {:ok, label: label}
  end

  test "directory of a peer hub through Rex" do
    name = "live-#{System.unique_integer([:positive])}"
    {:ok, _} = Hub.register_session(name, "live")

    entries =
      Hub.Test.Helpers.eventually(
        fn ->
          case Hub.Peers.directory() do
            [%{name: "*@self"}] -> nil
            list -> list
          end
        end,
        250
      )

    assert Enum.any?(entries, &(&1.name == "#{name}@self" and &1.remote_kind == "session"))
  end

  test "requests from an unknown host are refused by the receiving hub" do
    Hub.Test.Helpers.eventually(
      fn -> Hub.Peers.perform("self", %{"op" => "directory"}) |> elem(0) == :ok end,
      250
    )

    assert {:error, %{code: "refused"}} =
             Hub.Peers.perform("self", %{
               "op" => "request",
               "from_host" => "intruder",
               "call_id" => 1
             })
  end
end
