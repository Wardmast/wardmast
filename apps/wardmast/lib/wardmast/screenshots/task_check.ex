defmodule Wardmast.Screenshots.TaskCheck do
  @moduledoc """
  `ward screenshots check` / MCP `screenshots_plan_check` / `POST /api/issues/:id/screenshots/check`:
  the same plan check the `arb done` commit gate runs (`Wardmast.Screenshots.PlanCheck`), asked
  early by a worker about its own task, so a missing or invalid plan is fixed before `arb done`.

  It never touches git config or the checked copy; only the commit gate does that. The one thing
  it records is a plan the worker passes in (`plan:`): a worker placed in a pod or on a cluster
  node writes `.arbiter/screenshots.json` in a worktree the host cannot read (the file is
  gitignored, so no checkpoint carries it), and hands the body over here instead. A valid body is
  recorded (`PlanCheck.submit/3`) and the commit gate reads it back when the host worktree has no
  plan file of its own (#1693).
  """

  alias Wardmast.Screenshots.Config
  alias Wardmast.Screenshots.PlanCheck
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Worker

  @type error :: {:conflict | :not_found | :invalid, String.t()}

  # A real plan is a few hundred bytes; the cap keeps a runaway argument off the disk.
  @max_plan_bytes 65_536

  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(task_id, opts \\ []) when is_binary(task_id) do
    plan = Keyword.get(opts, :plan)

    with :ok <- validate_plan_arg(plan),
         {:ok, issue} <- fetch(Issue, task_id, "task #{task_id} not found"),
         {:ok, runner} <- runner(task_id) do
      workspace = load_workspace(issue.workspace_id)
      respond(Config.resolve(workspace, issue.repo), runner, task_id, plan)
    end
  end

  defp validate_plan_arg(nil), do: :ok

  defp validate_plan_arg(plan) when is_binary(plan) and byte_size(plan) <= @max_plan_bytes,
    do: :ok

  defp validate_plan_arg(plan) when is_binary(plan),
    do: {:error, {:invalid, "plan is larger than #{@max_plan_bytes} bytes"}}

  defp validate_plan_arg(_plan),
    do: {:error, {:invalid, "plan must be the text of .arbiter/screenshots.json"}}

  defp respond(:none, _runner, _task_id, _plan),
    do:
      {:ok,
       %{status: "not_configured", ok: true, messages: ["this repo has no screenshots config"]}}

  defp respond({:error, errors}, _runner, _task_id, _plan),
    do:
      {:error,
       {:invalid, "the screenshots config does not validate: " <> Enum.join(errors, "; ")}}

  defp respond({:ok, config}, %{worktree: worktree, target: target}, task_id, plan) do
    root = PlanCheck.store_root()
    submitted = plan || recorded(root, task_id)

    case PlanCheck.check(config, worktree, target, submitted: submitted) do
      :not_applicable ->
        {:ok,
         %{
           status: "not_applicable",
           ok: true,
           messages: ["the diff does not touch ui_paths: no plan needed"]
         }}

      {:ok, %{sha: nil}} ->
        {:ok,
         %{
           status: "no_plan",
           ok: true,
           messages: ["no plan (plan_required is false): default_routes will be shot"]
         }}

      {:ok, %{skip: skip, sha: sha} = checked} when is_binary(skip) ->
        record(root, task_id, plan, checked)
        {:ok, %{status: "skip", ok: true, sha: sha, messages: ["valid skip: #{skip}"]}}

      {:ok, %{sha: sha} = checked} ->
        record(root, task_id, plan, checked)
        {:ok, %{status: "ok", ok: true, sha: sha, messages: ["plan is valid"]}}

      {:error, messages} ->
        {:ok, %{status: "invalid", ok: false, messages: messages}}
    end
  end

  defp recorded(root, task_id) do
    case PlanCheck.submitted(root, task_id) do
      {:ok, body} -> body
      :error -> nil
    end
  end

  # Keep a passing submitted plan (not one the host worktree's own file shadowed) for the gate.
  defp record(root, task_id, plan, %{body: body}) when is_binary(plan) and body == plan,
    do: PlanCheck.submit(root, task_id, plan)

  defp record(_root, _task_id, _plan, _checked), do: :ok

  defp fetch(resource, id, message) do
    case Ash.get(resource, id) do
      {:ok, record} when not is_nil(record) -> {:ok, record}
      _ -> {:error, {:not_found, message}}
    end
  end

  defp load_workspace(nil), do: nil

  defp load_workspace(id) do
    case Ash.get(Workspace, id) do
      {:ok, ws} -> ws
      _ -> nil
    end
  end

  defp runner(task_id) do
    case Worker.test_runner(task_id) do
      {:ok, runner} ->
        {:ok, runner}

      {:error, :no_worker} ->
        {:error, {:conflict, "no live worker for task #{task_id}: there is no worktree to check"}}

      {:error, :no_worktree} ->
        {:error, {:conflict, "task #{task_id}'s run has no worktree to check"}}
    end
  end
end
