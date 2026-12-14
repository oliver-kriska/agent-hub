defmodule Chief.Repo.BeforeExtraction.AddHubCallLastUndeliveredAt do
  use Ecto.Migration

  # When the caller was told a last time, shortly before its deadline, that its call had still
  # not reached the callee (`undelivered_last_before_s` before it expires). Set by one
  # conditional update, so a call is told this once at most, across restarts.
  def change do
    alter table(:hub_calls) do
      add :last_undelivered_at, :utc_datetime_usec
    end
  end
end
