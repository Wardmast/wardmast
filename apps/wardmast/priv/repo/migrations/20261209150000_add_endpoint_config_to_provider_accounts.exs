defmodule Wardmast.Repo.Migrations.AddEndpointConfigToProviderAccounts do
  @moduledoc false
  use Ecto.Migration

  def change do
    alter table(:provider_accounts) do
      add :endpoint_config, :map, null: false, default: %{}
    end
  end
end
