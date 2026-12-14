defmodule Chief.Repo.BeforeExtraction.CreateHubWakeMarks do
  use Ecto.Migration

  # What the hub last woke each Antigravity conversation for (`Hub.Numbers.woke/1`), kept
  # across a hub restart (every upgrade is one): a held `listen` does not return again for
  # mail the conversation was already told of. One row per conversation number; `ids` is the
  # unread items' ids then (JSON since 0.1.0-pre.33; an Erlang term the hub wrote itself before,
  # which a later hub reads as no mark: `Hub.Numbers.stored_ids/1`); `at` when, in milliseconds
  # since the epoch (as the hub keeps it in memory).
  def change do
    create table(:hub_wake_marks, primary_key: false) do
      add :number, :string, primary_key: true
      add :ids, :binary, null: false
      add :at, :bigint, null: false
    end

    create index(:hub_wake_marks, [:at])
  end
end
