defmodule Wardmast.BoundaryModeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.BoundaryMode
  alias Wardmast.Settings
  alias Wardmast.Settings.Registry

  setup do
    prev_bm = Application.get_env(:wardmast, :boundary_mode)
    prev_reg = Application.get_env(:wardmast, :internal_registry)
    prev_env_bm = System.get_env("WARDMAST_BOUNDARY_MODE")
    prev_env_reg = System.get_env("WARDMAST_INTERNAL_REGISTRY")

    on_exit(fn ->
      restore_app(:boundary_mode, prev_bm)
      restore_app(:internal_registry, prev_reg)
      restore_env("WARDMAST_BOUNDARY_MODE", prev_env_bm)
      restore_env("WARDMAST_INTERNAL_REGISTRY", prev_env_reg)
      Settings.set_boundary_mode(nil)
      Settings.set_boundary_registry_prefix(nil)
    end)

    :ok
  end

  defp restore_app(k, nil), do: Application.delete_env(:wardmast, k)
  defp restore_app(k, v), do: Application.put_env(:wardmast, k, v)

  defp restore_env(k, nil), do: System.delete_env(k)
  defp restore_env(k, v), do: System.put_env(k, v)

  test "off by default, toggles via Settings or env/app config" do
    refute BoundaryMode.enabled?()

    {:ok, true} = Registry.put("boundary_mode", true)
    assert BoundaryMode.enabled?()

    {:ok, false} = Registry.put("boundary_mode", false)
    refute BoundaryMode.enabled?()

    System.put_env("WARDMAST_BOUNDARY_MODE", "true")
    assert BoundaryMode.enabled?()
    assert Registry.describe("boundary_mode").value == true
  end

  test "boundary_mode and boundary.registry_prefix are operator-only" do
    for {key, val} <- [{"boundary_mode", true}, {"boundary.registry_prefix", "reg.corp/mirror"}] do
      assert key in Registry.operator_only_keys()
      assert {:error, {:unauthorized, _}} = Registry.put(key, val, authority: :coordinator)
    end
  end

  test "identifies public registries and rewrites managed images onto internal prefix" do
    assert BoundaryMode.public_image?("ghcr.io/tailscale/tailscale:v1.104.1")
    assert BoundaryMode.public_image?("docker.io/library/debian:trixie-slim")
    assert BoundaryMode.public_image?("debian:12")
    assert BoundaryMode.public_image?("oci://ghcr.io/wardmast/charts/wardmast-node")
    refute BoundaryMode.public_image?("registry.internal.corp/arbiter/worker:1")
    refute BoundaryMode.public_image?("localhost:5000/arbiter/worker:1")

    Application.put_env(:wardmast, :boundary_mode, true)

    assert {:error, {:public_registry_forbidden, _}} =
             BoundaryMode.resolve_managed_image("ghcr.io/tailscale/tailscale:v1.104.1")

    {:ok, _} = Registry.put("boundary.registry_prefix", "registry.internal.corp/mirror")

    assert {:ok, "registry.internal.corp/mirror/tailscale/tailscale:v1.104.1"} =
             BoundaryMode.resolve_managed_image("ghcr.io/tailscale/tailscale:v1.104.1")

    assert {:ok, "oci://registry.internal.corp/mirror/wardmast/charts/wardmast-node"} =
             BoundaryMode.resolve_managed_image("oci://ghcr.io/wardmast/charts/wardmast-node")
  end
end
