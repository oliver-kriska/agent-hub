defmodule Chief.Repo.BeforeExtraction.NativeUsageWait do
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :usage_wait_until, :utc_datetime_usec
    end
  end
end
