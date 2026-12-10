defmodule WardmastWeb.NodeJoinBoundaryTest do
  use WardmastWeb.ConnCase, async: false

  alias Wardmast.Settings

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_settings_bnd = Settings.boundary_mode()
    prev_url = Settings.nodes_public_url()

    {:ok, _} = Settings.set_nodes_public_url("https://primary.example.ts.net")

    on_exit(fn ->
      if prev_bnd == nil,
        do: Application.delete_env(:wardmast, :boundary_mode),
        else: Application.put_env(:wardmast, :boundary_mode, prev_bnd)

      Settings.set_boundary_mode(prev_settings_bnd)
      Settings.set_nodes_public_url(prev_url)
    end)

    :ok
  end

  test "GET /nodes/join, GET /join, and POST /nodes/pair return 403 in boundary mode" do
    Application.put_env(:wardmast, :boundary_mode, true)

    conn_nodes_join =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(@endpoint, :get, "/nodes/join")

    assert conn_nodes_join.status == 403
    assert conn_nodes_join.resp_body =~ "boundary mode"
    refute conn_nodes_join.resp_body =~ "#!/usr/bin/env bash"

    conn_join =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(@endpoint, :get, "/join")

    assert conn_join.status == 403
    assert conn_join.resp_body =~ "boundary mode"

    conn_pair =
      Phoenix.ConnTest.build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json")
      |> Phoenix.ConnTest.dispatch(
        @endpoint,
        :post,
        "/nodes/pair",
        Jason.encode!(%{"hostname" => "box"})
      )

    assert conn_pair.status == 403
    assert %{"error" => %{"message" => err}} = Jason.decode!(conn_pair.resp_body)
    assert err =~ "boundary mode"
  end

  test "Settings.set_boundary_mode(true) dynamically disables GET /nodes/join" do
    conn_before =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(@endpoint, :get, "/nodes/join")

    assert conn_before.status == 200

    {:ok, _} = Settings.set_boundary_mode(true)

    conn_after =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.dispatch(@endpoint, :get, "/nodes/join")

    assert conn_after.status == 403
    assert conn_after.resp_body =~ "boundary mode"
  end
end
