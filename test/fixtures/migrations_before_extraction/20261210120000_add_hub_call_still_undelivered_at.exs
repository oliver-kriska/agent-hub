defmodule Chief.Repo.BeforeExtraction.AddHubCallStillUndeliveredAt do
  use Ecto.Migration

  # When the caller was told a second and last time that its call had not reached the callee
  # (`undelivered_again_after_s` after it was asked). Set by one conditional update, so a call
  # is told this once at most, across restarts.
  def change do
    alter table(:hub_calls) do
      add :still_undelivered_at, :utc_datetime_usec
    end
  end
end
