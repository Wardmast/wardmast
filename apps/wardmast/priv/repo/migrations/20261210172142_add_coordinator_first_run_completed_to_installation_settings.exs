defmodule Wardmast.Repo.Migrations.AddCoordinatorFirstRunCompletedToInstallationSettings do
  @moduledoc """
  HC T7 (bd-bn7brt): completion marker for the coordinator first-run
  conversation (`coordinator.first_run_completed`). Nullable: `nil` = automatic
  from server triggers, `true` = completed (clears `first_run`), `false` =
  reopened ("show intro again" in the dock).
  """

  use Ecto.Migration

  def change do
    alter table(:installation_settings) do
      add :coordinator_first_run_completed, :boolean
    end
  end
end
