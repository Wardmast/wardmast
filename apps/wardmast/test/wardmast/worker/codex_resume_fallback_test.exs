defmodule Wardmast.Worker.CodexResumeFallbackTest do
  @moduledoc """
  bd-16rqa5: Codex session resume must check rollout existence before running
  `codex exec resume`, fall back to a briefing resume when missing, and treat
  `no rollout found for thread id` in the output as that same fallback rather
  than crashing and parking the ticket.
  """
  use Wardmast.DataCase, async: false

  import Ash.Query, only: [filter: 2]
  import Wardmast.LifecycleFixtures, only: [put_state!: 2]

  alias Wardmast.Tasks.{Issue, Workspace}
  alias Wardmast.Worker
  alias Wardmast.Worker.Worktree
  alias Wardmast.Workers.Run

  @tid "01a25ccc-ef24-7362-9497-9a9c8593dbed"

  defp git(args, repo), do: System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)

  setup do
    tmp = Path.join(System.tmp_dir!(), "codex-rf-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "main", repo])
    {_, 0} = git(["config", "user.email", "repo@example.com"], repo)
    {_, 0} = git(["config", "user.name", "Repo"], repo)
    {_, 0} = git(["config", "commit.gpgsign", "false"], repo)
    File.write!(Path.join(repo, "README.md"), "seed\n")
    {_, 0} = git(["add", "README.md"], repo)
    {_, 0} = git(["commit", "-q", "-m", "seed"], repo)
    remote = Path.join(tmp, "repo-remote.git")
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", "-b", "main", remote])
    {_, 0} = git(["remote", "add", "origin", remote], repo)
    {_, 0} = git(["push", "-q", "origin", "main"], repo)

    put_app_env(:wardmast, :worktree_root, Path.join(tmp, "worktrees"))
    put_app_env(:wardmast, :repo_paths, %{"codexrf/repo" => repo})

    codex_home = Path.join(tmp, "codex-home")
    File.mkdir_p!(codex_home)
    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, ws} =
      Ash.create(Workspace, %{
        name: "crf-ws-#{System.unique_integer([:positive])}",
        prefix: "crf",
        config: %{"review" => %{"required" => false}}
      })

    {:ok, task} =
      Ash.create(Issue, %{title: "codex fallback task", workspace_id: ws.id, issue_type: :feature})

    task = put_state!(task, :active)
    branch = "bd-crf/#{task.id}"
    {:ok, path} = Worktree.create(repo, branch, "main")
    File.write!(Path.join(path, "work.txt"), "committed work\n")
    {_, 0} = git(["add", "work.txt"], path)
    {_, 0} = git(["commit", "-q", "-m", "wip"], path)

    %{tmp: tmp, repo: repo, task: task, path: path, branch: branch, codex_home: codex_home}
  end

  defp start_worker(ctx, extra_meta \\ %{}) do
    meta =
      Map.merge(
        %{
          branch: ctx.branch,
          repo_path: ctx.repo,
          worktree_path: ctx.path,
          target_branch: "main",
          merge_title: "Merge #{ctx.task.id}",
          review_spawn: false,
          provider: "codex",
          routing_config: %{provider: "codex", model: "gpt-5.6-terra"},
          commit_nudge_cap: 1
        },
        extra_meta
      )

    {:ok, pid} =
      Worker.start(
        task_id: ctx.task.id,
        repo: "codexrf/repo",
        workspace_id: ctx.task.workspace_id,
        meta: meta
      )

    on_exit(fn -> Wardmast.Test.ProcessCleanup.stop(pid, :normal) end)
    :ok = Worker.advance(pid, :claude)
    pid
  end

  defp codex_command(script) do
    [
      "sh",
      "-c",
      "exec \"$@\" < /dev/null",
      "sh",
      "/bin/sh",
      "-c",
      script,
      "sh",
      "exec",
      "--json",
      "--skip-git-repo-check",
      "--",
      "original prompt"
    ]
  end

  defp launches(log), do: log |> File.read!() |> String.split("\n", trim: true)

  defp wait_finished(task_id) do
    wait_until(fn -> match?(%Run{state: :finished}, latest_run(task_id)) end)
    latest_run(task_id)
  end

  defp wait_until(fun, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      fun.() || (Process.sleep(20) && false)
    end)
    |> Enum.find(fn ok -> ok || System.monotonic_time(:millisecond) > deadline end)
    |> then(&(&1 || flunk("condition not met within timeout")))
  end

  defp latest_run(task_id) do
    Run
    |> filter(task_id == ^task_id)
    |> Ash.read!()
    |> List.last()
  end

  test "pre-flight missing rollout on session resume falls back to briefing without invoking exec resume",
       ctx do
    pid = start_worker(ctx, %{resume: true, resume_session_id: @tid})
    log = Path.join(ctx.tmp, "preflight-argv.log")

    script = """
    echo "$*" | tr '\\n' ' ' >> #{log}; echo >> #{log}
    printf '{"type":"thread.started","thread_id":"fresh-thread-1"}\\n'
    printf 'arb %s\\n' done
    """

    {:ok, _port} =
      Wardmast.Worker.ClaudeSession.start(
        owner: pid,
        provider: "codex",
        worktree_path: ctx.path,
        env: [{"CODEX_HOME", ctx.codex_home}],
        command: codex_command(script)
      )

    wait_finished(ctx.task.id)

    run = latest_run(ctx.task.id)
    assert %Run{state: :finished, outcome: :succeeded} = run
    [launch] = launches(log)
    refute launch =~ "exec resume"
    assert launch =~ "no longer available"

    assert run.resume_fallback =~ "rollout"
    assert {:ok, %Issue{attention_cause: nil}} = Ash.get(Issue, ctx.task.id)
  end

  test "auto-resume with missing rollout falls back to a fresh briefed codex exec", ctx do
    pid = start_worker(ctx)
    log = Path.join(ctx.tmp, "autoresume-argv.log")
    counter = Path.join(ctx.tmp, "count")
    File.write!(counter, "0")

    script = """
    n=$(cat #{counter})
    n=$((n + 1))
    printf '%s' "$n" > #{counter}
    echo "$*" | tr '\\n' ' ' >> #{log}; echo >> #{log}
    if [ "$n" = "1" ]; then
      printf '{"type":"thread.started","thread_id":"#{@tid}"}\\n'
      exit 0
    fi
    printf '{"type":"thread.started","thread_id":"fresh-thread-2"}\\n'
    printf 'arb %s\\n' done
    """

    {:ok, _port} =
      Wardmast.Worker.ClaudeSession.start(
        owner: pid,
        provider: "codex",
        worktree_path: ctx.path,
        env: [{"CODEX_HOME", ctx.codex_home}],
        command: codex_command(script)
      )

    run = wait_finished(ctx.task.id)

    assert %Run{state: :finished, outcome: :succeeded} = run
    [first, second] = launches(log)
    refute first =~ "exec resume"
    refute second =~ "exec resume"
    assert second =~ "no longer available"

    assert run.resume_fallback =~ "rollout"
    assert {:ok, %Issue{attention_cause: nil}} = Ash.get(Issue, ctx.task.id)
  end

  test "a 'no rollout found for thread id' exit falls back to a fresh briefing run and does not park",
       ctx do
    # Seed a rollout so pre-flight passes, then have the stub emit Codex's
    # real `no rollout found for thread id` error and exit 1 on `exec resume`.
    rollout =
      Path.join([
        ctx.codex_home,
        "sessions",
        "2026",
        "12",
        "10",
        "rollout-2026-12-10T04-38-00-#{@tid}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(rollout))
    File.write!(rollout, "{}\n")

    pid = start_worker(ctx, %{resume: true, resume_session_id: @tid})
    log = Path.join(ctx.tmp, "crash-fallback-argv.log")

    script = """
    echo "$*" | tr '\\n' ' ' >> #{log}; echo >> #{log}
    case "$*" in
      *exec\\ resume*)
        printf 'Error: thread/resume: thread/resume failed: no rollout found for thread id #{@tid} (code -32600)\\n'
        exit 1
        ;;
    esac
    printf '{"type":"thread.started","thread_id":"fresh-thread-3"}\\n'
    printf 'arb %s\\n' done
    """

    {:ok, _port} =
      Wardmast.Worker.ClaudeSession.start(
        owner: pid,
        provider: "codex",
        worktree_path: ctx.path,
        env: [{"CODEX_HOME", ctx.codex_home}],
        command: codex_command(script)
      )

    run = wait_finished(ctx.task.id)

    assert %Run{state: :finished, outcome: :succeeded} = run
    [first, second] = launches(log)
    assert first =~ "exec resume"
    refute second =~ "exec resume"
    assert second =~ "no longer available"

    assert run.resume_fallback =~ "rollout"
    assert {:ok, %Issue{attention_cause: nil}} = Ash.get(Issue, ctx.task.id)
  end
end
