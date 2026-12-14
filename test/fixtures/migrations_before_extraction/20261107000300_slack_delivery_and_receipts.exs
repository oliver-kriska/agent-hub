defmodule Chief.Repo.BeforeExtraction.SlackDeliveryAndReceipts do
  use Ecto.Migration

  def change do
    alter table(:runs) do
      add :slack_channel_id, :string
      add :slack_lease_token, :string
      add :slack_lease_until, :utc_datetime_usec
    end

    alter table(:deliveries) do
      add :dedupe_key, :string
    end

    execute("UPDATE deliveries SET dedupe_key = lower(hex(randomblob(16)))", "SELECT 1")
    create unique_index(:deliveries, [:dedupe_key])

    create table(:slack_receipts, primary_key: false) do
      add :key, :string, primary_key: true
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
