defmodule WardmastWeb.Api.SessionFirstRunControllerTest do
  use WardmastWeb.ConnCase, async: false

  alias Wardmast.MCP.Scope
  alias Wardmast.Sessions.FirstRun
  alias Wardmast.Sessions.Session
  alias Wardmast.Tasks.Workspace

  setup do
    on_exit(fn -> FirstRun.reset() end)
    :ok
  end

  describe "GET /api/sessions/first_run" do
    test "returns first_run: true and the state-driven brief on a fresh install", %{conn: conn} do
      body = conn |> get("/api/sessions/first_run") |> json_response(200)

      assert body["first_run"] == true
      assert "no_workspace" in body["reasons"]
      assert "no_repos" in body["reasons"]
      assert "no_tracker" in body["reasons"]
      assert "no_prior_coordinator_session" in body["reasons"]
      assert body["brief"] == FirstRun.brief(FirstRun.state(can_dispatch: true))
      assert body["brief"] =~ "ward doctor"
    end

    test "returns first_run: false and brief: nil once configured with a prior session", %{
      conn: conn
    } do
      {:ok, _ws} =
        Ash.create(Workspace, %{
          name: "configured",
          prefix: "cfg",
          config: %{
            "repo_paths" => %{"app" => "/srv/example/app"},
            "tracker" => %{"type" => "github", "config" => %{"owner" => "a", "repo" => "b"}}
          }
        })

      {:ok, _session} = Ash.create(Session, %{provider: :claude_code, kind: :coordinator})

      body = conn |> get("/api/sessions/first_run") |> json_response(200)

      assert body["first_run"] == false
      assert body["reasons"] == []
      assert body["brief"] == nil
    end

    test "completion marker clears first_run and show_again restores it", %{conn: conn} do
      {:ok, true} = FirstRun.complete()

      assert %{"first_run" => false, "brief" => nil} =
               conn |> get("/api/sessions/first_run") |> json_response(200)

      {:ok, false} = FirstRun.show_again()
      body = conn |> get("/api/sessions/first_run") |> json_response(200)
      assert body["first_run"] == true
      assert is_binary(body["brief"])
      assert body["brief"] =~ "again"
    end

    test "rejects a worker token with 403", %{conn: conn} do
      {:ok, ws} = Ash.create(Workspace, %{name: "w", prefix: "w"})

      {:ok, task} =
        Ash.create(Wardmast.Tasks.Issue, %{title: "t", workspace_id: ws.id})

      token = Scope.mint_worker(task, "app")
      conn = Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token)

      assert json_response(get(conn, "/api/sessions/first_run"), 403)
    end
  end
end
