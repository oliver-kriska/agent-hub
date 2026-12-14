defmodule Hub.Orphans do
  @moduledoc """
  Oban jobs left `executing` while this BEAM kept running. On SQLite a queue's producer can
  die on "database is locked" (its fetch has no retry); the queue's supervisor restarts the
  queue and shuts its running jobs down, and nothing records their end, so their rows stay
  `executing` until the next boot.

  The host that starts the hub runs the only Oban that executes queues, so a row that is
  `executing` in the database and in none of this node's producers' running lists is not
  running anywhere. `check/3` names those orphans, and `sweep_thread_turns/2` applies the
  rule for Amp and Codex turns to them, never re-running a turn.

  What keeps a live job out: a producer fetches a job and records it as running in the same
  callback, and `Oban.check_queue/2` is a call to that producer, so a job fetched before the
  check is in its list. On top of that, a row counts only when two consecutive checks found
  it not running with the same `attempted_at`, attempted before the first of them, and it is
  taken with an update guarded by that `attempted_at`. A check that cannot read every
  running list acts on nothing. It assumes one BEAM runs these queues on this database.
  """
  import Ecto.Query
  require Logger

  @typedoc "Rows found not running at the last check: job id => its `attempted_at`."
  @type seen :: %{optional(integer()) => DateTime.t()}

  @doc """
  The ids of the jobs this node's queues are running, with the queues it runs. `:unknown`
  when that cannot be read for every queue: the Oban instance is not started, runs no
  queues (the CLI's, or Oban's testing modes), or a producer is gone or did not answer.
  """
  @spec running_job_ids(atom()) :: {:ok, [String.t()], MapSet.t(integer())} | :unknown
  def running_job_ids(oban \\ Oban) do
    queues = for {queue, _opts} <- Oban.config(oban).queues, do: to_string(queue)

    Enum.reduce_while(queues, {:ok, queues, MapSet.new()}, fn queue, {:ok, _, acc} ->
      case Oban.check_queue(oban, queue: queue) do
        %{running: ids} -> {:cont, {:ok, queues, MapSet.union(acc, MapSet.new(ids))}}
        _ -> {:halt, :unknown}
      end
    end)
    |> case do
      {:ok, [], _} -> :unknown
      result -> result
    end
  rescue
    # Oban.config/1 raises while the instance is not (yet, or any more) started
    RuntimeError -> :unknown
  end

  @doc """
  One check for the given worker names. Returns `{:ok, orphans, seen}`, where `orphans` are
  the jobs found not running at this check and the previous one (`seen`, as returned last
  time), or `:skip` when the running lists could not be read (keep the old `seen`).

  The time is taken before the running lists are read: a job fetched after that has a
  later `attempted_at` and is not considered, and one fetched before it is in its
  producer's list (a producer fetches and records the job in the same callback).
  """
  @spec check([String.t()], seen(), atom()) :: {:ok, [Oban.Job.t()], seen()} | :skip
  def check(workers, seen, oban \\ Oban) do
    now = DateTime.utc_now()

    case running_job_ids(oban) do
      :unknown ->
        :skip

      {:ok, queues, running} ->
        suspects =
          Hub.repo().all(
            from j in Oban.Job,
              where: j.state == "executing" and j.worker in ^workers,
              where: j.queue in ^queues and j.attempted_at < ^now,
              order_by: j.id
          )
          |> Enum.reject(&MapSet.member?(running, &1.id))

        orphans = Enum.filter(suspects, &(Map.get(seen, &1.id) == &1.attempted_at))
        {:ok, orphans, Map.new(suspects, &{&1.id, &1.attempted_at})}
    end
  end

  @doc """
  Moves an orphan's row out of `executing` with `set` and applies `rule` (a 0-arity function
  doing database work only) in one transaction, only if the row is still the same attempt.
  If the rule returns `{:error, _}` or raises, nothing is kept: the row stays `executing`
  and the next tick tries again.

  Returns `{:ok, rule_result}`, `:gone` (the job ended or was fetched again meanwhile) or
  `{:error, reason}` (logged).
  """
  @spec take(Oban.Job.t(), keyword(), (-> term())) :: {:ok, term()} | :gone | {:error, term()}
  def take(%Oban.Job{id: id, attempted_at: at}, set, rule) do
    repo = Hub.repo()

    repo.transaction(fn ->
      query =
        from j in Oban.Job,
          where: j.id == ^id and j.state == "executing" and j.attempted_at == ^at

      with {1, _} <- repo.update_all(query, set: set),
           {:error, _} = error <- rule.() do
        repo.rollback(error)
      else
        {0, _} -> repo.rollback(:gone)
        result -> result
      end
    end)
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, :gone} -> :gone
      {:error, reason} -> failed(id, inspect(reason))
    end
  rescue
    e -> failed(id, Exception.message(e))
  end

  defp failed(id, why) do
    Logger.error("orphaned job #{id} not reconciled, next tick tries again: #{why}")
    {:error, why}
  end

  @doc "The runtimes whose turns the hub runs as Oban jobs (`Hub.ThreadTurn`)."
  def thread_runtimes, do: [Hub.Adapter.AmpThread, Hub.Adapter.CodexThread]

  @doc """
  One sweep step for thread turns (Amp, Codex), with the rule
  `Hub.ThreadTurn.reconcile_orphans/1` applies at boot: the job is discarded, never re-run;
  an open request fails with the reason (the caller is answered), an answer turn's answer is
  handed back again. Nothing is dispatched here: `Hub.sweep/1` delivers. Returns the new
  `seen`.

  The turn's process itself is not stopped: nothing records its process group once the job's
  process is gone.
  """
  @spec sweep_thread_turns(seen(), atom()) :: seen()
  def sweep_thread_turns(seen, oban \\ Oban) do
    by_worker = Map.new(thread_runtimes(), &{inspect(&1.worker()), &1})

    case check(Map.keys(by_worker), seen, oban) do
      :skip ->
        seen

      {:ok, orphans, next} ->
        for job <- orphans do
          runtime = Map.fetch!(by_worker, job.worker)

          take(job, [state: "discarded", discarded_at: DateTime.utc_now()], fn ->
            interrupt(runtime, job.args)
          end)
        end

        next
    end
  end

  defp interrupt(runtime, args) do
    reason =
      "the #{runtime.label()} turn was interrupted: its job stopped while the hub kept running"

    Logger.warning(
      "hub: orphaned #{runtime.label()} turn for call #{inspect(args["call_id"])} " <>
        "(#{inspect(args["mode"])}) reconciled"
    )

    Hub.ThreadTurn.interrupted(runtime, args, reason, %{sweep: true})
  end
end
