defmodule Wardmast.Trackers.EpicMigrationTest do
  @moduledoc """
  `Wardmast.Trackers.EpicMigration`: legacy `"Epic:"` stories → native Shortcut
  Epics. Dry-run is the default (read-only), `apply/1` creates the epic, moves
  children via `PUT /stories/bulk`, re-points local rows and archives the old
  story, and `rollback/2` undoes it from the manifest — all driven end-to-end
  against a stateful `Req.Test` Shortcut stub.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Tasks.{Dependencies, Issue, Workspace}
  alias Wardmast.Trackers.EpicMigration
  alias Wardmast.Trackers.Shortcut.Config, as: SCConfig

  @env_var "WARDMAST_EPIC_MIGRATION_TEST_TOKEN"
  @old_description "Original description"

  setup do
    System.put_env(@env_var, "tok")

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "emr-mig",
        prefix: "emm",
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

    {:ok, upstream} = Agent.start_link(fn -> initial_upstream() end)
    install_stub(upstream)

    epic = task(ws, "Epic: multiple clinics", %{issue_type: :epic, tracker_ref: "1409"})
    child_a = task(ws, "Story A", %{tracker_ref: "77"})
    child_b = task(ws, "Story B", %{tracker_ref: "78"})

    context_child =
      task(ws, "Local child", %{
        tracker_type: :none,
        tracker_context_type: :shortcut,
        tracker_context_ref: "1409"
      })

    for child <- [child_a, child_b, context_child],
        do: {:ok, _} = Dependencies.add(epic.id, child.id, :parent_of, sync_upstream: false)

    {:ok,
     ws: ws,
     upstream: upstream,
     epic: epic,
     child_a: child_a,
     child_b: child_b,
     context_child: context_child}
  end

  # ---- helpers --------------------------------------------------------------

  defp task(ws, title, attrs) do
    Ash.create!(
      Issue,
      Map.merge(
        %{title: title, description: "d", workspace_id: ws.id, tracker_type: :shortcut},
        attrs
      )
    )
  end

  defp reload(%Issue{id: id}), do: Ash.get!(Issue, id)

  defp initial_upstream do
    %{
      stories: %{
        1409 => %{
          "id" => 1409,
          "name" => "Epic: multiple clinics",
          "description" => @old_description,
          "archived" => false,
          "completed" => false,
          "started" => true,
          "workflow_state_id" => 501,
          "owner_ids" => ["u1"],
          "epic_id" => nil
        },
        77 => %{"id" => 77, "name" => "Story A", "workflow_state_id" => 500, "epic_id" => nil},
        78 => %{"id" => 78, "name" => "Story B", "workflow_state_id" => 500, "epic_id" => 9}
      },
      epics: %{},
      next_epic_id: 1580,
      log: []
    }
  end

  defp calls(upstream), do: upstream |> Agent.get(& &1.log) |> Enum.reverse()
  defp writes(upstream), do: Enum.reject(calls(upstream), fn {m, _, _} -> m == "GET" end)
  defp upstream_epics(upstream), do: Agent.get(upstream, & &1.epics)
  defp upstream_story(upstream, id), do: Agent.get(upstream, & &1.stories[id])

  defp install_stub(upstream) do
    Req.Test.stub(Wardmast.Trackers.Shortcut.HTTP, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      path = String.replace_prefix(conn.request_path, "/api/v3", "")

      {status, resp} =
        Agent.get_and_update(upstream, fn state ->
          state = %{state | log: [{conn.method, path, body} | state.log]}
          {resp, state} = handle(conn.method, path, body, state)
          {resp, state}
        end)

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(resp)
    end)
  end

  defp handle_story_put(id, body, state) do
    id = String.to_integer(id)
    stories = Map.update!(state.stories, id, &Map.merge(&1, body))
    {{200, stories[id]}, %{state | stories: stories}}
  end

  defp handle("GET", "/stories/" <> rest, _body, state) do
    case String.split(rest, "/") do
      [id] -> {fetch_story(state, id), state}
      [_id, "comments"] -> {{200, [%{"id" => 1, "text" => "PR https://x/pr/1"}]}, state}
    end
  end

  defp handle("GET", "/epics/" <> id, _body, state) do
    case Map.fetch(state.epics, String.to_integer(id)) do
      {:ok, epic} -> {{200, epic}, state}
      :error -> {{404, %{"message" => "no epic"}}, state}
    end
  end

  defp handle("GET", "/search/epics", _body, state) do
    {{200, %{"data" => Map.values(state.epics)}}, state}
  end

  defp handle("GET", "/workflows", _body, state) do
    states = [
      %{"id" => 500, "name" => "Unstarted", "type" => "unstarted", "position" => 1},
      %{"id" => 501, "name" => "In Progress", "type" => "started", "position" => 2},
      %{"id" => 502, "name" => "Done", "type" => "done", "position" => 3}
    ]

    {{200, [%{"id" => 1, "states" => states}]}, state}
  end

  defp handle("GET", "/epic-workflow", _body, state) do
    states = [
      %{"id" => 10, "name" => "To Do", "type" => "unstarted", "position" => 1},
      %{"id" => 11, "name" => "In Progress", "type" => "started", "position" => 2},
      %{"id" => 12, "name" => "Done", "type" => "done", "position" => 3}
    ]

    {{200, %{"id" => 1, "epic_states" => states}}, state}
  end

  defp handle("POST", "/epics", body, state) do
    id = state.next_epic_id

    epic =
      Map.merge(
        %{"id" => id, "archived" => false, "epic_state_id" => 10, "completed" => false},
        body
      )

    {{201, epic}, %{state | next_epic_id: id + 1, epics: Map.put(state.epics, id, epic)}}
  end

  defp handle("POST", _path, _body, state), do: {{201, %{}}, state}

  defp handle("PUT", "/stories/bulk", %{"story_ids" => ids, "epic_id" => epic_id}, state) do
    stories =
      Enum.reduce(ids, state.stories, fn id, acc ->
        Map.update!(acc, id, &Map.put(&1, "epic_id", epic_id))
      end)

    {{200, []}, %{state | stories: stories}}
  end

  defp handle("PUT", "/stories/" <> id, %{"archived" => true}, %{fail_archive: fail_id} = state)
       when is_integer(fail_id) do
    if String.to_integer(id) == fail_id,
      do: {{500, %{"message" => "archive failed"}}, state},
      else: handle_story_put(id, %{"archived" => true}, state)
  end

  defp handle("PUT", "/stories/" <> id, body, state), do: handle_story_put(id, body, state)

  defp handle("PUT", "/epics/" <> id, body, state) do
    id = String.to_integer(id)
    epics = Map.update!(state.epics, id, &Map.merge(&1, body))
    {{200, epics[id]}, %{state | epics: epics}}
  end

  defp fetch_story(state, id) do
    case Map.fetch(state.stories, String.to_integer(id)) do
      {:ok, story} -> {200, story}
      :error -> {404, %{"message" => "no story"}}
    end
  end

  # ---- dry run --------------------------------------------------------------

  describe "plan/1 (default, read-only)" do
    test "detects the story-backed epic and reports children, with no writes", ctx do
      assert {:ok, plan} = EpicMigration.plan([])

      assert plan["mode"] == "dry_run"
      assert [candidate] = plan["candidates"]
      assert candidate["local_epic_id"] == ctx.epic.id
      assert candidate["old_tracker_ref"] == "1409"
      assert candidate["title"] == "Epic: multiple clinics"
      assert candidate["proposed_action"] == "migrate"
      assert candidate["target_state"] == "open"

      children = Map.new(candidate["child_tasks"], &{&1["tracker_ref"], &1})
      assert Map.keys(children) == ["77", "78"]
      assert children["78"]["current_epic_id"] == 9
      assert candidate["context_ref_children"] == [ctx.context_child.id]

      assert writes(ctx.upstream) == []
      assert Enum.all?(calls(ctx.upstream), fn {m, _, _} -> m == "GET" end)
      assert reload(ctx.epic).tracker_ref == "1409"
      assert reload(ctx.context_child).tracker_context_ref == "1409"
    end

    test "ignores epics already on a native ref and other workspaces' non-matching --ref",
         ctx do
      task(ctx.ws, "Native", %{issue_type: :epic, tracker_ref: "epic-5"})

      assert {:ok, %{"candidates" => [_]}} = EpicMigration.plan(workspace: ctx.ws.name)
      assert {:ok, %{"candidates" => []}} = EpicMigration.plan(ref: "9999")
      assert {:ok, %{"candidates" => [_]}} = EpicMigration.plan(ref: "1409")
    end
  end

  # ---- apply ----------------------------------------------------------------

  describe "apply/1" do
    test "creates the native epic, moves children, re-points local rows, archives old story",
         ctx do
      assert {:ok, manifest} = EpicMigration.apply(old_story: :archive)

      assert manifest["mode"] == "apply"
      assert [entry] = manifest["entries"]
      assert entry["status"] == "applied"
      assert entry["new_tracker_ref"] == "epic-1580"

      # upstream
      assert %{"name" => "Epic: multiple clinics", "description" => desc} =
               upstream_epics(ctx.upstream)[1580]

      assert desc =~ @old_description
      assert desc =~ "[migrated-from:1409]"
      assert desc =~ ctx.epic.id

      assert {"PUT", "/stories/bulk", %{"story_ids" => [77, 78], "epic_id" => 1580}} in writes(
               ctx.upstream
             )

      assert upstream_story(ctx.upstream, 77)["epic_id"] == 1580
      assert upstream_story(ctx.upstream, 78)["epic_id"] == 1580
      old = upstream_story(ctx.upstream, 1409)
      assert old["archived"] == true
      assert old["workflow_state_id"] == 502

      assert Enum.any?(writes(ctx.upstream), fn
               {"POST", "/stories/1409/comments", %{"text" => text}} ->
                 text =~ "Superseded by native Epic" and text =~ "1580"

               _ ->
                 false
             end)

      # local
      epic = reload(ctx.epic)
      assert epic.tracker_ref == "epic-1580"
      assert epic.tracker_snapshot["title"] == "Epic: multiple clinics"
      assert reload(ctx.context_child).tracker_context_ref == "epic-1580"
      assert reload(ctx.child_a).tracker_ref == "77"

      # manifest records what rollback needs
      assert entry["old_tracker_ref"] == "1409"

      assert Enum.sort_by(entry["children"], & &1["tracker_ref"])
             |> Enum.map(&{&1["tracker_ref"], &1["previous_epic_id"]}) ==
               [{"77", nil}, {"78", 9}]
    end

    test "--old-story=close leaves the old story unarchived", ctx do
      assert {:ok, %{"entries" => [%{"status" => "applied"}]}} =
               EpicMigration.apply(old_story: :close)

      old = upstream_story(ctx.upstream, 1409)
      assert old["archived"] == false
      assert old["workflow_state_id"] == 502
    end

    test "a closed local epic is created in the done epic state", ctx do
      {:ok, _} = Ash.update(reload(ctx.epic), %{}, action: :close)

      assert {:ok, %{"entries" => [%{"status" => "applied"}]}} = EpicMigration.apply([])
      assert upstream_epics(ctx.upstream)[1580]["epic_state_id"] == 12
    end

    test "is idempotent: a re-run finds nothing and writes nothing", ctx do
      assert {:ok, _} = EpicMigration.apply([])
      before = writes(ctx.upstream)

      assert {:ok, %{"entries" => []}} = EpicMigration.apply([])
      assert writes(ctx.upstream) == before
      assert map_size(upstream_epics(ctx.upstream)) == 1
    end

    test "reuses an upstream epic left by an interrupted run instead of duplicating it", ctx do
      Agent.update(ctx.upstream, fn s ->
        epic = %{
          "id" => 1580,
          "name" => "Epic: multiple clinics",
          "description" => "x\n[migrated-from:1409]",
          "archived" => false,
          "epic_state_id" => 10
        }

        %{s | epics: %{1580 => epic}, next_epic_id: 1581}
      end)

      assert {:ok, %{"entries" => [entry]}} = EpicMigration.apply([])
      assert entry["new_tracker_ref"] == "epic-1580"
      assert entry["created_epic"] == false
      assert map_size(upstream_epics(ctx.upstream)) == 1
      assert reload(ctx.epic).tracker_ref == "epic-1580"
    end

    test "a failure mid-way reports a partial entry and leaves local rows untouched", ctx do
      Agent.update(ctx.upstream, fn s -> %{s | stories: Map.delete(s.stories, 78)} end)

      assert {:error, {:partial, manifest}} = EpicMigration.apply([])
      assert [%{"status" => "failed"}] = manifest["entries"]
      assert reload(ctx.epic).tracker_ref == "1409"
    end
  end

  # ---- rollback -------------------------------------------------------------

  describe "rollback/2" do
    test "restores local refs, clears epic_id, un-archives old story, archives new epic", ctx do
      {:ok, manifest} = EpicMigration.apply(old_story: :archive)
      # the manifest must survive a JSON round trip (it is written to disk)
      manifest = manifest |> Jason.encode!() |> Jason.decode!()

      assert {:ok, result} = EpicMigration.rollback(manifest)
      assert [%{"status" => "rolled_back"}] = result["entries"]

      epic = reload(ctx.epic)
      assert epic.tracker_ref == "1409"
      assert epic.tracker_snapshot == ctx.epic.tracker_snapshot
      assert reload(ctx.context_child).tracker_context_ref == "1409"

      assert upstream_story(ctx.upstream, 77)["epic_id"] == nil
      assert upstream_story(ctx.upstream, 78)["epic_id"] == 9

      old = upstream_story(ctx.upstream, 1409)
      assert old["archived"] == false
      assert old["workflow_state_id"] == 501

      assert upstream_epics(ctx.upstream)[1580]["archived"] == true
    end

    test "a partial failure disposing the old story is still rolled back", ctx do
      # the close transition lands, then the archive PUT fails
      Agent.update(ctx.upstream, &Map.put(&1, :fail_archive, 1409))

      assert {:error, {:partial, manifest}} = EpicMigration.apply(old_story: :archive)
      assert [%{"status" => "failed", "failed_step" => "old_story"} = entry] = manifest["entries"]
      assert "old_story_comment" in entry["steps"]
      assert upstream_story(ctx.upstream, 1409)["workflow_state_id"] != 501

      Agent.update(ctx.upstream, &Map.delete(&1, :fail_archive))
      manifest = manifest |> Jason.encode!() |> Jason.decode!()

      assert {:ok, result} = EpicMigration.rollback(manifest)
      assert [%{"status" => "rolled_back"}] = result["entries"]

      old = upstream_story(ctx.upstream, 1409)
      assert old["workflow_state_id"] == 501
      assert old["archived"] == false
      assert reload(ctx.epic).tracker_ref == "1409"
    end

    test "is idempotent and --dry-run writes nothing", ctx do
      {:ok, manifest} = EpicMigration.apply([])
      before = writes(ctx.upstream)

      assert {:ok, %{"mode" => "rollback_dry_run"}} =
               EpicMigration.rollback(manifest, dry_run: true)

      assert writes(ctx.upstream) == before
      assert reload(ctx.epic).tracker_ref == "epic-1580"

      assert {:ok, rolled} = EpicMigration.rollback(manifest)
      after_first = writes(ctx.upstream)

      assert {:ok, %{"entries" => [%{"status" => "rolled_back"}]}} =
               EpicMigration.rollback(rolled)

      assert writes(ctx.upstream) == after_first
    end

    test "a reused (not created) epic is not archived on rollback", ctx do
      Agent.update(ctx.upstream, fn s ->
        epic = %{
          "id" => 1580,
          "name" => "Epic: multiple clinics",
          "description" => "[migrated-from:1409]",
          "archived" => false,
          "epic_state_id" => 10
        }

        %{s | epics: %{1580 => epic}}
      end)

      {:ok, manifest} = EpicMigration.apply([])
      assert {:ok, _} = EpicMigration.rollback(manifest)
      assert upstream_epics(ctx.upstream)[1580]["archived"] == false
    end
  end

  describe "manifest files and the mix task" do
    @describetag :tmp_dir

    test "apply writes the manifest and rollback accepts its path", ctx do
      path = Path.join(ctx.tmp_dir, "manifest.json")
      assert {:ok, _} = EpicMigration.apply(manifest_path: path)

      assert %{"entries" => [%{"status" => "applied"}]} = path |> File.read!() |> Jason.decode!()
      assert reload(ctx.epic).tracker_ref == "epic-1580"

      assert {:ok, _} = EpicMigration.rollback(path)
      assert reload(ctx.epic).tracker_ref == "1409"

      assert %{"entries" => [%{"status" => "rolled_back"}]} =
               path |> File.read!() |> Jason.decode!()
    end

    test "mix wardmast.migrate_epics defaults to a read-only dry run", ctx do
      out =
        ExUnit.CaptureIO.capture_io(fn ->
          Mix.Tasks.Wardmast.MigrateEpics.execute(["--workspace", ctx.ws.name])
        end)

      assert out =~ "dry_run"
      assert out =~ "nothing was written"
      assert writes(ctx.upstream) == []
      assert reload(ctx.epic).tracker_ref == "1409"
    end

    test "mix wardmast.migrate_epics --apply then --rollback round-trips", ctx do
      path = Path.join(ctx.tmp_dir, "m.json")

      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Wardmast.MigrateEpics.execute(["--apply", "--manifest", path])
      end)

      assert reload(ctx.epic).tracker_ref == "epic-1580"

      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Wardmast.MigrateEpics.execute(["--rollback", path])
      end)

      assert reload(ctx.epic).tracker_ref == "1409"
    end

    test "mix wardmast.migrate_epics rejects bad flags" do
      assert_raise Mix.Error, ~r/unrecognised/, fn ->
        Mix.Tasks.Wardmast.MigrateEpics.execute(["--bogus"])
      end

      assert_raise Mix.Error, ~r/exclusive/, fn ->
        Mix.Tasks.Wardmast.MigrateEpics.execute(["--apply", "--rollback", "x.json"])
      end
    end
  end
end
