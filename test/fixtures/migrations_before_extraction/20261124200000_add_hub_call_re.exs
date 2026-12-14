defmodule Chief.Repo.BeforeExtraction.AddHubCallRe do
  use Ecto.Migration

  # A follow-up names the caller's earlier call (`ask --re N`, `ask --replaces N`):
  # `re_call_id` is N, `replaces` whether it replaced N. Nullable and false by default: every
  # call before it follows nothing.
  def change do
    alter table(:hub_calls) do
      add :re_call_id, :integer
      add :replaces, :boolean, null: false, default: false
    end
  end
end
