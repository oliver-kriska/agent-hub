defmodule Chief.Repo.BeforeExtraction.IndexHubCallsStatusAndTime do
  use Ecto.Migration

  # What the hub reads on its timer and on every `agents` is the few calls in a state: open
  # (pending, delivered), closed and not yet handed back, cancelled lately. Without an index
  # led by the status each of those read the whole table (the sweep every 15 s: expiry, the
  # undelivered notice, the due retries, missed cancels). `inserted_at`: `hub stats`'s window
  # and its lists. Measured on a ledger of 50,000 calls (.claude/research/2026-12-10-ledger-queries.md).
  #
  # Not partial: the hub's queries pass the open statuses as parameters, and SQLite uses a
  # partial index only when the query's own text implies its condition.
  def change do
    create index(:hub_calls, [:status, :answer_delivered_at])
    create index(:hub_calls, [:inserted_at])
  end
end
