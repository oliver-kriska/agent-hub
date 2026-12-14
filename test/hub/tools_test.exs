defmodule Hub.ToolsTest do
  # The inbox tool's `since`: which delivered requests count as new for a `new_only` wait.
  use Hub.DataCase, async: false

  import Ecto.Query

  @wait %{"wait_seconds" => 5, "new_only" => true}

  setup do
    {:ok, _} = Hub.register(%{name: "boss", kind: "session"})
    {:ok, _} = Hub.register(%{name: "w", kind: "session"})
    %{ep: Hub.repo().get_by!(Hub.Endpoint, name: "w")}
  end

  defp delivered_at(at) do
    {:ok, call} =
      Hub.call(%{from: %{name: "boss", kind: "session"}, to: "w", body: "job"}, dispatch: :none)

    Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^call.id),
      set: [status: "delivered", delivered_at: at]
    )

    call
  end

  defp inbox(ep, extra), do: Hub.Tools.handle("inbox", Map.merge(@wait, extra), ep)

  test "a request delivered at or after since is new; one delivered before is not", %{ep: ep} do
    now = DateTime.utc_now()
    delivered_at(now)

    assert {:inbox, _, %{requests: [_]}} = inbox(ep, %{"since" => DateTime.to_iso8601(now)})

    later = DateTime.add(now, 1, :microsecond) |> DateTime.to_iso8601()
    assert {:wait, %{new_only: true}, _, _} = inbox(ep, %{"since" => later})
    assert {:wait, _, _, _} = inbox(ep, %{})
  end

  test "an answered request does not count, however recent", %{ep: ep} do
    since = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    call = delivered_at(DateTime.utc_now())

    Hub.repo().update_all(from(c in Hub.Call, where: c.id == ^call.id),
      set: [status: "answered"]
    )

    assert {:wait, _, _, _} = inbox(ep, %{"since" => since})
  end

  test "a since that is not an ISO 8601 time with an offset is ignored", %{ep: ep} do
    delivered_at(DateTime.utc_now())

    for bad <- ["yesterday", "2026-11-13T10:00:00", 12, nil] do
      assert {:wait, _, _, _} = inbox(ep, %{"since" => bad})
    end
  end
end
