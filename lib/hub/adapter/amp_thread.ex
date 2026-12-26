defmodule Hub.Adapter.AmpThread do
  @moduledoc """
  An Amp thread as an endpoint (`mix hub.register_amp NAME T-… --cwd DIR`). A request starts a
  headless turn in the thread (`amp threads continue T --execute --stream-json`, run in the
  registered directory) and the turn's final text is the answer. An answer to a call the
  thread made goes to a waiting `hub` CLI call first, otherwise into a new turn.

  Amp allows one executor per thread: if the thread is open in an interactive Amp, the turn
  is retried later and, if it stays busy, the call fails with that reason.

  A failed turn answers in the hub's words, never Amp's (its stderr, or an error result in
  the stream): a known refusal (`@refusals`: not signed in, out of credits, rate limited,
  thread not found) with its fixed reason, anything else with the exit status and the shape
  of the text. Amp's text can carry paths or the turn's input, and the answer goes to another
  agent; the text itself is in the call's hub events (`amp_turn_failed`), for the person
  running the hub.
  """
  @behaviour Hub.Adapter
  @behaviour Hub.ThreadTurn.Runtime

  @impl true
  def deliver_request(call), do: enqueue(call, "request")

  # A waiting `hub` call busy on the database past the offer's deadline does not take it, and
  # the answer goes into a turn instead; the late offer is dropped by the connection, so the
  # thread does not get it both ways.
  @impl true
  def deliver_answer(call) do
    case Hub.Adapter.Session.offer_answer(call) do
      [] -> enqueue(call, "answer")
      :held -> Hub.Adapter.Session.held()
      _ -> :ok
    end
  end

  defp enqueue(call, mode), do: Hub.ThreadTurn.enqueue(__MODULE__, call, mode)

  # the runtime Hub.ThreadTurn runs turns with
  @impl Hub.ThreadTurn.Runtime
  def kind, do: "amp_thread"
  @impl Hub.ThreadTurn.Runtime
  def label, do: "Amp"
  @impl Hub.ThreadTurn.Runtime
  def via, do: "amp"
  @impl Hub.ThreadTurn.Runtime
  def worker, do: Hub.Workers.AmpTurn
  @impl Hub.ThreadTurn.Runtime
  def program, do: {Application.get_env(:hub, :amp_bin, "amp"), "HUB_AMP_BIN"}

  @doc """
  One turn: `amp threads continue T --execute --stream-json` in the registered directory,
  the prompt on stdin. If the job dies first (its queue restarted while the hub runs), the
  watcher ends Amp's process group and removes both temp files: `Hub.Proc.watched/5`.
  """
  @impl Hub.ThreadTurn.Runtime
  def run(ep, prompt) do
    timeout = Hub.config()[:amp_turn_timeout_ms] || 1_800_000
    {bin, env} = program()
    stderr = Path.join(System.tmp_dir!(), "hub-amp-#{System.pid()}-#{Ecto.UUID.generate()}.err")
    args = ["threads", "continue", ep.address, "--execute", "--stream-json"]

    Hub.Proc.watched(bin, args, [cd: ep.cwd, stderr_path: stderr], prompt, fn port, pid ->
      result = Hub.Proc.collect(port, pid, timeout, Hub.Proc.turn_output_max())

      errors = Hub.Proc.read_head(stderr)

      outcome(result, errors, ep, timeout)
    end)
    |> Hub.ThreadTurn.missing_cli(bin, env)
  end

  defp outcome(result, errors, ep, timeout) do
    case result do
      {:exit, 0, stdout} ->
        final_text(stdout)

      {:exit, code, stdout} ->
        evidence = error_evidence(stdout, errors)

        cond do
          busy?(evidence) ->
            {:busy, "thread #{ep.address} is open in another Amp; close it or wait"}

          reason = refusal(evidence) ->
            {:error, {:stderr, "amp exited #{code}: #{reason}", String.replace_invalid(evidence)}}

          true ->
            {:error,
             {:stderr, "amp exited #{code}#{shape(errors)}", String.replace_invalid(evidence)}}
        end

      {:timeout, _} ->
        {:error, "Amp turn timed out after #{timeout} ms"}
    end
  end

  @doc """
  What a failed turn's output says about Amp itself: stderr, top-level `error` events (or
  events marked `is_error`) and any line that is not JSON. Assistant text is left out, so a
  thread that quotes Amp's refusal is not taken for a busy thread.
  """
  def error_evidence(stdout, stderr) do
    String.split(stdout, "\n", trim: true)
    |> Enum.reduce(stderr, fn line, acc ->
      case JSON.decode(line) do
        {:ok, %{} = event} ->
          if is_nil(event["parent_tool_use_id"]) and
               (event["type"] == "error" or event["is_error"] == true),
             do: acc <> "\n" <> line,
             else: acc

        {:ok, _} ->
          acc

        _ ->
          acc <> "\n" <> line
      end
    end)
  end

  # Amp's "one executor per thread" refusal: the old error code, and the message Amp CLI
  # prints since 2026-11-13 ("This thread is already open and active in another Amp (PID …").
  @busy ~r/EXECUTOR_ALREADY_CONNECTED|already open (?:and active )?in another Amp/

  @doc "Does this Amp CLI output say the thread is open in another Amp (one executor per thread)?"
  def busy?(output) when is_binary(output), do: Regex.match?(@busy, output)

  # Refusals Amp CLI prints in its own words (the strings of amp 0.0.1796385654-gf7b298), and
  # how the caller reads them. Anything else unknown answers with stderr's shape only.
  @refusals [
    {~r/Not logged in|API key required|No (?:Amp )?API key found|Invalid or missing API key|Access token expired|Session expired and could not be refreshed|Authentication failed\. Run .amp login/,
     "Amp is not signed in for the user running the hub, or its login expired; " <>
       "`amp login`, run as that user, fixes it"},
    {~r/out of credits|exceeded your usage limit|reached your free usage limit|usage limit has been reached/i,
     "Amp is out of credits or past its usage limit for the user running the hub"},
    {~r/Rate limit exceeded\. Try again shortly/,
     "Amp's server is rate limiting the user running the hub; try again later"},
    {~r/Thread not found|THREAD_NOT_FOUND/,
     "Amp cannot find the thread, or the user running the hub cannot open it; " <>
       "check the endpoint's registration"}
  ]

  @doc "A known Amp refusal in this output, as the fixed reason the caller reads; or nil."
  def refusal(output) when is_binary(output) do
    Enum.find_value(@refusals, fn {re, reason} -> if Regex.match?(re, output), do: reason end)
  end

  defp shape(stderr) do
    if String.trim(stderr) == "",
      do: " and printed nothing on stderr",
      else: " (stderr: #{size(stderr)}, kept in the call's hub events)"
  end

  defp size(text) do
    lines = text |> String.split("\n", trim: true) |> length()
    "#{lines} line(s), #{byte_size(text)} bytes"
  end

  # An error result Amp printed in a finished stream: its text is Amp's too, so the same rule.
  defp error_result(text) do
    text = if is_binary(text), do: String.replace_invalid(text), else: inspect(text)

    reason =
      refusal(text) ||
        "Amp reported an error (#{size(text)}, kept in the call's hub events)"

    {:error, {:stderr, reason, text}}
  end

  # Amp's result subtypes are short snake_case words ("error_max_turns"); anything else is
  # not repeated to the caller.
  defp subtype(s) when is_binary(s) do
    if Regex.match?(~r/\A[a-z_]{1,40}\z/, s), do: s, else: "ended with an error result"
  end

  defp subtype(_), do: "ended with an error result"

  @doc "Final assistant text of an `amp --stream-json` transcript."
  def final_text(stdout) do
    events =
      for line <- String.split(stdout, "\n", trim: true),
          {:ok, %{} = e} <- [Jason.decode(line)],
          is_nil(e["parent_tool_use_id"]),
          do: e

    result = events |> Enum.filter(&(&1["type"] == "result")) |> List.last()

    texts =
      for %{"type" => "assistant", "message" => %{"content" => blocks}} <- events,
          is_list(blocks),
          text = Enum.join(for(%{"type" => "text", "text" => t} <- blocks, is_binary(t), do: t)),
          text != "",
          do: text

    cond do
      result && result["is_error"] == true ->
        error_result(result["result"])

      result && result["subtype"] not in [nil, "success"] ->
        {:error, "Amp turn #{subtype(result["subtype"])}"}

      is_binary(result && result["result"]) and result["result"] != "" ->
        {:ok, result["result"]}

      texts != [] ->
        {:ok, List.last(texts)}

      true ->
        {:error, "Amp turn produced no text"}
    end
  end
end

defmodule Hub.Workers.AmpTurn do
  @moduledoc """
  Runs one headless turn in a registered Amp thread for a hub call, by the rules of
  `Hub.ThreadTurn` (one turn per call, busy retries, orphans never re-run).
  """
  use Oban.Worker, queue: :hub, max_attempts: 1, unique: Hub.ThreadTurn.unique()

  @impl true
  def perform(job), do: Hub.ThreadTurn.perform(Hub.Adapter.AmpThread, job)

  @doc "On hub boot: see `Hub.ThreadTurn.reconcile_orphans/1`."
  def reconcile_orphans, do: Hub.ThreadTurn.reconcile_orphans(Hub.Adapter.AmpThread)
end
