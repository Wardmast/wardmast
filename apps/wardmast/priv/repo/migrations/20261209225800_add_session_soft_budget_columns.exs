defmodule Wardmast.Repo.Migrations.AddSessionSoftBudgetColumns do
  @moduledoc """
  The per-session soft budget and the quota-aware launch gate for hosted
  coordinator sessions (bd-cq6kua, HC T10).

    * `budget_noted_at` — when `Wardmast.Sessions.BudgetWatch` last typed the
      soft-budget stop note into the session. The note goes out once per UTC
      day; keeping the stamp on the row is what holds that across a restart.
    * `launch_warning` — what `Wardmast.Sessions.LaunchGate` warned about when
      the session was launched while its account was near its quota limit
      (policy `warn`), so the launch surfaces can say so after the fact.
  """

  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :budget_noted_at, :utc_datetime_usec
      add :launch_warning, :text
    end
  end
end
