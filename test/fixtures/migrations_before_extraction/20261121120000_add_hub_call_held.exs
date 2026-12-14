defmodule Chief.Repo.BeforeExtraction.AddHubCallHeld do
  use Ecto.Migration

  # A call its callee holds for its user's decision (`Hub.hold_call/3`): since when, and the
  # one short question. A mark, not a status: the call stays `delivered`. Set by the callee's
  # `hold`, cleared by its next `progress` or `answer`. `held_shown_at`: when the caller was
  # told of this hold, stamped by one conditional update, so it is told once per hold.
  def change do
    alter table(:hub_calls) do
      add :held_at, :utc_datetime_usec
      add :held_reason, :string
      add :held_shown_at, :utc_datetime_usec
    end
  end
end
