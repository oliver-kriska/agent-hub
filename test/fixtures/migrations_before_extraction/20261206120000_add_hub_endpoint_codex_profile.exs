defmodule Chief.Repo.BeforeExtraction.AddHubEndpointCodexProfile do
  use Ecto.Migration

  # codex_thread endpoints: the Codex profile their turns run with (`codex exec --profile
  # NAME resume …`). Nullable: none means the user's default Codex config, as before.
  def change do
    alter table(:hub_endpoints) do
      add :codex_profile, :string
    end
  end
end
