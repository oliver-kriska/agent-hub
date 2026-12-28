defmodule Hub.WaitHookAckTextTest do
  # What `hub wait-hook` confirms and says when what did not fit could not be kept
  # (priv/hub/client/claude_code.exs, WaitHook), its pure parts called in this VM: the script's modules are
  # compiled here once, without its last line (which runs the CLI), as
  # Hub.UnreachableTextTest does.
  use ExUnit.Case, async: false

  # compiled from the script in setup_all, not by mix
  @compile {:no_warn_undefined, [HubCli, HubHeld, WaitHook]}

  @script Path.expand("../../priv/hub/hub.exs", __DIR__)

  setup_all do
    Hub.Test.Helpers.compile_client!(@script)

    :ok
  end

  # call 7 is held and its callee stopped: in two lists; its not-running notice did not fit
  test "a call in two lists with one item in the unkept rest is confirmed in neither" do
    box = %{
      "requests" => [%{"call_id" => 5}],
      "held" => [%{"call_id" => 7}],
      "not_running" => [%{"call_id" => 7}, %{"call_id" => 8}]
    }

    assert WaitHook.shown_ids(box, [7, 8]) == [5]
    assert WaitHook.shown_ids(box, []) == [5, 7, 7, 8]
  end

  test "the summary lists an undelivered notice and a held call, fixed words and numbers" do
    items =
      JSON.encode!(%{
        "undelivered" => [%{"call_id" => 12, "to" => "far", "status" => "pending"}],
        "held" => [%{"call_id" => 13, "to" => "near", "question" => "not in the summary"}]
      })

    header = WaitHook.header(items, "w", [])
    assert header =~ "- your call 12 to far: not picked up yet"
    assert header =~ "- your call 13 to near: held for a decision of its own user"
    refute header =~ "not in the summary"
    assert header =~ "Nothing here asks for an answer."
  end

  test "lines said quietly: a box of only those wakes nothing alone; a leftover of only those says so" do
    quiet = %{"call_id" => 1, "from" => "x", "quiet" => true}
    loud = %{"call_id" => 2, "from" => "x"}

    assert HubHeld.quiet_only?(%{"lines" => [quiet]})
    refute HubHeld.quiet_only?(%{"lines" => [quiet, loud]})
    refute HubHeld.quiet_only?(%{"lines" => [quiet], "requests" => [%{"call_id" => 3}]})
    refute HubHeld.quiet_only?(%{"lines" => [Map.put(quiet, "quiet", "true")]})
    refute HubHeld.quiet_only?(%{})
    refute HubHeld.quiet_only?(%{"text" => "plain", "lines" => [quiet]})
    refute HubHeld.quiet_only?("text")

    assert HubHeld.merge_all([%{"lines" => [loud]}, %{"lines" => [quiet]}])["lines"] == [
             loud,
             quiet
           ]

    # the hub names each call that waits under another name once: no box's line is dropped
    [one, two] = for n <- 1..2, do: %{"previous_session" => "Under old: call #{n}."}

    assert HubHeld.merge_all([one, two, one])["previous_session"] ==
             "Under old: call 1. Under old: call 2."

    items = JSON.encode!(%{"requests" => [%{"call_id" => 5, "from" => "x", "request" => "r"}]})

    assert WaitHook.header(items, "w", [], false, {3, :quiet}, nil) =~
             "3 more did not fit here, all lines said quietly: they go along with w's next delivery."
  end

  test "leftovers not kept: from the hub, a current hub sends them again; from kept files, no promise" do
    items = JSON.encode!(%{"requests" => [%{"call_id" => 5, "from" => "x", "request" => "r"}]})
    kept = {2, {:error, [7, 8]}}

    hub = WaitHook.header(items, "w", [], false, kept, nil)

    assert hub =~
             "2 more did not fit here and could not be kept (calls 7, 8): they are not confirmed as shown, so a current hub sends them again with the next delivery;"

    files = WaitHook.header(items, "w", [], false, kept, System.os_time(:millisecond) - 60_000)
    assert files =~ "2 more did not fit here and could not be kept (calls 7, 8): "
    refute files =~ "not confirmed as shown"
    refute files =~ "sends them again"
    assert files =~ "prints each call"
    assert files =~ "lists the open requests"
  end
end
