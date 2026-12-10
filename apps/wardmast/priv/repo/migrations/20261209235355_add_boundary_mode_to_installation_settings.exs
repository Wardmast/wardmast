defmodule Arbiter.Repo.Migrations.AddBoundaryModeToInstallationSettings do
  @moduledoc """
  BND-2: installation-wide `boundary_mode` switch and optional
  `boundary.registry_prefix` for mirroring container images internally.
  """

  use Ecto.Migration

  def change do
    alter table(:installation_settings) do
      add :boundary_mode, :boolean
      add :boundary_registry_prefix, :string
    end
  end
end
