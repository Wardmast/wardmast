defmodule Wardmast.Trackers.EpicMigration do
  @moduledoc """
  Migrates legacy `"Epic:"` stories to native Shortcut Epics, dry-run first
  (`docs/design/native-tracker-epics.md` §3).

  Before native epics, an epic was mirrored as an ordinary Shortcut *story*
  (e.g. `sc-1409` ⇄ `emr-8dkbas`). This module finds those local `:epic` tickets
  — `issue_type: :epic`, `tracker_type: :shortcut`, a `tracker_ref` that is not
  already `"epic-<id>"` — and converts each into a native Epic.

  Entry points: `mix wardmast.migrate_epics`, `arb tracker migrate-epics`
  (`POST /api/tracker/migrate_epics`) and `Wardmast.Release.migrate_epics/1`.

  ## Three operations

    * `plan/1` — **strictly read-only** (the default): only `GET`s upstream, no
      database write. Returns a JSON-able plan.
    * `apply/1` — per candidate, in order: create the native epic (or reuse the
      one an interrupted earlier run left, found by its
      `[migrated-from:<old_ref>]` description marker); move every
      `:parent_of` child story under it with `PUT /stories/bulk`; re-point the
      local epic's `tracker_ref` / `tracker_snapshot` and every
      `tracker_context_ref` that named the old story (one DB transaction);
      comment on the old story and then archive it (`old_story: :archive`, the
      default) or leave it closed-but-unarchived (`old_story: :close`) — it is
      **never deleted**, so `[sc-1409]` in commit messages and Slack threads
      keeps resolving. Returns a rollback *manifest*.
    * `rollback/2` — undoes an applied manifest: local rows restored, moved
      stories pointed back at their previous epic, the old story un-archived,
      and the created epic archived.

  ## Idempotency

  Once a ticket's `tracker_ref` is `"epic-<id>"` it is no longer a candidate, so
  re-running `apply/1` is a no-op. An interrupted run is resumed rather than
  duplicated (marker search above). `rollback/2` skips entries already
  `"rolled_back"`.

  ## Manifest

  `apply/1` returns `{:ok, manifest}` (or `{:error, {:partial, manifest}}` when
  some entry failed — the manifest still records what was done so it can be
  rolled back). With `manifest_path:` the manifest is also written to that file
  after every candidate, so a crash mid-run loses nothing. Everything in plans
  and manifests is string-keyed JSON data.

  ## Out of scope

  Only Shortcut has native epics today; epics on other trackers are reported
  under `"skipped"`. Labels and the old story's own `story_links` are not
  carried over; context-only children (no `tracker_ref`) only have their
  `tracker_context_ref` re-pointed — no upstream story is minted for them.
  """

  alias Wardmast.Repo
  alias Wardmast.Tasks.{Dependency, Issue, TrackerResync, Workspace}
  alias Wardmast.Trackers
  alias Wardmast.Trackers.Shortcut

  require Ash.Query

  @manifest_version 1
  @digest_comment_limit 20
  @digest_comment_chars 500

  @type opts :: keyword()
  @type result :: {:ok, map()} | {:error, term()}

  # ---- plan -----------------------------------------------------------------

  @doc """
  Read-only dry run. Options: `:workspace` (name or id), `:ref` (a legacy story
  ref such as `"1409"` / `"sc-1409"`), `:plan_out` (also write the plan JSON to
  this path).
  """
  @spec plan(opts()) :: result()
  def plan(opts \\ []) do
    {candidates, skipped} = discover(opts)

    items =
      Enum.map(candidates, fn {ws, issue} -> with_tracker(ws, fn -> build(issue, ws) end) end)

    plan = %{
      "version" => @manifest_version,
      "mode" => "dry_run",
      "generated_at" => now(),
      "candidates" => Enum.map(items, & &1.json),
      "skipped" => skipped,
      "summary" => summary(items)
    }

    write_json(opts[:plan_out], plan)
    {:ok, plan}
  end

  defp summary(items) do
    actions = Enum.frequencies_by(items, & &1.json["proposed_action"])

    %{
      "candidates" => length(items),
      "to_migrate" => Map.get(actions, "migrate", 0),
      "blocked" => Map.get(actions, "blocked", 0),
      "skip" => Map.get(actions, "skip", 0),
      "estimated_requests" => items |> Enum.map(& &1.json["estimated_requests"]) |> Enum.sum()
    }
  end

  # ---- apply ----------------------------------------------------------------

  @doc """
  Apply the migration. Options as `plan/1`, plus `:old_story` (`:archive`
  default | `:close`) and `:manifest_path`.
  """
  @spec apply(opts()) :: result()
  def apply(opts \\ []) do
    with {:ok, policy} <- old_story_policy(opts) do
      {candidates, skipped} = discover(opts)

      entries =
        Enum.reduce(candidates, [], fn {ws, issue}, done ->
          entry = with_tracker(ws, fn -> migrate(build(issue, ws), policy) end)
          done = done ++ [entry]

          # Persist as we go: a crash on candidate N keeps 1..N-1 rollback-able.
          write_json(opts[:manifest_path], manifest("apply", policy, done, skipped))
          done
        end)

      manifest = manifest("apply", policy, entries, skipped)
      write_json(opts[:manifest_path], manifest)

      if Enum.any?(entries, &(&1["status"] == "failed")),
        do: {:error, {:partial, manifest}},
        else: {:ok, manifest}
    end
  end

  defp old_story_policy(opts) do
    case opts[:old_story] do
      p when p in [nil, :archive, "archive"] -> {:ok, :archive}
      p when p in [:close, "close"] -> {:ok, :close}
      other -> {:error, {:invalid_old_story, other}}
    end
  end

  defp manifest(mode, policy, entries, skipped) do
    %{
      "version" => @manifest_version,
      "mode" => mode,
      "generated_at" => now(),
      "old_story_policy" => Atom.to_string(policy),
      "entries" => entries,
      "skipped" => skipped
    }
  end

  defp migrate(%{json: %{"proposed_action" => "migrate"}} = b, policy) do
    entry = base_entry(b, policy)

    result =
      with {:ok, entry, epic_id} <- ensure_epic(b, entry),
           {:ok, entry} <- move_children(b, entry, epic_id),
           {:ok, entry} <- repoint_local(b, entry, epic_id) do
        dispose_old_story(b, entry, policy)
      end

    case result do
      {:ok, entry} -> Map.put(entry, "status", "applied")
      {:error, entry} -> Map.put(entry, "status", "failed")
    end
  end

  defp migrate(%{json: json}, policy) do
    status = if json["proposed_action"] == "blocked", do: "failed", else: "skipped"

    json
    |> Map.take(["workspace_id", "local_epic_id", "old_tracker_ref", "title"])
    |> Map.merge(%{
      "status" => status,
      "failed_step" => "plan",
      "error" => Enum.join(json["blockers"] || [json["reason"]], "; "),
      "old_story_policy" => Atom.to_string(policy),
      "steps" => []
    })
  end

  defp base_entry(%{issue: issue, story: story, json: json} = b, policy) do
    %{
      "workspace_id" => issue.workspace_id,
      "local_epic_id" => issue.id,
      "title" => issue.title,
      "old_tracker_ref" => issue.tracker_ref,
      "old_tracker_snapshot" => issue.tracker_snapshot,
      "new_epic_id" => nil,
      "new_tracker_ref" => nil,
      "created_epic" => false,
      "children" =>
        Enum.map(b.movable, fn {child, _id, current} ->
          %{
            "issue_id" => child.id,
            "tracker_ref" => child.tracker_ref,
            "previous_epic_id" => current
          }
        end),
      "context_refs" =>
        Enum.map(
          b.repoints,
          &%{"issue_id" => &1.id, "old_tracker_context_ref" => issue.tracker_ref}
        ),
      "old_story" => %{
        "ref" => issue.tracker_ref,
        "policy" => Atom.to_string(policy),
        "previous_archived" => story["archived"] == true,
        "previous_workflow_state_id" => story["workflow_state_id"]
      },
      "target_state" => json["target_state"],
      "status" => "in_progress",
      "steps" => [],
      "warnings" => []
    }
  end

  # -- step 1: the native epic --------------------------------------------

  defp ensure_epic(%{issue: issue, story: story, json: json}, entry) do
    old_ref = issue.tracker_ref
    title = story["name"] || issue.title

    case Shortcut.find_migrated_epic(old_ref, title) do
      {:ok, %{"id" => id}} when is_integer(id) ->
        {:ok, entry |> record_epic(id, false) |> step("epic"), id}

      {:ok, nil} ->
        create_epic(entry, issue, story, json, title)

      {:error, reason} ->
        {:error, fail(entry, "epic", reason)}
    end
  end

  defp create_epic(entry, issue, story, json, title) do
    attrs = %{
      title: title,
      description: epic_description(story, issue),
      issue_type: :epic,
      status: String.to_existing_atom(json["target_state"]),
      owner_ids: story["owner_ids"]
    }

    case Shortcut.create(attrs) do
      {:ok, "epic-" <> raw = new_ref} ->
        id = String.to_integer(raw)
        entry = entry |> record_epic(id, true) |> step("epic")
        {:ok, digest_comments(entry, issue.tracker_ref, new_ref), id}

      {:error, reason} ->
        {:error, fail(entry, "epic", reason)}
    end
  end

  defp record_epic(entry, id, created?) do
    Map.merge(entry, %{
      "new_epic_id" => id,
      "new_tracker_ref" => "epic-#{id}",
      "created_epic" => created?
    })
  end

  defp epic_description(story, issue) do
    old_ref = issue.tracker_ref

    String.trim(
      (story["description"] || "") <>
        "\n\nMigrated from story sc-#{old_ref} (Wardmast #{issue.id})\n[migrated-from:#{old_ref}]"
    )
  end

  # One digest comment (not N requests) carrying the old story's comments over.
  # Best-effort: a failure is a warning, never a failed migration.
  defp digest_comments(entry, old_ref, new_ref) do
    with {:ok, comments} <- Shortcut.item_comments(old_ref),
         [_ | _] = texts <- digest_texts(comments),
         body = "Comments carried over from sc-#{old_ref}:\n\n" <> Enum.join(texts, "\n"),
         :ok <- Shortcut.add_comment(new_ref, body) do
      entry
    else
      [] -> entry
      {:error, reason} -> warn(entry, "digest comment: #{inspect(reason)}")
    end
  end

  defp digest_texts(comments) do
    comments
    |> Enum.map(& &1["text"])
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "" and not superseded?(&1)))
    |> Enum.take(@digest_comment_limit)
    |> Enum.map(&("- " <> String.slice(&1, 0, @digest_comment_chars)))
  end

  defp superseded?(text), do: String.contains?(text, "Superseded by native Epic")

  # -- step 2: children ----------------------------------------------------

  defp move_children(%{movable: movable}, entry, epic_id) do
    # On a resumed run a child may already sit under the reused epic; its real
    # previous epic is then unknowable here, so it is recorded as none.
    {entry, to_move} =
      Enum.reduce(movable, {entry, []}, fn {child, id, current}, {entry, acc} ->
        if current == epic_id,
          do: {mark_previous_unknown(entry, child.id), acc},
          else: {entry, [id | acc]}
      end)

    case to_move |> Enum.reverse() |> bulk(epic_id) do
      :ok -> {:ok, step(entry, "children")}
      {:error, reason} -> {:error, fail(entry, "children", reason)}
    end
  end

  defp bulk([], _epic_id), do: :ok
  defp bulk(ids, epic_id), do: Shortcut.bulk_set_epic(ids, epic_id)

  defp mark_previous_unknown(entry, issue_id) do
    update_in(entry["children"], fn children ->
      Enum.map(children, fn
        %{"issue_id" => ^issue_id} = c ->
          c |> Map.put("previous_epic_id", nil) |> Map.put("previous_unknown", true)

        c ->
          c
      end)
    end)
  end

  # -- step 3: local rows (one transaction) --------------------------------

  defp repoint_local(%{issue: issue, repoints: repoints}, entry, epic_id) do
    new_ref = "epic-#{epic_id}"

    snapshot =
      case Shortcut.fetch(new_ref) do
        {:ok, epic} -> epic_snapshot(epic, issue.tracker_snapshot)
        _ -> issue.tracker_snapshot
      end

    result =
      Repo.transaction(fn ->
        with {:ok, _} <- repoint(issue, %{tracker_ref: new_ref, tracker_snapshot: snapshot}),
             :ok <- repoint_each(repoints, new_ref) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, :ok} -> {:ok, step(entry, "local")}
      {:error, reason} -> {:error, fail(entry, "local", reason)}
    end
  end

  # Keep the description we last reconciled so the footer the migration
  # appended upstream reads as a tracker-side change a re-sync pulls in, not
  # as a local edit.
  defp epic_snapshot(epic, previous) do
    base = Shortcut |> TrackerResync.observe(epic) |> TrackerResync.initial_snapshot()

    case previous do
      %{"description" => desc} when is_binary(desc) -> Map.put(base, "description", desc)
      _ -> base
    end
  end

  defp repoint_each(issues, new_ref) do
    Enum.reduce_while(issues, :ok, fn issue, :ok ->
      case repoint(issue, %{tracker_context_ref: new_ref}) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp repoint(issue, params), do: Ash.update(issue, params, action: :repoint_tracker)

  # -- step 4: the old story ------------------------------------------------

  defp dispose_old_story(%{issue: issue}, entry, policy) do
    old_ref = issue.tracker_ref
    new_ref = entry["new_tracker_ref"]

    # Recorded *before* the first mutating call: a `with` `else` cannot see
    # bindings made inside its clauses, so a step added mid-`with` would be lost
    # from a failed entry and `rollback_old_story/1` would skip restoring the
    # story's state after a partial disposal (e.g. closed, then archive failed).
    entry = step(entry, "old_story_comment")

    with :ok <- comment_superseded(old_ref, new_ref, issue),
         :ok <- Shortcut.transition(old_ref, :closed),
         :ok <- archive_old(old_ref, policy) do
      {:ok, step(entry, "old_story")}
    else
      {:error, reason} -> {:error, fail(entry, "old_story", reason)}
    end
  end

  defp archive_old(old_ref, :archive), do: Shortcut.put_item(old_ref, %{"archived" => true})
  defp archive_old(_old_ref, :close), do: :ok

  # Skipped when a previous (interrupted) run already left the note.
  defp comment_superseded(old_ref, new_ref, issue) do
    already? =
      case Shortcut.item_comments(old_ref) do
        {:ok, comments} ->
          Enum.any?(
            comments,
            &String.contains?(
              &1["text"] || "",
              "Superseded by native Epic #" <> epic_number(new_ref)
            )
          )

        _ ->
          false
      end

    if already? do
      :ok
    else
      Shortcut.add_comment(
        old_ref,
        "Superseded by native Epic ##{epic_number(new_ref)} (#{Shortcut.link_for(new_ref)}); " <>
          "migrated by Wardmast (#{issue.id})."
      )
    end
  end

  defp epic_number("epic-" <> n), do: n

  # ---- rollback --------------------------------------------------------------

  @doc """
  Undo an applied manifest (a map, or a path to its JSON file). Options:
  `:dry_run` (report, write nothing) and `:manifest_path` (rewrite the manifest
  with each entry's resulting status; defaults to the path given as `manifest`).
  Entries already `"rolled_back"` are skipped, so a re-run is a no-op.
  """
  @spec rollback(map() | String.t(), opts()) :: result()
  def rollback(manifest, opts \\ [])

  def rollback(path, opts) when is_binary(path) do
    with {:ok, body} <- File.read(path),
         {:ok, manifest} when is_map(manifest) <- Jason.decode(body) do
      rollback(manifest, Keyword.put_new(opts, :manifest_path, path))
    else
      {:error, reason} -> {:error, {:unreadable_manifest, path, reason}}
      _ -> {:error, {:invalid_manifest, path}}
    end
  end

  def rollback(%{"entries" => entries} = manifest, opts) when is_list(entries) do
    if opts[:dry_run] do
      {:ok,
       %{manifest | "entries" => Enum.map(entries, &dry_rollback_entry/1)}
       |> Map.put("mode", "rollback_dry_run")}
    else
      rolled = Enum.map(entries, &rollback_entry/1)

      result =
        manifest
        |> Map.put("entries", rolled)
        |> Map.put("mode", "rollback")
        |> Map.put("rolled_back_at", now())

      write_json(opts[:manifest_path], result)

      if Enum.any?(rolled, &(&1["status"] == "rollback_failed")),
        do: {:error, {:partial, result}},
        else: {:ok, result}
    end
  end

  def rollback(_other, _opts), do: {:error, :invalid_manifest}

  defp dry_rollback_entry(%{"status" => "rolled_back"} = entry), do: entry

  defp dry_rollback_entry(entry) do
    Map.put(entry, "rollback_plan", rollback_actions(entry))
  end

  defp rollback_actions(entry) do
    steps = entry["steps"] || []

    [
      "local" in steps && "restore local tracker_ref/tracker_snapshot/tracker_context_ref",
      entry["children"] not in [nil, []] &&
        "restore epic_id on #{length(entry["children"])} stories",
      entry["old_story"] && "un-archive and restore old story #{entry["old_tracker_ref"]}",
      entry["created_epic"] && "archive #{entry["new_tracker_ref"]}"
    ]
    |> Enum.filter(& &1)
  end

  defp rollback_entry(%{"status" => "rolled_back"} = entry), do: entry
  defp rollback_entry(%{"status" => "skipped"} = entry), do: entry
  defp rollback_entry(%{"failed_step" => "plan"} = entry), do: entry

  defp rollback_entry(entry) do
    with_tracker_for(entry, fn ->
      errors =
        [
          rollback_local(entry),
          rollback_children(entry),
          rollback_old_story(entry),
          rollback_epic(entry)
        ]
        |> Enum.flat_map(fn
          :ok -> []
          {:error, reason} -> [inspect(reason)]
        end)

      case errors do
        [] -> entry |> Map.put("status", "rolled_back") |> Map.delete("error")
        _ -> entry |> Map.put("status", "rollback_failed") |> Map.put("rollback_errors", errors)
      end
    end)
  end

  defp rollback_local(%{"steps" => steps} = entry) do
    if "local" in steps do
      Repo.transaction(fn ->
        with :ok <- restore_epic(entry),
             :ok <- restore_contexts(entry) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
      |> case do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, {:local, reason}}
      end
    else
      :ok
    end
  end

  # Only undo what the migration did: a ticket someone has since re-pointed
  # elsewhere is left alone.
  defp restore_epic(entry) do
    new_ref = entry["new_tracker_ref"]

    case Ash.get(Issue, entry["local_epic_id"]) do
      {:ok, %Issue{tracker_ref: ^new_ref} = issue} ->
        case repoint(issue, %{
               tracker_ref: entry["old_tracker_ref"],
               tracker_snapshot: entry["old_tracker_snapshot"]
             }) do
          {:ok, _} -> :ok
          {:error, _} = err -> err
        end

      _ ->
        :ok
    end
  end

  defp restore_contexts(entry) do
    new_ref = entry["new_tracker_ref"]

    Enum.reduce_while(entry["context_refs"] || [], :ok, fn %{"issue_id" => id} = c, :ok ->
      case Ash.get(Issue, id) do
        {:ok, %Issue{tracker_context_ref: ^new_ref} = issue} ->
          case repoint(issue, %{tracker_context_ref: c["old_tracker_context_ref"]}) do
            {:ok, _} -> {:cont, :ok}
            {:error, _} = err -> {:halt, err}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp rollback_children(%{"children" => [_ | _] = children}) do
    children
    |> Enum.group_by(& &1["previous_epic_id"], fn c -> String.to_integer(c["tracker_ref"]) end)
    |> Enum.reduce_while(:ok, fn {previous, ids}, :ok ->
      case Shortcut.bulk_set_epic(Enum.sort(ids), previous) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp rollback_children(_entry), do: :ok

  defp rollback_old_story(%{"old_story" => %{"ref" => ref} = old, "steps" => steps} = entry) do
    if Enum.any?(steps, &(&1 in ["old_story", "old_story_comment"])) do
      payload =
        %{"archived" => old["previous_archived"] == true}
        |> then(fn p ->
          case old["previous_workflow_state_id"] do
            id when is_integer(id) -> Map.put(p, "workflow_state_id", id)
            _ -> p
          end
        end)

      with :ok <- Shortcut.put_item(ref, payload) do
        Shortcut.add_comment(
          ref,
          "Wardmast rolled back the migration to native Epic #{entry["new_tracker_ref"]}; " <>
            "this story is the epic of record again."
        )
      end
    else
      :ok
    end
  end

  defp rollback_old_story(_entry), do: :ok

  # Only an epic this migration created is archived; one it merely reused
  # (found by marker from an interrupted run) is left as it was found.
  defp rollback_epic(%{"created_epic" => true, "new_tracker_ref" => ref}) when is_binary(ref),
    do: Shortcut.put_item(ref, %{"archived" => true})

  defp rollback_epic(_entry), do: :ok

  defp with_tracker_for(entry, fun) do
    case Ash.get(Workspace, entry["workspace_id"]) do
      {:ok, ws} -> with_tracker(ws, fun)
      _ -> fun.()
    end
  end

  # ---- discovery & candidate building ----------------------------------------

  defp discover(opts) do
    workspaces = Map.new(Ash.read!(Workspace), &{&1.id, &1})
    ref = normalize_ref(opts[:ref])

    epics =
      Issue
      |> Ash.Query.filter(issue_type == :epic)
      |> Ash.read!()
      |> Enum.filter(
        &(legacy_candidate?(&1, ref) and in_workspace?(&1, workspaces, opts[:workspace]))
      )

    {shortcut, other} = Enum.split_with(epics, &(&1.tracker_type == :shortcut))

    skipped =
      Enum.map(other, fn e ->
        %{
          "local_epic_id" => e.id,
          "old_tracker_ref" => e.tracker_ref,
          "reason" => "unsupported_tracker: #{e.tracker_type} has no native-epic migration"
        }
      end)

    {Enum.map(shortcut, &{Map.fetch!(workspaces, &1.workspace_id), &1}), skipped}
  end

  defp legacy_candidate?(%Issue{tracker_type: :none}, _ref), do: false

  defp legacy_candidate?(%Issue{tracker_ref: tracker_ref}, ref) do
    is_binary(tracker_ref) and tracker_ref != "" and not String.starts_with?(tracker_ref, "epic-") and
      (is_nil(ref) or tracker_ref == ref)
  end

  defp in_workspace?(_issue, _workspaces, nil), do: true

  defp in_workspace?(issue, workspaces, selector) do
    case Map.get(workspaces, issue.workspace_id) do
      %Workspace{id: id, name: name} -> selector in [id, name]
      _ -> false
    end
  end

  defp normalize_ref(nil), do: nil

  defp normalize_ref(ref) when is_binary(ref) do
    case Shortcut.parse_ref(ref) do
      {:ok, parsed} -> parsed
      :error -> ref
    end
  end

  # Reads upstream (GET only) and the local graph for one candidate.
  defp build(%Issue{} = issue, %Workspace{} = ws) do
    old_ref = issue.tracker_ref

    base = %{
      "workspace_id" => ws.id,
      "workspace" => ws.name,
      "local_epic_id" => issue.id,
      "old_tracker_ref" => old_ref,
      "old_url" => Shortcut.link_for(old_ref),
      "title" => issue.title
    }

    with {:numeric, true} <- {:numeric, match?({_, ""}, Integer.parse(old_ref))},
         {:ok, story} <- Shortcut.fetch(old_ref) do
      build_ready(issue, ws, story, base)
    else
      {:numeric, false} ->
        skip(base, "tracker_ref #{inspect(old_ref)} is not a numeric Shortcut story id")

      {:error, reason} ->
        blocked(base, ["old story unreadable: #{describe(reason)}"])
    end
  end

  defp build_ready(issue, ws, story, base) do
    direct = direct_children(issue)

    {movable, local_only} =
      Enum.split_with(direct, fn c ->
        c.tracker_type == :shortcut and numeric?(c.tracker_ref)
      end)

    reads =
      movable
      |> Enum.sort_by(&String.to_integer(&1.tracker_ref))
      |> Enum.map(fn c ->
        {c, Integer.parse(c.tracker_ref), Shortcut.fetch(c.tracker_ref)}
      end)

    repoints = context_repoints(issue, ws)

    movable_ok =
      for {c, {id, ""}, {:ok, s}} <- reads, do: {c, id, s["epic_id"]}

    blockers =
      for {c, _, {:error, reason}} <- reads,
          do: "child story #{c.tracker_ref} (#{c.id}) unreadable: #{describe(reason)}"

    target = target_state(issue, direct)

    json =
      Map.merge(base, %{
        "proposed_action" => if(blockers == [], do: "migrate", else: "blocked"),
        "blockers" => blockers,
        "target_state" => target,
        "old_story" => %{
          "archived" => story["archived"] == true,
          "workflow_state_id" => story["workflow_state_id"]
        },
        "child_tasks" =>
          Enum.map(reads, fn {c, _, read} ->
            %{
              "id" => c.id,
              "tracker_ref" => c.tracker_ref,
              "state" => Atom.to_string(c.state),
              "current_epic_id" => current_epic_id(read),
              "upstream_error" => upstream_error(read)
            }
          end),
        "unmatched_local_children" => Enum.map(local_only, & &1.id),
        "context_ref_children" => Enum.map(repoints, & &1.id),
        # old story + comments + epic lookup/create/snapshot + children + bulk + disposal
        "estimated_requests" => 12 + length(movable)
      })

    %{json: json, issue: issue, story: story, movable: movable_ok, repoints: repoints}
  end

  defp current_epic_id({:ok, story}), do: story["epic_id"]
  defp current_epic_id(_), do: nil

  defp upstream_error({:error, reason}), do: describe(reason)
  defp upstream_error(_), do: nil

  defp skip(base, reason),
    do: %{
      json:
        Map.merge(base, %{
          "proposed_action" => "skip",
          "reason" => reason,
          "estimated_requests" => 0
        })
    }

  defp blocked(base, blockers),
    do: %{
      json:
        Map.merge(base, %{
          "proposed_action" => "blocked",
          "blockers" => blockers,
          "estimated_requests" => 1
        })
    }

  defp numeric?(ref), do: is_binary(ref) and match?({_, ""}, Integer.parse(ref))

  defp target_state(%Issue{state: :closed}, _children), do: "closed"

  defp target_state(_issue, children) do
    if Enum.any?(children, &(&1.state in [:active, :merging, :verifying, :closed])),
      do: "in_progress",
      else: "open"
  end

  defp direct_children(%Issue{id: id}) do
    ids =
      Dependency
      |> Ash.Query.filter(from_issue_id == ^id and type == :parent_of)
      |> Ash.read!()
      |> Enum.map(& &1.to_issue_id)

    case ids do
      [] -> []
      _ -> Issue |> Ash.Query.filter(id in ^ids) |> Ash.Query.sort(:id) |> Ash.read!()
    end
  end

  # Every ticket in the workspace whose context ref still names the old story
  # (the epic's children, their descendants, anything filed under it).
  defp context_repoints(%Issue{id: id, tracker_ref: old_ref}, %Workspace{id: ws_id}) do
    Issue
    |> Ash.Query.filter(workspace_id == ^ws_id and tracker_context_ref == ^old_ref and id != ^id)
    |> Ash.Query.sort(:id)
    |> Ash.read!()
    |> Enum.filter(&(&1.tracker_context_type in [nil, :shortcut]))
  end

  # ---- small helpers -----------------------------------------------------------

  defp with_tracker(ws, fun), do: Trackers.with_workspace(:shortcut, ws, fun)

  defp step(entry, name), do: Map.update!(entry, "steps", &(&1 ++ [name]))

  defp fail(entry, step_name, reason),
    do: entry |> Map.put("failed_step", step_name) |> Map.put("error", describe(reason))

  defp warn(entry, message), do: Map.update!(entry, "warnings", &(&1 ++ [message]))

  defp describe(%{message: message}) when is_binary(message), do: message
  defp describe(reason), do: inspect(reason)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp write_json(nil, _data), do: :ok

  defp write_json(path, data) do
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(data, pretty: true))
    File.rename!(tmp, path)
  end
end
