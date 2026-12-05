defmodule Wardmast.Trackers.LinearEpicsTest do
  @moduledoc """
  Native epics on Linear (bd-27nq83): `parentId` hierarchy with an optional
  "Epic" label, `epic_for/1`, `extract_issue_type/1`, flattened
  `search_stories({:epic, ref})`, and the opt-in `epic_mode: "project"`.
  """
  use ExUnit.Case, async: true

  alias Wardmast.Trackers.Linear
  alias Wardmast.Trackers.Linear.Config

  @parent_uuid "11111111-1111-1111-1111-111111111111"
  @project_uuid "22222222-2222-2222-2222-222222222222"
  @project_ref "project-" <> @project_uuid

  setup do
    Application.put_env(:wardmast, :linear_http_stub, true)
    on_exit(fn -> Application.delete_env(:wardmast, :linear_http_stub) end)
    :ok
  end

  defp put_config(extra \\ %{}) do
    Config.put_active(
      Map.merge(%{"credentials_ref" => "test-token", "team_id" => "team-1"}, extra)
    )

    on_exit(&Config.clear/0)
  end

  # Routes each GraphQL request through `responder.(parsed_body)` (returning the
  # `data` map) and forwards the parsed body to the test process.
  defp stub_linear(responder) do
    test_pid = self()

    Req.Test.stub(Wardmast.Trackers.Linear.HTTP, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      parsed = Jason.decode!(body)
      send(test_pid, {:gql, parsed})
      Req.Test.json(conn, %{"data" => responder.(parsed)})
    end)
  end

  defp query_has?(parsed, text), do: String.contains?(parsed["query"] || "", text)

  defp states_data do
    %{
      "team" => %{
        "states" => %{
          "nodes" => [
            %{"id" => "st-todo", "name" => "Todo", "type" => "unstarted", "position" => 1},
            %{"id" => "st-doing", "name" => "Doing", "type" => "started", "position" => 2},
            %{"id" => "st-done", "name" => "Done", "type" => "completed", "position" => 3}
          ]
        }
      }
    }
  end

  defp issue_data(identifier, uuid, extra \\ %{}) do
    %{
      "issue" =>
        Map.merge(
          %{
            "id" => uuid,
            "identifier" => identifier,
            "title" => "T #{identifier}",
            "description" => "",
            "state" => %{"id" => "st-todo", "name" => "Todo", "type" => "unstarted"},
            "team" => %{"id" => "team-1", "key" => "ENG"}
          },
          extra
        )
    }
  end

  defp collect_gql(acc \\ []) do
    receive do
      {:gql, parsed} -> collect_gql([parsed | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "create/1 — parent_issue mode (default)" do
    test "an :epic is a plain issue carrying the configured label" do
      put_config(%{"epic_label" => "Epic"})

      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "issueLabels") ->
            %{
              "issueLabels" => %{
                "nodes" => [%{"id" => "lbl-epic", "name" => "Epic", "team" => nil}]
              }
            }

          query_has?(parsed, "issueCreate") ->
            %{
              "issueCreate" => %{
                "success" => true,
                "issue" => %{"id" => @parent_uuid, "identifier" => "ENG-10"}
              }
            }

          true ->
            states_data()
        end
      end)

      assert {:ok, "ENG-10"} = Linear.create(%{title: "Big epic", issue_type: :epic})

      create = Enum.find(collect_gql(), &query_has?(&1, "issueCreate"))
      assert create["variables"]["input"]["labelIds"] == ["lbl-epic"]
      refute Map.has_key?(create["variables"]["input"], "parentId")
    end

    test "creates the label when the team has none by that name" do
      put_config(%{"epic_label" => "Epic"})

      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "issueLabelCreate") ->
            %{"issueLabelCreate" => %{"success" => true, "issueLabel" => %{"id" => "lbl-new"}}}

          query_has?(parsed, "issueLabels") ->
            %{"issueLabels" => %{"nodes" => []}}

          query_has?(parsed, "issueCreate") ->
            %{
              "issueCreate" => %{
                "success" => true,
                "issue" => %{"id" => @parent_uuid, "identifier" => "ENG-10"}
              }
            }

          true ->
            states_data()
        end
      end)

      assert {:ok, "ENG-10"} = Linear.create(%{title: "Big epic", issue_type: "epic"})
      create = Enum.find(collect_gql(), &query_has?(&1, "mutation CreateIssue"))
      assert create["variables"]["input"]["labelIds"] == ["lbl-new"]
    end

    test "no label is sent (nor looked up) when epic_label is not configured" do
      put_config()

      stub_linear(fn parsed ->
        if query_has?(parsed, "issueCreate") do
          %{
            "issueCreate" => %{
              "success" => true,
              "issue" => %{"id" => @parent_uuid, "identifier" => "ENG-10"}
            }
          }
        else
          states_data()
        end
      end)

      assert {:ok, "ENG-10"} = Linear.create(%{title: "Big epic", issue_type: :epic})
      requests = collect_gql()
      refute Enum.any?(requests, &query_has?(&1, "issueLabels"))
      create = Enum.find(requests, &query_has?(&1, "mutation CreateIssue"))
      refute Map.has_key?(create["variables"]["input"], "labelIds")
    end

    test "a child with a parent_ref is created with the parent's UUID as parentId" do
      put_config()

      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "mutation CreateIssue") ->
            %{
              "issueCreate" => %{
                "success" => true,
                "issue" => %{"id" => "child-uuid", "identifier" => "ENG-11"}
              }
            }

          query_has?(parsed, "query Issue(") ->
            assert parsed["variables"]["id"] == "ENG-10"
            issue_data("ENG-10", @parent_uuid)

          true ->
            states_data()
        end
      end)

      assert {:ok, "ENG-11"} =
               Linear.create(%{title: "Child", issue_type: :feature, parent_ref: "ENG-10"})

      create = Enum.find(collect_gql(), &query_has?(&1, "mutation CreateIssue"))
      assert create["variables"]["input"]["parentId"] == @parent_uuid
      refute Map.has_key?(create["variables"]["input"], "labelIds")
    end

    test "a child under a project ref is created with projectId" do
      put_config()

      stub_linear(fn parsed ->
        if query_has?(parsed, "mutation CreateIssue") do
          %{
            "issueCreate" => %{
              "success" => true,
              "issue" => %{"id" => "child-uuid", "identifier" => "ENG-11"}
            }
          }
        else
          states_data()
        end
      end)

      assert {:ok, "ENG-11"} = Linear.create(%{title: "Child", parent_ref: @project_ref})
      create = Enum.find(collect_gql(), &query_has?(&1, "mutation CreateIssue"))
      assert create["variables"]["input"]["projectId"] == @project_uuid
      refute Map.has_key?(create["variables"]["input"], "parentId")
    end

    test "an unresolvable parent never fails the create (best-effort link)" do
      put_config()

      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "mutation CreateIssue") ->
            %{
              "issueCreate" => %{
                "success" => true,
                "issue" => %{"id" => "child-uuid", "identifier" => "ENG-11"}
              }
            }

          query_has?(parsed, "query Issue(") ->
            %{"issue" => nil}

          true ->
            states_data()
        end
      end)

      assert {:ok, "ENG-11"} = Linear.create(%{title: "Child", parent_ref: "ENG-404"})
      create = Enum.find(collect_gql(), &query_has?(&1, "mutation CreateIssue"))
      refute Map.has_key?(create["variables"]["input"], "parentId")
    end
  end

  describe "link_parent/2 and unlink_parent/2 — parent_issue" do
    setup do
      put_config()
      :ok
    end

    test "link_parent sets parentId on the child via issueUpdate" do
      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "issueUpdate") ->
            %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => "child-uuid"}}}

          parsed["variables"]["id"] == "ENG-10" ->
            issue_data("ENG-10", @parent_uuid)

          true ->
            issue_data("ENG-11", "child-uuid")
        end
      end)

      assert :ok = Linear.link_parent("ENG-11", "ENG-10")
      update = Enum.find(collect_gql(), &query_has?(&1, "issueUpdate"))
      assert update["variables"]["id"] == "child-uuid"
      assert update["variables"]["input"] == %{"parentId" => @parent_uuid}
    end

    test "unlink_parent sends parentId: null when the child is still under that parent" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "issueUpdate") do
          %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => "child-uuid"}}}
        else
          issue_data("ENG-11", "child-uuid", %{
            "parent" => %{"id" => @parent_uuid, "identifier" => "ENG-10"}
          })
        end
      end)

      assert :ok = Linear.unlink_parent("ENG-11", "ENG-10")
      update = Enum.find(collect_gql(), &query_has?(&1, "issueUpdate"))
      assert update["variables"]["input"] == %{"parentId" => nil}
    end

    test "unlink_parent leaves a child that has since moved to another parent alone" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "issueUpdate") do
          flunk("must not detach a child that is under a different parent")
        else
          issue_data("ENG-11", "child-uuid", %{
            "parent" => %{"id" => "other", "identifier" => "ENG-99"}
          })
        end
      end)

      assert :ok = Linear.unlink_parent("ENG-11", "ENG-10")
      refute Enum.any?(collect_gql(), &query_has?(&1, "issueUpdate"))
    end

    test "link_parent to a project ref sets projectId" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "issueUpdate") do
          %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => "child-uuid"}}}
        else
          issue_data("ENG-11", "child-uuid")
        end
      end)

      assert :ok = Linear.link_parent("ENG-11", @project_ref)
      update = Enum.find(collect_gql(), &query_has?(&1, "issueUpdate"))
      assert update["variables"]["input"] == %{"projectId" => @project_uuid}
    end

    test "unlink_parent from a project ref sends projectId: null" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "issueUpdate") do
          %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => "child-uuid"}}}
        else
          issue_data("ENG-11", "child-uuid", %{"project" => %{"id" => @project_uuid}})
        end
      end)

      assert :ok = Linear.unlink_parent("ENG-11", @project_ref)
      update = Enum.find(collect_gql(), &query_has?(&1, "issueUpdate"))
      assert update["variables"]["input"] == %{"projectId" => nil}
    end

    test "a project ref cannot be the child" do
      assert {:error, :not_supported} = Linear.link_parent(@project_ref, "ENG-10")
    end
  end

  describe "fetch/1 query" do
    test "reads parent, project and labels but never nests children" do
      put_config()
      stub_linear(fn _ -> issue_data("ENG-1", "u1") end)

      assert {:ok, _} = Linear.fetch("ENG-1")
      [req] = collect_gql()
      query = req["query"]
      assert query =~ "parent {"
      assert query =~ "project {"
      assert query =~ "labels("
      refute query =~ "children {"
      assert query =~ "children(first: 1)"
    end
  end

  describe "extract_issue_type/1" do
    test "an Epic label maps to :epic (case-insensitive)" do
      assert {:ok, :epic} =
               Linear.extract_issue_type(%{"labels" => %{"nodes" => [%{"name" => "epic"}]}})
    end

    test "the configured epic_label also maps to :epic" do
      put_config(%{"epic_label" => "Initiative"})

      assert {:ok, :epic} =
               Linear.extract_issue_type(%{"labels" => %{"nodes" => [%{"name" => "Initiative"}]}})
    end

    test "Bug / Feature / Improvement labels map to bug / feature / chore" do
      for {label, type} <- [{"Bug", :bug}, {"Feature", :feature}, {"Improvement", :chore}] do
        assert {:ok, ^type} =
                 Linear.extract_issue_type(%{"labels" => %{"nodes" => [%{"name" => label}]}})
      end
    end

    test "an issue with sub-issues and no type label is an :epic" do
      assert {:ok, :epic} =
               Linear.extract_issue_type(%{
                 "labels" => %{"nodes" => []},
                 "children" => %{"nodes" => [%{"id" => "c1"}]}
               })
    end

    test "an explicit type label beats the sub-issues heuristic" do
      assert {:ok, :bug} =
               Linear.extract_issue_type(%{
                 "labels" => %{"nodes" => [%{"name" => "Bug"}]},
                 "children" => %{"nodes" => [%{"id" => "c1"}]}
               })
    end

    test "never yields a no-PR type; unknown signals give nil" do
      assert nil == Linear.extract_issue_type(%{"labels" => %{"nodes" => [%{"name" => "task"}]}})
      assert nil == Linear.extract_issue_type(%{})
    end
  end

  describe "epic_for/1" do
    test "reads the parent issue" do
      put_config()

      assert {:ok, %{ref: "ENG-10", title: "Big epic", description: "why"}} =
               Linear.epic_for(%{
                 "parent" => %{
                   "id" => @parent_uuid,
                   "identifier" => "ENG-10",
                   "title" => "Big epic",
                   "description" => "why"
                 }
               })
    end

    test "no parent means no epic — a plain Linear Project is not mirrored in parent_issue mode" do
      put_config()
      assert nil == Linear.epic_for(%{"project" => %{"id" => @project_uuid, "name" => "P"}})
      assert nil == Linear.epic_for(%{})
    end

    test "project mode reads the project as project-<uuid>, falling back to the parent" do
      put_config(%{"epic_mode" => "project"})

      assert {:ok, %{ref: @project_ref, title: "Roadmap", description: "d"}} =
               Linear.epic_for(%{
                 "project" => %{"id" => @project_uuid, "name" => "Roadmap", "description" => "d"},
                 "parent" => %{"identifier" => "ENG-10", "title" => "x"}
               })

      assert {:ok, %{ref: "ENG-10"}} =
               Linear.epic_for(%{"parent" => %{"identifier" => "ENG-10", "title" => "x"}})
    end
  end

  describe "search_stories({:epic, ref})" do
    setup do
      put_config()
      :ok
    end

    defp gql_node(identifier) do
      %{
        "id" => "id-#{identifier}",
        "identifier" => identifier,
        "title" => "Child #{identifier}",
        "url" => "https://linear.app/x/issue/#{identifier}",
        "state" => %{"id" => "s", "name" => "Todo", "type" => "unstarted"},
        "assignees" => %{"nodes" => []}
      }
    end

    test "filters flat on parent.id (resolved UUID) — no nested children — first: 100" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "issues(") do
          %{
            "issues" => %{
              "nodes" => [gql_node("ENG-11"), gql_node("ENG-12")],
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
          }
        else
          issue_data("ENG-10", @parent_uuid)
        end
      end)

      assert {:ok, [%{ref: "ENG-11"}, %{ref: "ENG-12"}]} =
               Linear.search_stories({:epic, "ENG-10"})

      search = Enum.find(collect_gql(), &query_has?(&1, "issues("))
      assert search["variables"]["filter"] == %{"parent" => %{"id" => %{"eq" => @parent_uuid}}}
      assert search["query"] =~ "first: 100"
      refute search["query"] =~ "children"
      # Bounded: only a single, explicitly-capped nested connection.
      assert search["query"] =~ "assignees(first:"
    end

    test "follows pagination cursors" do
      stub_linear(fn parsed ->
        cond do
          not query_has?(parsed, "issues(") ->
            issue_data("ENG-10", @parent_uuid)

          parsed["variables"]["after"] == nil ->
            %{
              "issues" => %{
                "nodes" => [gql_node("ENG-11")],
                "pageInfo" => %{"hasNextPage" => true, "endCursor" => "c1"}
              }
            }

          true ->
            %{
              "issues" => %{
                "nodes" => [gql_node("ENG-12")],
                "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
              }
            }
        end
      end)

      assert {:ok, [%{ref: "ENG-11"}, %{ref: "ENG-12"}]} =
               Linear.search_stories({:epic, "ENG-10"})
    end

    test "a project ref filters on project.id without a lookup" do
      stub_linear(fn _ ->
        %{
          "issues" => %{
            "nodes" => [gql_node("ENG-21")],
            "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
          }
        }
      end)

      assert {:ok, [%{ref: "ENG-21"}]} = Linear.search_stories({:epic, @project_ref})
      [search] = collect_gql()
      assert search["variables"]["filter"] == %{"project" => %{"id" => %{"eq" => @project_uuid}}}
    end

    test "a bare UUID is used as the parent id directly" do
      stub_linear(fn _ ->
        %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}
      end)

      assert {:ok, []} = Linear.search_stories({:epic, @parent_uuid})
      [search] = collect_gql()
      assert search["variables"]["filter"] == %{"parent" => %{"id" => %{"eq" => @parent_uuid}}}
    end
  end

  describe "epic_mode: project" do
    setup do
      put_config(%{"epic_mode" => "project"})
      :ok
    end

    test "parse_ref accepts project-<uuid> and the linear: prefix" do
      assert {:ok, @project_ref} = Linear.parse_ref(@project_ref)
      assert {:ok, @project_ref} = Linear.parse_ref("linear:" <> @project_ref)
      assert :error = Linear.parse_ref("project-")
    end

    test "create(:epic) runs projectCreate and returns project-<uuid>" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "projectCreate") do
          %{"projectCreate" => %{"success" => true, "project" => %{"id" => @project_uuid}}}
        else
          flunk("project-mode epic create must not call issueCreate")
        end
      end)

      assert {:ok, @project_ref} =
               Linear.create(%{title: "Roadmap", description: "desc", issue_type: :epic})

      [req] = collect_gql()

      assert req["variables"]["input"] == %{
               "name" => "Roadmap",
               "description" => "desc",
               "teamIds" => ["team-1"]
             }
    end

    test "a non-epic create under a project links it with projectId" do
      stub_linear(fn parsed ->
        if query_has?(parsed, "mutation CreateIssue") do
          %{
            "issueCreate" => %{
              "success" => true,
              "issue" => %{"id" => "c", "identifier" => "ENG-30"}
            }
          }
        else
          states_data()
        end
      end)

      assert {:ok, "ENG-30"} =
               Linear.create(%{title: "Child", issue_type: :feature, parent_ref: @project_ref})

      create = Enum.find(collect_gql(), &query_has?(&1, "mutation CreateIssue"))
      assert create["variables"]["input"]["projectId"] == @project_uuid
    end

    test "fetch/1 of a project ref returns an issue-shaped map" do
      stub_linear(fn parsed ->
        assert query_has?(parsed, "project(")
        assert parsed["variables"]["id"] == @project_uuid

        %{
          "project" => %{
            "id" => @project_uuid,
            "name" => "Roadmap",
            "description" => "desc",
            "url" => "https://linear.app/x/project/roadmap",
            "status" => %{"id" => "ps-1", "name" => "Started", "type" => "started"}
          }
        }
      end)

      assert {:ok, raw} = Linear.fetch(@project_ref)
      assert Linear.extract_title(raw) == "Roadmap"
      assert Linear.extract_description(raw) == "desc"
      assert Linear.issue_status(raw) == :in_progress
      assert raw["identifier"] == @project_ref
    end

    test "transition/2 maps the status onto a ProjectStatus via projectUpdate" do
      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "projectUpdate") ->
            %{"projectUpdate" => %{"success" => true}}

          query_has?(parsed, "projectStatuses") ->
            %{
              "projectStatuses" => %{
                "nodes" => [
                  %{"id" => "ps-plan", "name" => "Planned", "type" => "planned", "position" => 1},
                  %{"id" => "ps-go", "name" => "Started", "type" => "started", "position" => 2},
                  %{"id" => "ps-done", "name" => "Done", "type" => "completed", "position" => 3}
                ]
              }
            }

          true ->
            %{
              "project" => %{
                "id" => @project_uuid,
                "name" => "Roadmap",
                "status" => %{"id" => "ps-plan", "name" => "Planned", "type" => "planned"}
              }
            }
        end
      end)

      assert :ok = Linear.transition(@project_ref, :closed)
      update = Enum.find(collect_gql(), &query_has?(&1, "projectUpdate"))
      assert update["variables"]["id"] == @project_uuid
      assert update["variables"]["input"] == %{"statusId" => "ps-done"}
    end

    test "transition/2 never moves a completed project backwards" do
      stub_linear(fn parsed ->
        cond do
          query_has?(parsed, "projectUpdate") ->
            flunk("must not move a completed project back to started")

          query_has?(parsed, "projectStatuses") ->
            %{
              "projectStatuses" => %{
                "nodes" => [
                  %{"id" => "ps-go", "name" => "Started", "type" => "started", "position" => 2},
                  %{"id" => "ps-done", "name" => "Done", "type" => "completed", "position" => 3}
                ]
              }
            }

          true ->
            %{
              "project" => %{
                "id" => @project_uuid,
                "name" => "Roadmap",
                "status" => %{"id" => "ps-done", "name" => "Done", "type" => "completed"}
              }
            }
        end
      end)

      assert {:error, %{kind: :upstream_past_target}} =
               Linear.transition(@project_ref, :in_progress)
    end

    test "update_fields/2 renames / re-describes a project" do
      stub_linear(fn parsed ->
        assert query_has?(parsed, "projectUpdate")
        %{"projectUpdate" => %{"success" => true}}
      end)

      assert :ok = Linear.update_fields(@project_ref, %{title: "New", description: "D"})
      [req] = collect_gql()
      assert req["variables"]["input"] == %{"name" => "New", "description" => "D"}
    end

    test "link_for/1 builds a project URL" do
      Config.put_active(%{
        "credentials_ref" => "t",
        "epic_mode" => "project",
        "org_url_key" => "acme"
      })

      assert Linear.link_for(@project_ref) == "https://linear.app/acme/project/#{@project_uuid}"
    end

    test "claim-time hooks are no-ops on a project ref" do
      assert :ok = Linear.check_prior_claim(@project_ref)
    end

    test "searching a project's issues is the same flat filter" do
      stub_linear(fn _ ->
        %{"issues" => %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}}
      end)

      assert {:ok, []} = Linear.search_stories({:epic, @project_ref})
    end
  end
end
