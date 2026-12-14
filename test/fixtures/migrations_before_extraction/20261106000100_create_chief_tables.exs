defmodule Chief.Repo.BeforeExtraction.CreateChiefTables do
  use Ecto.Migration

  def change do
    create table(:agents) do
      add :name, :string, null: false
      add :repo_path, :string, null: false
      add :runtime, :string, null: false, default: "claude_channel"
      add :allowed_tools, :text, null: false, default: "[]"
      add :permission_mode, :string
      add :extra_args, :text, null: false, default: "[]"
      add :timeout_ms, :integer, null: false, default: 1_800_000
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agents, [:name])

    create table(:jobs) do
      add :name, :string, null: false
      add :agent_id, references(:agents, on_delete: :restrict), null: false
      add :prompt, :text, null: false
      add :cron, :string
      add :enabled, :boolean, null: false, default: true
      # Last minute the scheduler evaluated for this job (UTC, minute precision).
      add :schedule_checked_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:jobs, [:name])

    create table(:runs) do
      add :job_id, references(:jobs, on_delete: :nilify_all)
      add :agent_id, references(:agents, on_delete: :restrict), null: false
      add :source_run_id, references(:runs, on_delete: :nilify_all)
      add :trigger, :string, null: false
      add :prompt_snapshot, :text, null: false
      add :agent_config_snapshot, :text, null: false
      add :status, :string, null: false, default: "queued"
      add :outcome, :string
      add :summary, :text
      add :question, :text
      add :report_path, :string
      add :follow_ups, :text
      add :session_id, :string, null: false
      add :slack_thread_ts, :string
      add :scheduled_slot_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:runs, [:session_id])
    create index(:runs, [:status])
    create index(:runs, [:job_id])

    create table(:turns) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :index, :integer, null: false
      add :kind, :string, null: false
      add :session_id, :string, null: false
      add :input, :text, null: false
      add :sender_kind, :string, null: false
      add :sender_principal, :string, null: false
      add :sender_via, :string, null: false
      add :status, :string, null: false, default: "queued"
      add :os_pid, :integer
      add :exit_status, :integer
      add :raw_envelope, :text
      add :stderr_path, :string
      add :structured_output, :text
      add :agent_reported_status, :string
      add :error, :text
      add :note, :text
      add :started_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:turns, [:run_id, :index])

    # Safeguard 5: at most one active turn per session, enforced by the database.
    create unique_index(:turns, [:session_id],
             where: "status IN ('queued', 'launching', 'delivered', 'running')",
             name: :turns_one_active_per_session
           )

    create table(:messages) do
      add :run_id, references(:runs, on_delete: :nothing)
      add :turn_id, references(:turns, on_delete: :nothing)
      add :session_id, :string
      add :direction, :string, null: false
      add :kind, :string, null: false
      add :sender_kind, :string, null: false
      add :sender_principal, :string, null: false
      add :sender_via, :string, null: false
      add :body, :text
      add :meta, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:messages, [:run_id])

    # Safeguard 9: the messages/events log is append-only at the database level.
    execute(
      """
      CREATE TRIGGER messages_no_update BEFORE UPDATE ON messages
      BEGIN SELECT RAISE(ABORT, 'messages is append-only'); END;
      """,
      "DROP TRIGGER IF EXISTS messages_no_update"
    )

    execute(
      """
      CREATE TRIGGER messages_no_delete BEFORE DELETE ON messages
      BEGIN SELECT RAISE(ABORT, 'messages is append-only'); END;
      """,
      "DROP TRIGGER IF EXISTS messages_no_delete"
    )

    create table(:deliveries) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :turn_id, references(:turns, on_delete: :nilify_all)
      add :channel, :string, null: false
      add :kind, :string, null: false
      add :body, :text, null: false
      add :status, :string, null: false, default: "pending"
      add :attempts, :integer, null: false, default: 0
      add :external_ref, :string
      add :last_error, :text
      timestamps(type: :utc_datetime_usec)
    end

    create index(:deliveries, [:run_id])

    create table(:schedule_slots) do
      add :job_id, references(:jobs, on_delete: :delete_all), null: false
      add :slot_at, :utc_datetime_usec, null: false
      add :status, :string, null: false
      add :run_id, references(:runs, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # Safeguard 8: one enqueue (or one `missed` record) per (job, slot).
    create unique_index(:schedule_slots, [:job_id, :slot_at])
  end
end
