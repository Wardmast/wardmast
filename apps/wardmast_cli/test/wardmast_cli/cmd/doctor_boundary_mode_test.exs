defmodule WardmastCli.Cmd.DoctorBoundaryModeTest do
  use WardmastCli.CliCase, async: false

  alias WardmastCli.Cmd.Doctor

  @workspaces_resp %{"data" => [%{"id" => "ws-1", "name" => "default", "prefix" => "bd"}]}
  @repos_resp %{"data" => [%{"name" => "tonic", "source" => "default", "path" => "/srv/tonic"}]}

  defp matching_version_resp do
    %{
      "version" => WardmastCli.Version.app_version(),
      "sha" => WardmastCli.Version.git_sha_clean(),
      "built_at" => "2026-01-01T00:00:00Z",
      "booted_at" => "2026-01-01T00:01:00Z"
    }
  end

  defp base_routes(extra) do
    [
      {{"get", "/api/workspaces"}, {@workspaces_resp, 200}},
      {{"get", "/api/repos"}, {@repos_resp, 200}},
      {{"get", "/api/version"}, {matching_version_resp(), 200}},
      {{"get", "/api/server/migrations"}, {%{"status" => "ok", "pending_count" => 0}, 200}}
    ] ++ extra
  end

  test "reports [ ok ] and lists every egress source when boundary mode is active" do
    report = %{
      "enabled" => true,
      "env_forced" => true,
      "internal_registry_prefix" => "registry.internal:5000/mirror",
      "ok" => true,
      "problems" => [],
      "sources" => [
        %{
          "id" => "update_check",
          "name" => "Update check",
          "state" => "disabled",
          "endpoint" => nil,
          "detail" => "disabled in boundary mode"
        },
        %{
          "id" => "crash_reporting",
          "name" => "Crash reporting (AppSignal)",
          "state" => "disabled",
          "endpoint" => nil,
          "detail" => "forced off in boundary mode"
        },
        %{
          "id" => "dashboard_fonts",
          "name" => "Dashboard fonts",
          "state" => "bundled",
          "endpoint" => "/fonts/*",
          "detail" => "bundled locally under priv/static/fonts"
        },
        %{
          "id" => "container_registries",
          "name" => "Container registries",
          "state" => "configured",
          "endpoint" => "registry.internal:5000/mirror",
          "detail" => "internal registry configured"
        }
      ]
    }

    stub_routes(base_routes([{{"get", "/api/server/boundary_mode"}, {report, 200}}]))

    {out, _err, exit_code} = capture(fn -> Doctor.run(["--all"]) end)
    assert exit_code == 0
    assert out =~ "[ ok ] boundary mode"
    assert out =~ "Update check: disabled"
    assert out =~ "Crash reporting (AppSignal): disabled"
    assert out =~ "Dashboard fonts: bundled"
    assert out =~ "Container registries: configured (registry.internal:5000/mirror)"
  end

  test "reports [fail] when boundary mode has misconfigured public sources" do
    report = %{
      "enabled" => true,
      "env_forced" => false,
      "internal_registry_prefix" => nil,
      "ok" => false,
      "problems" => ["container_registries: public registries configured"],
      "sources" => [
        %{
          "id" => "container_registries",
          "name" => "Container registries",
          "state" => "misconfigured",
          "endpoint" => "ghcr.io/acme",
          "detail" => "public registries configured (ghcr.io/acme)"
        }
      ]
    }

    stub_routes(base_routes([{{"get", "/api/server/boundary_mode"}, {report, 200}}]))

    {out, _err, exit_code} = capture(fn -> Doctor.run(["--all"]) end)
    assert exit_code == 1
    assert out =~ "[fail] boundary mode"
    assert out =~ "Container registries: misconfigured (ghcr.io/acme)"
  end

  test "reports [n/a ] when boundary mode is off and still lists sources" do
    report = %{
      "enabled" => false,
      "env_forced" => false,
      "internal_registry_prefix" => nil,
      "ok" => true,
      "problems" => [],
      "sources" => [
        %{
          "id" => "update_check",
          "name" => "Update check",
          "state" => "enabled",
          "endpoint" => "https://api.github.com",
          "detail" => "polling GitHub releases"
        }
      ]
    }

    stub_routes(base_routes([{{"get", "/api/server/boundary_mode"}, {report, 200}}]))

    {out, _err, exit_code} = capture(fn -> Doctor.run(["--all"]) end)
    assert exit_code == 0
    assert out =~ "[n/a ] boundary mode"
    assert out =~ "Update check: enabled"
  end
end
