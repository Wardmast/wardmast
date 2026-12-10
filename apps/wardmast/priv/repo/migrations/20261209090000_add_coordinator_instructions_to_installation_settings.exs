defmodule Arbiter.Repo.Migrations.AddCoordinatorInstructionsToInstallationSettings do
  @moduledoc """
  The installation-level coordinator instructions overlay (bd-bz5tbn):
  free text appended to the bundled coordinator doctrine. Nullable; NULL = no
  overlay.
  """

  use Ecto.Migration

  def change do
    alter table(:installation_settings) do
      add :coordinator_instructions, :text
    end
  end
end
