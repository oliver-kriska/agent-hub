defmodule Chief.Repo.BeforeExtraction.Hub do
  use Ecto.Migration

  # The hub (switchboard) and chief (dispatcher) share one SQLite file for now; hub tables are
  # prefixed `hub_` and never reference chief tables, so they can move to their own database.
  def change do
    # Endpoints that are not chief agents: live sessions, CLI callers, Amp threads.
    # Chief agents are listed by chief itself (see Hub.Provider), remote ones by peer hubs.
    create table(:hub_endpoints) do
      add :name, :string, null: false
      add :kind, :string, null: false
      add :description, :text
      add :harness, :string
      add :address, :string
      add :cwd, :string
      add :last_seen_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:hub_endpoints, [:name])

    # One request from one endpoint to another, and its answer.
    create table(:hub_calls) do
      add :from_name, :string, null: false
      add :from_kind, :string, null: false
      add :from_via, :string
      # Caller-side context the caller's adapter needs to hand the answer back (e.g. "run:42").
      add :from_ref, :string
      add :to_name, :string, null: false
      add :to_kind, :string, null: false
      add :body, :text, null: false
      add :hop, :integer, null: false, default: 1
      add :parent_call_id, references(:hub_calls, on_delete: :nothing)
      # pending -> delivered -> answered | failed | expired | cancelled
      add :status, :string, null: false, default: "pending"
      add :answer, :text
      add :answer_from, :string
      add :answer_via, :string
      add :delivered_at, :utc_datetime_usec
      add :answered_at, :utc_datetime_usec
      add :answer_delivered_at, :utc_datetime_usec
      add :attempts, :integer, null: false, default: 0
      add :answer_attempts, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime_usec
      add :last_error, :text
      add :deadline_at, :utc_datetime_usec, null: false
      # A call that arrived from a peer hub: that hub's host and call id.
      add :origin_host, :string
      add :origin_call_id, :integer
      timestamps(type: :utc_datetime_usec)
    end

    create index(:hub_calls, [:to_name, :status])
    create index(:hub_calls, [:from_name, :status])
    create unique_index(:hub_calls, [:origin_host, :origin_call_id])

    # Append-only ledger of everything the switchboard did.
    create table(:hub_events) do
      add :call_id, :integer
      add :kind, :string, null: false
      add :sender_kind, :string
      add :sender_principal, :string
      add :sender_via, :string
      add :body, :text
      add :meta, :map
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:hub_events, [:call_id])

    for op <- ~w(update delete) do
      execute(
        """
        CREATE TRIGGER hub_events_no_#{op} BEFORE #{String.upcase(op)} ON hub_events
        BEGIN SELECT RAISE(ABORT, 'hub_events is append-only'); END;
        """,
        "DROP TRIGGER IF EXISTS hub_events_no_#{op}"
      )
    end

    # Chief side of agent-to-agent: what an agent is for (shown in the directory), the request
    # chain depth, the hub call a run serves and the call a waiting run expects an answer to.
    alter table(:agents) do
      add :description, :text
    end

    alter table(:runs) do
      add :hop, :integer, null: false, default: 0
      add :hub_call_id, :integer
      add :awaiting_call_id, :integer
    end

    create unique_index(:runs, [:hub_call_id])
  end
end
