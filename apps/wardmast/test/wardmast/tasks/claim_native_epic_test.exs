defmodule Wardmast.Tasks.ClaimNativeEpicTest do
  @moduledoc """
  Inbound native Shortcut Epics (`"epic-<id>"`): claiming one, mirroring a
  story's epic as a `:shortcut`-tracked epic (upgrading legacy `:none`
  mirrors), `tracker_sync` resync / never-close-by-reassignment, and
  `auto_close` propagation of an epic's close upstream.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.{Claim, Dependencies, Issue, Workspace}
  alias Wardmast.Trackers.Shortcut
  alias Wardmast.Trackers.Shortcut.Config, as: SCConfig

  require Ash.Query

  @env_var "WARDMAST_CLAIM_NATIVE_EPIC_TEST_TOKEN"
  @member "member-1"

  setup do
    System.put_env(@env_var, "tok")

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "native-epic",
        prefix: "nep",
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

    epic = start_supervised!(Supervisor.child_spec({Agent, fn -> epic_payload() end}, id: :epic))
    log = start_supervised!(Supervisor.child_spec({Agent, fn -> [] end}, id: :log))
    stub_shortcut(epic, log)

    {:ok, ws: ws, epic: epic, log: log}
  end

  defp epic_payload(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => 1409,
        "name" => "Multiple clinics",
        "description" => "Epic body",
        "owner_ids" => [@member],
        "epic_state_id" => 10,
        "started" => false,
        "completed" => false,
        "archived" => false
      },
      overrides
    )
  end

  defp story(id, epic_id) do
    %{
      "id" => id,
      "name" => "Story #{id}",
      "description" => "d",
      "owner_ids" => [@member],
      "completed" => false,
      "started" => false,
      "epic_id" => epic_id
    }
  end

  defp stub_shortcut(epic, log) do
    Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      Agent.update(log, &[{conn.method, conn.request_path, body} | &1])

      case {conn.method, conn.request_path} do
        {"GET", "/api/v3/member"} ->
          Req.Test.json(conn, %{"id" => @member})

        {"GET", "/api/v3/epics/1409"} ->
          Req.Test.json(conn, Agent.get(epic, & &1))

        {"PUT", "/api/v3/epics/1409"} ->
          # Moving to the "done" state completes the epic, as Shortcut does.
          if body["epic_state_id"] == 12,
            do: Agent.update(epic, &Map.merge(&1, %{"completed" => true, "epic_state_id" => 12}))

          Req.Test.json(conn, Agent.get(epic, & &1))

        {"GET", "/api/v3/epic-workflow"} ->
          Req.Test.json(conn, %{
            "id" => 1,
            "epic_states" => [
              %{"id" => 10, "name" => "To Do", "type" => "unstarted", "position" => 1},
              %{"id" => 11, "name" => "In Progress", "type" => "started", "position" => 2},
              %{"id" => 12, "name" => "Done", "type" => "done", "position" => 3}
            ]
          })

        {"GET", "/api/v3/stories/" <> id} when id in ["77", "78"] ->
          Req.Test.json(conn, story(String.to_integer(id), 1409))

        {"GET", "/api/v3/epics/1409/comments"} ->
          Req.Test.json(conn, [])

        {"POST", _} ->
          conn |> Plug.Conn.put_status(201) |> Req.Test.json(%{})

        {"GET", _} ->
          Req.Test.json(conn, [])

        {_, _} ->
          Req.Test.json(conn, %{})
      end
    end)
  end

  defp requests(log), do: log |> Agent.get(& &1) |> Enum.reverse()

  defp epics(ws) do
    Issue |> Ash.Query.filter(workspace_id == ^ws.id and issue_type == :epic) |> Ash.read!()
  end

  defp legacy_epic!(ws, ref) do
    Ash.create!(Issue, %{
      title: "Legacy mirror",
      description: "",
      issue_type: :epic,
      auto_close: true,
      tracker_type: :none,
      tracker_ref: ref,
      workspace_id: ws.id
    })
  end

  defp sync!(ws) do
    {:ok, plan} = Claim.plan(ws)
    {:ok, results} = Claim.apply_plan(ws, plan)
    {plan, results}
  end

  describe "claiming epic-<id>" do
    test "creates a :shortcut-tracked auto_close epic", %{ws: ws} do
      assert {:ok, :created, task} = Claim.claim(ws, "epic-1409")

      assert task.issue_type == :epic
      assert task.tracker_type == :shortcut
      assert task.tracker_ref == "epic-1409"
      assert task.auto_close == true
      assert task.title == "Multiple clinics"
      assert task.description == "Epic body"
    end

    test "re-claiming is :existing and a URL form resolves to the same epic", %{ws: ws} do
      assert {:ok, :created, task} = Claim.claim(ws, "epic-1409")

      assert {:ok, :existing, again} =
               Claim.claim(ws, "https://app.shortcut.com/acme/epic/1409")

      assert again.id == task.id
      assert [_] = epics(ws)
    end

    test "claiming epic-<id> upgrades a legacy :none mirror instead of duplicating it", %{ws: ws} do
      legacy = legacy_epic!(ws, "epic-1409")

      assert {:ok, :existing, task} = Claim.claim(ws, "epic-1409")

      assert task.id == legacy.id
      assert task.tracker_type == :shortcut
      assert [_] = epics(ws)
    end
  end

  describe "mirroring a story's epic" do
    test "creates a :shortcut-tracked epic and attaches without a redundant upstream PUT", %{
      ws: ws,
      log: log
    } do
      assert {:ok, :created, child} = Claim.claim(ws, "77")

      assert [epic] = epics(ws)
      assert epic.tracker_type == :shortcut
      assert epic.tracker_ref == "epic-1409"
      assert epic.auto_close == true
      assert %{children: [%{issue_id: id}]} = Dependencies.for_issue(epic.id)
      assert id == child.id

      # the tracker already has the story in the epic: no re-parenting write
      refute Enum.any?(requests(log), fn {m, p, _} ->
               m == "PUT" and String.starts_with?(p, "/api/v3/stories")
             end)
    end

    test "upgrades a legacy :none mirror in place", %{ws: ws} do
      legacy = legacy_epic!(ws, "epic-1409")

      assert {:ok, :created, _child} = Claim.claim(ws, "77")

      assert [epic] = epics(ws)
      assert epic.id == legacy.id
      assert epic.tracker_type == :shortcut
    end
  end

  describe "tracker_sync" do
    test "never closes an open epic just because it is absent from list_open", %{
      ws: ws,
      epic: epic
    } do
      {:ok, :created, task} = Claim.claim(ws, "epic-1409")
      # reassigned/co-owned by someone else: would close an ordinary story
      Agent.update(epic, &Map.put(&1, "owner_ids", ["someone-else"]))

      {plan, _results} = sync!(ws)

      refute Enum.any?(plan, &match?({:close, _, _}, &1))
      assert Ash.get!(Issue, task.id).state != :closed
    end

    test "resyncs title and description edits made upstream", %{ws: ws, epic: epic} do
      {:ok, :created, task} = Claim.claim(ws, "epic-1409")

      Agent.update(epic, &Map.merge(&1, %{"name" => "Renamed", "description" => "New body"}))

      {plan, results} = sync!(ws)

      assert [{:resync, id, _}] = plan
      assert id == task.id
      assert [{:resynced, _, _}] = results
      updated = Ash.get!(Issue, task.id)
      assert updated.title == "Renamed"
      assert updated.description == "New body"
    end

    test "an open epic is not proposed for auto-claim as a create", %{ws: ws} do
      {:ok, :created, _} = Claim.claim(ws, "epic-1409")
      {plan, _} = sync!(ws)
      refute Enum.any?(plan, &match?({:create, _, _}, &1))
    end
  end

  describe "close propagation" do
    defp close_child_of(epic_task, ws) do
      child =
        Ash.create!(Issue, %{
          title: "child",
          description: "d",
          workspace_id: ws.id,
          tracker_type: :none
        })

      {:ok, _} = Dependencies.add(epic_task.id, child.id, :parent_of)
      {:ok, child} = Ash.update(child, %{}, action: :start)
      {:ok, _} = Ash.update(child, %{reason: "done", close_upstream: false}, action: :close)
    end

    test "closing all children closes the epic and transitions + verifies upstream", %{
      ws: ws,
      epic: epic,
      log: log
    } do
      {:ok, :created, epic_task} = Claim.claim(ws, "epic-1409")

      close_child_of(epic_task, ws)

      assert Ash.get!(Issue, epic_task.id).state == :closed
      assert Agent.get(epic, & &1)["completed"] == true

      reqs = requests(log)
      assert {"PUT", "/api/v3/epics/1409", %{"epic_state_id" => 12}} in reqs
      # verification re-fetched the epic after the transition
      put_at = Enum.find_index(reqs, &match?({"PUT", "/api/v3/epics/1409", _}, &1))

      assert Enum.any?(Enum.drop(reqs, put_at + 1), &match?({"GET", "/api/v3/epics/1409", _}, &1))
    end

    test "task_sync_upstream_close repairs a closed epic whose upstream stayed open", %{
      ws: ws,
      epic: epic
    } do
      {:ok, :created, epic_task} = Claim.claim(ws, "epic-1409")

      {:ok, closed} =
        Ash.update(epic_task, %{reason: "manual", close_upstream: false}, action: :close)

      assert Agent.get(epic, & &1)["completed"] == false

      assert {:ok, _} = Ash.update(closed, %{}, action: :sync_upstream_close)
      assert Agent.get(epic, & &1)["completed"] == true
    end

    test "a closed epic is not reported as drift once upstream is completed", %{
      ws: ws,
      epic: epic
    } do
      {:ok, :created, epic_task} = Claim.claim(ws, "epic-1409")
      Ash.update!(epic_task, %{reason: "manual", close_upstream: true}, action: :close)
      assert Agent.get(epic, & &1)["completed"] == true

      {plan, _} = sync!(ws)
      refute Enum.any?(plan, &match?({:drift, _, _}, &1))
    end
  end

  describe "context fetch for :context_only children" do
    test "the adapter serves an epic-<id> context ref cleanly", %{ws: ws} do
      # Same calls Dispatch / ExternalReview make for `tracker_context_ref`.
      ctx =
        Wardmast.Trackers.with_workspace(:shortcut, ws, fn ->
          {:ok, raw} = Shortcut.fetch("epic-1409")
          {Shortcut.extract_title(raw), Shortcut.extract_description(raw)}
        end)

      assert ctx == {"Multiple clinics", "Epic body"}
    end
  end
end
