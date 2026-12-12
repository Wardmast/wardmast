defmodule Arbiter.Repo.Migrations.AddResumeFallbackToWorkerRuns do
  @moduledoc """
  bd-16rqa5: record why a session-mode resume fell back to a briefing / fresh
  session (e.g. missing Codex rollout in the run's CODEX_HOME or missing
  Claude session history); nil when no fallback occurred.
  """

  use Ecto.Migration

  def change do
    alter table(:worker_runs) do
      add :resume_fallback, :text
    end
  end
end
