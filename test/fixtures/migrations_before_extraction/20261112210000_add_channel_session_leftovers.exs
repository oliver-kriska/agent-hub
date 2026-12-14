defmodule Chief.Repo.BeforeExtraction.AddChannelSessionLeftovers do
  use Ecto.Migration

  # Commands a background session left running when chief stopped it without ending them (a
  # wake's preflight stop, the end-of-run close), as recorded: pid, start time, command. Cancel,
  # resolve and a hard timeout end the ones still running (Chief.Channel.end_carried_leftovers/1).
  def change do
    alter table(:channel_sessions) do
      add :leftovers, :text, null: false, default: "[]"
    end
  end
end
