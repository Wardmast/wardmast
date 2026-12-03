defmodule WardmastWeb.Api.TrackerControllerTest do
  use WardmastWeb.ConnCase, async: false

  alias Wardmast.Tasks.Workspace
  alias Wardmast.Trackers.GitHub.Config

  @viewer "tracker-worker"
  @env_var "WARDMAST_TRACKER_CTRL_TOKEN"

  setup %{conn: conn} do
    System.put_env(@env_var, "tracker-test-token")

    {:ok, github_ws} =
      Ash.create(Workspace, %{
        name: "tracker-ctrl-gh",
        prefix: "tctl",
        config: %{
          "tracker" => %{
            "type" => "github",
            "config" => %{
              "owner" => "ryanrborn",
              "repo" => "arbiter",
              "credentials_ref" => "env:#{@env_var}"
            }
          }
        }
      })

    {:ok, none_ws} = Ash.create(Workspace, %{name: "tracker-ctrl-none", prefix: "tcno"})

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    {:ok, conn: put_req_header(conn, "accept", "application/json"), gh: github_ws, none: none_ws}
  end

  defp stub(fun), do: Req.Test.stub(Wardmast.Trackers.GitHub.HTTP, fun)

  describe "GET /api/workspaces/:workspace_id/tracker/issues" do
    test "returns normalized issue summaries for a GitHub-configured workspace", %{
      conn: conn,
      gh: ws
    } do
      stub(fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/user"} ->
            Req.Test.json(conn, %{"login" => @viewer})

          {"GET", "/repos/ryanrborn/arbiter/issues"} ->
            Req.Test.json(conn, [
              %{
                "number" => 42,
                "title" => "First",
                "state" => "open",
                "html_url" => "https://github.com/ryanrborn/arbiter/issues/42",
                "assignees" => [%{"login" => @viewer}]
              }
            ])
        end
      end)

      conn = get(conn, ~p"/api/workspaces/#{ws.id}/tracker/issues")
      body = json_response(conn, 200)
      assert body["supported"] == true
      assert [item] = body["data"]
      assert item["ref"] == "42"
      assert item["title"] == "First"
      assert item["status"] == "open"
      assert item["url"] == "https://github.com/ryanrborn/arbiter/issues/42"
      assert item["assignees"] == [@viewer]
    end

    # bd-43sydg: a GitHub App cannot be an assignee, so with no personal token the
    # listing is by claim label and the response says so.
    test "a GitHub App tracker with no personal token lists by label and says so", %{conn: conn} do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
      mint = Wardmast.Worker.GitCredential.HTTP
      Application.put_env(:wardmast, :host_credential_req_options, plug: {Req.Test, mint})
      Wardmast.Worker.HostCredential.Cache.clear()
      on_exit(fn -> Application.delete_env(:wardmast, :host_credential_req_options) end)

      Req.Test.stub(mint, fn conn ->
        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{"token" => "ghs_app", "expires_at" => "2099-01-01T00:00:00Z"})
      end)

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "tracker-ctrl-app",
          prefix: "tcap",
          config: %{
            "tracker" => %{
              "type" => "github",
              "config" => %{"owner" => "acme", "repo" => "tonic", "claim_label" => "mine"}
            },
            "git_credentials" => %{
              "repos" => %{
                "tonic" => %{
                  "kind" => "github_app",
                  "app_id" => "42",
                  "installation_id" => "7",
                  "private_key_secret" => "APP_KEY"
                }
              }
            }
          },
          secrets: %{"APP_KEY" => pem}
        })

      stub(fn conn ->
        assert ["Bearer ghs_app"] = Plug.Conn.get_req_header(conn, "authorization")
        assert conn.request_path == "/repos/acme/tonic/issues"
        assert URI.decode_query(conn.query_string)["labels"] == "mine"
        Req.Test.json(conn, [%{"number" => 9, "title" => "Labelled", "state" => "open"}])
      end)

      body = conn |> get(~p"/api/workspaces/#{ws.id}/tracker/issues") |> json_response(200)
      assert [%{"ref" => "9"}] = body["data"]
      assert %{"mode" => "label", "label" => "mine", "note" => note} = body["filter"]
      assert note =~ "mine"
    end

    test "returns supported=false with empty data when tracker is none", %{conn: conn, none: ws} do
      conn = get(conn, ~p"/api/workspaces/#{ws.id}/tracker/issues")
      body = json_response(conn, 200)
      assert body["supported"] == false
      assert body["data"] == []
    end

    test "401 from tracker is surfaced as a tracker_error envelope", %{conn: conn, gh: ws} do
      stub(fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/user"} ->
            conn
            |> Plug.Conn.put_status(401)
            |> Req.Test.json(%{"message" => "Bad credentials"})
        end
      end)

      conn = get(conn, ~p"/api/workspaces/#{ws.id}/tracker/issues")
      assert %{"error" => %{"type" => "tracker_error"}} = json_response(conn, 401)
    end
  end

  describe "POST /api/workspaces/:workspace_id/tracker/tickets" do
    # bd-1ozks5: `assignee` is still accepted for one release — the local
    # assignee field is gone, so it's ignored and reported back as a warning
    # rather than rejected outright.
    test "accepts and ignores a deprecated `assignee`, with a warning", %{conn: conn, gh: ws} do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{"number" => 501, "html_url" => "https://github.com/o/r/issues/501"})
      end)

      conn =
        post(conn, ~p"/api/workspaces/#{ws.id}/tracker/tickets", %{
          "title" => "unclaimed work",
          "assignee" => "alice"
        })

      body = json_response(conn, 201)
      assert body["ref"] == "501"
      assert [warning] = body["warnings"]
      assert warning =~ "assignee"
    end

    test "no warnings key when assignee isn't passed", %{conn: conn, gh: ws} do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{"number" => 502, "html_url" => "https://github.com/o/r/issues/502"})
      end)

      conn = post(conn, ~p"/api/workspaces/#{ws.id}/tracker/tickets", %{"title" => "clean"})

      body = json_response(conn, 201)
      refute Map.has_key?(body, "warnings")
    end
  end

  describe "POST /api/tracker/migrate_epics" do
    setup do
      System.put_env("WARDMAST_EPIC_MIG_CTRL_TOKEN", "tok")

      {:ok, ws} =
        Ash.create(Workspace, %{
          name: "tracker-ctrl-sc",
          prefix: "tcsc",
          config: %{
            "tracker" => %{
              "type" => "shortcut",
              "config" => %{"credentials_ref" => "env:WARDMAST_EPIC_MIG_CTRL_TOKEN"}
            }
          }
        })

      epic =
        Ash.create!(Wardmast.Tasks.Issue, %{
          title: "Epic: legacy",
          description: "d",
          workspace_id: ws.id,
          issue_type: :epic,
          tracker_type: :shortcut,
          tracker_ref: "1409"
        })

      test_pid = self()

      Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fn conn ->
        send(test_pid, {:req, conn.method, conn.request_path})

        Req.Test.json(conn, %{"id" => 1409, "name" => "Epic: legacy", "archived" => false})
      end)

      on_exit(fn ->
        Wardmast.Trackers.Shortcut.Config.clear()
        System.delete_env("WARDMAST_EPIC_MIG_CTRL_TOKEN")
      end)

      {:ok, ws: ws, epic: epic}
    end

    test "defaults to a read-only plan", %{conn: conn, ws: ws, epic: epic} do
      conn = post(conn, "/api/tracker/migrate_epics", %{"workspace" => ws.name})

      assert %{"mode" => "dry_run", "candidates" => [c]} = json_response(conn, 200)
      assert c["local_epic_id"] == epic.id
      assert c["proposed_action"] == "migrate"

      assert_received {:req, "GET", "/api/v3/stories/1409"}
      refute_received {:req, "POST", _}
      refute_received {:req, "PUT", _}
      assert Ash.get!(Wardmast.Tasks.Issue, epic.id).tracker_ref == "1409"
    end

    test "rejects an unknown mode and a rollback without a manifest", %{conn: conn} do
      assert %{"error" => _} =
               conn
               |> post("/api/tracker/migrate_epics", %{"mode" => "nuke"})
               |> json_response(422)

      assert %{"error" => _} =
               conn
               |> post("/api/tracker/migrate_epics", %{"mode" => "rollback"})
               |> json_response(422)
    end

    test "a junk dry_run is a 400, not silently false", %{conn: conn} do
      conn =
        post(conn, "/api/tracker/migrate_epics", %{"mode" => "rollback", "dry_run" => "maybe"})

      assert json_response(conn, 400)
    end
  end
end
