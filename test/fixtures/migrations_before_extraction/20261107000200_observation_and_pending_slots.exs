defmodule Chief.Repo.BeforeExtraction.ObservationAndPendingSlots do
  use Ecto.Migration

  def up do
    alter table(:turns) do
      add :usage_limit_screen_tail, :text
    end

    # Invalidate atomically with every definition write, including disable/re-enable
    # between scheduler ticks. A tick alone cannot observe that transition reliably.
    execute("""
    CREATE TRIGGER jobs_drop_pending_slots AFTER UPDATE OF enabled, overlap ON jobs
    WHEN NEW.enabled = 0 OR NEW.overlap != 'coalesce'
    BEGIN
      UPDATE schedule_slots SET status = 'skipped'
      WHERE job_id = NEW.id AND status = 'coalesced';
    END
    """)

    execute("""
    UPDATE schedule_slots SET status = 'skipped'
    WHERE status = 'coalesced' AND job_id IN
      (SELECT id FROM jobs WHERE enabled = 0 OR overlap != 'coalesce')
    """)
  end

  def down do
    execute("DROP TRIGGER jobs_drop_pending_slots")

    alter table(:turns) do
      remove :usage_limit_screen_tail
    end
  end
end
