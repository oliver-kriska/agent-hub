defmodule Hub.SharedMail do
  @moduledoc """
  `shared_mail`: what waits for the hub names that MCP servers under Codex's shared app server
  hold in one folder (`hub codex-hook` asks at each prompt of a plain `codex`, whose thread's
  MCP server has no push). Counts only, as `online` shows names: no contents, and nothing is
  shown, taken or marked read.

  Such a server attaches with its folder and takes `<folder>-codex` (or `-2`, …) without a
  thread; the hub knows which connections are under the shared server (`shared` in the attach,
  `Hub.Presence.shared_held/0`) and their folder, not their thread. So the answer is every
  such name in the folder, with what waits for it, and the asker tells which one is its own.
  """

  import Ecto.Query

  alias Hub.Call

  # more would be a folder no session reads through: the asker says "several" all the same
  @max_names 20

  @doc """
  The names held by shared connections whose folder is `folder` (by its real path), each
  `%{"name", "requests", "answers", "lines", "notes", "notices"}`, by name; at most #{@max_names}. What the
  name's next `inbox` would list as new, read as a shared MCP server reads it (it states no
  session number: rows bound to no session):

  - `requests`: sent to the name and not delivered yet (`pending`; one it was shown and has
    not answered is not new);
  - `answers`: to its calls, closed and not handed back yet, but not one a live `ask` holds
    (`Hub.held_answer?/1`, which `inbox` leaves out too);
  - `lines`: said to it and not shown yet (`Hub.unseen_lines_query/1`);
  - `notes`: on requests it was shown and has not answered, not shown yet
    (`Hub.unseen_notes/1`);
  - `notices`: about its own calls, not shown yet: not picked up, held, or sent to a session
    not running now (`Hub.unseen_notices/1`). An older client reads the first three only.

  Not counted: withdrawals. `inbox` no longer lists a withdrawn request, and `answer` to it
  says it was withdrawn.
  """
  def counts(folder) when is_binary(folder) do
    real = Hub.Endpoint.real_path(folder)

    names =
      for {name, f} <- Hub.Presence.shared_held(),
          f == folder or Hub.Endpoint.real_path(f) == real,
          uniq: true,
          do: name

    names = names |> Enum.sort() |> Enum.take(@max_names)

    if names == [] do
      []
    else
      requests =
        by_name(
          from c in Call,
            where: c.status == "pending" and c.to_name in ^names and is_nil(c.to_session),
            group_by: c.to_name,
            select: {c.to_name, count(c.id)}
        )

      answers =
        from(c in Call,
          where:
            c.status in ^Call.closed_statuses() and is_nil(c.answer_delivered_at) and
              c.from_name in ^names and is_nil(c.from_session),
          select: {c.from_name, c.id}
        )
        |> Hub.repo().all()
        |> Enum.reject(fn {_name, id} -> Hub.held_answer?(id) end)
        |> Enum.frequencies_by(&elem(&1, 0))

      notes = Hub.unseen_notes(names)
      notices = Hub.unseen_notices(names)

      lines =
        by_name(
          from c in Hub.unseen_lines_query(DateTime.utc_now()),
            where: c.to_name in ^names and is_nil(c.to_session),
            group_by: c.to_name,
            select: {c.to_name, count(c.id)}
        )

      for name <- names,
          do: %{
            "name" => name,
            "requests" => Map.get(requests, name, 0),
            "answers" => Map.get(answers, name, 0),
            "lines" => Map.get(lines, name, 0),
            "notes" => Map.get(notes, name, 0),
            "notices" => Map.get(notices, name, 0)
          }
    end
  end

  defp by_name(query), do: query |> Hub.repo().all() |> Map.new()
end
