defmodule Wardmast.Tasks.DependenciesTrackerLinkTest do
  @moduledoc """
  `Dependencies.add/4` / `remove/3` re-parent the upstream item for a
  `:parent_of` edge whose endpoints are both tracker-linked (native epics),
  best effort and post-commit.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.{Dependencies, Dependency, Issue, Workspace}
  alias Wardmast.Trackers.Shortcut.Config, as: SCConfig

  require Ash.Query

  @env_var "WARDMAST_DEP_TRACKER_LINK_TEST_TOKEN"

  setup do
    System.put_env(@env_var, "tok")

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "dep-link",
        prefix: "dlk",
        config: %{
          "tracker" => %{
            "type" => "shortcut",
            "config" => %{"credentials_ref" => "env:#{@env_var}"}
          }
        }
      })

    on_exit(fn ->
      SCConfig.clear()
      System.delete_env(@env_var)
    end)

    test_pid = self()

    Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test_pid, {:req, conn.method, conn.request_path, body})

      status = if conn.request_path == "/api/v3/stories/boom", do: 500, else: 200
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{})
    end)

    {:ok, ws: ws}
  end

  defp task(ws, title, attrs) do
    Ash.create!(
      Issue,
      Map.merge(%{title: title, description: "d", workspace_id: ws.id}, attrs)
    )
  end

  defp tracked(ws, title, ref, extra \\ %{}),
    do: task(ws, title, Map.merge(%{tracker_type: :shortcut, tracker_ref: ref}, extra))

  defp edges(parent, child) do
    Dependency
    |> Ash.Query.filter(from_issue_id == ^parent.id and to_issue_id == ^child.id)
    |> Ash.read!()
  end

  test "adding a parent_of edge sets epic_id on the child story", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")

    assert {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 1409}}
  end

  test "removing the edge clears epic_id", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")
    {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 1409}}

    assert {:ok, 1} = Dependencies.remove(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => nil}}
  end

  test "remove with no type also unlinks when a parent_of edge is among those removed", %{
    ws: ws
  } do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")
    {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", _, %{"epic_id" => 1409}}

    assert {:ok, 1} = Dependencies.remove(epic.id, child.id)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => nil}}
  end

  test "a removal that matched nothing makes no upstream call", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")

    assert {:ok, 0} = Dependencies.remove(epic.id, child.id, :parent_of)
    refute_received {:req, _, _, _}
  end

  test "non-parent_of edges make no upstream call", %{ws: ws} do
    a = tracked(ws, "A", "11")
    b = tracked(ws, "B", "12")

    assert {:ok, _} = Dependencies.add(a.id, b.id, :blocks)
    refute_received {:req, _, _, _}
  end

  test "an endpoint without a tracker_ref (or :none) makes no upstream call", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    local_child = task(ws, "Local", %{tracker_type: :none})
    assert {:ok, _} = Dependencies.add(epic.id, local_child.id, :parent_of)

    local_parent = task(ws, "Local epic", %{issue_type: :epic, tracker_type: :none})
    child = tracked(ws, "Story", "77")
    assert {:ok, _} = Dependencies.add(local_parent.id, child.id, :parent_of)

    refute_received {:req, _, _, _}
  end

  test "sync_upstream: false skips the upstream call", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")

    assert {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of, sync_upstream: false)
    refute_received {:req, _, _, _}
  end

  test "an upstream failure never rolls back the local edge", %{ws: ws} do
    epic = tracked(ws, "Epic", "epic-1409", %{issue_type: :epic})
    child = tracked(ws, "Story", "boom")

    assert {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/boom", _}
    assert [_] = edges(epic, child)
  end

  test "removing an old parent re-points the child at its remaining epic, not nil", %{ws: ws} do
    epic_a = tracked(ws, "Epic A", "epic-1", %{issue_type: :epic})
    epic_b = tracked(ws, "Epic B", "epic-2", %{issue_type: :epic})
    child = tracked(ws, "Story", "77")

    {:ok, _} = Dependencies.add(epic_a.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 1}}
    {:ok, _} = Dependencies.add(epic_b.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 2}}

    assert {:ok, 1} = Dependencies.remove(epic_a.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 2}}
    refute_received {:req, _, _, %{"epic_id" => nil}}
  end

  test "removing the only epic parent still clears epic_id when a story parent remains", %{
    ws: ws
  } do
    epic = tracked(ws, "Epic", "epic-1", %{issue_type: :epic})
    story_parent = tracked(ws, "Parent story", "50")
    child = tracked(ws, "Story", "77")

    {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of)
    {:ok, _} = Dependencies.add(story_parent.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 1}}

    assert {:ok, 1} = Dependencies.remove(epic.id, child.id, :parent_of)
    assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => nil}}
  end

  test "a story-to-story parent_of edge makes no upstream call and logs no warning", %{ws: ws} do
    parent = tracked(ws, "Parent story", "50")
    child = tracked(ws, "Child story", "77")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Dependencies.add(parent.id, child.id, :parent_of)
        assert {:ok, 1} = Dependencies.remove(parent.id, child.id, :parent_of)
      end)

    refute log =~ "upstream parent"
    refute_received {:req, _, _, _}
  end
end
