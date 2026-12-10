defmodule WardmastCli.Cmd.Doctor.SandboxFamilyOverridesTest do
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.Doctor.Checks
  alias WardmastCli.Cmd.Doctor.Scope

  test "returns :na when no workspace defines sandbox.families overrides" do
    result =
      Checks.check_sandbox_family_overrides(%Scope{known?: true, sandbox_family_overrides: []})

    assert result.status == :na
    assert result.name == "sandbox family overrides"
  end

  test "returns :ok summarizing each family override and its inherited backend" do
    scope = %Scope{
      known?: true,
      sandbox_family_overrides: [
        %{
          "workspace" => "vstim",
          "scope" => "workspace",
          "family" => "google",
          "overrides" => %{"local_backend" => "bwrap", "review_backend" => "bwrap"},
          "inherited" => %{"local_backend" => "podman", "review_backend" => "podman"}
        }
      ]
    }

    result = Checks.check_sandbox_family_overrides(scope)
    assert result.status == :ok
    assert result.name == "sandbox family overrides"
    assert result.detail =~ "vstim"
    assert result.detail =~ "google"
    assert result.detail =~ "bwrap"
    assert result.detail =~ "podman"
  end
end
