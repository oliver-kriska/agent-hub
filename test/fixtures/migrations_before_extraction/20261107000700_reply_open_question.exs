defmodule Chief.Repo.BeforeExtraction.ReplyOpenQuestion do
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :open_question, :text
    end
  end
end
