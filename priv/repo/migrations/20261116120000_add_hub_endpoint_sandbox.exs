defmodule Hub.Repo.Migrations.AddHubEndpointSandbox do
  use Ecto.Migration

  # codex_thread endpoints: the sandbox their turns run in (read-only or workspace-write).
  def change do
    alter table(:hub_endpoints) do
      add :sandbox, :string
    end
  end
end
