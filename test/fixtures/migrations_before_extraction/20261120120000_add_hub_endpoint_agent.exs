defmodule Chief.Repo.BeforeExtraction.AddHubEndpointAgent do
  use Ecto.Migration

  # Session endpoints whose name the hub chose or took from a Rex pane: the agent process it
  # belongs to (`PID@START`), the harness's session id when it gave one, and where the name
  # came from (`folder` or `pane`). A name given with --as or HUB_NAME has none of these.
  def change do
    alter table(:hub_endpoints) do
      add :agent_key, :string
      add :agent_session, :string
      add :name_source, :string
    end

    create index(:hub_endpoints, [:agent_key])
    create index(:hub_endpoints, [:agent_session])
  end
end
