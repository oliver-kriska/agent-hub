defmodule Chief.Repo.BeforeExtraction.HubEndpointSecret do
  use Ecto.Migration

  # A name is owned by whoever holds its secret: only the SHA-256 is stored here, the secret
  # itself goes to the client once (in `welcome`). Existing endpoints start unowned (nil) and
  # are claimed by the next attach.
  def change do
    alter table(:hub_endpoints) do
      add :secret_hash, :string
    end
  end
end
