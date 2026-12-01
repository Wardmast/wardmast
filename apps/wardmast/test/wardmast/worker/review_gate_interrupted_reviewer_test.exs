defmodule Wardmast.Worker.ReviewGateInterruptedReviewerTest do
  @moduledoc """
  bd-4oj1mt — a reviewer pass whose pod was preempted (or evicted) is re-placed
  and re-run by the ReviewGate. It is an interruption, not a crash: it does not
  consume the round's verdict-retry budget and does not park the ticket. The
  re-runs are bounded, and the park that ends them names the interruption.
  A reviewer that really crashes keeps today's handling.

  Real git, a real author `Worker`, the real gate and a shell reviewer fixture;
  the interruption is the `{:worker_interrupted, id, info}` message
  `ClaudeSession.handle_exit/2` broadcasts (pinned in `NodeLostTest`).
  """

  use Wardmast.DataCase, async: false

  import Wardmast.LifecycleFixtures, only: [put_state!: 2]

  require Ash.Query

  alias Wardmast.CircuitBreaker
  alias Wardmast.ReviewGate.Round
  alias Wardmast.Tasks.{Issue, Workspace}
  alias Wardmast.Worker
  alias Wardmast.Worker.ReviewGate

  @probe Path.expand("../../fixtures/review_checkout_probe.sh", __DIR__)

  setup do
    CircuitBreaker.reset_all()
    on_exit(&CircuitBreaker.reset_all/0)

    tmp =
      Path.join(
        System.tmp_dir!(),
        "rg-rp-#{System.unique_integer([:positive])}-#{:erlang.phash2(self())}"
      )

    File.mkdir_p!(tmp)
    repo = init_repo(tmp)

    put_app_env(:wardmast, :worktree_root, Path.join(tmp, "worktrees"))
    put_app_env(:wardmast, :repo_paths, %{"trib/repo" => repo})

    on_exit(fn -> File.rm_rf!(tmp) end)

    %{repo: repo, tmp: tmp, log: Path.join(tmp, "probe.log")}
  end

  defp workspace! do
    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "rg-int-#{System.unique_integer([:positive])}",
        prefix: "ri",
        config: %{
          "review" => %{"required" => true, "require_ci_green" => false},
          "review_gate" => %{"max_fix_rounds" => 0}
        }
      })

    ws
  end

  defp preempted(id) do
    {:worker_interrupted, id,
     %{kind: :preempted, detail: "preempted by pod ci/runner-1 on node mesaana"}}
  end

  defp interrupt(gate_id, msg),
    do: Phoenix.PubSub.broadcast(Wardmast.PubSub, "worker:" <> gate_id, msg)

  defp escalations(rig, ctx) do
    "admiral"
    |> Wardmast.Messages.Message.inbox(workspace_id: ctx.ws.id)
    |> Enum.filter(&(&1.directive_ref == rig.task.id))
  end

  describe "a reviewer interrupted by pod preemption" do
    test "is re-run: no verdict-retry consumed, no cause recorded, not parked", ctx do
      ctx = Map.put(ctx, :ws, workspace!())
      rig = rig(ctx, "feature/ri-1")
      gate = start_gate(rig, ctx, command: [@probe, ctx.log, "HANG"])

      wait_until(fn -> passes(ctx) == 1 end)
      %{current_id: first_id, retries_left: retries} = :sys.get_state(gate)

      interrupt(first_id, preempted(first_id))
      wait_until(fn -> passes(ctx) == 2 end)

      state = :sys.get_state(gate)
      assert state.current_id != first_id
      assert state.retries_left == retries
      assert state.no_verdict_causes == []
      assert state.phase == :reviewing
      assert Ash.get!(Issue, rig.task.id).attention_cause != :reviewer_failed
      assert review_rounds(rig) == []
      stop_gate(gate)
    end

    test "then answers: the re-run's verdict is the round's, nothing parked", ctx do
      ctx = Map.put(ctx, :ws, workspace!())
      rig = rig(ctx, "feature/ri-2")
      gate = start_gate(rig, ctx, command: [@probe, ctx.log, "HANG"])

      wait_until(fn -> passes(ctx) == 1 end)
      %{current_id: first_id} = :sys.get_state(gate)

      :sys.replace_state(gate, &%{&1 | command: [@probe, ctx.log]})
      interrupt(first_id, preempted(first_id))

      assert_gate_reports(gate)
      assert passes(ctx) == 2
      assert [%{verdict: :approve, round: 1}] = review_rounds(rig)
      assert Ash.get!(Issue, rig.task.id).attention_cause != :reviewer_failed
    end

    test "a message for a pass the gate has moved past is ignored", ctx do
      ctx = Map.put(ctx, :ws, workspace!())
      rig = rig(ctx, "feature/ri-3")
      gate = start_gate(rig, ctx, command: [@probe, ctx.log, "HANG"])

      wait_until(fn -> passes(ctx) == 1 end)
      send(gate, preempted("some-other-pass"))
      _ = :sys.get_state(gate)

      assert passes(ctx) == 1
      stop_gate(gate)
    end

    test "repeated preemptions are bounded, then park naming preemption (not a crash)", ctx do
      ctx = Map.put(ctx, :ws, workspace!())
      rig = rig(ctx, "feature/ri-4")
      gate = start_gate(rig, ctx, command: [@probe, ctx.log, "HANG"], interrupt_retries: 2)

      wait_until(fn -> passes(ctx) == 1 end)

      for n <- 1..2 do
        %{current_id: id} = :sys.get_state(gate)
        interrupt(id, preempted(id))
        wait_until(fn -> passes(ctx) == n + 1 end)
      end

      %{current_id: last_id} = :sys.get_state(gate)
      ref = Process.monitor(gate)
      interrupt(last_id, preempted(last_id))
      assert_receive {:DOWN, ^ref, :process, ^gate, _}, Wardmast.Test.Timing.scale(10_000)

      assert passes(ctx) == 3
      assert Ash.get!(Issue, rig.task.id).attention_cause == :reviewer_failed
      assert [escalation] = escalations(rig, ctx)
      assert escalation.body =~ "preempt"
      assert escalation.body =~ "mesaana"
      refute escalation.body =~ "crashed"
      refute escalation.body =~ "exit 255"
    end
  end

  describe "a reviewer that really crashes" do
    test "is not re-run as an interruption: it ends as no-verdict, as before", ctx do
      ctx = Map.put(ctx, :ws, workspace!())
      rig = rig(ctx, "feature/ri-5")

      gate =
        start_gate(rig, ctx,
          command: ["sh", "-c", "echo crash >> \"$0\"; echo boom; exit 3", ctx.log],
          verdict_retries: 0
        )

      assert_gate_reports(gate)
      assert passes(ctx) == 1
      assert [escalation] = escalations(rig, ctx)
      refute escalation.body =~ "preempt"
    end
  end

  # ---- helpers -----------------------------------------------------------------

  defp assert_gate_reports(gate) do
    ref = Process.monitor(gate)
    assert_receive {:DOWN, ^ref, :process, ^gate, reason}, Wardmast.Test.Timing.scale(30_000)
    assert reason in [:normal, :noproc]
  end

  defp stop_gate(gate) do
    ref = Process.monitor(gate)
    GenServer.stop(gate, :normal)
    assert_receive {:DOWN, ^ref, :process, ^gate, _}, Wardmast.Test.Timing.scale(5_000)
  end

  defp review_rounds(rig) do
    Round
    |> Ash.Query.filter(task_id == ^rig.task.id and role == :review)
    |> Ash.read!()
    |> Enum.sort_by(& &1.round)
  end

  # One line per reviewer pass: `cwd=<checkout> head=<sha> dirty=<yes|no>`.
  defp probe_lines(ctx) do
    case File.read(ctx.log) do
      {:ok, body} -> String.split(body, "\n", trim: true)
      _ -> []
    end
  end

  defp passes(ctx), do: length(probe_lines(ctx))

  defp git(args, repo), do: System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
  defp git!(args, repo), do: {_, 0} = git(args, repo)

  defp init_repo(dir) do
    repo = Path.join(dir, "repo")
    bare = Path.join(dir, "origin.git")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    git!(["config", "user.email", "repo@example.com"], repo)
    git!(["config", "user.name", "Repo"], repo)
    git!(["config", "commit.gpgsign", "false"], repo)
    File.write!(Path.join(repo, "README.md"), "seed\n")
    git!(["add", "README.md"], repo)
    git!(["commit", "-q", "-m", "seed"], repo)
    {_, 0} = System.cmd("git", ["clone", "--bare", "-q", repo, bare])
    git!(["remote", "add", "origin", bare], repo)
    git!(["fetch", "-q", "origin"], repo)
    repo
  end

  defp sha(repo, ref) do
    case git(["rev-parse", ref], repo) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  # A feature branch with one commit, in its own worktree, already pushed.
  defp rig(ctx, branch) do
    {:ok, task} =
      Ash.create(Issue, %{title: "placement task", workspace_id: ctx.ws.id, issue_type: :feature})

    task = put_state!(task, :active)

    git!(["checkout", "-q", "-b", branch], ctx.repo)
    File.write!(Path.join(ctx.repo, "feature.txt"), "worker work\n")
    git!(["add", "feature.txt"], ctx.repo)
    git!(["commit", "-q", "-m", "feature work"], ctx.repo)
    git!(["checkout", "-q", "main"], ctx.repo)

    wt = Path.join(ctx.tmp, "wt-#{System.unique_integer([:positive])}")
    {_, 0} = System.cmd("git", ["worktree", "add", "-q", wt, branch], cd: ctx.repo)
    git!(["config", "user.email", "wt@example.com"], wt)
    git!(["config", "user.name", "WT"], wt)
    git!(["config", "commit.gpgsign", "false"], wt)
    git!(["push", "-q", "-u", "origin", branch], wt)

    on_exit(fn ->
      _ = System.cmd("git", ["-C", ctx.repo, "worktree", "remove", "--force", wt])
      File.rm_rf!(wt)
    end)

    %{
      task: task,
      branch: branch,
      wt: wt,
      head: sha(wt, "HEAD"),
      author: start_author(task, ctx, branch, wt)
    }
  end

  defp start_author(task, ctx, branch, wt) do
    {:ok, author} =
      Worker.start(
        task_id: task.id,
        repo: "trib/repo",
        workspace_id: ctx.ws.id,
        meta: %{
          branch: branch,
          repo_path: ctx.repo,
          worktree_path: wt,
          target_branch: "main",
          merge_title: "Merge #{task.id}",
          review_required: true,
          review_spawn: false
        }
      )

    on_exit(fn -> if Process.alive?(author), do: GenServer.stop(author, :normal) end)
    :ok = Worker.advance(author, :claude)
    send(author, {:__claude_session_done__, "arb done"})

    wait_until(fn ->
      match?(%{state: :waiting, waiting_on: :review_gate}, Worker.state(author))
    end)

    author
  end

  defp start_gate(rig, ctx, opts) do
    {:ok, gate} =
      ReviewGate.start(
        Keyword.merge(
          [
            author: rig.author,
            task_id: rig.task.id,
            workspace_id: ctx.ws.id,
            repo: "trib/repo",
            worktree_path: rig.wt,
            branch: rig.branch,
            target_branch: "main",
            timeout_ms: 15_000,
            rounds: 1
          ],
          opts
        )
      )

    gate
  end

  defp wait_until(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + Wardmast.Test.Timing.scale(timeout)
    do_wait(fun, deadline)
  end

  defp do_wait(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(20)
        do_wait(fun, deadline)
    end
  end
end
