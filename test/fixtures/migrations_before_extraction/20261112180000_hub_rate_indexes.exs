defmodule Chief.Repo.BeforeExtraction.HubRateIndexes do
  use Ecto.Migration

  # The rate limit counts a sender's (or a peer host's) calls of the last minute on every new
  # call, and looks for this minute's refusal in the ledger before logging another one.
  def change do
    create index(:hub_calls, [:from_name, :inserted_at])
    create index(:hub_calls, [:origin_host, :inserted_at])
    create index(:hub_events, [:kind, :inserted_at])
  end
end
