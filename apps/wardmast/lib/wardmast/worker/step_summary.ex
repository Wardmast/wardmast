defmodule Wardmast.Worker.StepSummary do
  @moduledoc """
  The one place a tool call's input/output is turned into the bounded,
  redacted strings that land on `Wardmast.Workers.RunStep`.

  Extracted from `Wardmast.Worker.ClaudeSession` in bd-apwfmy Phase 2, when a
  second producer of step rows appeared (`Wardmast.Workers.StepBackfill`,
  reconstructing calls from the on-disk session JSONL). The parent issue is
  explicit about why that extraction is not optional:

  > All step capture must hang off the existing single `ClaudeSession` emit
  > path. Adding a second path is how a secret escapes redaction on one
  > surface but not another.

  So the backfill does not get its own summarizer. Both callers funnel
  through these three functions, each of which applies `Wardmast.Redaction`
  before bounding — never after, and never optionally.

  ## Redaction is best-effort by construction

  `Wardmast.Redaction` is a plain string replace over *known* secret-marked
  values. It cannot find a secret nobody told it about, and the backfill's
  position is worse than the live path's: it redacts against the values the
  workspace holds *today*, not the ones the run actually had. That is why
  backfilled rows are tagged `source: "backfill"` — the provenance of a
  summary is part of how much you should trust it.
  """

  require Logger

  @input_summary_max 200
  @output_summary_max 2000

  @doc """
  Bounded, redacted one-line summary of a `tool_use` block's input.

  Picks the field a human would recognise the call by (`command`,
  `file_path`, `path`, `pattern`, `description`, `skill`) and only falls back
  to raw JSON when none is present.
  """
  @spec input_summary(map() | nil, [String.t()]) :: String.t()
  def input_summary(input, redact_values \\ []) do
    input
    |> summarize_tool_input()
    |> redact(redact_values)
  end

  @doc """
  Bounded, redacted summary of a `tool_result` block's already-extracted text.
  """
  @spec output_summary(String.t() | nil, [String.t()]) :: String.t()
  def output_summary(text, redact_values \\ [])

  def output_summary(nil, _redact_values), do: ""

  def output_summary(text, redact_values) when is_binary(text) do
    text
    |> redact(redact_values)
    |> truncate(@output_summary_max)
  end

  # bd-9isnkx: a third-party agent CLI's tool-step output shape is not a
  # contract — agy sends a plain string for a normal `run_command`, but on
  # exit, if it fails to cancel an orphaned background task, it emits
  # `%{"message" => "cannot kill task ..."}` instead. A missing clause here
  # used to raise `FunctionClauseError` from inside `on_port_data/4`,
  # mid-stream, killing the worker GenServer and losing an in-flight review
  # round with it. Any other shape (list, number, atom, unrecognised map)
  # degrades the same way rather than crashing the run. The `Logger.warning`
  # is what makes a new shape discoverable instead of silently swallowed —
  # grep worker logs for this message to find shapes worth a proper clause.
  def output_summary(term, redact_values) do
    summary =
      term
      |> stringify_unrecognized_output()
      |> redact(redact_values)
      |> truncate(@output_summary_max)

    Logger.warning(
      "Wardmast.Worker.StepSummary.output_summary/2: unrecognized step output shape, " <>
        "degrading instead of crashing: #{summary}"
    )

    summary
  end

  defp stringify_unrecognized_output(%{"message" => message}) when is_binary(message),
    do: message

  defp stringify_unrecognized_output(term), do: inspect(term, limit: 50)

  @doc """
  sha256 (hex) of the redacted, JSON-encoded tool input — a cheap "same call
  again" comparison for retry/thrash detection without re-parsing JSON.

  Never raises: an input that somehow fails to encode (it was decoded from
  valid JSON moments earlier, so this is a backstop rather than an expected
  path) yields `nil` rather than losing the row.
  """
  @spec input_digest(map() | nil, [String.t()]) :: String.t() | nil
  def input_digest(input, redact_values \\ [])
  def input_digest(nil, _redact_values), do: nil

  def input_digest(input, redact_values) do
    input
    |> Jason.encode!()
    |> redact(redact_values)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  rescue
    _ -> nil
  end

  @doc """
  The unredacted summary field of a tool input. Public because
  `ClaudeSession` renders the same string into its `⏵ Tool(...)` transcript
  line, where the surrounding code applies redaction to the whole line.
  """
  @spec summarize_tool_input(map() | nil | term()) :: String.t()
  def summarize_tool_input(input) when is_map(input) do
    cond do
      is_binary(input["command"]) -> truncate(input["command"], @input_summary_max)
      is_binary(input["file_path"]) -> input["file_path"]
      is_binary(input["path"]) -> input["path"]
      is_binary(input["pattern"]) -> truncate(input["pattern"], @input_summary_max)
      is_binary(input["description"]) -> truncate(input["description"], @input_summary_max)
      # Skill tool: render the skill name directly rather than falling through
      # to Jason.encode!/1, whose key-sort order can push "skill" past a
      # length-based truncation cutoff when "args" is long. Also gives a more
      # readable transcript line (`⏵ Skill(tdd)` vs raw JSON).
      is_binary(input["skill"]) -> input["skill"]
      true -> truncate(Jason.encode!(input), @input_summary_max)
    end
  end

  def summarize_tool_input(_input), do: ""

  @attr_max 2048

  @doc """
  Clamp the `input_summary` / `output_summary` of a `RunStep` attrs map to
  what the attribute accepts (`max_length: 2048` codepoints), ending in a
  visible `…` marker when cut. `truncate/2` counts graphemes, so combining
  marks or an unbounded `file_path` could still overflow and make
  `RunStep.create` reject (and the step vanish). Every `RunStep` writer calls
  this before `Ash.create`; under-length values are returned unchanged.
  """
  @spec fit_attrs(map()) :: map()
  def fit_attrs(attrs) when is_map(attrs) do
    Enum.reduce([:input_summary, :output_summary], attrs, fn key, acc ->
      case acc do
        %{^key => value} when is_binary(value) -> %{acc | key => fit(value)}
        _ -> acc
      end
    end)
  end

  defp fit(value) do
    if length(String.codepoints(value)) > @attr_max do
      kept = value |> String.codepoints() |> Enum.take(@attr_max - 1) |> Enum.join()
      kept <> "…"
    else
      value
    end
  end

  @doc "Truncate with an ellipsis marker, by graphemes."
  @spec truncate(String.t(), pos_integer()) :: String.t()
  def truncate(str, max) when is_binary(str) do
    if String.length(str) > max, do: String.slice(str, 0, max) <> "…", else: str
  end

  defp redact(text, [_ | _] = values) when is_binary(text),
    do: Wardmast.Redaction.redact(text, values)

  defp redact(text, _values), do: text
end
