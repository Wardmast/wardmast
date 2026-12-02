defmodule Wardmast.Tasks.NativeEpicMirroringTest do
  @moduledoc """
  Outbound native-epic mirroring on a Shortcut-tracked workspace: an
  `issue_type: :epic` ticket becomes a Shortcut Epic (`epic-<id>`), and a
  minted child — alone or in the same `BatchCreate` — is filed inside it.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.BatchCreate
  alias Wardmast.Tasks.Create
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace

  @env_var "GTE_NATIVE_EPIC_TEST_TOKEN"

  setup do
    System.put_env(@env_var, "test-shortcut-token")
    on_exit(fn -> System.delete_env(@env_var) end)

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "sc-ws-#{System.unique_integer([:positive])}",
        prefix: "sc#{System.unique_integer([:positive])}",
        config: %{
          "tracker" => %{
            "type" => "shortcut",
            "config" => %{"credentials_ref" => "env:#{@env_var}"}
          }
        }
      })

    test_pid = self()
    counter = :counters.new(1, [])

    Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test_pid, {:req, conn.method, conn.request_path, body})

      case {conn.method, conn.request_path} do
        {"POST", "/api/v3/epics"} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{"id" => 4000})

        {"GET", "/api/v3/workflows"} ->
          states = [%{"id" => 500, "name" => "Unstarted", "type" => "unstarted"}]
          Req.Test.json(conn, [%{"id" => 1, "states" => states}])

        {"POST", "/api/v3/stories"} ->
          :counters.add(counter, 1, 1)

          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{"id" => 5000 + :counters.get(counter, 1)})

        {"GET", "/api/v3/search/stories"} ->
          Req.Test.json(conn, %{"data" => []})

        other ->
          flunk("unexpected request #{inspect(other)}")
      end
    end)

    %{ws: ws}
  end

  defp posts(path) do
    Stream.repeatedly(fn ->
      receive do
        {:req, "POST", ^path, body} -> body
      after
        0 -> :done
      end
    end)
    |> Enum.take_while(&(&1 != :done))
  end

  test "an :epic ticket creates a native Shortcut Epic and persists epic-<id>", %{ws: ws} do
    assert {:ok, %Issue{} = epic, _warnings} =
             Create.run(%{
               "title" => "Multi clinic",
               "acceptance" => "done",
               "issue_type" => "epic",
               "workspace_id" => ws.id
             })

    assert epic.tracker_type == :shortcut
    assert epic.tracker_ref == "epic-4000"
    assert [%{"name" => "Multi clinic"}] = posts("/api/v3/epics")
    assert posts("/api/v3/stories") == []
  end

  test "a minted child of that epic is filed with epic_id", %{ws: ws} do
    {:ok, epic, _} =
      Create.run(%{
        "title" => "Parent epic",
        "acceptance" => "done",
        "issue_type" => "epic",
        "workspace_id" => ws.id
      })

    assert {:ok, %Issue{} = child, _} =
             Create.run(%{
               "title" => "Child story",
               "acceptance" => "done",
               "issue_type" => "bug",
               "workspace_id" => ws.id,
               "parent_id" => epic.id,
               "tracker_child_policy" => :mint
             })

    assert child.tracker_type == :shortcut
    assert child.tracker_ref == "5001"

    assert [%{"epic_id" => 4000, "story_type" => "bug", "name" => "Child story"}] =
             posts("/api/v3/stories")
  end

  test "BatchCreate mints the epic first even when listed last, and links every child", %{ws: ws} do
    entries = [
      %{"title" => "Child A", "ref" => "a", "parent_id" => "epic", "tracker_type" => "shortcut"},
      %{"title" => "Child B", "ref" => "b", "parent_id" => "epic", "tracker_type" => "shortcut"},
      %{"title" => "The epic", "ref" => "epic", "issue_type" => "epic"}
    ]

    entries = Enum.map(entries, &Map.put(&1, "acceptance", "done"))
    {:ok, parsed} = BatchCreate.parse(entries, fn attrs -> {:ok, attrs} end)
    assert {:ok, %{tickets: tickets}} = BatchCreate.run(parsed, workspace_id: ws.id)

    # Results stay in request order.
    assert Enum.map(tickets, & &1.ref) == ["a", "b", "epic"]
    assert Enum.all?(tickets, &(&1.failures == []))

    by_ref = Map.new(tickets, &{&1.ref, &1.issue})
    assert by_ref["epic"].tracker_ref == "epic-4000"

    # The epic POST preceded the stories' (they would carry no epic_id otherwise).
    assert [%{"name" => "The epic"}] = posts("/api/v3/epics")
    story_posts = posts("/api/v3/stories")
    assert length(story_posts) == 2
    assert Enum.all?(story_posts, &(&1["epic_id"] == 4000))
  end
end
