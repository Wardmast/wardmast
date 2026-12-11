defmodule WardmastWeb.Api.ServerBoundaryModeTest do
  use WardmastWeb.ConnCase, async: false

  alias Wardmast.Settings

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_settings_bnd = Settings.boundary_mode()
    prev_prefix = Settings.boundary_registry_prefix()

    on_exit(fn ->
      if prev_bnd == nil,
        do: Application.delete_env(:wardmast, :boundary_mode),
        else: Application.put_env(:wardmast, :boundary_mode, prev_bnd)

      Settings.set_boundary_mode(prev_settings_bnd)
      Settings.set_boundary_registry_prefix(prev_prefix)
    end)

    :ok
  end

  test "GET /api/server/boundary_mode reports every egress source under boundary mode", %{
    conn: conn
  } do
    Application.put_env(:wardmast, :boundary_mode, true)
    {:ok, _} = Settings.set_boundary_registry_prefix("registry.internal:5000/mirror")

    body = conn |> get("/api/server/boundary_mode") |> json_response(200)
    assert body["enabled"] == true
    assert body["internal_registry_prefix"] == "registry.internal:5000/mirror"
    assert is_list(body["sources"])

    by_id = Map.new(body["sources"], &{&1["id"], &1})

    for id <- ~w(
          update_check crash_reporting dashboard_fonts container_registries
          cli_downloads quota_polling node_join_script model_endpoints forges
        ) do
      assert Map.has_key?(by_id, id)
    end

    assert by_id["update_check"]["state"] == "disabled"
    assert by_id["crash_reporting"]["state"] == "disabled"
    assert by_id["dashboard_fonts"]["state"] == "bundled"
    assert by_id["container_registries"]["state"] == "configured"
    assert by_id["cli_downloads"]["state"] == "disabled"
    assert by_id["quota_polling"]["state"] == "disabled"
    assert by_id["node_join_script"]["state"] == "refused"
  end

  test "GET /api/server/boundary_mode reflects boundary mode off", %{conn: conn} do
    body = conn |> get("/api/server/boundary_mode") |> json_response(200)
    assert body["enabled"] == false
    assert is_list(body["sources"])
  end
end
