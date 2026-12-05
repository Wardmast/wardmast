defmodule Wardmast.Trackers.Gitlab do
  @moduledoc """
  GitLab Issues adapter implementing `Wardmast.Trackers.Tracker`.

  Wraps GitLab's REST API v4 (`https://<host>/api/v4`) for issue
  fetch/create/update/transition flows, so directives can sync to GitLab
  Issues. `create/1` POSTs `/projects/:id/issues` and returns the new issue's
  `iid` as the canonical ref; used by `arb create` to mirror a new task into
  the workspace's GitLab project.

  This is the tracker (issues) half of GitLab support — the merger (MR) half
  lives in `Wardmast.Mergers.Gitlab`. Together they make GitLab a first-class
  provider usable as both `merge.strategy` and `tracker.type`. The design
  deliberately mirrors `Wardmast.Trackers.GitHub`, differing only where the
  GitLab API differs (auth header, issue `iid`, `state_event` transitions,
  numeric assignee IDs).

  ## Active-workspace contract

  The `Tracker` behaviour callbacks take a `ref` (the issue `iid` as a string,
  e.g. `"42"`) with no workspace context. But GitLab needs a host, project,
  token, and a task-status → state/label mapping — all workspace-scoped. We
  resolve those through `Wardmast.Trackers.Gitlab.Config`, exactly as the GitHub
  and Jira adapters do for their backends:

    1. Callers (request middleware, CLI command, scheduler job) call
       `Config.put_active(workspace)` to populate the per-process config.
    2. `Application.get_env(:wardmast, :gitlab_tracker_default_config)` is the
       fallback for tools that run without a workspace context.
    3. With neither, callbacks return `{:error, %Error{kind: :config_missing}}`.

  ## `ref`

  The canonical ref for a project issue is its bare `iid` as a string (`"42"`).
  For a Premium/Ultimate Group Epic Work Item, the canonical ref is
  `"epic-<group>-<iid>"` (e.g. `"epic-acme-12"` or `"epic-acme/sub-12"`).
  Host / project / group come from the resolved workspace config. `parse_ref/1`
  accepts bare numbers, `"epic-<group>-<iid>"`, `"gitlab:"`/`"gl-"`/`"#"`
  prefixes, full issue URLs (`.../-/issues/42`), and group epic / work-item
  URLs (`.../groups/<group>/-/epics/12`, `.../groups/<group>/-/work_items/12`).

  ## Group Epics & Free-tier fallback

  When `group_id` is configured (and `epic_mode` is not `"issue_links"`),
  `create/1` with `issue_type: :epic` creates a Group Epic Work Item via
  GraphQL (`workItemCreate`), and child issues attach via `workItemUpdate`
  (`hierarchyWidget`). On GitLab Free (`403` or missing `"Epic"` work item
  type), or when `group_id` is unset / `epic_mode: "issue_links"`, creation
  falls back seamlessly to a Project Issue labelled `"type: epic"` and child
  linking uses `POST /projects/:id/issues/:iid/links` (`link_type: "relates_to"`).

  ## Auth

  GitLab uses a `PRIVATE-TOKEN` header, and the same token as an
  `Authorization: Bearer` credential. The header GitLab honours depends on the
  token kind: a personal/project access token is accepted in either, but an
  OAuth access token (what the dashboard's device flow stores) is only accepted
  as a Bearer credential. The credentials reference lives in the
  tracker config; `credentials_ref` is the shared small DSL — `"env:NAME"`
  looks up `System.get_env/1`, `"secret:KEY"` reads a workspace secret, and a
  bare string is treated as a literal token.

  ## Identity

  GitLab identifies users by numeric ID for assignment, but by `username` for
  display and filtering. This adapter uses **username** as the canonical
  identity string returned by `current_user/0` and extracted by `assignees/1`
  (mirroring GitHub's login model), and resolves username → numeric ID on
  demand when it must assign an issue (`signal_claim/3`, `create/1`).

  ## Status mapping

  GitLab Issues have only two native states — `opened` and `closed` — so the
  tracker-vocabulary `:in_progress` is expressed as an *opened* issue carrying a
  label (default `"in progress"`). `transition/2`:

    1. Resolves the target status to a `%{state, label}` pair via the
       workspace's `status_map` (see `Wardmast.Trackers.Gitlab.Config`).
    2. Fetches the issue to read its current state + labels.
    3. Swaps the *managed* status labels — adds the target's label and removes
       the other statuses' labels — leaving any unrelated labels untouched.
    4. `PUT`s the issue with the appropriate `state_event` (`close`/`reopen`)
       and the new `labels`.

  ## Tests

  Wired up to `Req.Test`: when
  `Application.get_env(:wardmast, :gitlab_http_stub, false)` is true, every
  request injects `plug: {Req.Test, #{inspect(Wardmast.Trackers.Gitlab.HTTP)}}`.
  This adapter **never** hits a real GitLab endpoint from tests.
  """

  @behaviour Wardmast.Trackers.Tracker

  require Logger

  alias Wardmast.Http.Client
  alias Wardmast.Http.Error, as: ErrorSpec
  alias Wardmast.Mergers.Gitlab.Endpoint
  alias Wardmast.Trackers.Gitlab.{Config, Error}

  @stub_name Wardmast.Trackers.Gitlab.HTTP

  @ownership_marker "Wardmast installation:"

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
  def fetch("epic-" <> _ = ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, group, iid} <- parse_epic_ref_err(ref),
         {:ok, full_path} <- resolve_group_full_path(cfg, group) do
      fetch_work_item(cfg, full_path, iid)
    end
  end

  def fetch(ref) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve() do
      request(cfg, :get, issue_path(ref), [])
      |> handle_json()
    end
  end

  @impl true
  def transition("epic-" <> _ = ref, status) when is_atom(status) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, %{state: target_state}} <- map_status(cfg, status),
         {:ok, wi} <- fetch(ref) do
      current_state = if wi["state"] == "CLOSED", do: "closed", else: "opened"

      if current_state == target_state do
        :ok
      else
        state_event = if target_state == "closed", do: "CLOSE", else: "REOPEN"
        update_work_item(cfg, %{"id" => wi["id"], "stateEvent" => state_event})
      end
    end
  end

  def transition(ref, status) when is_binary(ref) and is_atom(status) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, %{state: state, label: label}} <- map_status(cfg, status),
         {:ok, issue} <- request(cfg, :get, issue_path(ref), []) |> handle_json() do
      if already_in_state?(issue, state, label) do
        :ok
      else
        payload =
          %{"labels" => Enum.join(next_labels(cfg, issue, label), ",")}
          |> maybe_put_state_event(issue, state)

        request(cfg, :put, issue_path(ref), json: payload)
        |> expect_ok()
      end
    end
  end

  @impl true
  def update_fields("epic-" <> _ = ref, fields_map) when is_map(fields_map) do
    with {:ok, cfg} <- Config.resolve() do
      input = translate_work_item_fields(fields_map)

      if input == %{} do
        :ok
      else
        with {:ok, wi_id} <- fetch_work_item_id(cfg, ref) do
          update_work_item(cfg, Map.put(input, "id", wi_id))
        end
      end
    end
  end

  def update_fields(ref, fields_map) when is_binary(ref) and is_map(fields_map) do
    with {:ok, cfg} <- Config.resolve() do
      payload = translate_fields(fields_map)

      if payload == %{} do
        :ok
      else
        request(cfg, :put, issue_path(ref), json: payload)
        |> expect_ok()
      end
    end
  end

  @impl true
  def link_for("epic-" <> _ = ref) do
    base = Config.active_base_url() || "https://#{Config.active_host() || "gitlab.com"}"

    case parse_epic_ref(ref) do
      {:ok, group, iid} -> "#{base}/groups/#{group}/-/epics/#{iid}"
      :error -> "#{base}/groups/#{Config.active_project_id() || "group"}/-/epics/#{ref}"
    end
  end

  def link_for(ref) when is_binary(ref) do
    base = Config.active_base_url() || "https://#{Config.active_host() || "gitlab.com"}"
    project = Config.active_project_id() || "group/project"
    "#{base}/#{project}/-/issues/#{ref}"
  end

  @impl true
  def add_comment(ref, body) when is_binary(ref) and is_binary(body) do
    post_comment(ref, body)
  end

  @impl true
  def add_remote_link(ref, url, title)
      when is_binary(ref) and is_binary(url) and is_binary(title) do
    with {:ok, _cfg} <- Config.resolve() do
      case list_notes(ref) do
        {:ok, notes} ->
          case Enum.find(notes, &String.contains?(&1["body"] || "", url)) do
            nil -> post_remote_link_comment(ref, url, title)
            _existing -> :ok
          end

        {:error, _} ->
          post_remote_link_comment(ref, url, title)
      end
    end
  end

  @impl true
  def parse_ref(s) when is_binary(s) do
    cond do
      String.starts_with?(s, "gitlab:") ->
        s |> String.replace_prefix("gitlab:", "") |> parse_prefixed_ref()

      String.starts_with?(s, "gl-") ->
        s |> String.replace_prefix("gl-", "") |> parse_prefixed_ref()

      String.starts_with?(s, "#") ->
        s |> String.replace_prefix("#", "") |> integer_ref()

      String.starts_with?(s, "epic-") ->
        parse_epic_ref_string(s)

      String.starts_with?(s, "http://") or String.starts_with?(s, "https://") ->
        parse_url_ref(s)

      true ->
        integer_ref(s)
    end
  end

  def parse_ref(_), do: :error

  defp parse_prefixed_ref("epic-" <> _ = ref), do: parse_epic_ref_string(ref)
  defp parse_prefixed_ref(rest), do: integer_ref(rest)

  defp parse_url_ref(url) do
    cond do
      match = Regex.run(~r{/groups/(.+?)/-/(?:epics|work_items)/(\d+)}, url) ->
        [_, group, iid] = match
        with {:ok, n} <- integer_ref(iid), do: {:ok, "epic-#{group}-#{n}"}

      match = Regex.run(~r{/issues/(\d+)}, url) ->
        [_, id] = match
        integer_ref(id)

      true ->
        :error
    end
  end

  @impl true
  def list_open(opts) when is_list(opts) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, username} <- resolve_assignee(opts) do
      case fetch_assigned_open_issues(cfg, username) do
        {:ok, issues} -> {:ok, Enum.map(issues, &summarize/1)}
        {:error, _} = err -> err
      end
    end
  end

  @impl true
  def list_transitions("epic-" <> _ = ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, _wi} <- fetch(ref) do
      statuses =
        [:open, :in_progress, :closed]
        |> Enum.filter(&Map.has_key?(cfg.status_map, &1))

      {:ok, statuses}
    end
  end

  def list_transitions(ref) when is_binary(ref) do
    # GitLab imposes no transition state machine — an issue can move to any of
    # the mapped statuses at any time — so we validate the ref exists, then
    # return every tracker status the workspace knows how to map.
    with {:ok, cfg} <- Config.resolve(),
         {:ok, _issue} <- request(cfg, :get, issue_path(ref), []) |> handle_json() do
      statuses =
        [:open, :in_progress, :closed]
        |> Enum.filter(&Map.has_key?(cfg.status_map, &1))

      {:ok, statuses}
    end
  end

  @impl true
  def create(attrs) when is_map(attrs) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, title} <- fetch_title(attrs) do
      if group_epic_enabled?(cfg, attrs) do
        create_group_epic_with_fallback(cfg, attrs, title)
      else
        create_project_issue(cfg, attrs, title)
      end
    end
  end

  @impl true
  def link_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref) do
    set_parent(child_ref, parent_ref, :link)
  end

  @impl true
  def unlink_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref) do
    set_parent(child_ref, parent_ref, :unlink)
  end

  # ---- Tracker behaviour: claim callbacks ------------------------------------

  @impl true
  def current_user, do: viewer_username()

  @impl true
  def assignees(issue_map), do: assignee_usernames(issue_map)

  @impl true
  def issue_status(%{"state" => state}) when state in ["closed", "CLOSED"], do: :closed
  def issue_status(_), do: :open

  @impl true
  def extract_title(%{"title" => title}) when is_binary(title) and title != "", do: title
  def extract_title(_), do: "(no title)"

  @impl true
  def extract_description(%{"description" => body}) when is_binary(body), do: body

  def extract_description(%{"widgets" => widgets}) when is_list(widgets) do
    Enum.find_value(widgets, "", fn
      %{"type" => "DESCRIPTION", "description" => desc} when is_binary(desc) -> desc
      %{"description" => desc} when is_binary(desc) -> desc
      _ -> nil
    end)
  end

  def extract_description(_), do: ""

  @issue_type_labels %{
    "bug" => :bug,
    "defect" => :bug,
    "feature" => :feature,
    "enhancement" => :feature,
    "chore" => :chore,
    "maintenance" => :chore,
    "epic" => :epic,
    "task" => :task,
    "research" => :research,
    "decision" => :decision
  }

  @impl true
  def extract_issue_type(issue_map) when is_map(issue_map) do
    case work_item_type_name(issue_map) do
      "epic" -> {:ok, :epic}
      "bug" -> {:ok, :bug}
      _ -> extract_issue_type_from_labels(issue_map)
    end
  end

  def extract_issue_type(_), do: nil

  defp work_item_type_name(%{"workItemType" => %{"name" => name}}) when is_binary(name),
    do: String.downcase(String.trim(name))

  defp work_item_type_name(%{"issue_type" => name}) when is_binary(name),
    do: String.downcase(String.trim(name))

  defp work_item_type_name(_), do: nil

  defp extract_issue_type_from_labels(issue_map) do
    names = label_names(issue_map)

    case Enum.find_value(names, &match_explicit_issue_type_label/1) ||
           Enum.find_value(names, &match_bare_issue_type_label/1) do
      nil -> nil
      type -> {:ok, type}
    end
  end

  defp match_explicit_issue_type_label(name) do
    case name |> String.trim() |> String.downcase() do
      "type: " <> rest -> Map.get(@issue_type_labels, rest)
      _ -> nil
    end
  end

  defp match_bare_issue_type_label(name) do
    case name |> String.trim() |> String.downcase() do
      "type: " <> _rest ->
        nil

      normalized ->
        type = Map.get(@issue_type_labels, normalized)
        if Wardmast.Tasks.Issue.no_pr_type?(type), do: nil, else: type
    end
  end

  # Parse "priority: N" label written by create/1 for round-trip stability.
  @impl true
  def extract_priority(issue_map) do
    issue_map
    |> label_names()
    |> Enum.find_value(fn
      "priority: " <> rest -> parse_priority_label(rest)
      _ -> nil
    end)
  end

  # Parse "difficulty: N" label — no outbound create uses this label today,
  # but the inbound path honours it if someone adds it manually.
  @impl true
  def extract_difficulty(issue_map) do
    issue_map
    |> label_names()
    |> Enum.find_value(fn
      "difficulty: " <> rest -> parse_difficulty_label(rest)
      _ -> nil
    end)
  end

  defp parse_priority_label(rest) do
    case Integer.parse(rest) do
      {n, ""} when n >= 0 and n <= 4 -> {:ok, n}
      _ -> nil
    end
  end

  # #1519: the difficulty scale runs to D5 while priority stays P0..P4, so the
  # two labels no longer share a ceiling. A hand-added `difficulty: 5` label is
  # exactly the deliberate operator escalation the flagship rung exists for —
  # same reasoning as `GitHub.extract_difficulty/1`.
  defp parse_difficulty_label(rest) do
    case Integer.parse(rest) do
      {n, ""} when n >= 0 and n <= 5 -> {:ok, n}
      _ -> nil
    end
  end

  @impl true
  def check_prior_claim(ref) do
    case list_notes(ref) do
      {:ok, notes} ->
        case Enum.find(notes, &String.contains?(&1["body"] || "", @ownership_marker)) do
          nil -> :ok
          %{"body" => body} -> {:error, {:already_claimed, body}}
        end

      {:error, _} ->
        :ok
    end
  end

  @impl true
  def signal_claim(
        ref,
        task_id,
        %{
          workspace_name: name,
          workspace_prefix: prefix,
          current_user: username,
          host: host
        } = ctx
      ) do
    body =
      "Claimed as #{task_id} by #{name} (#{prefix}). #{@ownership_marker} #{host}."

    post_comment(ref, body)
    # Ownership on the tracker is never changed unless the claim asked for it (`assign: true`).
    if Map.get(ctx, :assign, false),
      do: ref |> assign_user(username) |> Wardmast.Trackers.Tracker.assign_outcome(),
      else: :ok
  end

  @impl true
  def search_by_title(title) when is_binary(title) do
    with {:ok, cfg} <- Config.resolve() do
      params = [search: title, in: "title", state: "opened", per_page: 25]

      case request(cfg, :get, "/issues", params: params) do
        {:ok, %Req.Response{status: status, body: items}}
        when status in 200..299 and is_list(items) ->
          norm = normalize_title(title)

          matches =
            items
            |> Enum.filter(fn item -> normalize_title(Map.get(item, "title", "")) == norm end)
            |> Enum.map(&summarize/1)

          {:ok, matches}

        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          {:ok, []}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, http_error(status, body)}

        {:error, exception} ->
          {:error, transport_error(exception)}
      end
    end
  end

  @impl true
  def search_stories({:epic, epic_ref}) when is_binary(epic_ref) do
    with {:ok, cfg} <- Config.resolve() do
      case parse_epic_ref(epic_ref) do
        {:ok, group, iid} ->
          search_work_item_children(cfg, group, iid)

        :error ->
          search_bare_epic_children(cfg, epic_ref)
      end
    end
  end

  def search_stories({:query, query}) when is_binary(query) do
    with {:ok, cfg} <- Config.resolve() do
      case paginate(cfg, "/issues", params: [search: query, per_page: 100]) do
        {:ok, issues} -> {:ok, Enum.map(issues, &summarize/1)}
        {:error, _} = err -> err
      end
    end
  end

  @impl true
  def epic_for(%{"widgets" => widgets}) when is_list(widgets) do
    case hierarchy_parent(widgets) do
      %{"iid" => _} = parent -> epic_from_work_item_parent(parent)
      _ -> nil
    end
  end

  def epic_for(%{"epic" => %{"iid" => _} = epic}) do
    epic_from_rest_epic(epic)
  end

  def epic_for(%{"iid" => iid} = issue_map) do
    if extract_issue_type(issue_map) == {:ok, :epic} do
      nil
    else
      lookup_epic_for_issue(to_string(iid))
    end
  end

  def epic_for(_), do: nil

  # ---- Public helpers ------------------------------------------------------

  @doc """
  Convenience: set the active workspace for the current process and run `fun`,
  restoring the previous config when `fun` returns. Useful in tests and
  one-shot scripts. Mirrors `Wardmast.Trackers.GitHub.with_workspace/2`.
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
  Returns the authenticated user's username (the "viewer") associated with the
  active workspace's token. Used by `arb claim` and `arb sync` to enforce
  assignment-as-claim: a task is only created for an issue assigned to *this*
  workspace's GitLab user.
  """
  @spec viewer_username() :: {:ok, String.t()} | {:error, Error.t()}
  def viewer_username do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, %{"username" => username}} when is_binary(username) <-
           root_request(cfg, :get, "/user", []) |> handle_json() do
      {:ok, username}
    else
      {:ok, _other} ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "GET /user returned no username",
           raw: nil
         }}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Post a note (comment) on a GitLab issue or Group Epic Work Item.
  """
  @spec post_comment(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def post_comment("epic-" <> _ = ref, body) when is_binary(body) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, wi_id} <- fetch_work_item_id(cfg, ref) do
      create_work_item_note(cfg, wi_id, body)
    end
  end

  def post_comment(ref, body) when is_binary(ref) and is_binary(body) do
    with {:ok, cfg} <- Config.resolve() do
      request(cfg, :post, issue_path(ref) <> "/notes", json: %{"body" => body})
      |> expect_ok()
    end
  end

  @doc """
  List notes (comments) on a GitLab issue or Group Epic Work Item.
  """
  @spec list_notes(String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_notes("epic-" <> _ = ref) do
    with {:ok, wi} <- fetch(ref) do
      {:ok, extract_work_item_notes(wi)}
    end
  end

  def list_notes(ref) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve() do
      request(cfg, :get, issue_path(ref) <> "/notes", params: [per_page: 100])
      |> handle_json()
    end
  end

  @doc """
  Assign a user (by username) to a GitLab issue or Group Epic Work Item.
  Non-fatal: callers should treat errors as soft failures (assignment requires
  project/group membership).

  GitLab assignment is by numeric user ID, so the username is resolved to an ID
  first via `GET /users?username=`.
  """
  @spec assign_user(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def assign_user("epic-" <> _ = ref, username) when is_binary(username) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, wi_id} <- fetch_work_item_id(cfg, ref),
         {:ok, user_id} <- resolve_user_id(cfg, username) do
      update_work_item(cfg, %{
        "id" => wi_id,
        "assigneesWidget" => %{"assigneeIds" => ["gid://gitlab/User/#{user_id}"]}
      })
    end
  end

  def assign_user(ref, username) when is_binary(ref) and is_binary(username) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, user_id} <- resolve_user_id(cfg, username) do
      request(cfg, :put, issue_path(ref), json: %{"assignee_ids" => [user_id]})
      |> expect_ok()
    end
  end

  @doc """
  Extracts assignee usernames from a fetched issue map. Tolerant of GitLab's
  two shapes: `"assignees"` (a list of user maps) and the legacy `"assignee"`
  (a single user map).
  """
  @spec assignee_usernames(map()) :: [String.t()]
  def assignee_usernames(%{"assignees" => list}) when is_list(list) do
    list
    |> Enum.flat_map(fn
      %{"username" => username} when is_binary(username) -> [username]
      _ -> []
    end)
    |> Enum.uniq()
  end

  def assignee_usernames(%{"assignee" => %{"username" => username}}) when is_binary(username),
    do: [username]

  def assignee_usernames(%{"widgets" => widgets}) when is_list(widgets) do
    Enum.find_value(widgets, [], fn
      %{"type" => "ASSIGNEES", "assignees" => %{"nodes" => nodes}} when is_list(nodes) ->
        nodes
        |> Enum.flat_map(fn
          %{"username" => username} when is_binary(username) -> [username]
          _ -> []
        end)
        |> Enum.uniq()

      _ ->
        nil
    end)
  end

  def assignee_usernames(_), do: []

  # ---- Internals: create --------------------------------------------------

  defp group_epic_enabled?(%{epic_mode: :auto, group_id: gid}, attrs)
       when is_binary(gid) and gid != "",
       do: epic_create?(attrs)

  defp group_epic_enabled?(_cfg, _attrs), do: false

  defp epic_create?(attrs) do
    case normalize_issue_type_str(pluck(attrs, [:issue_type, "issue_type"])) do
      "epic" -> true
      _ -> false
    end
  end

  defp create_group_epic_with_fallback(cfg, attrs, title) do
    case create_group_epic(cfg, attrs, title) do
      {:ok, ref} ->
        {:ok, ref}

      {:error, reason} ->
        if fallback_worthy_error?(reason) do
          Logger.info(
            "Gitlab: Group Epic Work Item unavailable (#{inspect(reason)}); " <>
              "falling back to Project Issue with \"type: epic\" label"
          )

          create_project_issue(cfg, attrs, title)
        else
          {:error, reason}
        end
    end
  end

  defp create_group_epic(cfg, attrs, title) do
    with {:ok, group_path} <- resolve_group_full_path(cfg, cfg.group_id),
         {:ok, type_id} <- fetch_epic_work_item_type_id(cfg, group_path),
         {:ok, wi} <- create_epic_work_item(cfg, group_path, type_id, attrs, title),
         :ok <- maybe_close_created_work_item(cfg, wi["id"], attrs) do
      ref = "epic-#{group_path}-#{wi["iid"]}"
      maybe_attach_created_parent(ref, attrs)
      {:ok, ref}
    end
  end

  defp create_project_issue(cfg, attrs, title) do
    payload = build_create_payload(cfg, attrs, title)

    case request(cfg, :post, "/issues", json: payload) do
      {:ok, %Req.Response{status: status, body: %{"iid" => iid}}}
      when status in 200..299 and is_integer(iid) ->
        ref = Integer.to_string(iid)
        maybe_attach_created_parent(ref, attrs)
        {:ok, ref}

      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: status,
           message: "GitLab create response missing \"iid\"",
           raw: body
         }}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, http_error(status, body)}

      {:error, exception} ->
        {:error, transport_error(exception)}
    end
  end

  defp maybe_attach_created_parent(child_ref, attrs) do
    case pluck(attrs, [:parent_ref, "parent_ref"]) do
      parent_ref when is_binary(parent_ref) and parent_ref != "" ->
        case link_parent(child_ref, parent_ref) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Gitlab: created #{child_ref} but failed to link parent #{parent_ref}: #{inspect(reason)}"
            )
        end

      _ ->
        :ok
    end
  end

  defp maybe_close_created_work_item(cfg, wi_id, attrs) when is_binary(wi_id) do
    case pluck(attrs, [:status, "status"]) do
      :closed -> update_work_item(cfg, %{"id" => wi_id, "stateEvent" => "CLOSE"})
      "closed" -> update_work_item(cfg, %{"id" => wi_id, "stateEvent" => "CLOSE"})
      _ -> :ok
    end
  end

  defp maybe_close_created_work_item(_cfg, _wi_id, _attrs), do: :ok

  defp fallback_worthy_error?(:epic_type_missing), do: true
  defp fallback_worthy_error?(%Error{kind: :forbidden}), do: true

  defp fallback_worthy_error?(%Error{kind: kind, message: msg})
       when kind in [:graphql_error, :validation_failed] and is_binary(msg) do
    Regex.match?(
      ~r/(forbidden|403|permission|not authorized|unauthorized|not available|license|tier|plan|epic.*not.*(support|avail|found|enabled))/i,
      msg
    )
  end

  defp fallback_worthy_error?(_), do: false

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

  # Map task-domain attrs onto GitLab's POST /projects/:id/issues body. `title`
  # is required; `description` and `labels` are optional — we skip them when
  # the caller didn't supply them. Labels are a merged set of: the
  # initial-status label from the workspace status_map, a `"priority: N"`
  # label when `:priority` is set, and a `"type: T"` label when `:issue_type`
  # is set (comma-joined, as GitLab expects).
  defp build_create_payload(cfg, attrs, title) do
    description = pluck(attrs, [:description, "description"])
    status = pluck(attrs, [:status, "status"]) || :open
    priority = pluck(attrs, [:priority, "priority"])
    issue_type = pluck(attrs, [:issue_type, "issue_type"])

    %{"title" => title}
    |> maybe_put("description", description)
    |> maybe_put_labels(cfg, status, priority, issue_type)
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

  # Merge labels from three sources into a single comma-joined string, GitLab's
  # expected `labels` param format. Only sets "labels" if there is at least one.
  # Pre-existing complexity 11 — baselined when bd-4x2yhq first
  # wired Credo up. Thresholds stay at the tool's own default so new
  # code is held to it; see the note in .credo.exs.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp maybe_put_labels(payload, cfg, status, priority, issue_type) do
    status_label =
      case Map.get(cfg.status_map, status) do
        %{label: label} when is_binary(label) and label != "" -> [label]
        _ -> []
      end

    priority_label =
      case priority do
        p when is_integer(p) -> ["priority: #{p}"]
        _ -> []
      end

    type_label =
      case normalize_issue_type_str(issue_type) do
        t when is_binary(t) and t != "" -> ["type: #{t}"]
        _ -> []
      end

    case status_label ++ priority_label ++ type_label do
      [] -> payload
      labels -> Map.put(payload, "labels", Enum.join(labels, ","))
    end
  end

  # ---- Internals: user resolution -----------------------------------------

  # Resolve a username (a purely numeric one is taken as the id) to a GitLab user id.
  defp resolve_user_id(cfg, username) when is_binary(username) do
    case Integer.parse(username) do
      {id, ""} ->
        {:ok, id}

      _ ->
        case root_request(cfg, :get, "/users", params: [username: username]) |> handle_json() do
          {:ok, [%{"id" => id} | _]} when is_integer(id) ->
            {:ok, id}

          {:ok, _} ->
            {:error,
             %Error{
               kind: :not_found,
               status: nil,
               message: "GitLab user #{inspect(username)} not found",
               raw: nil
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  # ---- Internals: list_open / pagination ---------------------------------

  # Resolve the assignee opt to a concrete GitLab username. Default (`:viewer`)
  # asks GitLab for the token's authenticated user.
  defp resolve_assignee(opts) do
    case Keyword.get(opts, :assignee, :viewer) do
      :viewer ->
        viewer_username()

      username when is_binary(username) and username != "" ->
        {:ok, username}

      other ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "list_open: invalid :assignee option #{inspect(other)}",
           raw: nil
         }}
    end
  end

  # Paginated fetch of open issues assigned to the given username. GitLab
  # supports `assignee_username`; we walk the `x-next-page` header until
  # exhausted so workspaces with >100 assigned issues come back complete.
  defp fetch_assigned_open_issues(cfg, username) do
    params = [assignee_username: username, state: "opened", per_page: 100]
    paginate(cfg, "/issues", params: params)
  end

  # Cap pages so a runaway response can't hammer the API. 50 pages × 100/page
  # = 5,000 issues, well above any human's claimable backlog.
  @max_pages 50

  defp paginate(cfg, path, req_opts) do
    Client.paginate(project_client(cfg), path, req_opts,
      max_pages: @max_pages,
      next_page: &next_page/3
    )
  end

  # GitLab paginates with an `x-next-page` header carrying the next page number
  # (empty when there is no next page). We thread it back into the same params
  # on the same path.
  defp next_page(headers, path, req_opts) do
    case header_value(headers, "x-next-page") do
      v when is_binary(v) and v != "" ->
        params = Keyword.get(req_opts, :params, [])
        {path, [params: Keyword.put(params, :page, v)]}

      _ ->
        nil
    end
  end

  defp header_value(headers, key) when is_map(headers) do
    case Map.get(headers, key) do
      [v | _] when is_binary(v) -> v
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp header_value(headers, key) when is_list(headers) do
    Enum.find_value(headers, fn
      {k, v} -> if String.downcase(to_string(k)) == key, do: v
      _ -> nil
    end)
  end

  defp header_value(_, _), do: nil

  # Normalizes a raw issue payload into a Tracker.summary.
  defp summarize(%{"iid" => iid} = issue) do
    %{
      ref: to_string(iid),
      title: title_or_default(issue),
      url: Map.get(issue, "web_url"),
      status: status_for(issue),
      assignees: assignee_usernames(issue),
      raw: issue
    }
  end

  defp title_or_default(%{"title" => title}) when is_binary(title) and title != "", do: title
  defp title_or_default(_), do: "(no title)"

  # An "in progress" issue is an opened issue carrying one of the in_progress
  # labels in the workspace's status_map. Anything else opened is :open;
  # anything closed is :closed.
  defp status_for(%{"state" => state}) when state in ["closed", "CLOSED"], do: :closed

  defp status_for(issue) do
    cfg = active_status_map()

    in_progress_label =
      case Map.get(cfg, :in_progress) do
        %{label: label} when is_binary(label) -> label
        _ -> nil
      end

    if in_progress_label && in_progress_label in label_names(issue) do
      :in_progress
    else
      :open
    end
  end

  defp active_status_map do
    case Config.resolve() do
      {:ok, %{status_map: map}} -> map
      _ -> %{}
    end
  end

  # ---- Internals: status / labels -----------------------------------------

  defp map_status(%{status_map: map}, status) do
    case Map.fetch(map, status) do
      {:ok, %{state: state} = entry} when state in ["opened", "closed"] ->
        {:ok, entry}

      _ ->
        {:error,
         %Error{
           kind: :transition_not_found,
           status: nil,
           message: "no GitLab state mapped for tracker status #{inspect(status)}",
           raw: nil
         }}
    end
  end

  # Returns true when the issue is already in the desired target state and has
  # the correct label (or no label is needed). Skipping the PUT in this case
  # prevents redundant API calls when concurrent close actions race.
  defp already_in_state?(issue, target_state, target_label) do
    Map.get(issue, "state") == target_state and
      (target_label == nil or target_label in label_names(issue))
  end

  # GitLab moves state via the `state_event` param, not by setting `state`.
  # Only include it when the issue must actually change state.
  defp maybe_put_state_event(payload, issue, target_state) do
    case {Map.get(issue, "state"), target_state} do
      {same, same} -> payload
      {_, "closed"} -> Map.put(payload, "state_event", "close")
      {_, "opened"} -> Map.put(payload, "state_event", "reopen")
      _ -> payload
    end
  end

  # Labels the adapter owns: every label named in the status_map. On a
  # transition we strip all of these, then add back the target's label — so an
  # issue never carries two status labels at once, and labels the adapter didn't
  # set are preserved.
  defp next_labels(cfg, issue, target_label) do
    managed =
      cfg.status_map
      |> Map.values()
      |> Enum.map(& &1.label)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    kept =
      issue
      |> label_names()
      |> Enum.reject(&MapSet.member?(managed, &1))

    case target_label do
      nil -> Enum.uniq(kept)
      label -> Enum.uniq(kept ++ [label])
    end
  end

  # GitLab returns issue labels as a list of strings; tolerate the map shape
  # (`%{"name" => ...}`) and WorkItem `LABELS` widgets too.
  defp label_names(%{"labels" => labels}) when is_list(labels) do
    Enum.flat_map(labels, fn
      name when is_binary(name) -> [name]
      %{"name" => name} when is_binary(name) -> [name]
      %{"title" => name} when is_binary(name) -> [name]
      _ -> []
    end)
  end

  defp label_names(%{"widgets" => widgets}) when is_list(widgets) do
    Enum.find_value(widgets, [], fn
      %{"type" => "LABELS", "labels" => %{"nodes" => nodes}} when is_list(nodes) ->
        Enum.flat_map(nodes, fn
          %{"title" => name} when is_binary(name) -> [name]
          %{"name" => name} when is_binary(name) -> [name]
          _ -> []
        end)

      _ ->
        nil
    end)
  end

  defp label_names(_), do: []

  # ---- Internals: field translation ---------------------------------------

  # Task-domain field keys -> GitLab issue attributes.
  @field_map %{
    title: "title",
    description: "description"
  }

  defp translate_fields(fields_map) do
    Enum.reduce(fields_map, %{}, fn {key, value}, acc ->
      atom_key = if is_atom(key), do: key, else: safe_atom(key)

      case Map.fetch(@field_map, atom_key) do
        {:ok, gl_key} -> Map.put(acc, gl_key, value)
        :error -> acc
      end
    end)
  end

  defp safe_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> :__unknown__
  end

  # ---- Internals: ref parsing / helpers -----------------------------------

  defp integer_ref(s) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> {:ok, Integer.to_string(n)}
      _ -> :error
    end
  end

  defp parse_epic_ref("epic-" <> _ = ref) do
    case Regex.run(~r/^epic-(.+)-(\d+)$/, ref) do
      [_, group, iid] when group != "" ->
        with {:ok, n} <- integer_ref(iid), do: {:ok, group, n}

      _ ->
        :error
    end
  end

  defp parse_epic_ref(_), do: :error

  defp parse_epic_ref_string(ref) do
    case parse_epic_ref(ref) do
      {:ok, group, iid} -> {:ok, "epic-#{group}-#{iid}"}
      :error -> :error
    end
  end

  defp issue_path(ref), do: "/issues/#{ref}"

  defp normalize_issue_type_str(t) when is_atom(t) and not is_nil(t),
    do: t |> Atom.to_string() |> String.downcase()

  defp normalize_issue_type_str(t) when is_binary(t) do
    case String.trim(t) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_issue_type_str(_), do: nil

  defp parse_epic_ref_err(ref) do
    case parse_epic_ref(ref) do
      {:ok, group, iid} ->
        {:ok, group, iid}

      :error ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "invalid GitLab epic ref #{inspect(ref)}",
           raw: nil
         }}
    end
  end

  # ---- Internals: parent linking (Work Items GraphQL + REST issue links) ---

  defp set_parent(child_ref, "epic-" <> _ = parent_ref, mode) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, _, _} <- parse_epic_ref_err_or_not_supported(parent_ref),
         {:ok, child_gid} <- fetch_work_item_id(cfg, child_ref),
         {:ok, parent_id_val} <- parent_gid_for_mode(cfg, parent_ref, mode) do
      update_work_item(cfg, %{
        "id" => child_gid,
        "hierarchyWidget" => %{"parentId" => parent_id_val}
      })
    end
  end

  defp set_parent("epic-" <> _, _parent_ref, _mode), do: {:error, :not_supported}

  defp set_parent(child_ref, parent_ref, mode) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, child_iid} <- integer_ref_or_not_supported(child_ref),
         {:ok, parent_iid} <- integer_ref_or_not_supported(parent_ref) do
      case mode do
        :link -> link_project_issues(cfg, child_iid, parent_iid)
        :unlink -> unlink_project_issues(cfg, child_iid, parent_iid)
      end
    end
  end

  defp parse_epic_ref_err_or_not_supported(ref) do
    case parse_epic_ref(ref) do
      {:ok, group, iid} -> {:ok, group, iid}
      :error -> {:error, :not_supported}
    end
  end

  defp integer_ref_or_not_supported(ref) do
    case integer_ref(ref) do
      {:ok, _} = ok -> ok
      :error -> {:error, :not_supported}
    end
  end

  defp parent_gid_for_mode(_cfg, _parent_ref, :unlink), do: {:ok, nil}
  defp parent_gid_for_mode(cfg, parent_ref, :link), do: fetch_work_item_id(cfg, parent_ref)

  defp link_project_issues(cfg, child_iid, parent_iid) do
    payload = %{
      "target_project_id" => cfg.project_id,
      "target_issue_iid" => parent_iid,
      "link_type" => "relates_to"
    }

    case request(cfg, :post, "/issues/#{child_iid}/links", json: payload) do
      {:ok, %Req.Response{status: status}} when status in 200..299 or status == 409 ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, http_error(status, body)}

      {:error, exception} ->
        {:error, transport_error(exception)}
    end
  end

  defp unlink_project_issues(cfg, child_iid, parent_iid) do
    with {:ok, links} <- fetch_issue_links(cfg, child_iid) do
      case Enum.find(links, &(to_string(&1["iid"]) == parent_iid)) do
        %{"issue_link_id" => link_id} ->
          request(cfg, :delete, "/issues/#{child_iid}/links/#{link_id}", [])
          |> expect_ok()

        _ ->
          :ok
      end
    end
  end

  defp fetch_issue_links(cfg, issue_iid) do
    case request(cfg, :get, "/issues/#{issue_iid}/links", []) |> handle_json() do
      {:ok, links} when is_list(links) -> {:ok, links}
      {:ok, _} -> {:ok, []}
      {:error, _} = err -> err
    end
  end

  # ---- Internals: Work Items GraphQL --------------------------------------

  defp resolve_group_full_path(cfg, group) when is_binary(group) do
    if Regex.match?(~r/^\d+$/, group) do
      case root_request(cfg, :get, "/groups/#{group}", []) |> handle_json() do
        {:ok, %{"full_path" => fp}} when is_binary(fp) and fp != "" ->
          {:ok, fp}

        {:ok, body} ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: nil,
             message: "GET /groups/#{group} missing full_path",
             raw: body
           }}

        {:error, _} = err ->
          err
      end
    else
      {:ok, group}
    end
  end

  defp resolve_project_full_path(cfg) do
    if Regex.match?(~r/^\d+$/, cfg.project_id) do
      case request(cfg, :get, "", []) |> handle_json() do
        {:ok, %{"path_with_namespace" => path}} when is_binary(path) and path != "" ->
          {:ok, path}

        {:ok, body} ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: nil,
             message: "GET /projects/#{cfg.project_id} missing path_with_namespace",
             raw: body
           }}

        {:error, _} = err ->
          err
      end
    else
      {:ok, cfg.project_id}
    end
  end

  defp fetch_epic_work_item_type_id(cfg, group_full_path) do
    with {:ok, namespace} <-
           cfg
           |> graphql(work_item_types_query(), %{"fullPath" => group_full_path})
           |> extract_graphql_data(["namespace"]) do
      nodes = get_in(namespace, ["workItemTypes", "nodes"]) || []

      case Enum.find(nodes, fn
             %{"name" => name, "id" => id} when is_binary(name) and is_binary(id) ->
               String.downcase(String.trim(name)) == "epic"

             _ ->
               false
           end) do
        %{"id" => type_id} -> {:ok, type_id}
        nil -> {:error, :epic_type_missing}
      end
    end
  end

  defp create_epic_work_item(cfg, group_full_path, type_id, attrs, title) do
    description = pluck(attrs, [:description, "description"])

    input =
      %{
        "namespacePath" => group_full_path,
        "workItemTypeId" => type_id,
        "title" => title
      }
      |> maybe_put_description_widget(description)

    case cfg
         |> graphql(work_item_create_mutation(), %{"input" => input})
         |> extract_graphql_mutation("workItemCreate") do
      {:ok, %{"workItem" => %{"id" => _, "iid" => _} = wi}} ->
        {:ok, wi}

      {:ok, other} ->
        {:error,
         %Error{
           kind: :graphql_error,
           status: nil,
           message: "GitLab workItemCreate response missing workItem",
           raw: other
         }}

      {:error, _} = err ->
        err
    end
  end

  defp fetch_work_item(cfg, full_path, iid) do
    with {:ok, namespace} <-
           cfg
           |> graphql(work_item_query(), %{"fullPath" => full_path, "iid" => to_string(iid)})
           |> extract_graphql_data(["namespace"]) do
      case Map.get(namespace, "workItem") do
        %{} = wi ->
          {:ok, wi}

        nil ->
          {:error,
           %Error{
             kind: :not_found,
             status: 404,
             message: "GitLab work item #{full_path}##{iid} not found",
             raw: nil
           }}
      end
    end
  end

  defp fetch_work_item_id(cfg, "epic-" <> _ = ref) do
    with {:ok, group, iid} <- parse_epic_ref_err(ref),
         {:ok, full_path} <- resolve_group_full_path(cfg, group) do
      fetch_work_item_id_in_namespace(cfg, full_path, iid)
    end
  end

  defp fetch_work_item_id(cfg, ref) do
    with {:ok, iid} <- integer_ref_or_not_supported(ref),
         {:ok, project_path} <- resolve_project_full_path(cfg) do
      fetch_work_item_id_in_namespace(cfg, project_path, iid)
    end
  end

  defp fetch_work_item_id_in_namespace(cfg, full_path, iid) do
    with {:ok, namespace} <-
           cfg
           |> graphql(work_item_id_query(), %{"fullPath" => full_path, "iid" => to_string(iid)})
           |> extract_graphql_data(["namespace"]) do
      case get_in(namespace, ["workItem", "id"]) do
        id when is_binary(id) and id != "" ->
          {:ok, id}

        _ ->
          {:error,
           %Error{
             kind: :not_found,
             status: 404,
             message: "GitLab work item #{full_path}##{iid} not found",
             raw: namespace
           }}
      end
    end
  end

  defp update_work_item(cfg, input) do
    with {:ok, _res} <-
           cfg
           |> graphql(work_item_update_mutation(), %{"input" => input})
           |> extract_graphql_mutation("workItemUpdate") do
      :ok
    end
  end

  defp create_work_item_note(cfg, noteable_id, body) do
    input = %{"noteableId" => noteable_id, "body" => body}

    with {:ok, _res} <-
           cfg
           |> graphql(create_note_mutation(), %{"input" => input})
           |> extract_graphql_mutation("createNote") do
      :ok
    end
  end

  defp extract_work_item_notes(%{"widgets" => widgets}) when is_list(widgets) do
    Enum.find_value(widgets, [], fn
      %{"type" => "NOTES", "discussions" => %{"nodes" => discussions}}
      when is_list(discussions) ->
        Enum.flat_map(discussions, fn
          %{"notes" => %{"nodes" => notes}} when is_list(notes) ->
            Enum.filter(notes, &is_map/1)

          _ ->
            []
        end)

      _ ->
        nil
    end)
  end

  defp extract_work_item_notes(_), do: []

  defp translate_work_item_fields(fields_map) do
    Enum.reduce(fields_map, %{}, fn {key, value}, acc ->
      atom_key = if is_atom(key), do: key, else: safe_atom(key)

      case atom_key do
        :title when is_binary(value) ->
          Map.put(acc, "title", value)

        :description when is_binary(value) ->
          Map.put(acc, "descriptionWidget", %{"description" => value})

        _ ->
          acc
      end
    end)
  end

  defp maybe_put_description_widget(input, desc) when is_binary(desc) and desc != "" do
    Map.put(input, "descriptionWidget", %{"description" => desc})
  end

  defp maybe_put_description_widget(input, _), do: input

  defp work_item_types_query do
    """
    query($fullPath: ID!) {
      namespace(fullPath: $fullPath) {
        id
        fullPath
        workItemTypes {
          nodes {
            id
            name
          }
        }
      }
    }
    """
  end

  defp work_item_id_query do
    """
    query($fullPath: ID!, $iid: String!) {
      namespace(fullPath: $fullPath) {
        workItem(iid: $iid) {
          id
        }
      }
    }
    """
  end

  defp work_item_query do
    """
    query($fullPath: ID!, $iid: String!) {
      namespace(fullPath: $fullPath) {
        id
        fullPath
        workItem(iid: $iid) {
          id
          iid
          title
          state
          webUrl
          author {
            username
          }
          workItemType {
            name
          }
          widgets {
            type
            ... on WorkItemWidgetDescription {
              description
            }
            ... on WorkItemWidgetAssignees {
              assignees {
                nodes {
                  username
                }
              }
            }
            ... on WorkItemWidgetLabels {
              labels {
                nodes {
                  title
                }
              }
            }
            ... on WorkItemWidgetHierarchy {
              parent {
                id
                iid
                title
                webUrl
                namespace {
                  fullPath
                }
                workItemType {
                  name
                }
              }
              children {
                nodes {
                  id
                  iid
                  title
                  state
                  webUrl
                  namespace {
                    fullPath
                  }
                  workItemType {
                    name
                  }
                }
              }
            }
            ... on WorkItemWidgetNotes {
              discussions {
                nodes {
                  notes {
                    nodes {
                      body
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    """
  end

  defp work_item_create_mutation do
    """
    mutation($input: WorkItemCreateInput!) {
      workItemCreate(input: $input) {
        workItem {
          id
          iid
          title
          state
          webUrl
        }
        errors
      }
    }
    """
  end

  defp work_item_update_mutation do
    """
    mutation($input: WorkItemUpdateInput!) {
      workItemUpdate(input: $input) {
        workItem {
          id
          iid
          state
        }
        errors
      }
    }
    """
  end

  defp create_note_mutation do
    """
    mutation($input: CreateNoteInput!) {
      createNote(input: $input) {
        errors
      }
    }
    """
  end

  # ---- Internals: epic_for / search_stories -------------------------------

  defp hierarchy_parent(widgets) do
    Enum.find_value(widgets, fn
      %{"type" => "HIERARCHY", "parent" => %{} = parent} -> parent
      _ -> nil
    end)
  end

  defp hierarchy_children(widgets) do
    Enum.find_value(widgets, [], fn
      %{"type" => "HIERARCHY", "children" => %{"nodes" => nodes}} when is_list(nodes) -> nodes
      _ -> nil
    end)
  end

  defp epic_from_work_item_parent(%{"iid" => iid} = parent) do
    group =
      get_in(parent, ["namespace", "fullPath"]) ||
        group_from_url(parent["webUrl"]) ||
        active_group_id()

    if is_binary(group) and group != "" do
      {:ok,
       %{
         ref: "epic-#{group}-#{iid}",
         title: extract_title(parent),
         description: extract_description(parent)
       }}
    end
  end

  defp epic_from_rest_epic(%{"iid" => iid} = epic) do
    group =
      group_from_url(epic["url"] || epic["web_url"]) ||
        resolve_rest_epic_group(epic["group_id"]) ||
        active_group_id()

    if is_binary(group) and group != "" do
      {:ok,
       %{
         ref: "epic-#{group}-#{iid}",
         title: extract_title(epic),
         description: extract_description(epic)
       }}
    end
  end

  defp resolve_rest_epic_group(gid) when is_integer(gid) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, fp} <- resolve_group_full_path(cfg, Integer.to_string(gid)) do
      fp
    else
      _ -> nil
    end
  end

  defp resolve_rest_epic_group(_), do: nil

  defp group_from_url(url) when is_binary(url) do
    case Regex.run(~r{/groups/(.+?)/-/(?:epics|work_items)/\d+}, url) do
      [_, group] when group != "" -> group
      _ -> nil
    end
  end

  defp group_from_url(_), do: nil

  defp active_group_id do
    case Config.resolve() do
      {:ok, %{group_id: gid}} when is_binary(gid) and gid != "" -> gid
      _ -> nil
    end
  end

  defp lookup_epic_for_issue(iid) do
    case Config.resolve() do
      {:ok, %{epic_mode: :auto, group_id: gid} = cfg} when is_binary(gid) and gid != "" ->
        case graphql_parent_epic(cfg, iid) do
          {:ok, _} = found -> found
          _ -> linked_epic_for_issue(cfg, iid)
        end

      {:ok, cfg} ->
        linked_epic_for_issue(cfg, iid)

      _ ->
        nil
    end
  end

  defp graphql_parent_epic(cfg, iid) do
    with {:ok, project_path} <- resolve_project_full_path(cfg),
         {:ok, wi} <- fetch_work_item(cfg, project_path, iid),
         %{"iid" => _} = parent <- hierarchy_parent(Map.get(wi, "widgets", [])) do
      epic_from_work_item_parent(parent)
    else
      _ -> nil
    end
  end

  defp linked_epic_for_issue(cfg, iid) do
    case fetch_issue_links(cfg, iid) do
      {:ok, links} ->
        case Enum.find(links, &(extract_issue_type(&1) == {:ok, :epic})) do
          %{"iid" => epic_iid} = linked ->
            {:ok,
             %{
               ref: to_string(epic_iid),
               title: extract_title(linked),
               description: extract_description(linked)
             }}

          _ ->
            nil
        end

      {:error, _} ->
        nil
    end
  end

  defp search_work_item_children(cfg, group, iid) do
    with {:ok, full_path} <- resolve_group_full_path(cfg, group),
         {:ok, wi} <- fetch_work_item(cfg, full_path, iid) do
      nodes = hierarchy_children(Map.get(wi, "widgets", []))
      {:ok, Enum.map(nodes, &summarize_work_item/1)}
    end
  end

  defp search_bare_epic_children(cfg, epic_ref) do
    with {:ok, iid} <- integer_ref_or_not_supported(epic_ref) do
      if cfg.epic_mode != :issue_links and is_binary(cfg.group_id) and cfg.group_id != "" do
        search_work_item_or_linked_children(cfg, iid)
      else
        search_linked_issue_children(cfg, iid)
      end
    end
  end

  defp search_work_item_or_linked_children(cfg, iid) do
    case search_work_item_children(cfg, cfg.group_id, iid) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        if fallback_worthy_error?(reason) or match?(%Error{kind: :not_found}, reason),
          do: search_linked_issue_children(cfg, iid),
          else: {:error, reason}
    end
  end

  defp search_linked_issue_children(cfg, iid) do
    with {:ok, links} <- fetch_issue_links(cfg, iid) do
      {:ok, Enum.map(links, &summarize/1)}
    end
  end

  defp summarize_work_item(%{"iid" => iid} = wi) do
    ref =
      if work_item_type_name(wi) == "epic" do
        group =
          get_in(wi, ["namespace", "fullPath"]) ||
            group_from_url(wi["webUrl"]) ||
            active_group_id()

        if is_binary(group) and group != "", do: "epic-#{group}-#{iid}", else: to_string(iid)
      else
        to_string(iid)
      end

    %{
      ref: ref,
      title: title_or_default(wi),
      url: Map.get(wi, "webUrl") || Map.get(wi, "web_url"),
      status: status_for(wi),
      assignees: assignee_usernames(wi),
      raw: wi
    }
  end

  defp normalize_title(title), do: title |> String.downcase() |> String.trim()

  defp post_remote_link_comment(ref, url, title)
       when is_binary(ref) and is_binary(url) and is_binary(title) do
    post_comment(ref, "**Remote Link:** [#{title}](#{url})")
  end

  # ---- Internals: HTTP ----------------------------------------------------

  # Project-scoped client: prepends /api/v4/projects/:project_id to `path`.
  @doc false
  def project_client(cfg),
    do: build_client(cfg, Endpoint.api_url(cfg) <> "/projects/#{cfg.project_id}")

  # Root client: prepends /api/v4 to `path` (for /user, /users — not scoped to
  # a project).
  @doc false
  def root_client(cfg), do: build_client(cfg, Endpoint.api_url(cfg))

  # GraphQL client: <base_url>/api/graphql.
  @doc false
  def graphql_client(cfg), do: build_client(cfg, Endpoint.base_url(cfg) <> "/api/graphql")

  defp graphql(cfg, query, variables) do
    cfg
    |> graphql_client()
    |> Client.request(:post, "", json: %{"query" => query, "variables" => variables})
    |> handle_json()
  end

  defp extract_graphql_data({:ok, %{"errors" => [_ | _] = errors}}, _path),
    do: {:error, graphql_error(errors)}

  defp extract_graphql_data({:ok, %{"data" => data}}, path) when is_map(data) do
    case get_in(data, path) do
      nil ->
        {:error,
         %Error{
           kind: :not_found,
           status: nil,
           message: "GraphQL response missing data at #{inspect(path)}",
           raw: data
         }}

      value ->
        {:ok, value}
    end
  end

  defp extract_graphql_data({:ok, resp}, path) do
    {:error,
     %Error{
       kind: :graphql_error,
       status: nil,
       message: "unexpected GraphQL response shape at #{inspect(path)}",
       raw: resp
     }}
  end

  defp extract_graphql_data({:error, _} = err, _path), do: err

  defp extract_graphql_mutation({:ok, %{"errors" => [_ | _] = errors}}, _key),
    do: {:error, graphql_error(errors)}

  defp extract_graphql_mutation({:ok, %{"data" => data}}, key) when is_map(data) do
    case Map.get(data, key) do
      %{"errors" => [_ | _] = user_errors} ->
        {:error, graphql_error(user_errors)}

      %{} = result ->
        {:ok, result}

      other ->
        {:error,
         %Error{
           kind: :graphql_error,
           status: nil,
           message: "GraphQL response missing mutation result #{inspect(key)}",
           raw: other || data
         }}
    end
  end

  defp extract_graphql_mutation({:ok, resp}, key) do
    {:error,
     %Error{
       kind: :graphql_error,
       status: nil,
       message: "unexpected GraphQL response for #{inspect(key)}",
       raw: resp
     }}
  end

  defp extract_graphql_mutation({:error, _} = err, _key), do: err

  defp graphql_error([%{"message" => msg} | _] = errors) when is_binary(msg),
    do: %Error{kind: :graphql_error, status: nil, message: msg, raw: errors}

  defp graphql_error([msg | _] = errors) when is_binary(msg),
    do: %Error{kind: :graphql_error, status: nil, message: msg, raw: errors}

  defp graphql_error(errors),
    do: %Error{kind: :graphql_error, status: nil, message: inspect(errors), raw: errors}

  defp build_client(cfg, base_url) do
    Client.new(
      base_url: base_url,
      headers: headers(cfg),
      errors: error_spec(),
      connect_options: Endpoint.connect_options(cfg),
      stub: {:gitlab_http_stub, @stub_name}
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

  defp request(cfg, method, path, req_opts),
    do: Client.request(project_client(cfg), method, path, req_opts)

  defp root_request(cfg, method, path, req_opts),
    do: Client.request(root_client(cfg), method, path, req_opts)

  defp handle_json(result), do: Client.handle_json(error_spec(), result)

  # For callbacks that only care about success vs failure (transition/update).
  defp expect_ok(result), do: Client.expect_ok(error_spec(), result)

  defp headers(%{token: token}) do
    [
      {"private-token", token},
      {"authorization", "Bearer " <> token},
      {"accept", "application/json"},
      {"content-type", "application/json"},
      {"user-agent", "arbiter"}
    ]
  end

  defp http_error(status, body), do: Client.http_error(error_spec(), status, body)

  defp kind_for_status(400), do: :validation_failed
  defp kind_for_status(401), do: :unauthenticated
  defp kind_for_status(403), do: :forbidden
  defp kind_for_status(404), do: :not_found
  defp kind_for_status(422), do: :validation_failed
  defp kind_for_status(status) when status >= 500 and status < 600, do: :server_error
  defp kind_for_status(_), do: :http

  # GitLab error bodies use "message" (string or map) or "error".
  defp error_message(%{"message" => msg}, _) when is_binary(msg), do: msg
  defp error_message(%{"message" => msg}, _) when is_map(msg) or is_list(msg), do: inspect(msg)
  defp error_message(%{"error" => msg}, _) when is_binary(msg), do: msg
  defp error_message(_, status), do: "HTTP #{status}"

  defp transport_error(exception), do: Client.transport_error(error_spec(), exception)
end
