defmodule Chief.Repo.BeforeExtraction.AddHubCallUndeliveredAt do
  use Ecto.Migration

  # When the caller was told its call had not reached the callee (`undelivered`, once per
  # call). Set by one conditional update, so a call is told about once at most.
  def change do
    alter table(:hub_calls) do
      add :undelivered_at, :utc_datetime_usec
    end
  end
end
