defmodule Wardmast.Worker.ResumePlacementNonblockingTest do
  @moduledoc """
  A resume re-places a node-run worker (`ClaudeSession.open_scoped_port/2` →
  `place_remote/4`). That used to run inside the Worker's own
  `:__resume_continuation__` callback, so for the whole placement (tens of seconds on a
  cluster node) every `GenServer.call` into the worker — `state/1`, the worker list, the
  dashboard, MCP — queued behind it and a stop request waited too. The placement now runs
  in a monitored helper process; the worker only continues the resume when it reports back.
  """
  use Wardmast.DataCase, async: false

  import Wardmast.LifecycleFixtures, only: [put_state!: 2]

  alias Wardmast.Tasks.{Issue, Workspace}
  alias Wardmast.Worker

  @handle {:remote, {"node-a", "run-resume", :ref}}

  setup do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rp-#{System.unique_integer([:positive])}",
        prefix: "rp"
      })

    {:ok, task} = Ash.create(Issue, %{title: "resume", workspace_id: ws.id, issue_type: :feature})
    task = put_state!(task, :active)
    test = self()

    # The placement blocks until the test lets it go.
    put_app_env(:wardmast, :resume_placement_fun, fn _remote, port_args, owner ->
      send(test, {:placing, self(), owner, port_args})

      receive do
        :go -> {:ok, %{port_args | remote: Map.put(port_args.remote, :prepared, @handle)}}
      end
    end)

    spawn_args = %{
      exec: "/bin/true",
      argv: ["claude", "--print", "go"],
      cd: System.tmp_dir!(),
      env: [],
      remote: %{node: "node-a", run_id: "run-resume", request: %{task_id: task.id}}
    }

    {:ok, pid} =
      Worker.start(
        task_id: task.id,
        repo: "rp/repo",
        workspace_id: task.workspace_id,
        meta: %{claude_spawn: spawn_args}
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid, :normal) end)
    :ok = Worker.advance(pid, :claude)

    session = %{exit_status: 0, output_lines: []}
    send(pid, {:__resume_continuation__, "sid-1", "fp-1", session})
    assert_receive {:placing, placer, ^pid, placed_args}, 5_000

    %{pid: pid, placer: placer, task: task, placed_args: placed_args}
  end

  defp timed(fun) do
    {us, result} = :timer.tc(fun)
    assert us < 500_000, "call took #{div(us, 1000)}ms while the placement was pending"
    result
  end

  test "state/1 and the worker list answer promptly during the placement", %{
    pid: pid,
    task: task
  } do
    snap = timed(fn -> Worker.state(pid) end)

    # the worker holds :working (it advanced to :claude); no agent is up until the placement answers
    assert snap.state == :working
    refute snap.session_opened
    refute snap.agent_live

    listed = timed(fn -> Worker.list_children() end)
    assert Enum.any?(listed, &(&1.task_id == task.id and not Map.has_key?(&1.meta, :stale_probe)))
  end

  test "a stop request during the placement is honoured at once", %{pid: pid, placer: placer} do
    ref = Process.monitor(pid)
    timed(fn -> GenServer.stop(pid, :normal, 5_000) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    # the helper does not outlive the worker
    pref = Process.monitor(placer)
    assert_receive {:DOWN, ^pref, :process, ^placer, _}, 5_000
  end

  test "the resume completes with the placed handle once the placement answers", %{
    pid: pid,
    placer: placer
  } do
    send(placer, :go)
    _ = :sys.get_state(pid)
    snap = Worker.state(pid)
    assert snap.session_opened
    # a re-open must place afresh: the consumed handle is not stashed
    refute match?(%{remote: %{prepared: {:remote, _}}}, snap.meta.claude_spawn)
  end

  test "the node run is placed with the resume argv, not the original spawn args", %{
    placed_args: placed_args
  } do
    assert "--resume" in placed_args.argv
    assert "sid-1" in placed_args.argv
  end
end
