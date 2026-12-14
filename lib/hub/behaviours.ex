defmodule Hub.Adapter do
  @moduledoc """
  How the hub reaches one kind of endpoint. `deliver_request/1` is called for a `pending`
  call addressed to this kind; `deliver_answer/1` for a closed call whose caller is this kind.

    * `:ok` – done (delivered / handed back); `{:ok, meta}` the same, with how it went (kept
      as the `delivered` or `answer_delivered` event's meta);
    * `{:retry, reason}` – try again later with backoff (endpoint offline, busy, transport down);
    * `{:error, reason}` – will never work; a request is closed as `failed` and the caller told;
    * `{:wait, reason}` – `deliver_answer/1` only: the caller is there but not ready yet (an
      answer held by its caller's waiting ask). Retried every 60 s; it does not count as an
      attempt.
  """
  @type result :: :ok | {:ok, map()} | {:retry, term()} | {:error, term()} | {:wait, term()}
  @callback deliver_request(Hub.Call.t()) :: result
  @callback deliver_answer(Hub.Call.t()) :: result
end

defmodule Hub.Adapter.Null do
  @moduledoc false
  @behaviour Hub.Adapter
  def deliver_request(_), do: {:error, "the hub itself takes no requests"}
  def deliver_answer(_), do: :ok
end

defmodule Hub.Adapter.Gone do
  @moduledoc """
  For a kind this hub does not have, on a call recorded before that kind went (see
  `Hub.Call`): a request to it fails once and is handed back to its caller, and an answer
  owed to such a caller settles at once, so neither is retried until its deadline.
  """
  @behaviour Hub.Adapter
  def deliver_request(_), do: {:error, "no endpoint of this kind on this hub"}
  def deliver_answer(_), do: :ok
end
