defmodule Wardmast.Worker.NudgePlacementNonblockingTest do
  @moduledoc """
  A gate nudge / fresh-session relaunch and the `{:__claude_session_open__, ...}` re-open
  of a node-run worker place the run on its node. That used to happen inside the Worker's
  own callback, blocking `state/1`, the worker list and a stop for the whole placement.
  Both now place in a monitored helper (the one the resume path uses) and continue when
  it reports back.
  """
  use Wardmast.DataCase, async: false

  import Wardmast.LifecycleFixtures, only: [put_state!: 2]

  alias Wardmast.Tasks.{Issue, Workspace}
  alias Wardmast.Worker

  @handle {:remote, {"node-a", "run-nudge", :ref}}

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "np-#{System.unique_integer([:positive])}",
        prefix: "np"
      })

    {:ok, task} = Ash.create(Issue, %{title: "nudge", workspace_id: ws.id, issue_type: :feature})
    task = put_state!(task, :active)
    test = self()

    put_app_env(:wardmast, :resume_placement_fun, fn _remote, port_args, owner ->
      send(test, {:placing, self(), owner, port_args})

      receive do
        :go -> {:ok, %{port_args | remote: Map.put(port_args.remote, :prepared, @handle)}}
      end
    end)

    spawn_args = %{
      exec: "/bin/true",
      argv: ["claude", "--print", "original prompt"],
      cd: System.tmp_dir!(),
      env: [],
      remote: %{node: "node-a", run_id: "run-nudge", request: %{task_id: task.id}}
    }

    %{task: task, spawn_args: spawn_args}
  end

  defp start_worker(task, meta) do
    {:ok, pid} =
      Worker.start(
        task_id: task.id,
        repo: "np/repo",
        workspace_id: task.workspace_id,
        meta: meta
      )

    on_exit(fn -> Wardmast.Test.ProcessCleanup.stop(pid, :normal) end)
    :ok = Worker.advance(pid, :claude)
    pid
  end

  defp timed(fun) do
    {us, result} = :timer.tc(fun)
    assert us < 500_000, "call took #{div(us, 1000)}ms while the placement was pending"
    result
  end

  defp stop_and_assert_helper_ends(pid, placer) do
    ref = Process.monitor(pid)
    timed(fn -> GenServer.stop(pid, :normal, 5_000) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    pref = Process.monitor(placer)
    assert_receive {:DOWN, ^pref, :process, ^placer, _}, 5_000
  end

  describe "gate nudge relaunch" do
    setup %{task: task, spawn_args: spawn_args} do
      pid =
        start_worker(task, %{
          claude_spawn: spawn_args,
          prepush_ref: :ref1,
          prepush_nudge_cap: 2
        })

      send(
        pid,
        {:__prepush_result__, :ref1, :main, %{result: {:failed, 1, "boom"}, steps: []}}
      )

      assert_receive {:placing, placer, ^pid, placed_args}, 5_000
      %{pid: pid, placer: placer, placed_args: placed_args}
    end

    test "state/1 and the worker list answer promptly during the placement", %{
      pid: pid,
      task: task
    } do
      snap = timed(fn -> Worker.state(pid) end)
      refute snap.agent_live
      listed = timed(fn -> Worker.list_children() end)
      assert Enum.any?(listed, &(&1.task_id == task.id))
    end

    test "a stop during the placement is honoured and the helper ends", %{
      pid: pid,
      placer: placer
    } do
      stop_and_assert_helper_ends(pid, placer)
    end

    test "the node run is placed with the nudge argv", %{placed_args: placed_args} do
      assert Enum.any?(placed_args.argv, &(is_binary(&1) and &1 =~ "boom"))
      refute "original prompt" in placed_args.argv
    end

    test "the relaunch completes with the placed handle and keeps claude_spawn pristine", %{
      pid: pid,
      placer: placer
    } do
      send(placer, :go)
      _ = :sys.get_state(pid)
      snap = Worker.state(pid)
      assert snap.session_opened
      refute match?(%{remote: %{prepared: {:remote, _}}}, snap.meta.claude_spawn)
      assert Enum.any?(snap.meta.claude_spawn.argv, &(is_binary(&1) and &1 =~ "boom"))
    end
  end

  describe "claude_session_open remote re-open" do
    setup %{task: task, spawn_args: spawn_args} do
      pid = start_worker(task, %{})

      # Unlinked and monitored, with the exit caught: a stop racing the call makes the
      # call exit :normal along with the worker, which must not take the test down.
      test_pid = self()

      {caller, _ref} =
        spawn_monitor(fn ->
          result =
            try do
              GenServer.call(pid, {:__claude_session_open__, spawn_args, %{}}, :infinity)
            catch
              :exit, reason -> {:exit, reason}
            end

          send(test_pid, {:open_result, self(), result})
        end)

      assert_receive {:placing, placer, ^pid, placed_args}, 5_000
      %{pid: pid, placer: placer, placed_args: placed_args, caller: caller}
    end

    test "state/1 and the worker list answer promptly during the placement", %{pid: pid} do
      timed(fn -> Worker.state(pid) end)
      timed(fn -> Worker.list_children() end)
    end

    test "a stop during the placement is honoured and the helper ends", %{
      pid: pid,
      placer: placer
    } do
      stop_and_assert_helper_ends(pid, placer)
    end

    test "the open replies with the placed handle once placement answers", %{
      placer: placer,
      caller: caller,
      placed_args: placed_args
    } do
      assert placed_args.argv == ["claude", "--print", "original prompt"]
      send(placer, :go)
      assert_receive {:open_result, ^caller, {:ok, @handle}}, 5_000
    end
  end
end
