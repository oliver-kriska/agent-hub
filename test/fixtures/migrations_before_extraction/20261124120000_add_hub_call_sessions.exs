defmodule Chief.Repo.BeforeExtraction.AddHubCallSessions do
  use Ecto.Migration

  # A session's number on each end of a call (`Hub.Numbers`): `from_session` is the asking
  # connection's at the ask, `to_session` the number of the connection that first took the
  # request. Later messages on the call go to that number only. Nullable: an end with no
  # number (a person's shell, a hub-run agent, a peer, an older client) is reached by name.
  def change do
    alter table(:hub_calls) do
      add :from_session, :string
      add :to_session, :string
    end

    create index(:hub_calls, [:to_session])
    create index(:hub_calls, [:from_session])
  end
end
