defmodule Wardmast.Trackers.ShortcutEpicsTest do
  @moduledoc """
  Native Shortcut Epics at the adapter seam: `"epic-<id>"` refs route to
  `/epics/<id>` (never `/stories`), `create/1` POSTs `/epics` for an epic and
  files a child story inside it, and `link_parent/2` / `unlink_parent/2`
  re-parent via `PUT /stories/:id`.
  """
  use ExUnit.Case, async: false

  alias Wardmast.Trackers.Shortcut
  alias Wardmast.Trackers.Shortcut.{Config, Error}

  @env_var "GTE_SHORTCUT_EPICS_TEST_TOKEN"

  setup do
    System.put_env(@env_var, "test-shortcut-token")

    Config.put_active(%{
      "credentials_ref" => "env:#{@env_var}",
      "status_map" => %{
        "open" => "Unstarted",
        "in_progress" => "In Progress",
        "closed" => "Done"
      }
    })

    on_exit(fn ->
      Config.clear()
      System.delete_env(@env_var)
    end)

    :ok
  end

  defp stub(fun), do: Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fun)

  # Forward every request to the test process and answer from `routes`
  # (`{method, path} => {status, body}`); an unrouted request fails loudly.
  defp route(routes) do
    test_pid = self()

    stub(fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test_pid, {:req, conn.method, conn.request_path, body})

      case Map.fetch(routes, {conn.method, conn.request_path}) do
        {:ok, {status, resp}} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(resp)

        :error ->
          flunk("unexpected #{conn.method} #{conn.request_path}")
      end
    end)
  end

  defp epic_workflow do
    %{
      "id" => 1,
      "epic_states" => [
        %{"id" => 10, "name" => "To Do", "type" => "unstarted", "position" => 1},
        %{"id" => 11, "name" => "In Progress", "type" => "started", "position" => 2},
        %{"id" => 12, "name" => "Done", "type" => "done", "position" => 3}
      ]
    }
  end

  describe "ref parsing and links" do
    test "parse_ref accepts epic forms and keeps story forms" do
      assert Shortcut.parse_ref("epic-1409") == {:ok, "epic-1409"}
      assert Shortcut.parse_ref("sc-epic-1409") == {:ok, "epic-1409"}
      assert Shortcut.parse_ref("shortcut:epic-1409") == {:ok, "epic-1409"}
      assert Shortcut.parse_ref("https://app.shortcut.com/acme/epic/1409") == {:ok, "epic-1409"}
      assert Shortcut.parse_ref("https://app.shortcut.com/acme/story/77") == {:ok, "77"}
      assert Shortcut.parse_ref("sc-77") == {:ok, "77"}
      assert Shortcut.parse_ref("epic-abc") == :error
    end

    test "link_for routes epics to /epic/" do
      assert Shortcut.link_for("epic-1409") == "https://app.shortcut.com/epic/1409"
      assert Shortcut.link_for("77") == "https://app.shortcut.com/story/77"
    end
  end

  describe "epic-<id> routing" do
    test "fetch/1 GETs /epics/:id and extract_issue_type reports :epic" do
      route(%{{"GET", "/api/v3/epics/1409"} => {200, %{"id" => 1409, "name" => "E"}}})

      assert {:ok, epic} = Shortcut.fetch("epic-1409")
      assert epic["name"] == "E"
      assert Shortcut.extract_issue_type(epic) == {:ok, :epic}
      assert_received {:req, "GET", "/api/v3/epics/1409", _}
    end

    test "extract_issue_type recognises a raw epic payload by epic_state_id" do
      assert Shortcut.extract_issue_type(%{"epic_state_id" => 10}) == {:ok, :epic}
      assert Shortcut.extract_issue_type(%{"story_type" => "bug", "id" => 1}) == {:ok, :bug}
    end

    test "update_fields/2 PUTs /epics/:id" do
      route(%{{"PUT", "/api/v3/epics/1409"} => {200, %{}}})
      assert :ok = Shortcut.update_fields("epic-1409", %{title: "New", description: "d"})

      assert_received {:req, "PUT", "/api/v3/epics/1409",
                       %{"name" => "New", "description" => "d"}}
    end

    test "add_comment/2 POSTs /epics/:id/comments" do
      route(%{{"POST", "/api/v3/epics/1409/comments"} => {201, %{}}})
      assert :ok = Shortcut.add_comment("epic-1409", "hello")
      assert_received {:req, "POST", "/api/v3/epics/1409/comments", %{"text" => "hello"}}
    end

    test "check_prior_claim/1 lists /epics/:id/comments" do
      route(%{
        {"GET", "/api/v3/epics/1409/comments"} =>
          {200, [%{"text" => "Claimed. Wardmast installation: host-a."}]}
      })

      assert {:error, {:already_claimed, _}} = Shortcut.check_prior_claim("epic-1409")
    end

    test "signal_claim/3 comments on the epic and does not assign by default" do
      route(%{{"POST", "/api/v3/epics/1409/comments"} => {201, %{}}})

      ctx = %{workspace_name: "ws", workspace_prefix: "w", current_user: "m1", host: "h"}
      assert :ok = Shortcut.signal_claim("epic-1409", "w-1", ctx)
      assert_received {:req, "POST", "/api/v3/epics/1409/comments", _}
    end

    test "add_remote_link/3 is unsupported on an epic and makes no request" do
      stub(fn _ -> flunk("no request expected") end)
      assert {:error, :not_supported} = Shortcut.add_remote_link("epic-1", "https://x", "t")
    end

    test "search_stories accepts a prefixed epic ref" do
      route(%{{"GET", "/api/v3/epics/1409/stories"} => {200, [%{"id" => 5, "name" => "s"}]}})
      assert {:ok, [%{ref: "5"}]} = Shortcut.search_stories({:epic, "epic-1409"})
    end
  end

  describe "epic states" do
    test "list_transitions/1 reads /epic-workflow and maps state types" do
      route(%{{"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()}})
      assert {:ok, [:open, :in_progress, :closed]} = Shortcut.list_transitions("epic-1409")
    end

    test "transition/2 PUTs epic_state_id from /epic-workflow" do
      route(%{
        {"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()},
        {"GET", "/api/v3/epics/1409"} => {200, %{"epic_state_id" => 10}},
        {"PUT", "/api/v3/epics/1409"} => {200, %{}}
      })

      assert :ok = Shortcut.transition("epic-1409", :closed)
      assert_received {:req, "PUT", "/api/v3/epics/1409", %{"epic_state_id" => 12}}
      refute_received {:req, _, "/api/v3/stories" <> _, _}
    end

    test "transition/2 leaves an epic already on the target alone" do
      route(%{
        {"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()},
        {"GET", "/api/v3/epics/1409"} => {200, %{"epic_state_id" => 12}}
      })

      assert :ok = Shortcut.transition("epic-1409", :closed)
      refute_received {:req, "PUT", _, _}
    end

    test "transition/2 never moves an epic backwards (except :open)" do
      route(%{
        {"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()},
        {"GET", "/api/v3/epics/1409"} => {200, %{"epic_state_id" => 12}}
      })

      assert {:error, %Error{kind: :upstream_past_target}} =
               Shortcut.transition("epic-1409", :in_progress)
    end

    test "transition(:open) resets an epic" do
      route(%{
        {"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()},
        {"PUT", "/api/v3/epics/1409"} => {200, %{}}
      })

      assert :ok = Shortcut.transition("epic-1409", :open)
      assert_received {:req, "PUT", "/api/v3/epics/1409", %{"epic_state_id" => 10}}
    end
  end

  describe "create/1" do
    test "an :epic POSTs /epics and returns epic-<id>" do
      route(%{{"POST", "/api/v3/epics"} => {201, %{"id" => 321}}})

      assert {:ok, "epic-321"} =
               Shortcut.create(%{title: "Big", description: "d", issue_type: "epic"})

      assert_received {:req, "POST", "/api/v3/epics", %{"name" => "Big", "description" => "d"}}
      refute_received {:req, _, "/api/v3/stories", _}
    end

    test "a non-default status resolves epic_state_id from /epic-workflow" do
      route(%{
        {"GET", "/api/v3/epic-workflow"} => {200, epic_workflow()},
        {"POST", "/api/v3/epics"} => {201, %{"id" => 322}}
      })

      assert {:ok, "epic-322"} =
               Shortcut.create(%{title: "Big", issue_type: :epic, status: :in_progress})

      assert_received {:req, "POST", "/api/v3/epics", %{"epic_state_id" => 11}}
    end

    test "a story sets story_type and epic_id from an epic parent_ref" do
      route(%{
        {"GET", "/api/v3/workflows"} =>
          {200,
           [
             %{
               "id" => 1,
               "states" => [%{"id" => 500, "name" => "Unstarted", "type" => "unstarted"}]
             }
           ]},
        {"POST", "/api/v3/stories"} => {201, %{"id" => 900}}
      })

      assert {:ok, "900"} =
               Shortcut.create(%{
                 title: "Child",
                 issue_type: "bug",
                 parent_ref: "epic-321"
               })

      assert_received {:req, "POST", "/api/v3/stories",
                       %{"epic_id" => 321, "story_type" => "bug", "name" => "Child"}}
    end

    test "a plain story create is unchanged (no epic_id / story_type)" do
      route(%{
        {"GET", "/api/v3/workflows"} =>
          {200,
           [
             %{
               "id" => 1,
               "states" => [%{"id" => 500, "name" => "Unstarted", "type" => "unstarted"}]
             }
           ]},
        {"POST", "/api/v3/stories"} => {201, %{"id" => 901}}
      })

      assert {:ok, "901"} = Shortcut.create(%{title: "Plain", issue_type: "task"})
      assert_received {:req, "POST", "/api/v3/stories", body}
      refute Map.has_key?(body, "epic_id")
      refute Map.has_key?(body, "story_type")
    end
  end

  describe "link_parent/2 and unlink_parent/2" do
    test "link PUTs the story's epic_id" do
      route(%{{"PUT", "/api/v3/stories/77"} => {200, %{}}})
      assert :ok = Shortcut.link_parent("77", "epic-321")
      assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => 321}}
    end

    test "unlink PUTs a null epic_id" do
      route(%{{"PUT", "/api/v3/stories/77"} => {200, %{}}})
      assert :ok = Shortcut.unlink_parent("77", "epic-321")
      assert_received {:req, "PUT", "/api/v3/stories/77", %{"epic_id" => nil}}
    end

    test "a non-epic parent or an epic child is :not_supported without a request" do
      stub(fn _ -> flunk("no request expected") end)
      assert {:error, :not_supported} = Shortcut.link_parent("77", "88")
      assert {:error, :not_supported} = Shortcut.link_parent("epic-1", "epic-2")
      assert {:error, :not_supported} = Shortcut.unlink_parent("77", "88")
    end

    test "an HTTP failure is returned" do
      route(%{{"PUT", "/api/v3/stories/77"} => {404, %{"message" => "nope"}}})
      assert {:error, %Error{kind: :not_found}} = Shortcut.link_parent("77", "epic-321")
    end
  end
end
