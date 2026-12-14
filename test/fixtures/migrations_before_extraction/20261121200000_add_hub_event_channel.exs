defmodule Chief.Repo.BeforeExtraction.AddHubEventChannel do
  use Ecto.Migration

  # A channel post (`Hub.post/2`) is a ledger event of kind `posted` with no call: `channel`
  # is its channel's name (no `#`, lower case), nil for every other event. Posts are read by
  # channel in id order (`Hub.channel_posts/2`, `hub tail '#name'`) and counted by sender
  # against the per-minute budget: two partial indexes, of posts only. Additive: the
  # append-only triggers on hub_events stay as they are.
  def change do
    alter table(:hub_events) do
      add :channel, :string
    end

    create index(:hub_events, [:channel, :id], where: "channel IS NOT NULL")

    create index(:hub_events, [:sender_principal, :inserted_at],
             name: :hub_events_posts_by_sender,
             where: "kind = 'posted'"
           )
  end
end
