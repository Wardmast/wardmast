defmodule Wardmast.Worker.Image.BoundaryModeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.NodeAgent.K8s.ControllerManifest
  alias Wardmast.NodeAgent.K8s.InstallManifest
  alias Wardmast.Nodes.ClusterInstall
  alias Wardmast.Settings
  alias Wardmast.Worker.Image.Pins
  alias Wardmast.Worker.Image.Prebuilt
  alias Wardmast.Worker.Image.Registry

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_reg = Application.get_env(:wardmast, :internal_registry)
    prev_settings_bnd = Settings.boundary_mode()
    prev_settings_reg = Settings.boundary_registry_prefix()
    prev_nodes_url = Settings.nodes_public_url()
    prev_nodes_reg = Settings.nodes_registry()
    prev_chart_ref = Settings.nodes_chart_ref()

    on_exit(fn ->
      restore_app_env(:boundary_mode, prev_bnd)
      restore_app_env(:internal_registry, prev_reg)
      Settings.set_boundary_mode(prev_settings_bnd)
      Settings.set_boundary_registry_prefix(prev_settings_reg)
      Settings.set_nodes_public_url(prev_nodes_url)
      Settings.set_nodes_registry(prev_nodes_reg)
      Settings.set_nodes_chart_ref(prev_chart_ref)
    end)

    :ok
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:wardmast, key)
  defp restore_app_env(key, val), do: Application.put_env(:wardmast, key, val)

  describe "Registry.fetch/1 and Registry.resolve/3" do
    test "refuses public registries in boundary mode while allowing internal ones" do
      Application.put_env(:wardmast, :boundary_mode, true)

      assert {:error, {:public_registry_forbidden, "ghcr.io/acme"}} =
               Registry.fetch(config: %{registry: "ghcr.io/acme"})

      assert {:error, {:public_registry_forbidden, "docker.io/acme"}} =
               Registry.resolve(%{config: %{}}, "my-repo", config: %{registry: "docker.io/acme"})

      assert {:error, {:public_registry_forbidden, "ghcr.io/repo"}} =
               Registry.resolve(
                 %{
                   config: %{
                     "worker" => %{
                       "repos" => %{"my-repo" => %{"image" => %{"registry" => "ghcr.io/repo"}}}
                     }
                   }
                 },
                 "my-repo",
                 config: %{registry: "registry.internal:5000/arbiter"}
               )

      assert {:ok, %Registry{registry: "registry.internal:5000/arbiter"}} =
               Registry.fetch(config: %{registry: "registry.internal:5000/arbiter"})
    end
  end

  describe "Prebuilt.plan/3 and Pins.resolve_remote/2" do
    test "Prebuilt.plan refuses public image refs before running skopeo/podman" do
      Application.put_env(:wardmast, :boundary_mode, true)
      parent = self()

      runner = fn cmd, args, _opts ->
        send(parent, {:runner_called, cmd, args})
        {"", 1}
      end

      assert {:error, {:public_registry_forbidden, "ghcr.io/acme/ci:latest"}} =
               Prebuilt.plan(".", "main",
                 image: %{ref: "ghcr.io/acme/ci:latest"},
                 runner: runner
               )

      refute_receive {:runner_called, _, _}
    end

    test "Pins.resolve_remote refuses public refs without prefix and rewrites with internal prefix" do
      Application.put_env(:wardmast, :boundary_mode, true)
      parent = self()
      digest = "sha256:" <> String.duplicate("a", 64)

      refuse_runner = fn cmd, args, _opts ->
        send(parent, {:unexpected_runner, cmd, args})
        {"", 1}
      end

      assert {:error, msg} =
               Pins.resolve_remote("docker.io/library/debian:12", runner: refuse_runner)

      assert msg =~ "boundary mode"
      refute_receive {:unexpected_runner, _, _}

      {:ok, _} = Settings.set_boundary_registry_prefix("registry.internal:5000/mirror")

      allow_runner = fn cmd, args, _opts ->
        send(parent, {:ran, cmd, args})
        {digest <> "\n", 0}
      end

      assert {:ok, ^digest} =
               Pins.resolve_remote("docker.io/library/debian:12", runner: allow_runner)

      assert_receive {:ran, "skopeo",
                      [
                        "inspect",
                        "--no-tags",
                        "--format",
                        "{{.Digest}}",
                        "docker://registry.internal:5000/mirror/library/debian:12"
                      ]}
    end
  end

  describe "K8s tailscale sidecar, controller image, and chart refs" do
    @base_opts [
      image: "registry.internal:5000/wardmast/wardmast-controller:0.1.0",
      primary_url: "https://arbiter.internal",
      node_name: "k8s-1"
    ]

    test "ControllerManifest refuses ghcr.io/tailscale without internal prefix and rewrites when set" do
      Application.put_env(:wardmast, :boundary_mode, true)

      assert {:error, {:public_registry_forbidden, "ghcr.io/tailscale/tailscale:" <> _}} =
               ControllerManifest.deployment([reach: :tailscale] ++ @base_opts)

      assert {:ok, _} = Settings.set_boundary_registry_prefix("registry.internal:5000/mirror")

      assert {:ok, deployment} = ControllerManifest.deployment([reach: :tailscale] ++ @base_opts)

      sidecar =
        deployment
        |> get_in(["spec", "template", "spec", "containers"])
        |> Enum.find(&(&1["name"] == "tailscale"))

      assert String.starts_with?(
               sidecar["image"],
               "registry.internal:5000/mirror/tailscale/tailscale:"
             )
    end

    test "ControllerManifest refuses public controller image without internal prefix" do
      Application.put_env(:wardmast, :boundary_mode, true)

      assert {:error, {:public_registry_forbidden, "ghcr.io/wardmast/wardmast-controller:0.1.0"}} =
               ControllerManifest.deployment(
                 Keyword.put(@base_opts, :image, "ghcr.io/wardmast/wardmast-controller:0.1.0")
               )
    end

    test "InstallManifest refuses public registries param and public tailscale without prefix" do
      Application.put_env(:wardmast, :boundary_mode, true)

      assert {:error, errors} =
               InstallManifest.parse(%{
                 "name" => "k8s-1",
                 "primary_cidrs" => "10.0.0.1/32",
                 "registries" => "ghcr.io/my-app/=secret"
               })

      assert Enum.any?(errors, &String.contains?(&1, "boundary mode"))

      assert {:ok, spec} =
               InstallManifest.parse(%{
                 "name" => "k8s-1",
                 "reach" => "tailscale",
                 "api_cidrs" => "10.0.0.1/32"
               })

      assert {:error, {:public_registry_forbidden, "ghcr.io/tailscale/tailscale:" <> _}} =
               InstallManifest.render(spec,
                 image: "registry.internal:5000/wardmast/controller:0.1.0",
                 primary_url: "https://arbiter.internal",
                 registry: "registry.internal:5000/arbiter/"
               )
    end

    test "ClusterInstall.values_server refuses public defaults without prefix and rewrites when set" do
      Application.put_env(:wardmast, :boundary_mode, true)
      {:ok, _} = Settings.set_nodes_public_url("https://arbiter.internal")
      {:ok, _} = Settings.set_nodes_registry("registry.internal:5000/arbiter")

      assert {:error, {:public_registry_forbidden, _}} = ClusterInstall.values_server()

      {:ok, _} = Settings.set_boundary_registry_prefix("registry.internal:5000/mirror")

      assert {:ok, server} = ClusterInstall.values_server()

      assert Keyword.fetch!(server, :chart_ref) ==
               "oci://registry.internal:5000/mirror/wardmast/charts/wardmast-node"

      assert Keyword.fetch!(server, :image_repository) ==
               "registry.internal:5000/mirror/wardmast/wardmast-controller"
    end
  end
end
