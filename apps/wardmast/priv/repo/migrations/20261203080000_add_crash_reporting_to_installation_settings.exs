defmodule Arbiter.Repo.Migrations.AddCrashReportingToInstallationSettings do
  @moduledoc """
  PKG 17 (bd-8j363w): opt-in crash reporting flag (`crash_reporting_enabled`,
  NULL/false = off by default) and resettable random per-install identifier
  (`crash_reporting_install_id`).
  """

  use Ecto.Migration

  def change do
    alter table(:installation_settings) do
      add :crash_reporting_enabled, :boolean
      add :crash_reporting_install_id, :string
    end
  end
end
