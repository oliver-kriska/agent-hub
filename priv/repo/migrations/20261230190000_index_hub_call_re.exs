defmodule Hub.Repo.Migrations.IndexHubCallRe do
  use Ecto.Migration

  def change do
    create_if_not_exists index(:hub_calls, [:re_call_id])
  end
end
