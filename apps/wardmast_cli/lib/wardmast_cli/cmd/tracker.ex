defmodule WardmastCli.Cmd.Tracker do
  @moduledoc """
  `arb tracker <verb>` — operations on the workspace's external tracker.

      arb tracker migrate-epics                       dry run (read-only plan)
      arb tracker migrate-epics --apply               migrate, write the rollback manifest
      arb tracker migrate-epics --rollback <manifest> undo an applied migration

  `migrate-epics` converts legacy `"Epic:"` stories (local `:epic` tickets whose
  `tracker_ref` is a plain Shortcut story id such as `1409`) into native
  Shortcut Epics: it creates the epic, moves the child stories under it with
  `PUT /stories/bulk`, re-points the local `tracker_ref` / `tracker_context_ref`
  / `tracker_snapshot`, and comments on + archives the old story (never
  deleting it). It is **read-only unless `--apply` (or `--rollback`) is given**.

  Flags:

      --dry-run             the default; accepted for explicitness
      --apply               perform the migration; writes the rollback manifest
      --workspace <n>       the workspace to scan (also `-w`); default: the selected workspace
      --ref <ref>           limit to one legacy story ref (`1409` / `sc-1409`)
      --old-story <p>       archive (default) | close — what to do with the old story
      --manifest <path>     where --apply writes the manifest
                            (default: migration-manifest-<timestamp>.json)
      --plan-out <path>     also write the dry-run plan JSON to a file
      --rollback <path>     undo the manifest at <path>, then rewrite it with each
                            entry's status; add --dry-run to preview
      --json                print the full JSON document

  Wraps `POST /api/tracker/migrate_epics`. Re-running `--apply` is idempotent
  (a migrated epic's ref is `epic-<id>`, so it is no longer a candidate) and so
  is `--rollback` (entries already rolled back are skipped).
  """

  alias WardmastCli.{ArgParser, Client, Output, Workspace}

  @switches [
    json: :boolean,
    dry_run: :boolean,
    apply: :boolean,
    ref: :string,
    old_story: :string,
    manifest: :string,
    plan_out: :string,
    rollback: :string
  ]

  def run(argv) do
    case argv do
      ["migrate-epics" | rest] ->
        migrate_epics(rest)

      ["--help" | _] ->
        IO.puts(@moduledoc)

      ["-h" | _] ->
        IO.puts(@moduledoc)

      [] ->
        Output.die("tracker requires a subcommand", "verbs: migrate-epics")

      [unknown | _] ->
        Output.die("unknown tracker subcommand: #{unknown}", "verbs: migrate-epics")
    end
  end

  defp migrate_epics(argv) do
    if Output.help?(argv) do
      IO.puts(@moduledoc)
    else
      {opts, rest, mode} =
        ArgParser.parse(argv, command: "ward tracker migrate-epics", switches: @switches)

      validate!(opts, rest)

      cond do
        opts[:rollback] -> rollback(opts, mode)
        opts[:apply] -> apply_run(opts, mode)
        true -> plan(opts, mode)
      end
    end
  end

  defp validate!(opts, rest) do
    rest == [] or Output.die("tracker migrate-epics takes no positional arguments")
    opts[:apply] && opts[:rollback] && Output.die("--apply and --rollback are exclusive")
    opts[:apply] && opts[:dry_run] && Output.die("--apply and --dry-run are exclusive")
    :ok
  end

  defp plan(opts, mode) do
    {:ok, doc} = post(body("plan", opts))
    if opts[:plan_out], do: write!(opts[:plan_out], doc)
    emit(doc, mode)

    if mode == :text,
      do: IO.puts("\nDry run — nothing was written. Re-run with --apply to migrate.")
  end

  defp apply_run(opts, mode) do
    path = opts[:manifest] || "migration-manifest-#{stamp()}.json"
    {status, doc} = post_any(body("apply", opts))
    write!(path, doc)
    emit(doc, mode)
    IO.puts(:stderr, "ward: rollback manifest written to #{path}")
    if status == :partial, do: partial_exit()
  end

  defp rollback(opts, mode) do
    path = opts[:rollback]

    manifest =
      with {:ok, raw} <- File.read(path),
           {:ok, %{} = m} <- Jason.decode(raw) do
        m
      else
        _ -> Output.die("cannot read manifest #{path}")
      end

    dry? = opts[:dry_run] == true

    {status, doc} =
      post_any(Map.merge(body("rollback", opts), %{"manifest" => manifest, "dry_run" => dry?}))

    unless dry?, do: write!(path, doc)
    emit(doc, mode)
    if status == :partial, do: partial_exit()
  end

  defp body(mode, opts) do
    %{
      "mode" => mode,
      "workspace" => Workspace.selected_id(),
      "ref" => opts[:ref],
      "old_story" => opts[:old_story]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # One request runs the whole migration synchronously (a dozen-plus sequential
  # Shortcut calls per candidate), so it must outlive the client's 10s default —
  # a timeout after the server already migrated would discard the manifest.
  @request_timeout_ms :timer.minutes(10)

  defp post(body) do
    case Client.post("/api/tracker/migrate_epics", body, receive_timeout: @request_timeout_ms) do
      {:ok, doc} -> {:ok, doc}
      {:error, err} -> Output.die(err)
    end
  end

  # A 207 (some entry failed) still carries the manifest; surface it as `:partial`.
  defp post_any(body) do
    case Client.post("/api/tracker/migrate_epics", body, receive_timeout: @request_timeout_ms) do
      {:ok, %{"entries" => entries} = doc} ->
        failed? = Enum.any?(entries, &(&1["status"] in ["failed", "rollback_failed"]))
        {if(failed?, do: :partial, else: :ok), doc}

      {:ok, doc} ->
        {:ok, doc}

      {:error, err} ->
        Output.die(err)
    end
  end

  @spec partial_exit() :: no_return()
  defp partial_exit do
    IO.puts(:stderr, "ward: some entries FAILED — the manifest records what was done.")
    Output.halt(1)
  end

  defp emit(doc, :json), do: IO.puts(Jason.encode!(doc))

  defp emit(doc, :text) do
    IO.puts("Epic migration (#{doc["mode"]}):")
    Enum.each(doc["candidates"] || [], &emit_candidate/1)
    Enum.each(doc["entries"] || [], &IO.puts("  " <> entry_line(&1)))

    for s <- doc["skipped"] || [], do: IO.puts("  skipped #{s["local_epic_id"]}: #{s["reason"]}")

    if (doc["candidates"] || []) == [] and (doc["entries"] || []) == [],
      do: IO.puts("  (no story-backed epics to migrate)")
  end

  defp emit_candidate(c) do
    IO.puts(
      "  #{c["old_tracker_ref"]} #{inspect(c["title"])} (#{c["local_epic_id"]}): " <>
        "#{c["proposed_action"]}, #{length(c["child_tasks"] || [])} child stories, " <>
        "target state #{c["target_state"]}"
    )

    for b <- c["blockers"] || [], do: IO.puts("      blocked: #{b}")
  end

  defp entry_line(e) do
    "#{e["old_tracker_ref"]} -> #{e["new_tracker_ref"] || "-"} (#{e["local_epic_id"]}): " <>
      "#{e["status"]}#{if e["error"], do: " — #{e["error"]}", else: ""}"
  end

  defp write!(path, doc), do: File.write!(path, Jason.encode!(doc, pretty: true))

  defp stamp, do: DateTime.utc_now() |> Calendar.strftime("%Y%m%dT%H%M%SZ")
end
