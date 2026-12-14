defmodule Chief.Repo.BeforeExtraction.AddAgentGuard do
  use Ecto.Migration

  # The agent's own additions to Chief.Guard's default deny set (JSON array, like allowed_tools).
  def change do
    alter table(:agents) do
      add :deny_rules, :text, null: false, default: "[]"
    end
  end
end
