defmodule Wardmast.Trackers.Linear do
  @moduledoc """
  Linear adapter implementing `Wardmast.Trackers.Tracker`.

  Wraps Linear's GraphQL API (`https://api.linear.app/graphql`) for issue
  fetch/create/update/transition flows, so directives can sync to Linear
  issues. `create/1` uses the `issueCreate` mutation and returns the new
  issue's identifier (e.g. `"ENG-123"`) as the canonical ref.

  ## Active-workspace contract

  The `Tracker` behaviour callbacks take a `ref` (the issue identifier, e.g.
  `"ENG-123"`) with no workspace context. Linear needs an API token, an
  optional team ID, and a task-status → state-name mapping — all
  workspace-scoped. We resolve those through `Wardmast.Trackers.Linear.Config`:

    1. Callers (request middleware, CLI command, scheduler job) call
       `Config.put_active(workspace)` to populate the per-process config.
    2. `Application.get_env(:wardmast, :linear_tracker_default_config)` is the
       fallback for tools that run without a workspace context.
    3. With neither, callbacks return `{:error, %Error{kind: :config_missing}}`.

  ## `ref`

  The canonical ref is the issue identifier as a string (e.g. `"ENG-123"`),
  which is the team key + hyphen + number. Linear also exposes a UUID per
  issue, but the identifier is more ergonomic for humans and is stable.
  `parse_ref/1` accepts the identifier, `"linear:"` / `"lin-"` prefixes, and
  full Linear issue URLs.

  ## Auth

  Linear authenticates with a plain `Authorization: <token>` header — no
  `Bearer` prefix for API keys. OAuth tokens can be passed with the
  `Bearer` prefix embedded in the token value when using `credentials_ref`.

  ## Status mapping

  Linear workflow states are team-scoped and named. The adapter resolves the
  target state for a transition in two stages:

    1. If the workspace's `status_map` names a state for the tracker status, look
       up a state with that name in the team's workflow states.
    2. Otherwise, fall back to the Linear state `type` field:
         * `:open` → type `"unstarted"` or `"backlog"` (first match)
         * `:in_progress` / `:pr_opened` / `:approved_unmerged` → `"started"`
         * `:closed` / `:merged` → `"completed"`

  States with type `"triage"` or `"cancelled"` have no tracker-vocabulary
  equivalent and are never selected by the type-fallback path; they remain
  reachable via an explicit `status_map` entry.

  ## Native epics (`docs/design/native-tracker-epics.md` §1.5)

  By default a Wardmast `:epic` is an ordinary Linear issue and its children
  are sub-issues: `create/1` sends `parentId` (the parent's UUID, resolved
  from its identifier) and `link_parent/2` / `unlink_parent/2` write
  `issueUpdate(parentId: ...)` / `parentId: null`. With `epic_label` set the
  epic issue also carries that label. `epic_for/1` reads `issue.parent`,
  `extract_issue_type/1` reads the labels, and `search_stories({:epic, ref})`
  is a flat `parent.id` filter (see `Wardmast.Trackers.Linear.Epics` for the
  10,000-point complexity budget).

  With `epic_mode: "project"` an epic is a Linear Project instead
  (`projectCreate` / `projectUpdate`, ref `"project-<uuid>"`), children are
  linked with `projectId`, and `epic_for/1` reads `issue.project`. Project refs
  route through `fetch/1`, `transition/2` (a `ProjectStatus` picked by type),
  `update_fields/2`, `add_comment/2`, `add_remote_link/3` and
  `list_transitions/1`.

  ## Optional callbacks

  * `add_comment/2` — posts a comment on the issue (Linear accepts Markdown
    natively, so no format conversion is needed).
  * `add_remote_link/3` — attaches a URL to the issue via Linear's
    `attachmentCreate` mutation (the canonical way to link a PR to a Linear
    ticket).
  * `check_prior_claim/1` — scans issue comments for the Wardmast ownership
    marker.
  * `signal_claim/3` — posts the ownership comment and assigns the viewer.

  ## Tests

  Wired up to `Req.Test`: when
  `Application.get_env(:wardmast, :linear_http_stub, false)` is true, every
  request injects `plug: {Req.Test, #{inspect(Wardmast.Trackers.Linear.HTTP)}}`.
  This adapter **never** hits the real Linear endpoint from tests.
  """

  @behaviour Wardmast.Trackers.Tracker

  alias Wardmast.Http.Client
  alias Wardmast.Http.Error, as: ErrorSpec
  alias Wardmast.Trackers.Linear.{Config, Epics, Error}

  require Logger

  @stub_name Wardmast.Trackers.Linear.HTTP

  # Linear state types that map to tracker-vocabulary atoms (used as fallback
  # when no explicit status_map entry is configured).
  @type_to_status %{
    "unstarted" => :open,
    "backlog" => :open,
    "started" => :in_progress,
    "completed" => :closed,
    "cancelled" => :closed
  }

  # Which Linear state types to prefer for each tracker status, in priority order.
  @status_type_preference %{
    open: ["unstarted", "backlog"],
    in_progress: ["started"],
    closed: ["completed"],
    pr_opened: ["started"],
    approved_unmerged: ["started"],
    merged: ["completed"]
  }

  # ---- Tracker behaviour ---------------------------------------------------

  @impl true
  def prepare(workspace, opts \\ []) do
    Config.put_active(workspace)

    case Keyword.get(opts, :repo) do
      repo when is_binary(repo) and repo != "" ->
        Config.override_repo(workspace, repo)

      _ ->
        :ok
    end

    :ok
  end

  @impl true
  def fetch(ref) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve() do
      case Epics.project_uuid(ref) do
        {:ok, uuid} ->
          fetch_project(cfg, uuid)

        :error ->
          graphql(cfg, issue_query(), %{"id" => ref})
          |> extract_data(["issue"])
      end
    end
  end

  @impl true
  def transition(ref, status) when is_binary(ref) and is_atom(status) do
    case Epics.project_uuid(ref) do
      {:ok, uuid} -> transition_project(uuid, status)
      :error -> transition_issue(ref, status)
    end
  end

  defp transition_issue(ref, status) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, raw_issue} <- fetch(ref),
         team_id = get_in(raw_issue, ["team", "id"]),
         {:ok, states} <- fetch_team_states(cfg, team_id),
         {:ok, state_id} <- resolve_state_id(cfg, states, status),
         guard <- guard_forward(raw_issue, states, status, state_id) do
      case guard do
        :ok ->
          vars = %{"id" => raw_issue["id"], "stateId" => state_id}

          graphql(cfg, update_issue_mutation(), vars)
          |> extract_success(["issueUpdate"])

        :noop ->
          :ok

        {:error, _} = err ->
          err
      end
    end
  end

  # A forward transition must never move an issue backwards (bd-4i7kky for
  # `:closed`, every lifecycle event since bd-30ukqo): a status can map to
  # an intermediate state, and an issue already further along the team's
  # workflow — a later `started` state, or any `completed`/`cancelled` one when
  # the target is not — is left where it is. Linear orders states by `type`
  # (backlog < unstarted < started < completed/cancelled) then `position`.
  # An issue whose current state can't be placed is closed as before.
  #
  # `:open` is exempt (the deliberate `:requeue` / `:reopen` reset, bd-36ytcl),
  # and an issue already exactly on the target is `:noop` — nothing declined.
  defp guard_forward(_raw_issue, _states, :open, _target_id), do: :ok

  defp guard_forward(raw_issue, states, status, target_id) do
    current_id = get_in(raw_issue, ["state", "id"])
    current = Enum.find(states, &(&1["id"] == current_id))
    target = Enum.find(states, &(&1["id"] == target_id))

    cond do
      current_id == target_id ->
        :noop

      current && target && state_at_or_past?(current, target) ->
        {:error,
         %Error{
           kind: :upstream_past_target,
           status: nil,
           message:
             "#{raw_issue["identifier"]} is in #{inspect(current["name"])}, already at or past " <>
               "the #{status}-mapped state #{inspect(target["name"])} — leaving it where it is",
           raw: nil
         }}

      true ->
        :ok
    end
  end

  @state_type_rank %{
    "backlog" => 0,
    "unstarted" => 0,
    "started" => 1,
    "completed" => 2,
    "cancelled" => 2
  }

  defp state_at_or_past?(%{"id" => id}, %{"id" => id}), do: true

  defp state_at_or_past?(current, target) do
    cur_rank = Map.get(@state_type_rank, current["type"])
    target_rank = Map.get(@state_type_rank, target["type"])

    cond do
      is_nil(cur_rank) or is_nil(target_rank) ->
        false

      cur_rank != target_rank ->
        cur_rank > target_rank

      true ->
        is_number(current["position"]) and is_number(target["position"]) and
          current["position"] > target["position"]
    end
  end

  @impl true
  def update_fields(ref, fields_map) when is_binary(ref) and is_map(fields_map) do
    case Epics.project_uuid(ref) do
      {:ok, uuid} -> update_project_fields(uuid, fields_map)
      :error -> update_issue_fields(ref, fields_map)
    end
  end

  defp update_issue_fields(ref, fields_map) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, raw_issue} <- fetch(ref),
         payload <- translate_fields(fields_map),
         false <- map_size(payload) == 0 do
      vars = %{"id" => raw_issue["id"], "input" => payload}

      graphql(cfg, update_issue_mutation_fields(), vars)
      |> extract_success(["issueUpdate"])
    else
      true -> :ok
      err -> err
    end
  end

  @impl true
  def link_for(ref) when is_binary(ref) do
    {kind, id} =
      case Epics.project_uuid(ref) do
        {:ok, uuid} -> {"project", uuid}
        :error -> {"issue", ref}
      end

    case Config.resolve() do
      {:ok, %{org_url_key: key}} when is_binary(key) ->
        "https://linear.app/#{key}/#{kind}/#{id}"

      _ ->
        "https://linear.app/#{kind}/#{id}"
    end
  end

  @impl true
  def add_comment(ref, body) when is_binary(ref) and is_binary(body) do
    with {:ok, cfg} <- Config.resolve() do
      case Epics.project_uuid(ref) do
        {:ok, uuid} ->
          graphql(cfg, Epics.project_comment_mutation(), %{"projectId" => uuid, "body" => body})
          |> extract_success(["projectUpdateCreate"])

        :error ->
          with {:ok, raw_issue} <- fetch(ref) do
            vars = %{"issueId" => raw_issue["id"], "body" => body}

            graphql(cfg, create_comment_mutation(), vars)
            |> extract_success(["commentCreate"])
          end
      end
    end
  end

  @impl true
  def add_remote_link(ref, url, title)
      when is_binary(ref) and is_binary(url) and is_binary(title) do
    with {:ok, cfg} <- Config.resolve() do
      case Epics.project_uuid(ref) do
        {:ok, uuid} ->
          vars = %{"projectId" => uuid, "url" => url, "title" => title}

          graphql(cfg, Epics.project_link_mutation(), vars)
          |> extract_success(["entityExternalLinkCreate"])

        :error ->
          with {:ok, raw_issue} <- fetch(ref) do
            vars = %{"issueId" => raw_issue["id"], "url" => url, "title" => title}

            graphql(cfg, create_attachment_mutation(), vars)
            |> extract_success(["attachmentCreate"])
          end
      end
    end
  end

  @impl true
  def parse_ref(s) when is_binary(s) do
    case String.replace_prefix(s, "linear:", "") do
      "project-" <> _ = project -> validate_project_ref(project)
      bare -> parse_issue_ref(bare)
    end
  end

  def parse_ref(_), do: :error

  defp parse_issue_ref("lin-" <> rest), do: validate_identifier(rest)

  defp parse_issue_ref(s) do
    if String.starts_with?(s, ["http://", "https://"]) do
      case Regex.run(~r{/issue/([A-Z][A-Z0-9]*-\d+)}, s) do
        [_, id] -> {:ok, id}
        _ -> :error
      end
    else
      validate_identifier(s)
    end
  end

  @impl true
  def list_open(opts) when is_list(opts) do
    with {:ok, cfg} <- Config.resolve() do
      filter = build_list_open_filter(cfg, opts)
      vars = %{"filter" => filter, "teamId" => cfg.team_id}

      case graphql(cfg, list_open_query(), vars) |> extract_data(["issues", "nodes"]) do
        {:ok, nodes} when is_list(nodes) ->
          {:ok, Enum.map(nodes, &summarize/1)}

        {:ok, _} ->
          {:ok, []}

        {:error, _} = err ->
          err
      end
    end
  end

  @impl true
  def list_transitions(ref) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, states} <- transition_states(cfg, ref) do
      atoms =
        states
        |> Enum.map(fn %{"type" => type} -> Map.get(@type_to_status, type) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      {:ok, atoms}
    end
  end

  @impl true
  def create(attrs) when is_map(attrs) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, title} <- fetch_title(attrs),
         {:ok, team_id} <- resolve_team_id(cfg) do
      if cfg.epic_mode == :project and epic_attrs?(attrs),
        do: create_project(cfg, team_id, title, attrs),
        else: create_issue(cfg, team_id, title, attrs)
    end
  end

  defp epic_attrs?(attrs), do: pluck(attrs, [:issue_type, "issue_type"]) in [:epic, "epic"]

  defp create_issue(cfg, team_id, title, attrs) do
    with {:ok, input} <- build_create_input(cfg, team_id, title, attrs) do
      case graphql(cfg, create_issue_mutation(), %{"input" => input}) do
        {:ok, %{"data" => %{"issueCreate" => %{"success" => true, "issue" => issue}}}} ->
          {:ok, issue["identifier"]}

        {:ok, %{"data" => %{"issueCreate" => %{"success" => false}}}} ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: nil,
             message: "Linear issueCreate returned success=false",
             raw: nil
           }}

        {:ok, %{"errors" => errors}} ->
          {:error, graphql_error(errors)}

        {:ok, resp} ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: nil,
             message: "unexpected issueCreate response",
             raw: resp
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  # An `epic_mode: "project"` epic: a Linear Project on the configured team.
  # The ref is `"project-<uuid>"`.
  defp create_project(cfg, team_id, title, attrs) do
    input =
      %{"name" => title, "teamIds" => [team_id]}
      |> maybe_put("description", pluck(attrs, [:description, "description"]))

    case graphql(cfg, Epics.project_create_mutation(), %{"input" => input}) do
      {:ok, %{"data" => %{"projectCreate" => %{"success" => true, "project" => %{"id" => uuid}}}}}
      when is_binary(uuid) ->
        {:ok, Epics.project_ref(uuid)}

      {:ok, %{"errors" => [_ | _] = errors}} ->
        {:error, graphql_error(errors)}

      {:ok, resp} ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "Linear projectCreate did not return a project",
           raw: resp
         }}

      {:error, _} = err ->
        err
    end
  end

  @impl true
  def current_user do
    with {:ok, cfg} <- Config.resolve() do
      case graphql(cfg, viewer_query(), %{}) |> extract_data(["viewer"]) do
        {:ok, %{"id" => id}} when is_binary(id) ->
          {:ok, id}

        {:ok, _other} ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: nil,
             message: "Linear viewer query returned no id",
             raw: nil
           }}

        {:error, _} = err ->
          err
      end
    end
  end

  @impl true
  def assignees(%{"assignees" => %{"nodes" => nodes}}) when is_list(nodes) do
    nodes
    |> Enum.flat_map(fn
      %{"id" => id} when is_binary(id) -> [id]
      _ -> []
    end)
    |> Enum.uniq()
  end

  def assignees(_), do: []

  @impl true
  def issue_status(%{"state" => %{"type" => type}}) do
    Map.get(@type_to_status, type, :open)
  end

  def issue_status(_), do: :open

  @impl true
  def extract_title(%{"title" => title}) when is_binary(title) and title != "", do: title
  def extract_title(_), do: "(no title)"

  @impl true
  def extract_description(%{"description" => desc}) when is_binary(desc), do: desc
  def extract_description(_), do: ""

  # Linear priority integers: 0=No priority (unset), 1=Urgent, 2=High,
  # 3=Medium, 4=Low. Map to Wardmast P0..P3; 0 (None) → nil (use default P2).
  # Note: Linear 4 (Low) maps to Wardmast P3, not P4 — Linear has no "Lowest".
  @impl true
  def extract_priority(%{"priority" => 1}), do: {:ok, 0}
  def extract_priority(%{"priority" => 2}), do: {:ok, 1}
  def extract_priority(%{"priority" => 3}), do: {:ok, 2}
  def extract_priority(%{"priority" => 4}), do: {:ok, 3}
  def extract_priority(%{"priority" => 0}), do: nil
  def extract_priority(_), do: nil

  @impl true
  def extract_difficulty(raw_issue) do
    with {:ok, %{estimate_buckets: buckets}} when not is_nil(buckets) <- Config.resolve(),
         pts when is_number(pts) <- Map.get(raw_issue, "estimate") do
      {:ok, points_to_difficulty(buckets, pts)}
    else
      _ -> nil
    end
  end

  @ownership_marker "Wardmast installation:"

  @impl true
  def check_prior_claim(ref) when is_binary(ref) do
    if Epics.project_ref?(ref), do: :ok, else: check_issue_prior_claim(ref)
  end

  defp check_issue_prior_claim(ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, raw_issue} <- fetch(ref) do
      case graphql(cfg, issue_comments_query(), %{"id" => raw_issue["id"]})
           |> extract_data(["issue", "comments", "nodes"]) do
        {:ok, comments} when is_list(comments) ->
          case Enum.find(comments, &String.contains?(&1["body"] || "", @ownership_marker)) do
            nil -> :ok
            %{"body" => body} -> {:error, {:already_claimed, body}}
          end

        _ ->
          :ok
      end
    else
      _ -> :ok
    end
  end

  @impl true
  def signal_claim(ref, task_id, ctx) do
    if Epics.project_ref?(ref), do: :ok, else: signal_issue_claim(ref, task_id, ctx)
  end

  defp signal_issue_claim(
         ref,
         task_id,
         %{
           workspace_name: name,
           workspace_prefix: prefix,
           current_user: user_id,
           host: host
         } = ctx
       ) do
    body = "Claimed as #{task_id} by #{name} (#{prefix}). #{@ownership_marker} #{host}."
    add_comment(ref, body)
    # Ownership on the tracker is never changed unless the claim asked for it (`assign: true`).
    if Map.get(ctx, :assign, false),
      do: ref |> assign_user(user_id) |> Wardmast.Trackers.Tracker.assign_outcome(),
      else: :ok
  end

  # ---- Native epics ---------------------------------------------------------

  # Re-parent an issue under / out of its epic: `issueUpdate` with `parentId`
  # (an issue epic) or `projectId` (a Project epic); `null` detaches. A Project
  # cannot itself be a child.
  @impl true
  def link_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref),
    do: set_parent(child_ref, parent_ref, :link)

  @impl true
  def unlink_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref),
    do: set_parent(child_ref, parent_ref, :unlink)

  defp set_parent(child_ref, parent_ref, mode) do
    if Epics.project_ref?(child_ref) do
      {:error, :not_supported}
    else
      with {:ok, cfg} <- Config.resolve(),
           {:ok, child} <- fetch(child_ref),
           {:ok, input} <- parent_input(child, parent_ref, mode) do
        apply_parent_input(cfg, child, input)
      end
    end
  end

  # `:noop` — an unlink of a child that has since moved to another parent must
  # not detach it from where it now lives.
  defp apply_parent_input(_cfg, _child, :noop), do: :ok

  defp apply_parent_input(cfg, child, input) do
    graphql(cfg, update_issue_mutation_fields(), %{"id" => child["id"], "input" => input})
    |> extract_success(["issueUpdate"])
  end

  defp parent_input(child, parent_ref, mode) do
    case Epics.project_uuid(parent_ref) do
      {:ok, uuid} ->
        project_parent_input(child, uuid, mode)

      :error ->
        issue_parent_input(child, parent_ref, mode)
    end
  end

  defp project_parent_input(_child, uuid, :link), do: {:ok, %{"projectId" => uuid}}

  defp project_parent_input(child, uuid, :unlink) do
    if get_in(child, ["project", "id"]) == uuid,
      do: {:ok, %{"projectId" => nil}},
      else: {:ok, :noop}
  end

  defp issue_parent_input(_child, parent_ref, :link) do
    with {:ok, uuid} <- issue_uuid(parent_ref), do: {:ok, %{"parentId" => uuid}}
  end

  defp issue_parent_input(child, parent_ref, :unlink) do
    if get_in(child, ["parent", "identifier"]) == parent_ref,
      do: {:ok, %{"parentId" => nil}},
      else: {:ok, :noop}
  end

  @doc """
  The tracker-side epic of a fetched issue: its parent issue (`"ENG-10"`); in
  `epic_mode: "project"` its Project (`"project-<uuid>"`) first, then the parent.
  A bare Project is never mirrored in `parent_issue` mode — Projects are
  ordinary planning containers there.
  """
  @impl true
  def epic_for(issue_map) when is_map(issue_map) do
    case Config.resolve() do
      {:ok, %{epic_mode: :project}} ->
        Epics.project_epic(issue_map) || Epics.parent_epic(issue_map)

      _ ->
        Epics.parent_epic(issue_map)
    end
  end

  def epic_for(_), do: nil

  @impl true
  def extract_issue_type(issue_map) when is_map(issue_map) do
    label =
      case Config.resolve() do
        {:ok, cfg} -> cfg.epic_label
        _ -> nil
      end

    Epics.issue_type(issue_map, label)
  end

  def extract_issue_type(_), do: nil

  # Every child of an epic via one flat, paginated `issues(filter:)` — never a
  # nested `children` selection (see `Wardmast.Trackers.Linear.Epics`).
  @impl true
  def search_stories({:epic, ref}) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, filter} <- epic_filter(ref) do
      collect_issue_pages(cfg, filter)
    end
  end

  def search_stories({:query, query}) when is_binary(query) do
    with {:ok, cfg} <- Config.resolve() do
      filter = maybe_filter_team(%{"title" => %{"containsIgnoreCase" => query}}, cfg.team_id)
      collect_issue_pages(cfg, filter)
    end
  end

  defp epic_filter(ref) do
    case {Epics.project_uuid(ref), Epics.uuid?(ref), parse_ref(ref)} do
      {{:ok, uuid}, _, _} -> {:ok, %{"project" => %{"id" => %{"eq" => uuid}}}}
      {_, true, _} -> {:ok, %{"parent" => %{"id" => %{"eq" => ref}}}}
      {_, _, {:ok, identifier}} -> parent_filter(identifier)
      _ -> {:error, invalid_epic_ref(ref)}
    end
  end

  defp parent_filter(identifier) do
    with {:ok, uuid} <- issue_uuid(identifier),
         do: {:ok, %{"parent" => %{"id" => %{"eq" => uuid}}}}
  end

  defp invalid_epic_ref(ref) do
    %Error{
      kind: :validation_failed,
      status: nil,
      message: "not a Linear epic ref: #{inspect(ref)}",
      raw: nil
    }
  end

  @max_pages Epics.max_pages()

  defp collect_issue_pages(cfg, filter), do: collect_issue_pages(cfg, filter, nil, [], 1)

  defp collect_issue_pages(cfg, filter, after_cursor, acc, page) do
    vars = %{"filter" => filter, "after" => after_cursor}

    with {:ok, %{"nodes" => nodes} = conn} when is_list(nodes) <-
           graphql(cfg, Epics.epic_children_query(), vars) |> extract_data(["issues"]) do
      acc = acc ++ Enum.map(nodes, &summarize/1)

      case conn do
        %{"pageInfo" => %{"hasNextPage" => true, "endCursor" => cursor}}
        when is_binary(cursor) and page < @max_pages ->
          collect_issue_pages(cfg, filter, cursor, acc, page + 1)

        _ ->
          {:ok, acc}
      end
    end
  end

  # ---- Internals: Projects (epic_mode: "project") ---------------------------

  defp fetch_project(cfg, uuid) do
    with {:ok, project} <-
           graphql(cfg, Epics.project_query(), %{"id" => uuid}) |> extract_data(["project"]) do
      {:ok, Epics.normalize_project(project)}
    end
  end

  defp fetch_project_statuses(cfg) do
    case graphql(cfg, Epics.project_statuses_query(), %{})
         |> extract_data(["projectStatuses", "nodes"]) do
      {:ok, nodes} when is_list(nodes) -> {:ok, Enum.map(nodes, &Epics.normalize_status/1)}
      {:ok, _} -> {:ok, []}
      {:error, _} = err -> err
    end
  end

  # `status_map` names issue workflow states, so a project is always resolved
  # by `ProjectStatus` type (planned / started / completed).
  defp transition_project(uuid, status) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, raw} <- fetch_project(cfg, uuid),
         {:ok, states} <- fetch_project_statuses(cfg),
         {:ok, state_id} <- resolve_state_id(%{cfg | status_map: %{}}, states, status) do
      case guard_forward(raw, states, status, state_id) do
        :ok -> project_update(cfg, uuid, %{"statusId" => state_id})
        :noop -> :ok
        {:error, _} = err -> err
      end
    end
  end

  @project_fields %{title: "name", description: "description"}

  defp update_project_fields(uuid, fields_map) do
    input =
      for {key, value} <- fields_map,
          atom_key = if(is_atom(key), do: key, else: safe_atom(key)),
          name = Map.get(@project_fields, atom_key),
          into: %{},
          do: {name, value}

    with {:ok, cfg} <- Config.resolve() do
      if map_size(input) == 0, do: :ok, else: project_update(cfg, uuid, input)
    end
  end

  defp project_update(cfg, uuid, input) do
    graphql(cfg, Epics.project_update_mutation(), %{"id" => uuid, "input" => input})
    |> extract_success(["projectUpdate"])
  end

  # ---- Public helpers ------------------------------------------------------

  @doc """
  Convenience: set the active workspace for the current process and run `fun`,
  restoring the previous config when `fun` returns. Mirrors
  `Wardmast.Trackers.GitHub.with_workspace/2`.
  """
  @spec with_workspace(map() | Wardmast.Tasks.Workspace.t(), (-> result)) :: result
        when result: any()
  def with_workspace(workspace_or_config, fun) when is_function(fun, 0) do
    prev = Process.get({Config, :active_workspace_config})
    Config.put_active(workspace_or_config)

    try do
      fun.()
    after
      if prev, do: Config.put_active(prev), else: Config.clear()
    end
  end

  @doc """
  Assign a user (by Linear user ID) to an issue.
  """
  @spec assign_user(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def assign_user(ref, user_id) when is_binary(ref) and is_binary(user_id) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, raw_issue} <- fetch(ref) do
      vars = %{"id" => raw_issue["id"], "assigneeId" => user_id}

      graphql(cfg, assign_user_mutation(), vars)
      |> extract_success(["issueUpdate"])
    end
  end

  defp transition_states(cfg, ref) do
    if Epics.project_ref?(ref) do
      fetch_project_statuses(cfg)
    else
      with {:ok, raw_issue} <- fetch(ref) do
        fetch_team_states(cfg, get_in(raw_issue, ["team", "id"]))
      end
    end
  end

  # ---- Internals: status resolution ---------------------------------------

  defp resolve_state_id(cfg, states, status) do
    target_name = Map.get(cfg.status_map, status)
    preferred_types = Map.get(@status_type_preference, status, [])

    cond do
      is_binary(target_name) and target_name != "" ->
        case Enum.find(states, fn %{"name" => name} -> name == target_name end) do
          %{"id" => id} ->
            {:ok, id}

          nil ->
            {:error,
             %Error{
               kind: :transition_not_found,
               status: nil,
               message:
                 "no Linear state named #{inspect(target_name)} found in team's workflow states " <>
                   "(configured via status_map for #{inspect(status)})",
               raw: nil
             }}
        end

      preferred_types != [] ->
        case find_state_by_types(states, preferred_types) do
          {:ok, id} ->
            {:ok, id}

          :error ->
            {:error,
             %Error{
               kind: :transition_not_found,
               status: nil,
               message:
                 "no Linear state with type in #{inspect(preferred_types)} found " <>
                   "in team's workflow states for tracker status #{inspect(status)}",
               raw: nil
             }}
        end

      true ->
        {:error,
         %Error{
           kind: :transition_not_found,
           status: nil,
           message: "no state mapping for tracker status #{inspect(status)}",
           raw: nil
         }}
    end
  end

  defp find_state_by_types(states, types) do
    Enum.find_value(types, :error, fn type ->
      case Enum.find(states, fn %{"type" => t} -> t == type end) do
        %{"id" => id} -> {:ok, id}
        nil -> nil
      end
    end)
  end

  defp fetch_team_states(cfg, nil) do
    # No team_id — fetch states from the first available team
    case graphql(cfg, all_teams_states_query(), %{}) |> extract_data(["teams", "nodes"]) do
      {:ok, [%{"states" => %{"nodes" => states}} | _]} when is_list(states) ->
        {:ok, states}

      {:ok, []} ->
        {:error,
         %Error{
           kind: :not_found,
           status: nil,
           message: "no teams found in Linear organization",
           raw: nil
         }}

      {:ok, _} ->
        {:ok, []}

      {:error, _} = err ->
        err
    end
  end

  defp fetch_team_states(cfg, team_id) when is_binary(team_id) do
    case graphql(cfg, team_states_query(), %{"teamId" => team_id})
         |> extract_data(["team", "states", "nodes"]) do
      {:ok, states} when is_list(states) -> {:ok, states}
      {:ok, _} -> {:ok, []}
      {:error, _} = err -> err
    end
  end

  # ---- Internals: list_open -----------------------------------------------

  defp build_list_open_filter(cfg, opts) do
    base_filter = %{
      "state" => %{"type" => %{"nin" => ["completed", "cancelled"]}}
    }

    case Keyword.get(opts, :assignee, :viewer) do
      :viewer ->
        Map.put(base_filter, "assignee", %{"isMe" => %{"eq" => true}})

      login when is_binary(login) and login != "" ->
        Map.put(base_filter, "assignee", %{"id" => %{"eq" => login}})

      _ ->
        base_filter
    end
    |> maybe_filter_team(cfg.team_id)
  end

  defp maybe_filter_team(filter, nil), do: filter

  defp maybe_filter_team(filter, team_id) when is_binary(team_id),
    do: Map.put(filter, "team", %{"id" => %{"eq" => team_id}})

  defp summarize(%{"identifier" => identifier} = issue) do
    %{
      ref: identifier,
      title: Map.get(issue, "title", "(no title)"),
      url: Map.get(issue, "url"),
      status: issue_status(issue),
      assignees: assignees(issue),
      raw: issue
    }
  end

  defp summarize(issue) do
    %{
      ref: Map.get(issue, "id", ""),
      title: Map.get(issue, "title", "(no title)"),
      url: Map.get(issue, "url"),
      status: issue_status(issue),
      assignees: assignees(issue),
      raw: issue
    }
  end

  # ---- Internals: create --------------------------------------------------

  defp fetch_title(%{title: title}) when is_binary(title) and title != "", do: {:ok, title}
  defp fetch_title(%{"title" => title}) when is_binary(title) and title != "", do: {:ok, title}

  defp fetch_title(_),
    do:
      {:error,
       %Error{
         kind: :validation_failed,
         status: nil,
         message: "create requires a non-empty :title",
         raw: nil
       }}

  defp resolve_team_id(%{team_id: id}) when is_binary(id) and id != "", do: {:ok, id}

  defp resolve_team_id(cfg) do
    case graphql(cfg, all_teams_states_query(), %{}) |> extract_data(["teams", "nodes"]) do
      {:ok, [%{"id" => id} | _]} when is_binary(id) ->
        {:ok, id}

      {:ok, []} ->
        {:error,
         %Error{
           kind: :not_found,
           status: nil,
           message:
             "no team_id configured and no teams found in Linear organization. " <>
               "Set workspace.config[\"tracker\"][\"config\"][\"team_id\"].",
           raw: nil
         }}

      {:ok, _} ->
        {:error,
         %Error{
           kind: :config_missing,
           status: nil,
           message:
             "team_id not set in Linear config. " <>
               "Set workspace.config[\"tracker\"][\"config\"][\"team_id\"].",
           raw: nil
         }}

      {:error, _} = err ->
        err
    end
  end

  defp build_create_input(cfg, team_id, title, attrs) do
    description = pluck(attrs, [:description, "description"])
    status = pluck(attrs, [:status, "status"]) || :open
    priority = pluck(attrs, [:priority, "priority"])

    input =
      %{"teamId" => team_id, "title" => title}
      |> maybe_put("description", description)
      |> maybe_put_priority(priority)
      |> put_epic_label(cfg, team_id, attrs)
      |> put_parent_link(pluck(attrs, [:parent_ref, "parent_ref"]))

    # Resolve initial state if a status_map entry or type mapping exists
    case resolve_initial_state(cfg, team_id, status) do
      {:ok, state_id} -> {:ok, Map.put(input, "stateId", state_id)}
      {:error, _} -> {:ok, input}
    end
  end

  # Epic issues carry the configured label (`epic_label`). Best-effort: a label
  # that can't be resolved/created is logged and skipped, never fails the create.
  defp put_epic_label(input, %{epic_label: label} = cfg, team_id, attrs) when is_binary(label) do
    with true <- epic_attrs?(attrs),
         {:ok, id} <- resolve_label_id(cfg, team_id, label) do
      Map.put(input, "labelIds", [id])
    else
      {:error, reason} ->
        Logger.warning("Linear: could not label epic #{inspect(label)}: #{inspect(reason)}")
        input

      _ ->
        input
    end
  end

  defp put_epic_label(input, _cfg, _team_id, _attrs), do: input

  defp resolve_label_id(cfg, team_id, label) do
    vars = %{"filter" => %{"name" => %{"eqIgnoreCase" => label}}}

    with {:ok, nodes} <-
           graphql(cfg, Epics.labels_query(), vars) |> extract_data(["issueLabels", "nodes"]) do
      case Enum.find(nodes, &label_in_scope?(&1, team_id)) do
        %{"id" => id} -> {:ok, id}
        nil -> create_label(cfg, team_id, label)
      end
    end
  end

  # Workspace-wide labels have no team; team labels must be this team's.
  defp label_in_scope?(%{"team" => %{"id" => id}}, team_id), do: id == team_id
  defp label_in_scope?(_label, _team_id), do: true

  defp create_label(cfg, team_id, label) do
    vars = %{"input" => %{"name" => label, "teamId" => team_id}}

    graphql(cfg, Epics.label_create_mutation(), vars)
    |> extract_data(["issueLabelCreate", "issueLabel", "id"])
  end

  # Link a new issue under its epic: a project ref → `projectId`; an issue
  # identifier → `parentId` (the parent's UUID). Best-effort — an unresolvable
  # parent is logged and the issue is still created.
  defp put_parent_link(input, parent_ref) when is_binary(parent_ref) and parent_ref != "" do
    case parent_link_input(parent_ref) do
      {:ok, link} ->
        Map.merge(input, link)

      {:error, reason} ->
        Logger.warning("Linear: could not link new issue under #{parent_ref}: #{inspect(reason)}")
        input
    end
  end

  defp put_parent_link(input, _parent_ref), do: input

  defp parent_link_input(parent_ref) do
    case Epics.project_uuid(parent_ref) do
      {:ok, uuid} -> {:ok, %{"projectId" => uuid}}
      :error -> with {:ok, uuid} <- issue_uuid(parent_ref), do: {:ok, %{"parentId" => uuid}}
    end
  end

  defp issue_uuid(ref) do
    case fetch(ref) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, _} -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  defp resolve_initial_state(cfg, team_id, status) do
    with {:ok, states} <- fetch_team_states(cfg, team_id) do
      resolve_state_id(cfg, states, status)
    end
  end

  defp pluck(map, keys) do
    Enum.find_value(keys, fn k ->
      case Map.fetch(map, k) do
        {:ok, v} -> v
        :error -> nil
      end
    end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Outbound inverse of `extract_priority/1`. Linear: 0=No priority, 1=Urgent,
  # 2=High, 3=Medium, 4=Low. Wardmast P0..P3 → 1..4; P4 → 4 (Linear has no
  # lower level than Low).
  defp maybe_put_priority(payload, p) when is_integer(p) and p >= 0 and p <= 4,
    do: Map.put(payload, "priority", min(p + 1, 4))

  defp maybe_put_priority(payload, _), do: payload

  # ---- Internals: field translation ---------------------------------------

  @field_map %{
    title: "title",
    description: "description"
  }

  defp translate_fields(fields_map) do
    Enum.reduce(fields_map, %{}, fn {key, value}, acc ->
      atom_key = if is_atom(key), do: key, else: safe_atom(key)

      case Map.fetch(@field_map, atom_key) do
        {:ok, linear_key} -> Map.put(acc, linear_key, value)
        :error -> acc
      end
    end)
  end

  defp safe_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__unknown__
  end

  # ---- Internals: ref parsing ---------------------------------------------

  # Linear identifiers follow the pattern TEAM-123 where TEAM is 1+ uppercase
  # letters/digits (starting with a letter) and 123 is a positive integer.
  @identifier_re ~r/^[A-Z][A-Z0-9]*-\d+$/

  defp validate_identifier(s) when is_binary(s) do
    if Regex.match?(@identifier_re, s), do: {:ok, s}, else: :error
  end

  defp validate_project_ref(s) do
    if Epics.project_ref?(s), do: {:ok, s}, else: :error
  end

  # ---- Internals: GraphQL -------------------------------------------------

  defp issue_query do
    """
    query Issue($id: String!) {
      issue(id: $id) {
        id
        identifier
        title
        description
        priority
        estimate
        url
        state {
          id
          name
          type
        }
        assignees {
          nodes {
            id
            name
            email
          }
        }
        team {
          id
          key
        }
        parent {
          id
          identifier
          title
          description
        }
        project {
          id
          name
          description
        }
        labels(first: 20) {
          nodes {
            id
            name
          }
        }
        children(first: 1) {
          nodes {
            id
          }
        }
        comments(first: 0) {
          nodes {
            id
          }
        }
      }
    }
    """
  end

  defp issue_comments_query do
    """
    query IssueComments($id: String!) {
      issue(id: $id) {
        comments(first: 50) {
          nodes {
            id
            body
          }
        }
      }
    }
    """
  end

  defp viewer_query do
    """
    query {
      viewer {
        id
        name
        email
      }
    }
    """
  end

  defp team_states_query do
    """
    query TeamStates($teamId: String!) {
      team(id: $teamId) {
        states {
          nodes {
            id
            name
            type
            position
          }
        }
      }
    }
    """
  end

  defp all_teams_states_query do
    """
    query {
      teams {
        nodes {
          id
          key
          name
          states {
            nodes {
              id
              name
              type
              position
            }
          }
        }
      }
    }
    """
  end

  defp list_open_query do
    """
    query ListIssues($filter: IssueFilter) {
      issues(filter: $filter, first: 100) {
        nodes {
          id
          identifier
          title
          url
          state {
            id
            name
            type
          }
          assignees {
            nodes {
              id
              name
              email
            }
          }
        }
      }
    }
    """
  end

  defp update_issue_mutation do
    """
    mutation UpdateIssue($id: String!, $stateId: String!) {
      issueUpdate(id: $id, input: { stateId: $stateId }) {
        success
        issue {
          id
          identifier
          state {
            id
            name
            type
          }
        }
      }
    }
    """
  end

  defp update_issue_mutation_fields do
    """
    mutation UpdateIssueFields($id: String!, $input: IssueUpdateInput!) {
      issueUpdate(id: $id, input: $input) {
        success
        issue {
          id
          identifier
        }
      }
    }
    """
  end

  defp create_issue_mutation do
    """
    mutation CreateIssue($input: IssueCreateInput!) {
      issueCreate(input: $input) {
        success
        issue {
          id
          identifier
        }
      }
    }
    """
  end

  defp create_comment_mutation do
    """
    mutation CreateComment($issueId: String!, $body: String!) {
      commentCreate(input: { issueId: $issueId, body: $body }) {
        success
        comment {
          id
        }
      }
    }
    """
  end

  defp create_attachment_mutation do
    """
    mutation CreateAttachment($issueId: String!, $url: String!, $title: String!) {
      attachmentCreate(input: { issueId: $issueId, url: $url, title: $title }) {
        success
        attachment {
          id
        }
      }
    }
    """
  end

  defp assign_user_mutation do
    """
    mutation AssignUser($id: String!, $assigneeId: String!) {
      issueUpdate(id: $id, input: { assigneeId: $assigneeId }) {
        success
      }
    }
    """
  end

  # ---- Internals: HTTP / GraphQL ------------------------------------------

  # Linear is a single GraphQL endpoint: every call is a POST to `base_url`
  # with no path, so the shared client is configured with an empty path.
  defp client(cfg) do
    Client.new(
      base_url: cfg.base_url,
      headers: headers(cfg),
      errors: error_spec(),
      stub: {:linear_http_stub, @stub_name}
    )
  end

  # Classification needs no request config, so call sites holding only a
  # response can build an error without re-resolving the client.
  defp error_spec do
    ErrorSpec.new(
      module: Error,
      classify_kind: fn status, _body -> kind_for_status(status) end,
      error_message: &error_message/2
    )
  end

  defp graphql(cfg, query, variables) do
    body = %{"query" => query, "variables" => variables}

    cfg
    |> client()
    |> Client.request(:post, "", json: body)
    |> then(&Client.handle_json(error_spec(), &1))
  end

  # Unwrap a successful GraphQL response body along a key path, returning the
  # value at the path or an error if any key is missing or GraphQL errors exist.
  defp extract_data({:ok, %{"errors" => [_ | _] = errors}}, _path) do
    {:error, graphql_error(errors)}
  end

  defp extract_data({:ok, %{"data" => data}}, path) when is_map(data) do
    case get_in(data, path) do
      nil ->
        {:error,
         %Error{
           kind: :graphql_error,
           status: nil,
           message: "GraphQL response missing data at #{inspect(path)}",
           raw: data
         }}

      value ->
        {:ok, value}
    end
  end

  defp extract_data({:ok, resp}, path) do
    {:error,
     %Error{
       kind: :graphql_error,
       status: nil,
       message: "unexpected GraphQL response shape; expected data at #{inspect(path)}",
       raw: resp
     }}
  end

  defp extract_data({:error, _} = err, _path), do: err

  # Check that a mutation response has `success: true`.
  defp extract_success({:ok, %{"errors" => [_ | _] = errors}}, _path) do
    {:error, graphql_error(errors)}
  end

  defp extract_success({:ok, %{"data" => data}}, path) when is_map(data) do
    case get_in(data, path) do
      %{"success" => true} ->
        :ok

      %{"success" => false} ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "Linear mutation at #{inspect(path)} returned success=false",
           raw: get_in(data, path)
         }}

      nil ->
        {:error,
         %Error{
           kind: :graphql_error,
           status: nil,
           message: "GraphQL response missing mutation result at #{inspect(path)}",
           raw: data
         }}

      other ->
        {:error,
         %Error{
           kind: :graphql_error,
           status: nil,
           message: "unexpected mutation result shape",
           raw: other
         }}
    end
  end

  defp extract_success({:ok, resp}, path) do
    {:error,
     %Error{
       kind: :graphql_error,
       status: nil,
       message: "unexpected GraphQL response; expected mutation result at #{inspect(path)}",
       raw: resp
     }}
  end

  defp extract_success({:error, _} = err, _path), do: err

  defp headers(%{token: token}) do
    [
      {"authorization", token},
      {"content-type", "application/json"},
      {"user-agent", "arbiter"}
    ]
  end

  defp graphql_error([%{"message" => msg} | _]) do
    %Error{kind: :graphql_error, status: nil, message: msg, raw: nil}
  end

  defp graphql_error(errors) do
    %Error{kind: :graphql_error, status: nil, message: "GraphQL error", raw: errors}
  end

  defp kind_for_status(400), do: :validation_failed
  defp kind_for_status(401), do: :unauthenticated
  defp kind_for_status(403), do: :forbidden
  defp kind_for_status(404), do: :not_found
  defp kind_for_status(422), do: :validation_failed
  defp kind_for_status(status) when status >= 500 and status < 600, do: :server_error
  defp kind_for_status(_), do: :http

  defp error_message(%{"errors" => [%{"message" => msg} | _]}, _) when is_binary(msg), do: msg
  defp error_message(%{"message" => msg}, _) when is_binary(msg), do: msg
  defp error_message(_, status), do: "HTTP #{status}"

  defp points_to_difficulty(buckets, pts) do
    case Enum.find(buckets, fn {max, _} -> pts <= max end) do
      {_, d} -> d
      nil -> over_ceiling_difficulty(buckets)
    end
  end

  # Points above the top bucket land at D4 ("extreme") — the stock behaviour,
  # and the reason the default table stops at D3: D5 is never reached by an
  # implicit fallthrough. #1519: if an operator explicitly configured a bucket
  # above D4, honour it here too, otherwise a high point count would map
  # *lower* than a smaller one.
  defp over_ceiling_difficulty(buckets) do
    buckets
    |> Enum.map(fn {_, d} -> d end)
    |> Enum.max(fn -> 4 end)
    |> max(4)
  end
end
