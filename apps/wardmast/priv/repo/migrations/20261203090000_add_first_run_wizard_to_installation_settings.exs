defmodule Arbiter.Repo.Migrations.AddFirstRunWizardToInstallationSettings do
  @moduledoc """
  The first-run wizard's outcome (`completed` | `skipped`). Nullable; NULL means
  the wizard has neither been finished nor skipped, so an installation with no
  workspace is still led to it.
  """

  use Ecto.Migration

  def change do
    alter table(:installation_settings) do
      add :first_run_wizard, :text
    end
  end
end
