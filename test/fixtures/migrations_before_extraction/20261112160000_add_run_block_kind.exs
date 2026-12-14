defmodule Chief.Repo.BeforeExtraction.AddRunBlockKind do
  use Ecto.Migration

  # What kind of block a blocked run is in, when its text alone would make chief advise the
  # wrong next step (the kinds are listed above `schema "runs"` in lib/chief/schemas.ex).
  # Null for an ordinary block.
  def change do
    alter table(:runs) do
      add :block_kind, :string
    end
  end
end
