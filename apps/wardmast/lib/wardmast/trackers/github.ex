defmodule Wardmast.Trackers.GitHub do
  @moduledoc """
  GitHub Issues adapter implementing `Wardmast.Trackers.Tracker`.

  Wraps GitHub's REST API v3 (`https://api.github.com`) for issue
  fetch/create/update/transition flows, so directives can sync to GitHub
  Issues. `create/1` POSTs `/repos/:owner/:repo/issues` and returns the new
  issue number as the canonical ref; used by `arb create` to mirror a new
  task into the workspace's GitHub repo.

  ## Active-workspace contract

  The `Tracker` behaviour callbacks take a `ref` (the issue number as a
  string, e.g. `"42"`) with no workspace context. But GitHub needs an owner,
  repo, token, and a task-status → state/label mapping — all workspace-scoped.
  We resolve those through `Wardmast.Trackers.GitHub.Config`, exactly as the
  Jira and Shortcut adapters do for their backends:

    1. Callers (request middleware, CLI command, scheduler job) call
       `Config.put_active(workspace)` to populate the per-process config.
    2. `Application.get_env(:wardmast, :github_tracker_default_config)` is the
       fallback for tools that run without a workspace context.
    3. With neither, callbacks return `{:error, %Error{kind: :config_missing}}`.

  ## `ref`

  The canonical ref is the bare issue number as a string (`"42"`). Owner / repo
  come from the resolved workspace config — the ref carries only the
  issue-local datum, mirroring how the Jira tracker's ref is the issue key with
  host / project resolved from config. `parse_ref/1` accepts the bare number,
  the `"github:"`/`"gh-"`/`"#"` prefixes, and full issue URLs.

  ## Auth

  GitHub uses **Bearer** auth (`Authorization: Bearer <token>`). The
  credentials reference lives in the tracker config; `credentials_ref` is a
  small DSL — currently only `"env:NAME"` is supported (looks up
  `System.get_env/1`); a bare string is treated as a literal token.

  A repo with a `github_app` entry in `git_credentials` is served with the App's
  repo-restricted installation token instead, and `credentials_ref` becomes
  optional (bd-43sydg; see `Wardmast.Trackers.GitHub.Config`). Only the *personal
  identity* calls (`current_user/0`, the assignee query) use `credentials_ref`; an
  App cannot be an assignee, so without one `current_user/0` is the claim label
  (`"label:<name>"`), `list_open/1` filters on that label and `claim_filter/0`
  says so.

  ## Status mapping

  GitHub Issues have only two native states — `open` and `closed` — so the
  tracker-vocabulary `:in_progress` is expressed as an open issue carrying a
  label (default `"in progress"`). `transition/2`:

    1. Resolves the target status to a `%{state, label}` pair via the
       workspace's `status_map` (see `Wardmast.Trackers.GitHub.Config`).
    2. Fetches the issue to read its current labels.
    3. Swaps the *managed* status labels — adds the target's label and removes
       the other statuses' labels — leaving any unrelated labels untouched.
    4. `PATCH`es the issue with the new `state` + `labels`.

  ## Native epics (bd-4pvge3)

    * `create/1` with `issue_type: :epic` sets GitHub's native `"type": "Epic"`
      when the org/repo Issue Types include it (and always keeps the
      `"type: epic"` label); a `:parent_ref` attaches the new issue as a
      sub-issue using the integer `.id` from the create response.
    * `link_parent/2` / `unlink_parent/2` call `POST .../issues/:parent/sub_issues`
      / `DELETE .../sub_issue` with the child's integer `.id` (resolved by a GET).
      A 403/404/422 (100-child or 8-level cap, old GHES) posts a
      `"Parent epic: #N"` cross-link comment instead of failing.
    * `epic_for/1` prefers `GET .../issues/:n/parent`, then the read-only
      `"milestone-<n>"` grouping. `search_stories({:epic, n})` lists sub-issues
      (or milestone issues for `"milestone-<n>"`).

  ## Tests

  Wired up to `Req.Test`: when
  `Application.get_env(:wardmast, :github_http_stub, false)` is true, every
  request injects `plug: {Req.Test, #{inspect(Wardmast.Trackers.GitHub.HTTP)}}`.
  This adapter **never** hits a real GitHub endpoint from tests.
  """

  @behaviour Wardmast.Trackers.Tracker

  require Logger

  alias Wardmast.Http.Client
  alias Wardmast.Providers.Github, as: Provider
  alias Wardmast.Trackers.GitHub.{Config, Error}

  @stub_name Wardmast.Trackers.GitHub.HTTP

  # The `current_user/0` of a tracker with no personal identity (see `claim_filter/0`).
  @label_identity "label:"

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
      request(cfg, :get, issue_path(cfg, ref), [])
      |> handle_json()
    end
  end

  @impl true
  def transition(ref, status) when is_binary(ref) and is_atom(status) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, %{state: state, label: label}} <- map_status(cfg, status),
         {:ok, issue} <- request(cfg, :get, issue_path(cfg, ref), []) |> handle_json() do
      if already_in_state?(issue, state, label) do
        :ok
      else
        payload = %{
          "state" => state,
          "labels" => next_labels(cfg, issue, label)
        }

        request(cfg, :patch, issue_path(cfg, ref), json: payload)
        |> expect_ok()
      end
    end
  end

  @impl true
  def update_fields(ref, fields_map) when is_binary(ref) and is_map(fields_map) do
    with {:ok, cfg} <- Config.resolve() do
      payload = translate_fields(fields_map)

      request(cfg, :patch, issue_path(cfg, ref), json: payload)
      |> expect_ok()
    end
  end

  @impl true
  def link_for(ref) when is_binary(ref) do
    case Config.active_repo_slug() do
      slug when is_binary(slug) -> "#{Config.active_web_base()}/#{slug}/issues/#{ref}"
      nil -> "#{Config.active_web_base()}/owner/repo/issues/#{ref}"
    end
  end

  @impl true
  def add_comment(ref, body) when is_binary(ref) and is_binary(body) do
    post_comment(ref, body)
  end

  @impl true
  def add_remote_link(ref, url, title)
      when is_binary(ref) and is_binary(url) and is_binary(title) do
    with {:ok, _cfg} <- Config.resolve() do
      case list_comments(ref) do
        {:ok, comments} ->
          case Enum.find(comments, &String.contains?(&1["body"] || "", url)) do
            nil ->
              post_remote_link_comment(ref, url, title)

            _existing ->
              :ok
          end

        {:error, _} ->
          post_remote_link_comment(ref, url, title)
      end
    end
  end

  @impl true
  def parse_ref(s) when is_binary(s) do
    cond do
      String.starts_with?(s, "github:") ->
        s |> String.replace_prefix("github:", "") |> integer_ref()

      String.starts_with?(s, "gh-") ->
        s |> String.replace_prefix("gh-", "") |> integer_ref()

      String.starts_with?(s, "#") ->
        s |> String.replace_prefix("#", "") |> integer_ref()

      String.starts_with?(s, "http://") or String.starts_with?(s, "https://") ->
        case Regex.run(~r{/issues/(\d+)}, s) do
          [_, id] -> {:ok, id}
          _ -> :error
        end

      true ->
        integer_ref(s)
    end
  end

  def parse_ref(_), do: :error

  @impl true
  def list_open(opts) when is_list(opts) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, filter} <- resolve_filter(cfg, opts) do
      case fetch_open_issues(cfg, filter) do
        {:ok, issues} -> {:ok, Enum.map(issues, &summarize/1)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  How `list_open/1` narrows the claim set when it is not "assigned to the
  workspace user": `%{mode: :label, label:, note:}` when the tracker is a GitHub
  App with no personal token (an App cannot be an assignee), else `nil`. Callers
  put it in their response so the operator sees which filter was used.
  """
  @spec claim_filter() :: %{mode: :label, label: String.t(), note: String.t()} | nil
  def claim_filter do
    case Config.claim_label() do
      nil ->
        nil

      label ->
        %{
          mode: :label,
          label: label,
          note:
            "No personal GitHub token is configured (the tracker authenticates as a GitHub App, " <>
              "which cannot be an assignee): issues are filtered by the #{inspect(label)} label " <>
              "(tracker.config.claim_label) instead of by assignee."
        }
    end
  end

  @impl true
  def list_transitions(ref) when is_binary(ref) do
    # GitHub imposes no transition state machine — an issue can move to any of
    # the mapped statuses at any time — so we validate the ref exists, then
    # return every tracker status the workspace knows how to map.
    with {:ok, cfg} <- Config.resolve(),
         {:ok, _issue} <- request(cfg, :get, issue_path(cfg, ref), []) |> handle_json() do
      statuses =
        [:open, :in_progress, :closed]
        |> Enum.filter(&Map.has_key?(cfg.status_map, &1))

      {:ok, statuses}
    end
  end

  @impl true
  def create(attrs) when is_map(attrs) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, title} <- fetch_title(attrs),
         {:ok, payload} <- build_create_payload(cfg, attrs, title) do
      case request(cfg, :post, "/repos/#{cfg.owner}/#{cfg.repo}/issues", json: payload) do
        {:ok, %Req.Response{status: status, body: %{"number" => number} = body}}
        when status in 200..299 and is_integer(number) ->
          attach_new_issue(cfg, body, pluck(attrs, [:parent_ref, "parent_ref"]))
          {:ok, Integer.to_string(number)}

        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
          {:error,
           %Error{
             kind: :validation_failed,
             status: status,
             message: "GitHub create response missing \"number\"",
             raw: body
           }}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, http_error(status, body)}

        {:error, exception} ->
          {:error, transport_error(exception)}
      end
    end
  end

  # Best-effort: a freshly created issue is attached under its epic using the
  # integer `.id` already in the create response. A failure never fails the
  # create (the local `:parent_of` edge and the mirrored issue both exist).
  defp attach_new_issue(cfg, %{"id" => id, "number" => number}, parent_ref)
       when is_integer(id) and is_binary(parent_ref) and parent_ref != "" do
    if milestone_ref?(parent_ref) do
      :ok
    else
      case add_sub_issue(cfg, to_string(number), id, parent_ref) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "GitHub: could not attach ##{number} under epic ##{parent_ref}: #{inspect(reason)}"
          )
      end
    end
  end

  defp attach_new_issue(_cfg, _body, _parent_ref), do: :ok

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

  # Map task-domain attrs onto GitHub's POST /repos/:o/:r/issues body. `title`
  # is required; `body` and labels are optional — we skip them when the
  # caller didn't supply them. Labels are a merged set of: the
  # initial-status label from the workspace status_map, a `"priority: N"` label
  # when `:priority` is set, and a `"type: T"` label when `:issue_type` is set.
  defp build_create_payload(cfg, attrs, title) do
    description = pluck(attrs, [:description, "description"])
    status = pluck(attrs, [:status, "status"]) || :open
    priority = pluck(attrs, [:priority, "priority"])
    issue_type = pluck(attrs, [:issue_type, "issue_type"])

    payload =
      %{"title" => title}
      |> maybe_put("body", description)
      |> maybe_put_labels(cfg, status, priority, issue_type)
      |> maybe_put_native_type(cfg, issue_type)

    {:ok, payload}
  end

  # An epic is created with GitHub's native "Epic" Issue Type when the org/repo
  # defines one (the `"type: epic"` label is kept either way). Creating issue
  # types needs org admin, so we only *read* them and fall back to the label.
  defp maybe_put_native_type(payload, cfg, issue_type) when issue_type in [:epic, "epic"] do
    case epic_issue_type_name(cfg) do
      name when is_binary(name) -> Map.put(payload, "type", name)
      nil -> payload
    end
  end

  defp maybe_put_native_type(payload, _cfg, _issue_type), do: payload

  defp epic_issue_type_name(cfg) do
    Enum.find_value(
      ["/orgs/#{cfg.owner}/issue-types", "/repos/#{cfg.owner}/#{cfg.repo}/issue-types"],
      fn path ->
        case request(cfg, :get, path, []) do
          {:ok, %Req.Response{status: status, body: types}}
          when status in 200..299 and is_list(types) ->
            Enum.find_value(types, &epic_type_name/1)

          _ ->
            nil
        end
      end
    )
  end

  defp epic_type_name(%{"name" => name} = type) when is_binary(name) do
    if String.downcase(name) == "epic" and Map.get(type, "is_enabled", true) != false, do: name
  end

  defp epic_type_name(_), do: nil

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

  # Merge labels from three sources: the workspace status_map for the initial
  # tracker status, a "priority: N" label when priority is given, and a "type: T"
  # label when issue_type is given. Only sets "labels" if there is at least one.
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
      case issue_type do
        t when is_binary(t) and t != "" -> ["type: #{t}"]
        _ -> []
      end

    all_labels = status_label ++ priority_label ++ type_label

    case all_labels do
      [] -> payload
      labels -> Map.put(payload, "labels", labels)
    end
  end

  # ---- Tracker behaviour: native epics (Sub-issues) --------------------------

  # Sub-issues need the child's internal integer `.id` (NOT its `number`), so
  # `link_parent/2` / `unlink_parent/2` resolve it with a GET first. GitHub caps
  # a parent at 100 sub-issues and 8 levels of nesting (422), and older GHES /
  # missing permissions answer 403/404; those degrade to a cross-link comment on
  # the child instead of failing the local edge.
  @impl true
  def link_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref) do
    if milestone_ref?(parent_ref) do
      {:error, :not_supported}
    else
      with {:ok, cfg} <- Config.resolve(),
           {:ok, id} <- issue_db_id(cfg, child_ref) do
        add_sub_issue(cfg, child_ref, id, parent_ref)
      end
    end
  end

  @impl true
  def unlink_parent(child_ref, parent_ref) when is_binary(child_ref) and is_binary(parent_ref) do
    if milestone_ref?(parent_ref) do
      {:error, :not_supported}
    else
      with {:ok, cfg} <- Config.resolve(),
           {:ok, id} <- issue_db_id(cfg, child_ref) do
        remove_sub_issue(cfg, id, parent_ref)
      end
    end
  end

  defp milestone_ref?(ref), do: String.starts_with?(ref, "milestone-")

  defp issue_db_id(cfg, ref) do
    case cfg |> request(:get, issue_path(cfg, ref), []) |> handle_json() do
      {:ok, %{"id" => id}} when is_integer(id) ->
        {:ok, id}

      {:ok, body} ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "GitHub issue ##{ref} response missing integer \"id\"",
           raw: body
         }}

      {:error, _} = error ->
        error
    end
  end

  defp remove_sub_issue(cfg, id, parent_ref) do
    path = issue_path(cfg, parent_ref) <> "/sub_issue"

    case request(cfg, :delete, path, json: %{"sub_issue_id" => id}) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      # Not a sub-issue of that parent (any more): already detached.
      {:ok, %Req.Response{status: status}} when status in [404, 422] ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, http_error(status, body)}

      {:error, exception} ->
        {:error, transport_error(exception)}
    end
  end

  defp add_sub_issue(cfg, child_ref, id, parent_ref) do
    path = issue_path(cfg, parent_ref) <> "/sub_issues"

    case request(cfg, :post, path, json: %{"sub_issue_id" => id, "replace_parent" => true}) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: body} = resp} when status in [403, 404, 422] ->
        case http_error(status, body, resp) do
          %Error{kind: :rate_limited} = error -> {:error, error}
          error -> cross_link_fallback(child_ref, parent_ref, error)
        end

      {:ok, %Req.Response{status: status, body: body} = resp} ->
        {:error, http_error(status, body, resp)}

      {:error, exception} ->
        {:error, transport_error(exception)}
    end
  end

  defp cross_link_fallback(child_ref, parent_ref, %Error{} = error) do
    Logger.warning(
      "GitHub: sub-issue link ##{child_ref} -> ##{parent_ref} refused " <>
        "(#{error.status}: #{error.message}); posting a cross-link comment instead"
    )

    body = "Parent epic: ##{parent_ref}"

    # Digit-boundary match: "Parent epic: #1" must not be satisfied by "#12".
    existing = Regex.compile!("Parent epic: ##{Regex.escape(parent_ref)}(?!\\d)")

    with {:ok, comments} <- list_comments(child_ref),
         true <- Enum.any?(comments, &Regex.match?(existing, &1["body"] || "")) do
      :ok
    else
      _ -> post_comment(child_ref, body)
    end
  end

  @impl true
  def search_stories({:epic, ref}) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, issues} <- epic_children(cfg, ref) do
      {:ok, Enum.map(issues, &summarize/1)}
    end
  end

  def search_stories({:query, query}) when is_binary(query) do
    with {:ok, cfg} <- Config.resolve() do
      q = "#{query} repo:#{cfg.owner}/#{cfg.repo} is:issue"

      case request(cfg, :get, "/search/issues", params: [q: q, per_page: 25]) do
        {:ok, %Req.Response{status: status, body: %{"items" => items}}}
        when status in 200..299 and is_list(items) ->
          {:ok, items |> Enum.reject(&Map.has_key?(&1, "pull_request")) |> Enum.map(&summarize/1)}

        {:ok, %Req.Response{status: status}} when status in 200..299 ->
          {:ok, []}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, http_error(status, body)}

        {:error, exception} ->
          {:error, transport_error(exception)}
      end
    end
  end

  defp epic_children(cfg, "milestone-" <> n) do
    paginate(cfg, "/repos/#{cfg.owner}/#{cfg.repo}/issues",
      params: [milestone: n, state: "all", per_page: 100]
    )
  end

  defp epic_children(cfg, ref),
    do: paginate(cfg, issue_path(cfg, ref) <> "/sub_issues", params: [per_page: 100])

  # ---- Tracker behaviour: claim callbacks ------------------------------------

  @impl true
  def current_user do
    case Config.claim_label() do
      nil -> viewer_login()
      label -> {:ok, @label_identity <> label}
    end
  end

  # Without a personal identity the claim identity is the claim label: an issue
  # carrying it and held by no person is "assigned to me"; one a person holds is
  # theirs. An unlabelled issue is nobody's.
  @impl true
  def assignees(issue_map) do
    people = assignee_logins(issue_map)

    case Config.claim_label() do
      label when is_binary(label) and people == [] ->
        if label in label_names(issue_map), do: [@label_identity <> label], else: []

      _ ->
        people
    end
  end

  @impl true
  def issue_status(%{"state" => "closed"}), do: :closed
  def issue_status(_), do: :open

  @impl true
  def extract_title(%{"title" => title}) when is_binary(title) and title != "", do: title
  def extract_title(_), do: "(no title)"

  @impl true
  def extract_description(%{"body" => body}) when is_binary(body), do: body
  def extract_description(_), do: ""

  # Parse "priority: N" label written by GitHub.create/1 for round-trip stability.
  @impl true
  def extract_priority(issue_map) do
    issue_map
    |> label_names()
    |> Enum.find_value(fn
      "priority: " <> rest ->
        case Integer.parse(rest) do
          {n, ""} when n >= 0 and n <= 4 -> {:ok, n}
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  # Parse "difficulty: N" label — no outbound create uses this label today,
  # but the inbound path honours it if someone adds it manually. #1519: the
  # scale runs to D5, and a hand-added `difficulty: 5` label IS the deliberate
  # operator escalation that level exists for, so it is honoured rather than
  # silently dropped.
  @impl true
  def extract_difficulty(issue_map) do
    issue_map
    |> label_names()
    |> Enum.find_value(fn
      "difficulty: " <> rest ->
        case Integer.parse(rest) do
          {n, ""} when n >= 0 and n <= 5 -> {:ok, n}
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  # Maps a GitHub label to an Wardmast issue_type. Only *unambiguous* single-
  # word conventional labels are mapped; anything else (custom labels,
  # multi-word labels with no recognized synonym) returns nil so the schema
  # default (`:feature`) holds. `:task` and `:research` (the non-reviewable,
  # no-PR-expected types) are ONLY derived from the explicit "type: task" round-trip label
  # written by `GitHub.create/1` — a bare "task" label is deliberately left
  # unmapped (falls through to `:feature`), because in the wild "task" usually
  # means "a work item", not "no code expected". Explicit "type: X" labels are
  # checked before bare labels, so an issue carrying both an explicit
  # round-trip label and a conflicting bare label (e.g. ["bug", "type: task"])
  # honours the explicit label. Among bare labels, under-mapping to `:feature`
  # costs a reviewer a no-op pass; over-mapping to `:task` silently drops the
  # PR a bug/feature/chore ticket was supposed to produce, so bare labels
  # never resolve to `:task` or `:research`.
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

  # Parse "type: X" (written by GitHub.create/1 for round-trip stability) or a
  # bare conventional label name (GitHub's own default labels, e.g. "bug",
  # "enhancement"). Explicit "type: X" labels take priority over bare labels.
  # The epic of a fetched issue: its native parent issue (Sub-issues,
  # `GET .../issues/:n/parent`) first; else the issue's milestone, kept as a
  # read-only grouping (`"milestone-<n>"`; it carries its own title, so no extra
  # API call). A failed parent lookup degrades to the milestone read.
  @impl true
  def epic_for(issue_map) when is_map(issue_map) do
    case native_parent(issue_map) do
      {:ok, _} = epic -> epic
      nil -> milestone_epic(issue_map)
    end
  end

  def epic_for(_), do: nil

  defp native_parent(%{"number" => number}) when is_integer(number) do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, %{"number" => parent} = issue} when is_integer(parent) <-
           cfg |> request(:get, issue_path(cfg, number) <> "/parent", []) |> handle_json() do
      {:ok,
       %{
         ref: Integer.to_string(parent),
         title: extract_title(issue),
         description: extract_description(issue)
       }}
    else
      _ -> nil
    end
  end

  defp native_parent(_), do: nil

  defp milestone_epic(%{"milestone" => %{"number" => n, "title" => title} = ms})
       when is_integer(n) and is_binary(title) do
    {:ok, %{ref: "milestone-#{n}", title: title, description: ms["description"] || ""}}
  end

  defp milestone_epic(_), do: nil

  # A native Issue Type of "Epic" wins; anything else falls through to labels.
  @impl true
  def extract_issue_type(%{"type" => %{"name" => name}} = issue_map) when is_binary(name) do
    if String.downcase(name) == "epic", do: {:ok, :epic}, else: label_issue_type(issue_map)
  end

  def extract_issue_type(issue_map), do: label_issue_type(issue_map)

  defp label_issue_type(issue_map) do
    names = label_names(issue_map)

    case Enum.find_value(names, &match_explicit_issue_type_label/1) do
      nil ->
        case Enum.find_value(names, &match_bare_issue_type_label/1) do
          nil -> nil
          type -> {:ok, type}
        end

      type ->
        {:ok, type}
    end
  end

  defp match_explicit_issue_type_label(name) do
    case name |> String.trim() |> String.downcase() do
      "type: " <> rest -> match_issue_type_synonym(rest)
      _ -> nil
    end
  end

  defp match_bare_issue_type_label(name) do
    case name |> String.trim() |> String.downcase() do
      "type: " <> _rest ->
        nil

      normalized ->
        type = match_issue_type_synonym(normalized)
        if Wardmast.Tasks.Issue.no_pr_type?(type), do: nil, else: type
    end
  end

  defp match_issue_type_synonym(name), do: Map.get(@issue_type_labels, name)

  defp label_names(%{"labels" => labels}) when is_list(labels) do
    Enum.flat_map(labels, fn
      %{"name" => name} when is_binary(name) -> [name]
      name when is_binary(name) -> [name]
      _ -> []
    end)
  end

  defp label_names(_), do: []

  @ownership_marker "Wardmast installation:"

  @impl true
  def check_prior_claim(ref) do
    case list_comments(ref) do
      {:ok, comments} ->
        case Enum.find(comments, &String.contains?(&1["body"] || "", @ownership_marker)) do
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
          current_user: login,
          host: host
        } = ctx
      ) do
    body =
      "Claimed as #{task_id} by #{name} (#{prefix}). #{@ownership_marker} #{host}."

    post_comment(ref, body)
    # Ownership on the tracker is never changed unless the claim asked for it (`assign: true`).
    cond do
      not Map.get(ctx, :assign, false) ->
        :ok

      label_identity?(login) ->
        {:warn, "GitHub App mode claims by label; the issue was not assigned on the tracker"}

      true ->
        ref |> assign_user(login) |> Wardmast.Trackers.Tracker.assign_outcome()
    end
  end

  # ---- Public helpers ------------------------------------------------------

  @doc """
  Convenience: set the active workspace for the current process and run `fun`,
  restoring the previous config when `fun` returns. Useful in tests and
  one-shot scripts. Mirrors `Wardmast.Trackers.Jira.with_workspace/2`.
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
  Returns the authenticated user's login (the "viewer") associated with the
  active workspace's token. Used by `arb claim` and `arb sync` to enforce
  assignment-as-claim: a task is only created for an issue assigned to *this*
  workspace's GitHub user.
  """
  @spec viewer_login() :: {:ok, String.t()} | {:error, Error.t()}
  def viewer_login do
    with {:ok, cfg} <- Config.resolve(),
         {:ok, cfg} <- identity_cfg(cfg),
         {:ok, %{"login" => login}} when is_binary(login) <-
           request(cfg, :get, "/user", []) |> handle_json() do
      {:ok, login}
    else
      {:ok, _other} ->
        {:error,
         %Error{
           kind: :validation_failed,
           status: nil,
           message: "GET /user returned no login",
           raw: nil
         }}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Lists open issues in the workspace's repo assigned to the given login.

  Pull requests are filtered out — GitHub's `/repos/:owner/:repo/issues`
  endpoint returns both, distinguished by a `"pull_request"` key.

  Paginated: walks `Link: <...>; rel="next"` headers until exhausted, so
  workspaces with >100 assigned issues still come back complete.
  """
  @spec list_assigned_open_issues(String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_assigned_open_issues(login) when is_binary(login) do
    with {:ok, cfg} <- Config.resolve() do
      fetch_open_issues(cfg, {:assignee, login})
    end
  end

  @doc """
  Post a comment on a GitHub issue.
  """
  @spec post_comment(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def post_comment(ref, body) when is_binary(ref) and is_binary(body) do
    with {:ok, cfg} <- Config.resolve() do
      path = "/repos/#{cfg.owner}/#{cfg.repo}/issues/#{ref}/comments"
      request(cfg, :post, path, json: %{"body" => body}) |> expect_ok()
    end
  end

  defp post_remote_link_comment(ref, url, title)
       when is_binary(ref) and is_binary(url) and is_binary(title) do
    body = "**Remote Link:** [#{title}](#{url})"
    post_comment(ref, body)
  end

  @doc """
  List comments on a GitHub issue (first page, up to 100).
  """
  @spec list_comments(String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_comments(ref) when is_binary(ref) do
    with {:ok, cfg} <- Config.resolve() do
      path = "/repos/#{cfg.owner}/#{cfg.repo}/issues/#{ref}/comments"
      request(cfg, :get, path, params: [per_page: 100]) |> handle_json()
    end
  end

  @doc """
  Searches open issues in the workspace's repo for issues whose title matches
  `title` (case-insensitive, trimmed exact match).

  Uses the GitHub Search API. Returns the list of matching issue summaries.
  Returns `{:ok, []}` when no matches are found. API errors return
  `{:error, %Error{}}`.
  """
  @impl true
  @spec search_by_title(String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def search_by_title(title) when is_binary(title) do
    with {:ok, cfg} <- Config.resolve() do
      escaped_title = String.replace(title, "\"", "\\\"")
      query = "\"#{escaped_title}\" in:title repo:#{cfg.owner}/#{cfg.repo} is:issue is:open"

      case request(cfg, :get, "/search/issues", params: [q: query, per_page: 25]) do
        {:ok, %Req.Response{status: status, body: %{"items" => items}}}
        when status in 200..299 ->
          norm = normalize_title(title)

          matches =
            items
            |> Enum.reject(&Map.has_key?(&1, "pull_request"))
            |> Enum.filter(fn item ->
              normalize_title(Map.get(item, "title", "")) == norm
            end)
            |> Enum.map(fn item ->
              %{
                ref: to_string(item["number"]),
                title: item["title"],
                url: item["html_url"]
              }
            end)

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

  defp normalize_title(title), do: title |> String.downcase() |> String.trim()

  @doc """
  Add a login as an assignee to a GitHub issue. Non-fatal: callers should
  treat errors as soft failures (assignment requires collaborator access).
  """
  @spec assign_user(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def assign_user(ref, login) when is_binary(ref) and is_binary(login) do
    with {:ok, cfg} <- Config.resolve() do
      path = "/repos/#{cfg.owner}/#{cfg.repo}/issues/#{ref}/assignees"
      request(cfg, :post, path, json: %{"assignees" => [login]}) |> expect_ok()
    end
  end

  @doc """
  Extracts assignee logins from a fetched issue map. Tolerant of GitHub's two
  shapes: `"assignees"` (a list of user maps) and the legacy `"assignee"`
  (a single user map).
  """
  @spec assignee_logins(map()) :: [String.t()]
  def assignee_logins(%{"assignees" => list}) when is_list(list) do
    list
    |> Enum.flat_map(fn
      %{"login" => login} when is_binary(login) -> [login]
      _ -> []
    end)
    |> Enum.uniq()
  end

  def assignee_logins(%{"assignee" => %{"login" => login}}) when is_binary(login), do: [login]
  def assignee_logins(_), do: []

  # ---- Internals: list_open / pagination ---------------------------------

  # Resolve the `:assignee` opt to the issue filter. Default (`:viewer`) asks
  # GitHub for the personal token's authenticated user — keeps the caller from
  # having to thread "who am I" through the API. With no personal identity (a
  # GitHub App) the filter is the claim label, whatever `:assignee` says (the
  # label identity `current_user/0` handed out is not a login).
  defp resolve_filter(%{claim_label: label}, _opts) when is_binary(label),
    do: {:ok, {:label, label}}

  defp resolve_filter(_cfg, opts) do
    case Keyword.get(opts, :assignee, :viewer) do
      :viewer ->
        with {:ok, login} <- viewer_login(), do: {:ok, {:assignee, login}}

      login when is_binary(login) and login != "" ->
        {:ok, {:assignee, login}}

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

  # Paginated fetch: walks the Link header's rel="next" until exhausted.
  # Returns the accumulated list of issues, with PRs filtered out (GitHub's
  # /issues endpoint mixes them in).
  defp fetch_open_issues(cfg, filter) do
    initial_path = "/repos/#{cfg.owner}/#{cfg.repo}/issues"
    initial_params = filter_params(filter) ++ [state: "open", per_page: 100]

    paginate(cfg, initial_path, params: initial_params)
  end

  defp filter_params({:assignee, login}), do: [assignee: login]
  defp filter_params({:label, label}), do: [labels: label]

  # The personal-identity calls (`GET /user`) use `credentials_ref`; the App's
  # installation token cannot answer them. No personal token is no identity.
  defp identity_cfg(%{identity_token: token} = cfg) when is_binary(token),
    do: {:ok, %{cfg | token: token, pool: nil}}

  defp identity_cfg(_cfg) do
    {:error,
     %Error{
       kind: :config_missing,
       status: nil,
       message:
         "GitHub tracker has no personal credentials_ref: a GitHub App has no user identity " <>
           "(claiming uses the claim label instead)",
       raw: nil
     }}
  end

  defp label_identity?(login),
    do: is_binary(login) and String.starts_with?(login, @label_identity)

  # Cap pages so a runaway response can't hammer the API. 50 pages × 100/page
  # = 5,000 issues, well above any human's claimable backlog.
  @max_pages 50

  defp paginate(cfg, path, req_opts) do
    Client.paginate(client(cfg), path, req_opts,
      max_pages: @max_pages,
      next_page: &Provider.next_page/3,
      # The issues feed includes pull requests; the tracker only wants issues.
      transform_page: fn page -> Enum.reject(page, &Map.has_key?(&1, "pull_request")) end
    )
  end

  # Normalizes a raw issue payload into a Tracker.summary.
  defp summarize(%{"number" => number} = issue) do
    %{
      ref: to_string(number),
      title: title_or_default(issue),
      url: Map.get(issue, "html_url"),
      status: status_for(issue),
      assignees: assignee_logins(issue),
      raw: issue
    }
  end

  defp title_or_default(%{"title" => title}) when is_binary(title) and title != "", do: title
  defp title_or_default(_), do: "(no title)"

  # An "in progress" issue is an open issue carrying one of the in_progress
  # labels in the workspace's status_map. Anything else open is :open;
  # anything else closed is :closed.
  defp status_for(%{"state" => "closed"}), do: :closed

  defp status_for(issue) do
    cfg = active_status_map()

    in_progress_label =
      case Map.get(cfg, :in_progress) do
        %{label: label} when is_binary(label) -> label
        _ -> nil
      end

    if in_progress_label && in_progress_label in current_label_names(issue) do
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
      {:ok, %{state: state} = entry} when state in ["open", "closed"] ->
        {:ok, entry}

      _ ->
        {:error,
         %Error{
           kind: :transition_not_found,
           status: nil,
           message: "no GitHub state mapped for tracker status #{inspect(status)}",
           raw: nil
         }}
    end
  end

  # Returns true when the issue is already in the desired target state and
  # has the correct label (or no label is needed). Skipping the PATCH in
  # this case prevents redundant API calls — e.g. when two concurrent close
  # actions race through the `:close` transition and both trigger SyncTracker,
  # the second PATCH to an already-closed issue would otherwise 422.
  defp already_in_state?(issue, target_state, target_label) do
    issue["state"] == target_state and
      (target_label == nil or target_label in current_label_names(issue))
  end

  # Labels the adapter owns: every label named in the status_map. On a
  # transition we strip all of these, then add back the target's label — so
  # an issue never carries two status labels at once, and labels the adapter
  # didn't set are preserved.
  defp next_labels(cfg, issue, target_label) do
    managed =
      cfg.status_map
      |> Map.values()
      |> Enum.map(& &1.label)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    kept =
      issue
      |> current_label_names()
      |> Enum.reject(&MapSet.member?(managed, &1))

    case target_label do
      nil -> Enum.uniq(kept)
      label -> Enum.uniq(kept ++ [label])
    end
  end

  defp current_label_names(%{"labels" => labels}) when is_list(labels) do
    Enum.flat_map(labels, fn
      %{"name" => name} when is_binary(name) -> [name]
      name when is_binary(name) -> [name]
      _ -> []
    end)
  end

  defp current_label_names(_), do: []

  # ---- Internals: field translation ---------------------------------------

  # Task-domain field keys -> GitHub issue attributes.
  @field_map %{
    title: "title",
    description: "body"
  }

  defp translate_fields(fields_map) do
    Enum.reduce(fields_map, %{}, fn {key, value}, acc ->
      atom_key = if is_atom(key), do: key, else: safe_atom(key)

      case Map.fetch(@field_map, atom_key) do
        {:ok, gh_key} -> Map.put(acc, gh_key, value)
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

  defp integer_ref(s) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> {:ok, Integer.to_string(n)}
      _ -> :error
    end
  end

  defp issue_path(cfg, ref), do: "/repos/#{cfg.owner}/#{cfg.repo}/issues/#{ref}"

  # ---- Internals: HTTP ----------------------------------------------------

  # Gate through the shared priority-aware GitHub budget (bd-3p5vqc). Tracker
  # transitions/updates are foreground (a task is actively waiting) and so are
  # never withheld; the gate still feeds observed rate-limit headers back to
  # the limiter to keep its numbers current. No retry: unlike the merger, the
  # tracker doesn't do write-heavy bursts that provoke GitHub's secondary
  # rate limit.
  defp client(cfg), do: Provider.client(cfg, Error, stub_name: @stub_name)

  defp request(cfg, method, path, req_opts),
    do: Client.request(client(cfg), method, path, req_opts)

  defp handle_json(result), do: Client.handle_json(Provider.error_spec(Error), result)

  # For callbacks that only care about success vs failure (transition/update).
  defp expect_ok(result), do: Client.expect_ok(Provider.error_spec(Error), result)

  # `resp` is the full `%Req.Response{}` when available, so rate-limit headers
  # can be read to compute `retry_after_ms` (bd-2wilou — mirrors the same
  # classification `Wardmast.Mergers.Github.Error` already does for the merger
  # path, bd-1m8k7d).
  defp http_error(status, body, resp \\ nil),
    do: Client.http_error(Provider.error_spec(Error), status, body, resp)

  defp transport_error(exception),
    do: Client.transport_error(Provider.error_spec(Error), exception)
end
