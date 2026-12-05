defmodule Wardmast.Trackers.GitlabEpicsIntegrationTest do
  @moduledoc """
  End-to-end DataCase integration for GitLab Group Epics (Work Items GraphQL)
  and Free-tier fallback Project Issues across `CreateUpstream`, `BatchCreate`,
  `Dependencies`, `Claim`, `Sync.upstream_closed?/2`, and `SyncTracker`.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.{BatchCreate, Claim, Dependencies, Issue, Workspace}
  alias Wardmast.Trackers.Gitlab.Config
  alias Wardmast.Trackers.Sync

  @env_var "GTE_GITLAB_EPICS_INT_TOKEN"

  setup do
    System.put_env(@env_var, "test-gitlab-token")

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    :ok
  end

  defp gitlab_ws(extra_cfg \\ %{}) do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "gl-ws-#{System.unique_integer([:positive])}",
        prefix: "gl",
        config: %{
          "tracker" => %{
            "type" => "gitlab",
            "child_policy" => "mint",
            "config" =>
              Map.merge(
                %{
                  "host" => "gitlab.com",
                  "project_id" => "acme/widgets",
                  "group_id" => "acme",
                  "credentials_ref" => "env:#{@env_var}"
                },
                extra_cfg
              )
          }
        }
      })

    ws
  end

  describe "Sync.upstream_closed?/2 and Sync.verify_closed/1" do
    test "upstream_closed?/2 handles both GraphQL Work Item states and REST issue states" do
      assert Sync.upstream_closed?(:gitlab, %{"state" => "CLOSED"}) == true
      assert Sync.upstream_closed?(:gitlab, %{"state" => "OPEN"}) == false
      assert Sync.upstream_closed?(:gitlab, %{"state" => "closed"}) == true
      assert Sync.upstream_closed?(:gitlab, %{"state" => "opened"}) == false
      assert Sync.upstream_closed?(:gitlab, %{}) == false
    end

    test "verify_closed/1 issues follow-up close when Work Item Epic is still OPEN" do
      test_pid = self()
      ws = gitlab_ws()

      {:ok, epic} =
        Ash.create(Issue, %{
          title: "Epic",
          issue_type: :epic,
          tracker_type: :gitlab,
          tracker_ref: "epic-acme-12",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        query = body["query"]

        cond do
          String.contains?(query, "workItem(iid:") ->
            Req.Test.json(conn, %{
              "data" => %{
                "namespace" => %{
                  "workItem" => %{
                    "id" => "gid://gitlab/WorkItem/555",
                    "iid" => "12",
                    "state" => "OPEN"
                  }
                }
              }
            })

          String.contains?(query, "workItemUpdate") ->
            send(test_pid, {:follow_up_close, body["variables"]["input"]})

            Req.Test.json(conn, %{
              "data" => %{
                "workItemUpdate" => %{
                  "workItem" => %{"id" => "gid://gitlab/WorkItem/555", "state" => "CLOSED"},
                  "errors" => []
                }
              }
            })
        end
      end)

      Wardmast.Trackers.prepare(epic, ws)
      assert :ok = Sync.verify_closed(epic)

      assert_received {:follow_up_close,
                       %{"id" => "gid://gitlab/WorkItem/555", "stateEvent" => "CLOSE"}}
    end

    test "verify_closed/1 issues follow-up close when fallback Project Issue is still opened" do
      test_pid = self()
      ws = gitlab_ws(%{"epic_mode" => "issue_links"})

      {:ok, epic} =
        Ash.create(Issue, %{
          title: "Fallback Epic",
          issue_type: :epic,
          tracker_type: :gitlab,
          tracker_ref: "88",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        case conn.method do
          "GET" ->
            Req.Test.json(conn, %{
              "iid" => 88,
              "state" => "opened",
              "labels" => ["type: epic"]
            })

          "PUT" ->
            {:ok, raw, conn} = Plug.Conn.read_body(conn)
            send(test_pid, {:follow_up_put, Jason.decode!(raw)})
            Req.Test.json(conn, %{"iid" => 88, "state" => "closed"})
        end
      end)

      Wardmast.Trackers.prepare(epic, ws)
      assert :ok = Sync.verify_closed(epic)

      assert_received {:follow_up_put, %{"state_event" => "close", "labels" => "type: epic"}}
    end
  end

  describe "SyncTracker close propagation for epics" do
    test "closing all children of an auto_close Work Item Epic closes the local epic and GraphQL Work Item" do
      test_pid = self()
      ws = gitlab_ws()

      {:ok, epic} =
        Ash.create(Issue, %{
          title: "Auto-close Epic",
          issue_type: :epic,
          auto_close: true,
          tracker_type: :gitlab,
          tracker_ref: "epic-acme-12",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      {:ok, child} =
        Ash.create(Issue, %{
          title: "Only child",
          tracker_type: :gitlab,
          tracker_ref: "45",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of, sync_upstream: false)

      state = start_supervised!({Agent, fn -> %{epic: "OPEN", child: "opened"} end})

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)

        case {conn.method, conn.request_path} do
          {"GET", "/api/v4/projects/acme/widgets/issues/45"} ->
            Req.Test.json(conn, %{
              "iid" => 45,
              "state" => Agent.get(state, & &1.child),
              "labels" => []
            })

          {"PUT", "/api/v4/projects/acme/widgets/issues/45"} ->
            Agent.update(state, &%{&1 | child: "closed"})
            Req.Test.json(conn, %{"iid" => 45, "state" => "closed"})

          {"POST", "/api/graphql"} ->
            query = body["query"]

            cond do
              String.contains?(query, "workItem(iid:") ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{
                      "workItem" => %{
                        "id" => "gid://gitlab/WorkItem/555",
                        "iid" => "12",
                        "state" => Agent.get(state, & &1.epic)
                      }
                    }
                  }
                })

              String.contains?(query, "workItemUpdate") ->
                send(test_pid, {:epic_closed, body["variables"]["input"]})
                Agent.update(state, &%{&1 | epic: "CLOSED"})

                Req.Test.json(conn, %{
                  "data" => %{
                    "workItemUpdate" => %{
                      "workItem" => %{"id" => "gid://gitlab/WorkItem/555", "state" => "CLOSED"},
                      "errors" => []
                    }
                  }
                })
            end
        end
      end)

      assert {:ok, _closed_child} = Ash.update(child, %{close_upstream: true}, action: :close)

      assert Ash.get!(Issue, epic.id).state == :closed

      assert_received {:epic_closed,
                       %{"id" => "gid://gitlab/WorkItem/555", "stateEvent" => "CLOSE"}}
    end

    test "SyncTracker closes a fallback Project Issue epic and preserves its type: epic label" do
      test_pid = self()
      ws = gitlab_ws(%{"epic_mode" => "issue_links"})

      {:ok, epic} =
        Ash.create(Issue, %{
          title: "Fallback Epic",
          issue_type: :epic,
          tracker_type: :gitlab,
          tracker_ref: "88",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      state = start_supervised!({Agent, fn -> "opened" end})

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", "/api/v4/projects/acme/widgets/issues/88"} ->
            Req.Test.json(conn, %{
              "iid" => 88,
              "state" => Agent.get(state, & &1),
              "labels" => ["in progress", "type: epic"]
            })

          {"PUT", "/api/v4/projects/acme/widgets/issues/88"} ->
            {:ok, raw, conn} = Plug.Conn.read_body(conn)
            decoded = Jason.decode!(raw)
            send(test_pid, {:put_fallback, decoded})
            Agent.update(state, fn _ -> "closed" end)
            Req.Test.json(conn, %{"iid" => 88, "state" => "closed"})
        end
      end)

      assert {:ok, closed} = Ash.update(epic, %{close_upstream: true}, action: :close)
      assert closed.state == :closed
      assert_received {:put_fallback, %{"state_event" => "close", "labels" => "type: epic"}}
    end
  end

  describe "BatchCreate, CreateUpstream, and Claim integration" do
    test "BatchCreate with epic + child mints Group Epic first and links child via hierarchyWidget" do
      test_pid = self()
      ws = gitlab_ws()

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)

        case {conn.method, conn.request_path} do
          {"POST", "/api/graphql"} ->
            query = body["query"]

            cond do
              String.contains?(query, "workItemTypes") ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{
                      "workItemTypes" => %{
                        "nodes" => [%{"id" => "gid://gitlab/WorkItemType/8", "name" => "Epic"}]
                      }
                    }
                  }
                })

              String.contains?(query, "workItemCreate") ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "workItemCreate" => %{
                      "workItem" => %{"id" => "gid://gitlab/WorkItem/555", "iid" => "12"},
                      "errors" => []
                    }
                  }
                })

              String.contains?(query, "workItem(iid:") and
                  body["variables"]["fullPath"] == "acme/widgets" ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/901"}}
                  }
                })

              String.contains?(query, "workItem(iid:") and body["variables"]["fullPath"] == "acme" ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/555"}}
                  }
                })

              String.contains?(query, "workItemUpdate") ->
                send(test_pid, {:linked_hierarchy, body["variables"]["input"]})

                Req.Test.json(conn, %{
                  "data" => %{
                    "workItemUpdate" => %{
                      "workItem" => %{"id" => "gid://gitlab/WorkItem/901"},
                      "errors" => []
                    }
                  }
                })
            end

          {"GET", "/api/v4/projects/acme/widgets/issues"} ->
            Req.Test.json(conn, [])

          {"POST", "/api/v4/projects/acme/widgets/issues"} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => 45})
        end
      end)

      {:ok, entries} =
        BatchCreate.parse(
          [
            %{"ref" => "e1", "title" => "Epic One", "issue_type" => "epic"},
            %{
              "ref" => "c1",
              "title" => "Child One",
              "issue_type" => "feature",
              "parent_id" => "e1"
            }
          ],
          &{:ok, &1}
        )

      assert {:ok, %{tickets: [epic_res, child_res]}} =
               BatchCreate.run(entries, workspace_id: ws.id)

      assert epic_res.issue.tracker_ref == "epic-acme-12"
      assert child_res.issue.tracker_ref == "45"

      assert_received {:linked_hierarchy,
                       %{
                         "id" => "gid://gitlab/WorkItem/901",
                         "hierarchyWidget" => %{"parentId" => "gid://gitlab/WorkItem/555"}
                       }}
    end

    test "Free-tier BatchCreate (403 on GraphQL) falls back seamlessly to Project Issue + issue link" do
      test_pid = self()
      ws = gitlab_ws()
      next_iid = start_supervised!({Agent, fn -> 87 end})

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)

        case {conn.method, conn.request_path} do
          {"POST", "/api/graphql"} ->
            conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "403 Forbidden"})

          {"GET", "/api/v4/projects/acme/widgets/issues"} ->
            Req.Test.json(conn, [])

          {"POST", "/api/v4/projects/acme/widgets/issues"} ->
            iid = Agent.get_and_update(next_iid, fn n -> {n + 1, n + 1} end)
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => iid})

          {"POST", "/api/v4/projects/acme/widgets/issues/" <> _ = path} ->
            send(test_pid, {:fallback_link, path, body})
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})
        end
      end)

      {:ok, entries} =
        BatchCreate.parse(
          [
            %{"ref" => "e1", "title" => "Free Epic", "issue_type" => "epic"},
            %{
              "ref" => "c1",
              "title" => "Free Child",
              "issue_type" => "feature",
              "parent_id" => "e1"
            }
          ],
          &{:ok, &1}
        )

      assert {:ok, %{tickets: [epic_res, child_res]}} =
               BatchCreate.run(entries, workspace_id: ws.id)

      assert epic_res.failures == []
      assert child_res.failures == []
      assert epic_res.issue.tracker_ref == "88"
      assert child_res.issue.tracker_ref == "89"

      assert_received {:fallback_link, "/api/v4/projects/acme/widgets/issues/89/links",
                       %{
                         "target_project_id" => "acme/widgets",
                         "target_issue_iid" => "88",
                         "link_type" => "relates_to"
                       }}
    end

    test "Claim.claim mirrors a child issue's parent Group Epic via epic_for/1" do
      ws = gitlab_ws()

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)

        case {conn.method, conn.request_path} do
          {"GET", "/api/v4/user"} ->
            Req.Test.json(conn, %{"id" => 1, "username" => "me"})

          {"GET", "/api/v4/projects/acme/widgets/issues/45"} ->
            Req.Test.json(conn, %{
              "iid" => 45,
              "title" => "Child from GitLab",
              "description" => "Desc",
              "state" => "opened",
              "assignees" => [%{"username" => "me"}],
              "labels" => ["type: feature"]
            })

          {"GET", "/api/v4/projects/acme/widgets/issues/45/notes"} ->
            Req.Test.json(conn, [])

          {"POST", "/api/v4/projects/acme/widgets/issues/45/notes"} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"id" => 1})

          {"POST", "/api/graphql"} ->
            assert body["variables"]["fullPath"] == "acme/widgets"

            Req.Test.json(conn, %{
              "data" => %{
                "namespace" => %{
                  "workItem" => %{
                    "id" => "gid://gitlab/WorkItem/901",
                    "widgets" => [
                      %{
                        "type" => "HIERARCHY",
                        "parent" => %{
                          "iid" => "12",
                          "title" => "Upstream Epic",
                          "namespace" => %{"fullPath" => "acme"},
                          "workItemType" => %{"name" => "Epic"},
                          "widgets" => [%{"type" => "DESCRIPTION", "description" => "Epic body"}]
                        }
                      }
                    ]
                  }
                }
              }
            })
        end
      end)

      assert {:ok, :created, task} = Claim.claim(ws, "45")
      assert task.tracker_ref == "45"
      assert task.issue_type == :feature

      %{parents: [%{issue: epic}]} = Dependencies.for_issue(task.id)
      assert epic.issue_type == :epic
      assert epic.tracker_type == :gitlab
      assert epic.tracker_ref == "epic-acme-12"
      assert epic.auto_close == true
      assert epic.title == "Upstream Epic"
    end

    test "Dependencies.add and remove sync :parent_of via GraphQL hierarchyWidget and Free-tier /links" do
      test_pid = self()
      ws = gitlab_ws()

      {:ok, epic} =
        Ash.create(Issue, %{
          title: "Epic",
          issue_type: :epic,
          tracker_type: :gitlab,
          tracker_ref: "epic-acme-12",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      {:ok, child} =
        Ash.create(Issue, %{
          title: "Child",
          tracker_type: :gitlab,
          tracker_ref: "45",
          skip_upstream_create: true,
          workspace_id: ws.id
        })

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        query = body["query"]

        cond do
          String.contains?(query, "workItem(iid:") and
              body["variables"]["fullPath"] == "acme/widgets" ->
            Req.Test.json(conn, %{
              "data" => %{"namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/901"}}}
            })

          String.contains?(query, "workItem(iid:") and body["variables"]["fullPath"] == "acme" ->
            Req.Test.json(conn, %{
              "data" => %{"namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/555"}}}
            })

          String.contains?(query, "workItemUpdate") ->
            send(test_pid, {:hierarchy_update, body["variables"]["input"]})

            Req.Test.json(conn, %{
              "data" => %{
                "workItemUpdate" => %{
                  "workItem" => %{"id" => "gid://gitlab/WorkItem/901"},
                  "errors" => []
                }
              }
            })
        end
      end)

      assert {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)

      assert_received {:hierarchy_update,
                       %{
                         "id" => "gid://gitlab/WorkItem/901",
                         "hierarchyWidget" => %{"parentId" => "gid://gitlab/WorkItem/555"}
                       }}

      assert {:ok, 1} = Dependencies.remove(epic.id, child.id, :parent_of)

      assert_received {:hierarchy_update,
                       %{
                         "id" => "gid://gitlab/WorkItem/901",
                         "hierarchyWidget" => %{"parentId" => nil}
                       }}
    end

    test "Claim.claim claims an epic-<group>-<iid> Work Item directly as an :epic with auto_close: true" do
      ws = gitlab_ws()

      Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)

        case {conn.method, conn.request_path} do
          {"GET", "/api/v4/user"} ->
            Req.Test.json(conn, %{"id" => 1, "username" => "me"})

          {"GET", "/api/v4/users"} ->
            Req.Test.json(conn, [%{"id" => 1, "username" => "me"}])

          {"POST", "/api/graphql"} ->
            query = body["query"]

            cond do
              String.contains?(query, "workItem(iid:") ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{
                      "workItem" => %{
                        "id" => "gid://gitlab/WorkItem/555",
                        "iid" => "12",
                        "title" => "Direct Epic",
                        "state" => "OPEN",
                        "workItemType" => %{"name" => "Epic"},
                        "widgets" => [
                          %{"type" => "DESCRIPTION", "description" => "Epic scope"},
                          %{"type" => "ASSIGNEES", "assignees" => %{"nodes" => []}},
                          %{"type" => "NOTES", "discussions" => %{"nodes" => []}}
                        ]
                      }
                    }
                  }
                })

              String.contains?(query, "createNote") ->
                Req.Test.json(conn, %{"data" => %{"createNote" => %{"errors" => []}}})

              String.contains?(query, "workItemUpdate") ->
                Req.Test.json(conn, %{
                  "data" => %{
                    "workItemUpdate" => %{
                      "workItem" => %{"id" => "gid://gitlab/WorkItem/555"},
                      "errors" => []
                    }
                  }
                })
            end
        end
      end)

      assert {:ok, :created, epic} = Claim.claim(ws, "epic-acme-12")
      assert epic.issue_type == :epic
      assert epic.tracker_type == :gitlab
      assert epic.tracker_ref == "epic-acme-12"
      assert epic.auto_close == true
      assert epic.title == "Direct Epic"
      assert epic.description == "Epic scope"
    end
  end
end
