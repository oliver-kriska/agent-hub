defmodule Hub.ThreadTurn do
  @moduledoc """
  One headless turn in an agent thread the hub wakes for a call (`amp_thread`,
  `codex_thread`): the rules both turn workers share. A runtime module
  (`Hub.Adapter.AmpThread`, `Hub.Adapter.CodexThread`) runs the turn; this module decides
  when a turn may start, what its outcome does to the call, and what an orphaned job means.

  At most one job per call and mode ever exists (a re-dispatch after a lost lease does not
  start a second turn). A turn never starts for a call that no longer needs it, and never
  runs twice: no retries (`max_attempts: 1`; a snooze does not use up the attempt). A
  request's answer is always recorded or logged; an answer turn that fails puts the answer
  back in the thread's `inbox` (`Hub.answer_not_taken/2`), where `wake` or the thread's own
  `inbox` finds it.

  A thread busy elsewhere is retried every 60 s, at most `@max_busy` times (counted in
  `meta["snoozed"]`: a snooze gives the attempt back), then the call fails with the reason.
  An orphaned job (the hub died during a turn) is never re-run: see `reconcile_orphans/1`.

  A runtime implements `Hub.ThreadTurn.Runtime`.
  """
  import Ecto.Query
  alias Hub.{Call, Endpoint}

  @max_busy 10

  @doc "The Oban unique options both turn workers use: one job per call, mode and `n`."
  def unique,
    do: [
      keys: [:call_id, :mode, :n],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable, :completed]
    ]

  @doc """
  Enqueue a turn for `call` (`mode` `"request"` or `"answer"`). `n`: an answer handed back
  again (after `Hub.answer_not_taken/2`) is a new job.
  """
  def enqueue(runtime, call, mode) do
    n = if mode == "answer", do: call.answer_attempts, else: 0

    case Oban.insert(runtime.worker().new(%{call_id: call.id, mode: mode, n: n})) do
      {:ok, _} -> :ok
      {:error, reason} -> {:retry, reason}
    end
  end

  @doc "An Oban worker's `perform/1` for `runtime`."
  def perform(runtime, %Oban.Job{args: %{"call_id" => id, "mode" => mode}} = job) do
    repo = Hub.repo()

    with %Call{} = call <- repo.get(Call, id) || {:cancel, "call #{id} is gone"},
         :ok <- still_needed(call, mode) do
      name = if mode == "request", do: call.to_name, else: call.from_name

      case repo.get_by(Endpoint, name: name, kind: runtime.kind()) do
        nil ->
          finish(
            runtime,
            call,
            mode,
            {:error, "#{runtime.label()} thread endpoint #{name} is gone"}
          )

        ep ->
          turn(runtime, ep, call, mode, busy_count(job))
      end
    end
  end

  # No retries (`max_attempts: 1`), so a raise must not discard the job silently: a request
  # fails with the reason, an answer goes back to the caller's inbox and is handed back again.
  defp turn(runtime, ep, call, mode, snoozed) do
    ep |> runtime.run(prompt(call, mode)) |> handle(runtime, call, mode, snoozed)
  rescue
    e -> finish(runtime, call, mode, {:error, "hub error: " <> Exception.message(e)})
  catch
    # only the exit's shape: its reason can carry the call's text
    :exit, why -> finish(runtime, call, mode, {:error, "hub error: exit " <> Hub.exit_text(why)})
  end

  # A request turn only for an open call; an answer turn only while it is not handed back.
  defp still_needed(%Call{status: status} = call, "request") do
    if status in ["pending", "delivered"],
      do: :ok,
      else: {:cancel, "call #{call.id} is already #{status}"}
  end

  defp still_needed(_call, "answer"), do: :ok

  defp busy_count(%Oban.Job{meta: meta}), do: (meta || %{})["snoozed"] || 0

  defp prompt(call, "request") do
    Hub.frame_request(call) <>
      "\nYour final message in this turn is sent back to #{call.from_name} as the answer."
  end

  defp prompt(call, "answer"), do: Hub.frame_answer(call)

  # A failure whose text is for the person running the hub, not for the caller: the stderr
  # goes into the call's events, the answer says only its shape.
  defp handle({:error, {:stderr, reason, text}}, runtime, call, mode, snoozed) do
    Hub.log(
      call.id,
      prefix(runtime) <> "_turn_failed",
      sender(runtime),
      String.slice(text, 0, 4_000)
    )

    handle({:error, reason}, runtime, call, mode, snoozed)
  end

  defp handle({:busy, reason}, runtime, call, _mode, snoozed) when snoozed < @max_busy do
    Hub.log(call.id, prefix(runtime) <> "_thread_busy", sender(runtime), reason)
    {:snooze, 60}
  end

  defp handle({:busy, reason}, runtime, call, mode, _),
    do: finish(runtime, call, mode, {:error, reason})

  defp handle(other, runtime, call, mode, _), do: finish(runtime, call, mode, other)

  defp finish(runtime, call, "request", {:ok, text}),
    do: record(runtime, call, fit(runtime, text), "answered")

  defp finish(runtime, call, "request", {:error, reason}),
    do: record(runtime, call, "the #{runtime.label()} turn failed: #{reason}", "failed")

  defp finish(_runtime, _call, "answer", {:ok, _}), do: :ok

  defp finish(runtime, call, "answer", {:error, reason}) do
    Hub.log(call.id, "answer_turn_failed", sender(runtime), reason)
    Hub.answer_not_taken(call.id, "the #{runtime.label()} answer turn failed: #{reason}")
    :ok
  end

  # The answer must land: an error here (call cancelled or expired meanwhile) is logged.
  defp record(runtime, call, text, status) do
    case Hub.answer(call.id, call.to_name, text, via: runtime.via(), status: status) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Hub.log(call.id, "answer_dropped", sender(runtime), reason)
        :ok
    end
  end

  # Hub messages are capped (Rex frames); keep the head of an oversized answer and say so.
  @max 199_000
  @doc false
  def fit(_runtime, text) when byte_size(text) <= @max, do: text

  def fit(runtime, text) do
    head = text |> binary_part(0, @max) |> String.chunk(:valid) |> List.first()

    head <>
      "\n\n[truncated by the hub: the #{runtime.label()} answer was #{byte_size(text)} " <>
      "bytes; ask the thread for a file path to get the rest]"
  end

  @doc """
  On hub boot: a turn job of `runtime` still `executing` was orphaned by a dead hub. Its
  turn may have run, so it is never re-run (one turn per call): the job is discarded, and
  an open request fails with the reason, which goes back to the caller. An answer turn's
  answer is handed back again (`Hub.answer_not_taken/2`). Nothing is dispatched here: this
  runs before the hub tree is up, so the sweep delivers. Returns how many were found.
  """
  def reconcile_orphans(runtime) do
    repo = Hub.repo()
    worker = inspect(runtime.worker())

    orphans =
      repo.all(
        from j in Oban.Job,
          where: j.state == "executing" and j.worker == ^worker,
          select: %{id: j.id, args: j.args}
      )

    for %{id: job_id, args: args} <- orphans do
      repo.update_all(from(j in Oban.Job, where: j.id == ^job_id and j.state == "executing"),
        set: [state: "discarded", discarded_at: DateTime.utc_now()]
      )

      interrupted(
        runtime,
        args,
        "the #{runtime.label()} turn was interrupted by a hub restart",
        %{}
      )
    end

    length(orphans)
  end

  @doc """
  What an interrupted turn means for its call (boot reconcile and the running hub's orphan
  sweep): logged; an open request fails with `reason`, an answer turn's answer is handed back
  again. Database work only; an error (the call closed meanwhile) is not a failure.
  """
  def interrupted(runtime, %{"call_id" => call_id, "mode" => mode}, reason, meta) do
    Hub.log(call_id, prefix(runtime) <> "_turn_orphaned", sender(runtime), reason, meta)

    case {mode, Hub.repo().get(Call, call_id)} do
      {"request", %Call{to_name: to}} ->
        Hub.answer(call_id, to, reason <> "; ask again if still needed",
          via: runtime.via(),
          status: "failed",
          dispatch: :none
        )

        :ok

      {"answer", %Call{}} ->
        Hub.answer_not_taken(call_id, reason)
        :ok

      _ ->
        :ok
    end
  end

  # args without a call (never written by the hub): the job is only discarded
  def interrupted(_runtime, _args, _reason, _meta), do: :ok

  @not_found "was not found on the hub's PATH"
  @not_run "is not a program the hub can run"

  @doc """
  A turn whose CLI the hub cannot find says what to do: the hub runs it from its own PATH, or
  from the path in `env` (`HUB_CODEX_BIN`, `HUB_AMP_BIN`, read at start).
  """
  def missing_cli({:error, "runtime executable not found: " <> _}, bin, env) do
    # by a path no PATH was searched, and the file can be there without its execute bit
    if String.contains?(bin, "/"),
      do:
        {:error,
         "#{bin} (#{env}) #{@not_run}; set #{env} to the full path of one, or take it out, " <>
           "and restart the hub"},
      else:
        {:error,
         "#{bin} #{@not_found}; start the hub where `#{bin}` runs, or set #{env} to its full " <>
           "path and restart the hub"}
  end

  def missing_cli(result, _bin, _env), do: result

  @doc """
  Why a thread endpoint cannot be woken, or nil: its latest request turn failed because the
  hub could not find or run the CLI. Read from the calls, so `mix hub.endpoints` (another VM) sees it
  too, and no binary is looked up per listing. A later turn that ran clears it.
  """
  def unrunnable(%Endpoint{kind: kind, name: name}) do
    with runtime when not is_nil(runtime) <- runtime(kind),
         %Call{id: id, status: "failed", answer: answer} <- last_turn(name, runtime.via()),
         why when is_binary(why) <- not_started(answer || "") do
      "#{runtime.label()}'s CLI #{why} at the last turn (call #{id})"
    else
      _ -> nil
    end
  end

  defp not_started(answer) do
    cond do
      String.contains?(answer, @not_found) -> @not_found
      String.contains?(answer, @not_run) -> "was not a program the hub could run"
      true -> nil
    end
  end

  defp runtime("amp_thread"), do: Hub.Adapter.AmpThread
  defp runtime("codex_thread"), do: Hub.Adapter.CodexThread
  defp runtime(_), do: nil

  defp last_turn(name, via) do
    Hub.repo().one(
      from c in Call,
        where: c.to_name == ^name and c.answer_via == ^via and not is_nil(c.answered_at),
        order_by: [desc: c.answered_at, desc: c.id],
        limit: 1
    )
  end

  defp sender(runtime), do: %{kind: "hub", principal: runtime.kind()}
  defp prefix(runtime), do: runtime.via()
end

defmodule Hub.ThreadTurn.Runtime do
  @moduledoc "A kind of thread the hub runs turns in (`Hub.ThreadTurn`)."
  @doc "The endpoint kind (`\"amp_thread\"`)."
  @callback kind() :: String.t()
  @doc "How people call it (`\"Amp\"`)."
  @callback label() :: String.t()
  @doc "The call's `answer_via` (`\"amp\"`), also the prefix of its event kinds."
  @callback via() :: String.t()
  @doc "Its Oban worker."
  @callback worker() :: module()
  @doc "The program a turn runs, a name or a path, and the variable that can name it by path."
  @callback program() :: {String.t(), String.t()}
  @doc """
  One turn for an endpoint and a prompt. `{:error, {:stderr, reason, text}}`: `reason` goes to
  the caller, `text` only into the call's events.
  """
  @callback run(%Hub.Endpoint{}, String.t()) ::
              {:ok, String.t()}
              | {:busy, String.t()}
              | {:error, String.t() | {:stderr, String.t(), String.t()}}
end
