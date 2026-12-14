defmodule Chief.Repo.BeforeExtraction.SlackReviewSafety do
  use Ecto.Migration

  def change do
    alter table(:deliveries) do
      add :post_attempted_at, :utc_datetime_usec
    end

    # Existing Slack workers incremented attempts before HTTP. Treat those rows as
    # ambiguous sends rather than allowing the new first-post fast path to duplicate them.
    execute(
      "UPDATE deliveries SET post_attempted_at = updated_at WHERE channel = 'slack' AND attempts > 0",
      "SELECT 1"
    )

    create unique_index(:runs, [:slack_channel_id, :slack_thread_ts])
  end
end
