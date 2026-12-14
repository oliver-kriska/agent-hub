defmodule Chief.Repo.BeforeExtraction.AddAgentWorkspace do
  use Ecto.Migration

  # Where a Claude agent edits: "in_place" (the checkout at repo_path) or "worktree" (Claude Code's
  # native background isolation). Rendered into the session's settings file by Chief.Guard.
  def change do
    alter table(:agents) do
      add :workspace, :string, null: false, default: "in_place"
    end
  end
end
