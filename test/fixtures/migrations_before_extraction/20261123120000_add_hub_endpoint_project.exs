defmodule Chief.Repo.BeforeExtraction.AddHubEndpointProject do
  use Ecto.Migration

  # A session's project (`Hub.Tools.attach/1`): the root of the main git checkout its folder
  # (`cwd`) is in, as its client found it, else the folder itself. `agents` marks the entries
  # in the caller's project `here`. Nullable: sessions of older clients have none.
  def change do
    alter table(:hub_endpoints) do
      add :project, :string
    end
  end
end
