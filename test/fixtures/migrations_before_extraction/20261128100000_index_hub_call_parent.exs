defmodule Chief.Repo.BeforeExtraction.IndexHubCallParent do
  use Ecto.Migration

  def change do
    create_if_not_exists index(:hub_calls, [:parent_call_id])
  end
end
