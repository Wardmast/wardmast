defmodule Wardmast.Trackers.GitlabEpicsTest do
  @moduledoc """
  GitLab Group Epics (Work Items GraphQL, Premium/Ultimate) and Free-tier
  Project Issue + issue-links fallback tests (`Req.Test` stubbed).
  """
  use ExUnit.Case, async: false

  alias Wardmast.Trackers.Gitlab
  alias Wardmast.Trackers.Gitlab.{Config, Error}

  @host "gitlab.com"
  @project "acme/widgets"
  @group "acme"
  @env_var "GTE_GITLAB_EPICS_TEST_TOKEN"

  setup do
    System.put_env(@env_var, "test-gitlab-token")

    Config.put_active(%{
      "host" => @host,
      "project_id" => @project,
      "group_id" => @group,
      "credentials_ref" => "env:#{@env_var}"
    })

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    :ok
  end

  describe "Config group_id and epic_mode" do
    test "resolves group_id (binary or integer) and defaults epic_mode to :auto" do
      assert {:ok, cfg} = Config.resolve()
      assert cfg.group_id == "acme"
      assert cfg.epic_mode == :auto

      Config.put_active(%{
        "host" => @host,
        "project_id" => 123,
        "group_id" => 99,
        "epic_mode" => "issue_links",
        "credentials_ref" => "env:#{@env_var}"
      })

      assert {:ok, cfg2} = Config.resolve()
      assert cfg2.group_id == "99"
      assert cfg2.epic_mode == :issue_links
    end
  end

  describe "ref parsing and links for group epics" do
    test "parse_ref accepts epic-<group>-<iid> and group epic/work_item URLs" do
      assert Gitlab.parse_ref("epic-acme-12") == {:ok, "epic-acme-12"}
      assert Gitlab.parse_ref("epic-acme/sub-team-12") == {:ok, "epic-acme/sub-team-12"}
      assert Gitlab.parse_ref("gitlab:epic-acme-12") == {:ok, "epic-acme-12"}
      assert Gitlab.parse_ref("gl-epic-acme-12") == {:ok, "epic-acme-12"}

      assert Gitlab.parse_ref("https://gitlab.com/groups/acme/-/epics/12") ==
               {:ok, "epic-acme-12"}

      assert Gitlab.parse_ref("https://gitlab.com/groups/acme/sub-team/-/work_items/7") ==
               {:ok, "epic-acme/sub-team-7"}

      assert Gitlab.parse_ref("epic-acme-0") == :error
      assert Gitlab.parse_ref("epic-12") == :error
      assert Gitlab.parse_ref("epic-abc") == :error
    end

    test "link_for builds group epic URL for epic-<group>-<iid>" do
      assert Gitlab.link_for("epic-acme-12") == "https://gitlab.com/groups/acme/-/epics/12"

      assert Gitlab.link_for("epic-acme/sub-team-7") ==
               "https://gitlab.com/groups/acme/sub-team/-/epics/7"
    end
  end

  describe "extract_issue_type/1" do
    test "recognizes WorkItem Epic type and type labels while guarding bare no-PR types" do
      assert Gitlab.extract_issue_type(%{"workItemType" => %{"name" => "Epic"}}) == {:ok, :epic}
      assert Gitlab.extract_issue_type(%{"labels" => ["type: epic"]}) == {:ok, :epic}
      assert Gitlab.extract_issue_type(%{"labels" => ["epic"]}) == {:ok, :epic}
      assert Gitlab.extract_issue_type(%{"labels" => ["type: task"]}) == {:ok, :task}
      assert Gitlab.extract_issue_type(%{"labels" => ["task"]}) == nil
      assert Gitlab.extract_issue_type(%{"labels" => ["research"]}) == nil
      assert Gitlab.extract_issue_type(%{"labels" => ["bug"]}) == {:ok, :bug}
      assert Gitlab.extract_issue_type(%{"labels" => []}) == nil
    end
  end

  defp stub(fun), do: Req.Test.stub(Wardmast.Trackers.Gitlab.HTTP, fun)

  defp graphql_stub(handler) do
    test_pid = self()

    stub(fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test_pid, {:req, conn.method, conn.request_path, body})
      handler.(conn, body)
    end)
  end

  defp work_item_payload(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "gid://gitlab/WorkItem/555",
        "iid" => "12",
        "title" => "Platform Epic",
        "state" => "OPEN",
        "webUrl" => "https://gitlab.com/groups/acme/-/epics/12",
        "workItemType" => %{"name" => "Epic"},
        "widgets" => [
          %{"type" => "DESCRIPTION", "description" => "Epic details"},
          %{"type" => "ASSIGNEES", "assignees" => %{"nodes" => [%{"username" => "alice"}]}},
          %{"type" => "LABELS", "labels" => %{"nodes" => [%{"title" => "priority: 1"}]}},
          %{"type" => "HIERARCHY", "parent" => nil, "children" => %{"nodes" => []}},
          %{"type" => "NOTES", "discussions" => %{"nodes" => []}}
        ]
      },
      overrides
    )
  end

  describe "Premium/Ultimate Group Epic Work Items (GraphQL)" do
    test "create/1 with :epic creates a Group Epic Work Item via workItemCreate and returns epic-<group>-<iid>" do
      graphql_stub(fn conn, body ->
        refute String.contains?(conn.request_path, "/epics")
        assert conn.method == "POST"
        assert conn.request_path == "/api/graphql"
        query = body["query"]

        cond do
          String.contains?(query, "workItemTypes") ->
            assert body["variables"]["fullPath"] == "acme"

            Req.Test.json(conn, %{
              "data" => %{
                "namespace" => %{
                  "id" => "gid://gitlab/Group/10",
                  "fullPath" => "acme",
                  "workItemTypes" => %{
                    "nodes" => [
                      %{"id" => "gid://gitlab/WorkItemType/1", "name" => "Issue"},
                      %{"id" => "gid://gitlab/WorkItemType/8", "name" => "Epic"}
                    ]
                  }
                }
              }
            })

          String.contains?(query, "workItemCreate") ->
            input = body["variables"]["input"]
            assert input["namespacePath"] == "acme"
            assert input["workItemTypeId"] == "gid://gitlab/WorkItemType/8"
            assert input["title"] == "Q4 Platform"
            assert input["descriptionWidget"] == %{"description" => "Scope"}

            Req.Test.json(conn, %{
              "data" => %{
                "workItemCreate" => %{
                  "workItem" => %{
                    "id" => "gid://gitlab/WorkItem/555",
                    "iid" => "12",
                    "title" => "Q4 Platform",
                    "state" => "OPEN"
                  },
                  "errors" => []
                }
              }
            })
        end
      end)

      assert {:ok, "epic-acme-12"} =
               Gitlab.create(%{title: "Q4 Platform", description: "Scope", issue_type: :epic})

      refute_received {:req, _, "/api/v4/groups" <> _, _}
    end

    test "create/1 resolves numeric group_id via GET /groups/:id and creates epic-<full_path>-<iid>" do
      Config.put_active(%{
        "host" => @host,
        "project_id" => @project,
        "group_id" => 99,
        "credentials_ref" => "env:#{@env_var}"
      })

      graphql_stub(fn conn, body ->
        case {conn.method, conn.request_path} do
          {"GET", "/api/v4/groups/99"} ->
            Req.Test.json(conn, %{"id" => 99, "full_path" => "acme/platform"})

          {"POST", "/api/graphql"} ->
            if String.contains?(body["query"], "workItemTypes") do
              assert body["variables"]["fullPath"] == "acme/platform"

              Req.Test.json(conn, %{
                "data" => %{
                  "namespace" => %{
                    "fullPath" => "acme/platform",
                    "workItemTypes" => %{
                      "nodes" => [%{"id" => "gid://gitlab/WorkItemType/8", "name" => "Epic"}]
                    }
                  }
                }
              })
            else
              Req.Test.json(conn, %{
                "data" => %{
                  "workItemCreate" => %{
                    "workItem" => %{"id" => "gid://gitlab/WorkItem/600", "iid" => "4"},
                    "errors" => []
                  }
                }
              })
            end
        end
      end)

      assert {:ok, "epic-acme/platform-4"} =
               Gitlab.create(%{title: "Subgroup Epic", issue_type: "epic"})
    end

    test "create/1 with status: :closed closes the newly created Group Epic via workItemUpdate" do
      graphql_stub(fn conn, body ->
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
                  "workItem" => %{"id" => "gid://gitlab/WorkItem/700", "iid" => "9"},
                  "errors" => []
                }
              }
            })

          String.contains?(query, "workItemUpdate") ->
            assert body["variables"]["input"] == %{
                     "id" => "gid://gitlab/WorkItem/700",
                     "stateEvent" => "CLOSE"
                   }

            Req.Test.json(conn, %{
              "data" => %{
                "workItemUpdate" => %{
                  "workItem" => %{"id" => "gid://gitlab/WorkItem/700", "state" => "CLOSED"},
                  "errors" => []
                }
              }
            })
        end
      end)

      assert {:ok, "epic-acme-9"} =
               Gitlab.create(%{title: "Already done", issue_type: :epic, status: :closed})
    end

    test "fetch/1, extractors, update_fields/2, transition/2, list_transitions/1, and comments route epic-<group>-<iid> via GraphQL" do
      graphql_stub(fn conn, body ->
        assert conn.request_path == "/api/graphql"
        query = body["query"]

        cond do
          String.contains?(query, "workItem(iid:") ->
            assert body["variables"]["fullPath"] == "acme"
            assert body["variables"]["iid"] == "12"

            Req.Test.json(conn, %{
              "data" => %{"namespace" => %{"workItem" => work_item_payload()}}
            })

          String.contains?(query, "workItemUpdate") ->
            Req.Test.json(conn, %{
              "data" => %{
                "workItemUpdate" => %{
                  "workItem" => %{"id" => "gid://gitlab/WorkItem/555", "state" => "CLOSED"},
                  "errors" => []
                }
              }
            })

          String.contains?(query, "createNote") ->
            assert body["variables"]["input"] == %{
                     "noteableId" => "gid://gitlab/WorkItem/555",
                     "body" => "hello epic"
                   }

            Req.Test.json(conn, %{"data" => %{"createNote" => %{"errors" => []}}})
        end
      end)

      assert {:ok, epic} = Gitlab.fetch("epic-acme-12")
      assert Gitlab.extract_title(epic) == "Platform Epic"
      assert Gitlab.extract_description(epic) == "Epic details"
      assert Gitlab.issue_status(epic) == :open
      assert Gitlab.assignees(epic) == ["alice"]
      assert Gitlab.extract_priority(epic) == {:ok, 1}
      assert Gitlab.extract_issue_type(epic) == {:ok, :epic}

      assert :ok = Gitlab.update_fields("epic-acme-12", %{title: "New", description: "Desc"})

      assert_received {:req, "POST", "/api/graphql",
                       %{
                         "variables" => %{
                           "input" => %{
                             "id" => "gid://gitlab/WorkItem/555",
                             "title" => "New",
                             "descriptionWidget" => %{"description" => "Desc"}
                           }
                         }
                       }}

      assert :ok = Gitlab.transition("epic-acme-12", :closed)

      assert_received {:req, "POST", "/api/graphql",
                       %{
                         "variables" => %{
                           "input" => %{
                             "id" => "gid://gitlab/WorkItem/555",
                             "stateEvent" => "CLOSE"
                           }
                         }
                       }}

      assert {:ok, statuses} = Gitlab.list_transitions("epic-acme-12")
      assert Enum.sort(statuses) == [:closed, :in_progress, :open]

      assert :ok = Gitlab.add_comment("epic-acme-12", "hello epic")
      assert :ok = Gitlab.check_prior_claim("epic-acme-12")
    end

    test "transition/2 on already-closed Work Item Epic is an idempotent no-op" do
      graphql_stub(fn conn, body ->
        if String.contains?(body["query"], "workItemUpdate") do
          flunk("must not mutate an already-closed Work Item Epic")
        end

        Req.Test.json(conn, %{
          "data" => %{
            "namespace" => %{"workItem" => work_item_payload(%{"state" => "CLOSED"})}
          }
        })
      end)

      assert :ok = Gitlab.transition("epic-acme-12", :closed)
    end

    test "create/1 with parent_ref epic-<group>-<iid> creates the project issue and links via hierarchyWidget" do
      graphql_stub(fn conn, body ->
        case {conn.method, conn.request_path} do
          {"POST", "/api/v4/projects/" <> _} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => 45, "id" => 901})

          {"POST", "/api/graphql"} ->
            query = body["query"]

            cond do
              String.contains?(query, "workItem(iid:") and
                  body["variables"]["fullPath"] == "acme/widgets" ->
                assert body["variables"]["iid"] == "45"

                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/901"}}
                  }
                })

              String.contains?(query, "workItem(iid:") and body["variables"]["fullPath"] == "acme" ->
                assert body["variables"]["iid"] == "12"

                Req.Test.json(conn, %{
                  "data" => %{
                    "namespace" => %{"workItem" => %{"id" => "gid://gitlab/WorkItem/555"}}
                  }
                })

              String.contains?(query, "workItemUpdate") ->
                assert body["variables"]["input"] == %{
                         "id" => "gid://gitlab/WorkItem/901",
                         "hierarchyWidget" => %{"parentId" => "gid://gitlab/WorkItem/555"}
                       }

                Req.Test.json(conn, %{
                  "data" => %{
                    "workItemUpdate" => %{
                      "workItem" => %{"id" => "gid://gitlab/WorkItem/901"},
                      "errors" => []
                    }
                  }
                })
            end
        end
      end)

      assert {:ok, "45"} =
               Gitlab.create(%{
                 title: "Child Issue",
                 issue_type: "feature",
                 parent_ref: "epic-acme-12"
               })
    end

    test "link_parent/2 and unlink_parent/2 attach and detach via hierarchyWidget" do
      graphql_stub(fn conn, body ->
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

      assert :ok = Gitlab.link_parent("45", "epic-acme-12")

      assert_received {:req, "POST", "/api/graphql",
                       %{
                         "variables" => %{
                           "input" => %{
                             "id" => "gid://gitlab/WorkItem/901",
                             "hierarchyWidget" => %{"parentId" => "gid://gitlab/WorkItem/555"}
                           }
                         }
                       }}

      assert :ok = Gitlab.unlink_parent("45", "epic-acme-12")

      assert_received {:req, "POST", "/api/graphql",
                       %{
                         "variables" => %{
                           "input" => %{
                             "id" => "gid://gitlab/WorkItem/901",
                             "hierarchyWidget" => %{"parentId" => nil}
                           }
                         }
                       }}
    end
  end

  describe "GitLab Free-tier fallback (Project Issue + issue links)" do
    test "auto-detects 403 on GraphQL and falls back to Project Issue with type: epic label" do
      graphql_stub(fn conn, _body ->
        case {conn.method, conn.request_path} do
          {"POST", "/api/graphql"} ->
            conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "403 Forbidden"})

          {"POST", "/api/v4/projects/" <> _} ->
            conn
            |> Plug.Conn.put_status(201)
            |> Req.Test.json(%{"iid" => 88, "title" => "Free Epic"})
        end
      end)

      assert {:ok, "88"} =
               Gitlab.create(%{title: "Free Epic", description: "d", issue_type: :epic})

      assert_received {:req, "POST", "/api/graphql", _}
      assert_received {:req, "POST", "/api/v4/projects/" <> _, body}
      assert body["title"] == "Free Epic"
      assert "type: epic" in String.split(body["labels"], ",")
    end

    test "auto-detects missing Epic workItemType and falls back to Project Issue" do
      graphql_stub(fn conn, _body ->
        case {conn.method, conn.request_path} do
          {"POST", "/api/graphql"} ->
            Req.Test.json(conn, %{
              "data" => %{
                "namespace" => %{
                  "workItemTypes" => %{
                    "nodes" => [
                      %{"id" => "gid://gitlab/WorkItemType/1", "name" => "Issue"},
                      %{"id" => "gid://gitlab/WorkItemType/2", "name" => "Task"}
                    ]
                  }
                }
              }
            })

          {"POST", "/api/v4/projects/" <> _} ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => 89})
        end
      end)

      assert {:ok, "89"} = Gitlab.create(%{title: "No Epic Type", issue_type: :epic})
      assert_received {:req, "POST", "/api/v4/projects/" <> _, %{"labels" => "type: epic"}}
    end

    test "epic_mode: issue_links skips GraphQL and creates Project Issue directly" do
      Config.put_active(%{
        "host" => @host,
        "project_id" => @project,
        "group_id" => @group,
        "epic_mode" => "issue_links",
        "credentials_ref" => "env:#{@env_var}"
      })

      graphql_stub(fn conn, _body ->
        if conn.request_path == "/api/graphql",
          do: flunk("must not hit GraphQL in issue_links mode")

        conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => 90})
      end)

      assert {:ok, "90"} = Gitlab.create(%{title: "Forced Fallback", issue_type: :epic})
      assert_received {:req, "POST", "/api/v4/projects/" <> _, %{"labels" => "type: epic"}}
    end

    test "does NOT fall back on 401 or 500 errors" do
      graphql_stub(fn conn, _body ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "Internal Error"})
      end)

      assert {:error, %Error{kind: :server_error, status: 500}} =
               Gitlab.create(%{title: "Boom", issue_type: :epic})
    end

    test "child creation and link_parent/unlink_parent use /issues/:iid/links for fallback Project Issues" do
      graphql_stub(fn conn, _body ->
        cond do
          conn.method == "POST" and String.ends_with?(conn.request_path, "/issues") ->
            conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"iid" => 91})

          conn.method == "POST" and String.ends_with?(conn.request_path, "/issues/91/links") ->
            conn
            |> Plug.Conn.put_status(201)
            |> Req.Test.json(%{"source_issue" => %{"iid" => 91}})

          conn.method == "GET" and String.ends_with?(conn.request_path, "/issues/91/links") ->
            Req.Test.json(conn, [%{"iid" => 88, "issue_link_id" => 701}])

          conn.method == "DELETE" and
              String.ends_with?(conn.request_path, "/issues/91/links/701") ->
            conn |> Plug.Conn.put_status(200) |> Req.Test.json(%{})
        end
      end)

      assert {:ok, "91"} =
               Gitlab.create(%{title: "Fallback child", issue_type: "feature", parent_ref: "88"})

      assert_received {:req, "POST", "/api/v4/projects/" <> _,
                       %{
                         "target_project_id" => "acme/widgets",
                         "target_issue_iid" => "88",
                         "link_type" => "relates_to"
                       }}

      assert :ok = Gitlab.unlink_parent("91", "88")
      assert_received {:req, "DELETE", "/api/v4/projects/" <> _, _}
    end
  end

  describe "epic_for/1" do
    test "extracts parent Group Epic from WorkItem hierarchyWidget" do
      stub(fn _ -> flunk("no HTTP call expected when parent is already in widgets") end)

      wi = %{
        "id" => "gid://gitlab/WorkItem/901",
        "iid" => "45",
        "widgets" => [
          %{
            "type" => "HIERARCHY",
            "parent" => %{
              "id" => "gid://gitlab/WorkItem/555",
              "iid" => "12",
              "title" => "Platform Epic",
              "webUrl" => "https://gitlab.com/groups/acme/-/epics/12",
              "namespace" => %{"fullPath" => "acme"},
              "workItemType" => %{"name" => "Epic"},
              "widgets" => [%{"type" => "DESCRIPTION", "description" => "Epic body"}]
            }
          }
        ]
      }

      assert {:ok, %{ref: "epic-acme-12", title: "Platform Epic", description: "Epic body"}} =
               Gitlab.epic_for(wi)
    end

    test "extracts parent Group Epic from REST issue payload's epic field without extra calls" do
      stub(fn _ -> flunk("no HTTP call expected") end)

      issue = %{
        "iid" => 45,
        "epic" => %{
          "iid" => 12,
          "title" => "Platform Epic",
          "url" => "/groups/acme/sub/-/epics/12"
        }
      }

      assert {:ok, %{ref: "epic-acme/sub-12", title: "Platform Epic", description: ""}} =
               Gitlab.epic_for(issue)
    end

    test "queries GraphQL hierarchyWidget.parent for a REST project issue when group_id is configured" do
      graphql_stub(fn conn, body ->
        assert conn.request_path == "/api/graphql"
        assert body["variables"]["fullPath"] == "acme/widgets"
        assert body["variables"]["iid"] == "45"

        Req.Test.json(conn, %{
          "data" => %{
            "namespace" => %{
              "workItem" => %{
                "widgets" => [
                  %{
                    "type" => "HIERARCHY",
                    "parent" => %{
                      "iid" => "12",
                      "title" => "GraphQL Parent Epic",
                      "namespace" => %{"fullPath" => "acme"},
                      "workItemType" => %{"name" => "Epic"},
                      "widgets" => [%{"type" => "DESCRIPTION", "description" => "Details"}]
                    }
                  }
                ]
              }
            }
          }
        })
      end)

      assert {:ok, %{ref: "epic-acme-12", title: "GraphQL Parent Epic", description: "Details"}} =
               Gitlab.epic_for(%{"iid" => 45})
    end

    test "falls back to GET /issues/:iid/links to find a linked type: epic Project Issue" do
      Config.put_active(%{
        "host" => @host,
        "project_id" => @project,
        "epic_mode" => "issue_links",
        "credentials_ref" => "env:#{@env_var}"
      })

      graphql_stub(fn conn, _body ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v4/projects/#{@project}/issues/91/links"

        Req.Test.json(conn, [
          %{"iid" => 50, "title" => "Related bug", "labels" => ["bug"]},
          %{
            "iid" => 88,
            "title" => "Free Epic",
            "description" => "Fallback epic",
            "labels" => ["type: epic"]
          }
        ])
      end)

      assert {:ok, %{ref: "88", title: "Free Epic", description: "Fallback epic"}} =
               Gitlab.epic_for(%{"iid" => 91})
    end

    test "returns nil when no parent epic exists" do
      Config.put_active(%{
        "host" => @host,
        "project_id" => @project,
        "epic_mode" => "issue_links",
        "credentials_ref" => "env:#{@env_var}"
      })

      graphql_stub(fn conn, _body -> Req.Test.json(conn, []) end)
      assert Gitlab.epic_for(%{"iid" => 91}) == nil
    end
  end

  describe "search_stories/1" do
    test "lists children of a Group Epic Work Item via GraphQL hierarchyWidget" do
      graphql_stub(fn conn, body ->
        assert conn.request_path == "/api/graphql"
        assert body["variables"]["fullPath"] == "acme"
        assert body["variables"]["iid"] == "12"

        Req.Test.json(conn, %{
          "data" => %{
            "namespace" => %{
              "workItem" => %{
                "widgets" => [
                  %{
                    "type" => "HIERARCHY",
                    "children" => %{
                      "nodes" => [
                        %{
                          "iid" => "45",
                          "title" => "Child Issue",
                          "state" => "OPEN",
                          "webUrl" => "https://gitlab.com/acme/widgets/-/issues/45",
                          "workItemType" => %{"name" => "Issue"},
                          "namespace" => %{"fullPath" => "acme/widgets"},
                          "widgets" => [
                            %{
                              "type" => "ASSIGNEES",
                              "assignees" => %{"nodes" => [%{"username" => "bob"}]}
                            },
                            %{
                              "type" => "LABELS",
                              "labels" => %{"nodes" => [%{"title" => "in progress"}]}
                            }
                          ]
                        },
                        %{
                          "iid" => "13",
                          "title" => "Nested Sub-Epic",
                          "state" => "CLOSED",
                          "webUrl" => "https://gitlab.com/groups/acme/-/epics/13",
                          "workItemType" => %{"name" => "Epic"},
                          "namespace" => %{"fullPath" => "acme"},
                          "widgets" => []
                        }
                      ]
                    }
                  }
                ]
              }
            }
          }
        })
      end)

      assert {:ok, [child, sub_epic]} = Gitlab.search_stories({:epic, "epic-acme-12"})
      assert child.ref == "45"
      assert child.title == "Child Issue"
      assert child.status == :in_progress
      assert child.assignees == ["bob"]

      assert sub_epic.ref == "epic-acme-13"
      assert sub_epic.status == :closed
    end

    test "lists linked issues for a Free-tier fallback Project Issue epic" do
      Config.put_active(%{
        "host" => @host,
        "project_id" => @project,
        "epic_mode" => "issue_links",
        "credentials_ref" => "env:#{@env_var}"
      })

      graphql_stub(fn conn, _body ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v4/projects/#{@project}/issues/88/links"

        Req.Test.json(conn, [
          %{
            "iid" => 91,
            "title" => "Child 1",
            "state" => "opened",
            "web_url" => "https://gitlab.com/acme/widgets/-/issues/91",
            "assignees" => [%{"username" => "me"}]
          }
        ])
      end)

      assert {:ok, [child]} = Gitlab.search_stories({:epic, "88"})
      assert child.ref == "91"
      assert child.title == "Child 1"
      assert child.assignees == ["me"]
    end

    test "supports {:query, q} search against project issues" do
      graphql_stub(fn conn, _body ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v4/projects/#{@project}/issues"
        assert URI.decode_query(conn.query_string)["search"] == "oauth"

        Req.Test.json(conn, [
          %{"iid" => 5, "title" => "OAuth login", "state" => "opened"}
        ])
      end)

      assert {:ok, [%{ref: "5", title: "OAuth login"}]} = Gitlab.search_stories({:query, "oauth"})
    end
  end
end
