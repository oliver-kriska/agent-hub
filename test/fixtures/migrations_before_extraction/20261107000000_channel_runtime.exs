defmodule Chief.Repo.BeforeExtraction.ChannelRuntime do
  use Ecto.Migration

  def change do
    alter table(:turns) do
      # channel runtime: the event id the agent must ack, and the receipt/deadline clock
      add :message_ref, :string
      add :delivered_at, :utc_datetime_usec
      add :acked_at, :utc_datetime_usec
      add :deadline_at, :utc_datetime_usec
    end

    alter table(:runs) do
      add :blocked_reason, :text
      add :blocked_notified_at, :utc_datetime_usec
    end

    alter table(:jobs) do
      add :overlap, :string, null: false, default: "skip"
      add :catch_up, :string, null: false, default: "skip_missed"
      add :catch_up_cap, :integer, null: false, default: 1
      add :version, :integer, null: false, default: 1
    end

    alter table(:runs) do
      add :job_version, :integer
    end

    # One launch of an interactive session. A relaunch/resume is a new generation with a new
    # token; the previous generation is revoked in the same transaction.
    create table(:channel_sessions) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :session_id, :string, null: false
      add :generation, :integer, null: false
      add :token_hash, :string, null: false
      add :status, :string, null: false
      add :launch_mode, :string, null: false
      add :rex_session, :string
      add :rex_block, :string
      add :claude_pid, :integer
      add :launched_at, :utc_datetime_usec
      add :connected_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
      add :note, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:channel_sessions, [:token_hash])
    create unique_index(:channel_sessions, [:session_id, :generation])

    # one active owner (launch generation) per Claude session
    create unique_index(:channel_sessions, [:session_id],
             where: "status IN ('launching', 'live')",
             name: :channel_sessions_one_owner
           )
  end
end
