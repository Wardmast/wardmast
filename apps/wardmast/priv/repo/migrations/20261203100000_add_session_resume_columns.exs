defmodule Arbiter.Repo.Migrations.AddSessionResumeColumns do
  @moduledoc """
  Resume-on-relaunch lineage for browser-hosted coordinator sessions (bd-avph78,
  RFC §7.5/§12.5).

    * `resumed_from_id` — the earlier session row this one was relaunched from.
      Following it walks the row lineage; each row's own `provider_session_id`
      is the provider-side id it held (rollover keeps that current).
    * `resume_mode` — `resumed` (the launch argv carried `--resume <sid>`) or
      `cold` (the previous provider session was missing/expired/unseedable).
    * `resume_note` — the operator-readable reason for the mode, shown on the
      sessions list so a cold start is never silent.

  No foreign key on `resumed_from_id`: it is history, like `usage_events`'
  `session_id`.
  """

  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :resumed_from_id, :binary_id
      add :resume_mode, :text
      add :resume_note, :text
    end

    create index(:sessions, [:resumed_from_id])
  end

  def down do
    drop index(:sessions, [:resumed_from_id])

    alter table(:sessions) do
      remove :resumed_from_id
      remove :resume_mode
      remove :resume_note
    end
  end
end
