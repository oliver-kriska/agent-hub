defmodule Chief.Repo.BeforeExtraction.UsageBackoff do
  use Ecto.Migration

  def change do
    alter table(:agents) do
      add :usage_limited, :boolean, null: false, default: false
      add :quota_reset_at, :utc_datetime_usec
    end

    alter table(:runs) do
      add :quota_reset_at, :utc_datetime_usec
    end

    create index(:schedule_slots, [:job_id, :status])
  end
end
