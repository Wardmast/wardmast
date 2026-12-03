defmodule Mix.Tasks.Wardmast.MigrateEpics do
  @shortdoc "Migrate legacy \"Epic:\" stories to native Shortcut Epics (dry-run by default)"
  @moduledoc """
  Converts local `:epic` tickets backed by a plain Shortcut *story* (e.g.
  `sc-1409` ⇄ `emr-8dkbas`) into native Shortcut Epics: creates the epic, moves
  the child stories under it with `PUT /stories/bulk`, re-points the local
  `tracker_ref` / `tracker_context_ref` / `tracker_snapshot`, comments on and
  archives the old story (never deleting it), and writes a rollback manifest.
  See `Wardmast.Trackers.EpicMigration` and
  `docs/design/native-tracker-epics.md` §3.

  ## Usage

      mix wardmast.migrate_epics                         # dry run (read-only)
      mix wardmast.migrate_epics --workspace emricare --ref 1409
      mix wardmast.migrate_epics --apply                 # writes migration-manifest-<ts>.json
      mix wardmast.migrate_epics --apply --old-story close --manifest out.json
      mix wardmast.migrate_epics --rollback migration-manifest-<ts>.json

  ## Options

    * `--dry-run` — the default; accepted for explicitness. Strictly read-only.
    * `--apply` — perform the migration.
    * `--workspace NAME|ID` / `--ref REF` — narrow the candidates.
    * `--old-story archive|close` — what to do with the old story (default
      `archive`; `close` leaves it closed but unarchived).
    * `--manifest PATH` — where `--apply` writes the rollback manifest.
    * `--plan-out PATH` — also write the dry-run plan JSON to a file.
    * `--rollback PATH` — undo a manifest immediately (add `--dry-run` to
      preview).
    * `--json` — print the full JSON document instead of the summary.

  Idempotent: a migrated epic's ref is `epic-<id>`, so it is no longer a
  candidate, and `--rollback` skips entries already rolled back.

  Release installs: `Wardmast.Release.migrate_epics/1`.
  """

  use Mix.Task

  @switches [
    dry_run: :boolean,
    apply: :boolean,
    workspace: :string,
    ref: :string,
    old_story: :string,
    manifest: :string,
    plan_out: :string,
    rollback: :string,
    json: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    # Config only: `Wardmast.Release.migrate_epics/1` starts Ash + the Repo
    # itself, never the full application next to a live server.
    Mix.Task.run("app.config")
    execute(argv)
  end

  @doc "Parse `argv` and hand off to `Wardmast.Release.migrate_epics/1`."
  @spec execute([String.t()]) :: :ok
  def execute(argv) do
    {opts, _rest, invalid} = OptionParser.parse(argv, strict: @switches)

    unless invalid == [] do
      Mix.raise("unrecognised option(s): #{Enum.map_join(invalid, ", ", &elem(&1, 0))}")
    end

    if opts[:apply] && opts[:rollback], do: Mix.raise("--apply and --rollback are exclusive")

    if opts[:apply] && opts[:dry_run],
      do: Mix.raise("--apply and --dry-run are exclusive")

    release_opts =
      [
        apply?: Keyword.get(opts, :apply, false),
        dry_run?: Keyword.get(opts, :dry_run, false),
        json?: Keyword.get(opts, :json, false),
        manifest_path: opts[:manifest]
      ] ++ Keyword.take(opts, [:workspace, :ref, :plan_out, :rollback]) ++ old_story(opts)

    case Wardmast.Release.migrate_epics(release_opts) do
      {:ok, _} -> :ok
      {:error, _} -> Mix.raise("epic migration did not complete cleanly")
    end
  end

  defp old_story(opts) do
    case opts[:old_story] do
      nil -> []
      "archive" -> [old_story: :archive]
      "close" -> [old_story: :close]
      other -> Mix.raise("--old-story must be archive or close, got #{inspect(other)}")
    end
  end
end
