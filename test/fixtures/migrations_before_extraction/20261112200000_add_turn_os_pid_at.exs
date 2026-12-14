defmodule Chief.Repo.BeforeExtraction.AddTurnOsPidAt do
  use Ecto.Migration

  # When the turn's os_pid was recorded (just after the spawn). Cancel and resolve signal the
  # stored process group only if that PID's process started no later than this, so a PID
  # reused since is left alone (Chief.Channel.ProcTree.started_by?/2).
  def change do
    alter table(:turns) do
      add :os_pid_at, :utc_datetime_usec
    end
  end
end
