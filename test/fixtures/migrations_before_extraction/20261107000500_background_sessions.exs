defmodule Chief.Repo.BeforeExtraction.BackgroundSessions do
  use Ecto.Migration

  def change do
    alter table(:channel_sessions) do
      add :native_session_id, :string
      add :native_short_id, :string
    end
  end
end
