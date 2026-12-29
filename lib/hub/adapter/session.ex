defmodule Hub.Adapter.Session do
  @moduledoc """
  Live sessions (any harness) attached over the hub socket. Events go to their connections:
  Claude Code sessions with channel push see them at once; others find them with `inbox`
  (reading the inbox counts as delivery). Offline sessions are retried with backoff and
  immediately when they attach again.
  """
  @behaviour Hub.Adapter

  # Notes the caller added before the request went out follow it once the dispatcher has
  # marked it delivered (`Hub.show_notes/1`).
  @impl true
  # To the connections of its bound number, or, not bound yet, to one session's (`Hub.Numbers`).
  def deliver_request(call),
    do:
      took(
        call.to_name,
        Hub.Presence.takers(
          call.to_name,
          request_event(call),
          fn -> true end,
          call.to_session || :bind
        )
      )

  # `{:ok, %{}}` when an `await` handed it back meanwhile: the mark it made stays as it is.
  @impl true
  def deliver_answer(call) do
    case offer_answer(call) do
      :handed_back -> {:ok, %{}}
      :held -> held()
      took -> took(call.from_name, took)
    end
  end

  @held "held by its caller's waiting ask until its result is shown"
  @doc """
  An answer an `ask` to several or an `await` holds unmarked until its result is shown (`:held`, from
  `Hub.held_answer?/1` or `Hub.Presence.takers/4`): offered again in a minute with no attempt counted
  (`Hub.run_dispatch/1`'s `{:wait, reason}`); its text is the call's `last_error` meanwhile.
  """
  def held, do: {:wait, @held}

  @doc """
  The call's outcome offered to its caller's connections (`Hub.Presence.takers/3`): how each
  took it, or `:handed_back`. A caller back after losing the hub (`await`) may hand it back
  between the two rounds; then it is neither pushed nor put into a turn as well.

  One held already is offered to nobody, not even to another `ask` that waits on that very call:
  if the hold is let go, that ask gets it at the new offer; if it is confirmed, never.
  """
  def offer_answer(call) do
    if Hub.held_answer?(call.id),
      do: :held,
      else:
        Hub.Presence.takers(
          call.from_name,
          answer_event(call),
          fn -> Hub.answer_due?(call.id, call.status) end,
          call.from_session || :any
        )
  end

  # Not taken (offline, or the connection busy on the database past the offer's deadline):
  # retried with backoff, and listed by `inbox` meanwhile, so a busy database delays it only.
  # Taken: `{:ok, meta}` says how (`Hub.Presence.takers/2`), for the `delivered` event. Taken
  # by several connections of the name: the first one's, with "connections" (how many).
  def offer(name, event), do: took(name, Hub.Presence.takers(name, event))

  # "session": the number of the first taker that has one, which binds a request.
  defp took(name, took) do
    case took do
      [how] -> {:ok, how}
      [how | _] = took -> {:ok, how |> Map.put("connections", length(took)) |> numbered(took)}
      [] -> {:retry, "#{name} is not connected or did not take it in time"}
    end
  end

  defp numbered(how, took) do
    case Enum.find_value(took, & &1["session"]) do
      nil -> Map.delete(how, "session")
      number -> Map.put(how, "session", number)
    end
  end

  def request_event(call) do
    %{
      "type" => "event",
      "content" => Hub.frame_request(call),
      "meta" =>
        pinned(call, %{
          "kind" => "request",
          "call_id" => to_string(call.id),
          "from" => call.from_name,
          "hop" => to_string(call.hop)
        })
    }
  end

  @doc "Told to the callee when the caller withdraws a request it already got."
  def cancelled_event(call) do
    %{
      "type" => "event",
      "content" => Hub.frame_cancelled(call),
      "meta" => %{
        "kind" => "cancelled",
        "call_id" => to_string(call.id),
        "from" => call.from_name
      }
    }
  end

  @doc "Told to the caller when its call to a session stayed undelivered (`Hub.sweep/1`)."
  def undelivered_event(call) do
    %{
      "type" => "event",
      "content" => Hub.frame_undelivered(call),
      "meta" =>
        %{
          "kind" => "undelivered",
          "call_id" => to_string(call.id),
          "from" => "hub",
          "to" => call.to_name
        }
        # the second notice (`Hub.undelivered_again/1`) and the last (`Hub.undelivered_last/1`):
        # other items, not repeats of the first to a client that drops an event it has shown
        # by its meta
        |> Map.merge(undelivered_notice(call))
    }
  end

  @doc false
  def undelivered_notice(%{last_undelivered_at: %DateTime{}}), do: %{"notice" => "last"}
  def undelivered_notice(%{still_undelivered_at: %DateTime{}}), do: %{"notice" => "again"}
  def undelivered_notice(_call), do: %{}

  @doc "Told to the caller once when the session that has its call is not running (`Hub.not_running/2`)."
  def not_running_event(call) do
    %{
      "type" => "event",
      "content" => Hub.frame_not_running(call),
      "meta" =>
        %{
          "kind" => "not_running",
          "call_id" => to_string(call.id),
          "from" => "hub",
          "to" => call.to_name
        }
        |> Map.merge(not_running_notice(call))
    }
  end

  @doc false
  def not_running_notice(%{to_session: nil}), do: %{"notice" => "unheld"}
  def not_running_notice(%{restart_notice: true}), do: %{"notice" => "restart"}
  def not_running_notice(_call), do: %{}

  @doc "Told to the caller once when the callee holds its call for its user (`Hub.hold_call/3`)."
  def held_event(call) do
    %{
      "type" => "event",
      "content" => Hub.frame_held(call),
      "meta" => %{
        "kind" => "held",
        "call_id" => to_string(call.id),
        # which hold: a call held again is told again, and that is another item
        "held_at" => call.held_at && DateTime.to_iso8601(call.held_at),
        "from" => "hub",
        "to" => call.to_name
      }
    }
  end

  @doc "A note the caller added to a request the callee has (`Hub.note/4`)."
  def note_event(call, note) do
    %{
      "type" => "event",
      "content" => Hub.frame_note(call, note),
      "meta" => %{
        "kind" => "note",
        "call_id" => to_string(call.id),
        "note_id" => to_string(note.id),
        "from" => call.from_name
      }
    }
  end

  defp pinned(%{from_via: "person_bridge", to_session: number}, meta) when is_binary(number),
    do: Map.put(meta, "pinned", true)

  defp pinned(_, meta), do: meta

  @doc "A line (`Hub.say/2`) for its receiver: pushed only to connections that name `line`."
  def line_event(call) do
    meta = %{"kind" => "line", "call_id" => to_string(call.id), "from" => call.from_name}
    meta = pinned(call, meta)

    %{
      "type" => "event",
      "content" => Hub.frame_line(call),
      # a quiet line, pushed along with another event (`Hub.Conn`): a client that knows the
      # mark need not count it as a delivery of its own
      "meta" => if(Map.get(call, :quiet) == true, do: Map.put(meta, "quiet", true), else: meta)
    }
  end

  def answer_event(call) do
    meta = %{
      "kind" => "answer",
      "call_id" => to_string(call.id),
      "from" => call.answer_from || "hub",
      "status" => call.status
    }

    %{
      "type" => "event",
      "content" => Hub.frame_answer(call),
      "meta" =>
        if(call.answer_via == "person_bridge" and is_binary(call.from_session),
          do: Map.put(meta, "pinned", true),
          else: meta
        )
    }
  end
end
