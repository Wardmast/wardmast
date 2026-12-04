defmodule Wardmast.Workers.PrepushSteps do
  @moduledoc """
  Reads and writes the pre-push recipe's per-step results for a run
  (`Wardmast.Workers.PrepushStep`, bd-8wdrql).

  `record/4` is called by the worker once per gate pass with the
  `t:Wardmast.Worker.PrepushCheck.step_result/0` list; `list/1` and `to_map/1`
  feed `arb worker show` / `worker_show`.
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query
  require Logger

  alias Wardmast.Redaction
  alias Wardmast.Worker.OutputLog
  alias Wardmast.Worker.PrepushCheck
  alias Wardmast.Workers.PrepushStep

  @max_output_bytes 8_000

  @doc """
  Record `steps` (one gate pass, `attempt` counting from 1) against `run_id`.
  Best-effort: returns `:ok` whatever happens; a run with no id records nothing.
  """
  @spec record(String.t() | nil, String.t() | nil, pos_integer(), [map()]) :: :ok
  def record(nil, _task_id, _attempt, _steps), do: :ok

  def record(run_id, task_id, attempt, steps) when is_list(steps) do
    now = DateTime.utc_now()

    steps
    |> Enum.with_index()
    |> Enum.each(fn {step, position} ->
      attrs = %{
        run_id: run_id,
        task_id: task_id,
        attempt: attempt,
        position: position,
        name: step.name,
        cmd: step.cmd,
        scope: to_string(step.scope),
        status: step.status,
        exit_status: step.exit_status,
        duration_ms: step.duration_ms,
        output: step.output |> redact() |> PrepushCheck.fit(@max_output_bytes),
        # Keep recipe order stable under `occurred_at` sorting.
        occurred_at: DateTime.add(now, position, :microsecond)
      }

      save_log(run_id, attempt, position, step)
      write(attrs)
    end)
  end

  defp write(attrs) do
    case Ash.create(PrepushStep, attrs) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "PrepushSteps.record swallowed for task=#{attrs.task_id}: #{inspect(reason)}"
        )
    end
  rescue
    e ->
      Logger.warning(
        "PrepushSteps.record raised for task=#{attrs.task_id}: #{Exception.message(e)}"
      )
  end

  defp redact(text) when is_binary(text), do: Redaction.redact_patterns(text)
  defp redact(_), do: ""

  @doc """
  Where a step's full output is kept: `<output_log_root>/<run_id>.prepush/
  <attempt>-<position>-<name>.log` on the primary, beside the run's transcript
  (`Wardmast.Worker.OutputLog`). Step output comes back to the primary from the
  executor (host, sandbox or node agent), so local and remote runs both land
  here. Surfaced as `log_path` in `worker_show` / `arb worker show`.
  """
  @spec log_path(String.t(), pos_integer(), non_neg_integer(), String.t()) :: String.t()
  def log_path(run_id, attempt, position, name) do
    safe = String.replace(to_string(name), ~r/[^A-Za-z0-9_.-]/, "_")
    Path.join([OutputLog.root(), run_id <> ".prepush", "#{attempt}-#{position}-#{safe}.log"])
  end

  defp save_log(run_id, attempt, position, %{full_output: full} = step)
       when is_binary(run_id) and run_id != "" and is_binary(full) do
    path = log_path(run_id, attempt, position, step.name)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, redact(full)) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("PrepushSteps.record could not save #{path}: #{inspect(reason)}")
    end
  end

  defp save_log(_run_id, _attempt, _position, _step), do: :ok

  defp existing_log_path(%PrepushStep{run_id: run_id} = s) when is_binary(run_id) do
    path = log_path(run_id, s.attempt, s.position, s.name)
    if File.regular?(path), do: path
  end

  defp existing_log_path(_), do: nil

  @doc "A run's recorded steps, oldest attempt first and in recipe order within one."
  @spec list(String.t() | nil) :: [PrepushStep.t()]
  def list(nil), do: []

  def list(run_id) do
    PrepushStep
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(attempt: :asc, position: :asc)
    |> Ash.read!()
  rescue
    _ -> []
  end

  @doc """
  How well the gate's checks covered the runs that recorded steps since `since`, per node
  (bd-1yxerr): `%{node_id | nil => %{runs: n, unrun: m}}`, `nil` being the primary. `runs`
  counts runs with at least one recorded step; `unrun` those where at least one step could
  not be run (`:error`, the gate failed open) or was skipped for the environment
  (`skipped: infra`). A node whose backend cannot execute the recipe (the Kubernetes
  controller has no `exec`) shows `unrun == runs`, which `arb server doctor` turns into a
  line, so the fail-open is visible without reading the journal.
  """
  @spec coverage(DateTime.t()) :: %{
          optional(String.t() | nil) => %{runs: non_neg_integer(), unrun: non_neg_integer()}
        }
  def coverage(%DateTime{} = since) do
    rows =
      Wardmast.Repo.all(
        from(s in "worker_prepush_steps",
          join: r in "worker_runs",
          on: r.id == s.run_id,
          where: s.occurred_at >= type(^since, :utc_datetime_usec),
          select: {r.node_id, s.run_id, s.status, fragment("substr(?, 1, 14)", s.output)}
        )
      )

    rows
    |> Enum.group_by(fn {node, _run, _status, _head} -> node end)
    |> Map.new(fn {node, steps} ->
      by_run = Enum.group_by(steps, fn {_node, run, _status, _head} -> run end)
      unrun = Enum.count(by_run, fn {_run, rows} -> Enum.any?(rows, &unrun_step?/1) end)
      {node, %{runs: map_size(by_run), unrun: unrun}}
    end)
  rescue
    _ -> %{}
  end

  defp unrun_step?({_node, _run, "error", _head}), do: true
  defp unrun_step?({_node, _run, "skipped", "skipped: infra"}), do: true
  defp unrun_step?(_), do: false

  @doc "A step row as the JSON-ready map `arb worker show` / `worker_show` render."
  @spec to_map(PrepushStep.t()) :: map()
  def to_map(%PrepushStep{} = s) do
    %{
      attempt: s.attempt,
      name: Wardmast.Text.scrub(s.name),
      cmd: Wardmast.Text.scrub(s.cmd),
      scope: s.scope,
      status: to_string(s.status),
      exit_status: s.exit_status,
      duration_ms: s.duration_ms,
      output: Wardmast.Text.scrub(s.output),
      log_path: existing_log_path(s)
    }
  end
end
