defmodule Hub.Repo do
  use Ecto.Repo, otp_app: :hub, adapter: Ecto.Adapters.SQLite3

  @doc """
  The longest one Repo call (a query, or a whole transaction) can take before Ecto returns
  its own error when the database is slow or the pool is stuck, from this repo's pool
  settings: the query timeout or the pool's drop of a queued request, whichever is later.
  Work bounded from the outside, such as an Oban job timeout, should allow this much per
  call, so that a slow database surfaces as the database's error and not as a kill. (A pool
  that keeps serving requests queued ahead of this one has no such bound: see below.)

  DBConnection (db_connection 2.10.2, connection_pool.ex and holder.ex), with `I` the
  `queue_interval` and `T` the `queue_target`:
    * `timeout` runs from the request, the wait for a connection included, but is armed only
      when a connection is handed over: a late handover fails at once;
    * the wait itself has no timer. The pool polls every `I`. A poll that finds the oldest
      queued request already there at the previous poll checks it: if the delay recorded
      at the previous check was over `T`, it drops every request older than `2T`, and it
      records the oldest request's delay. When a request survives a drop, the next poll
      sees a new oldest request and skips the check.
    * So in a pool stuck since the request queued, the drop comes at most `max(3I, 2T + 2I)`
      after it queued, on the pool process's clock (scheduling lag adds to it). A model of
      the poll code reaches that worst case exactly for intervals from 0.1 to 20 s and
      targets from 50 ms to 5 s; measured 10.8 to 14.8 s with `I` 2.5 s and `T` 5 s.
    * While connections still come back, a request waits its turn: it is handed over, or
      dropped at a checkin once older than `2T` in slow mode. No setting bounds that wait;
      a request handed over after `timeout` fails at once.

  SQLite's `busy_timeout` happens inside the query, so `timeout` covers it. A `timeout` of
  `:infinity` leaves the call unbounded.
  """
  @spec max_call_ms(keyword()) :: pos_integer() | :infinity
  def max_call_ms(config \\ config()) do
    # DBConnection's defaults when a setting is absent.
    case Keyword.get(config, :timeout, 15_000) do
      :infinity ->
        :infinity

      timeout ->
        target = Keyword.get(config, :queue_target, 50)
        interval = Keyword.get(config, :queue_interval, 2_000)
        Enum.max([timeout, 3 * interval, 2 * target + 2 * interval])
    end
  end
end
