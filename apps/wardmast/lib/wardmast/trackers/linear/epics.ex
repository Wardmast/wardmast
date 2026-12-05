defmodule Wardmast.Trackers.Linear.Epics do
  @moduledoc """
  Pure helpers behind `Wardmast.Trackers.Linear`'s native-epic support
  (`docs/design/native-tracker-epics.md` §1.5): ref parsing, issue-type /
  epic derivation from a fetched issue map, project normalisation and the
  GraphQL documents. No I/O lives here — the adapter owns every request.

  ## Two epic constructs

    * **`parent_issue`** (default) — an epic is a Linear issue; children point
      at it with `parentId`. Its ref is the issue identifier (`"ENG-10"`).
    * **`project`** (`epic_mode: "project"`) — an epic is a Linear Project;
      children point at it with `projectId`. Its ref is `"project-<uuid>"`.

  ## Complexity

  Linear rejects any single query above 10,000 complexity points (0.1 per
  scalar field, 1 per object, multiplied by a connection's `first`). Reading an
  epic's children therefore never nests `children` under the epic: it is the
  flat `issues(filter: {parent: {id: {eq: $id}}}, first: 100)` below, with the
  one nested connection (`assignees`) explicitly capped, so a full page costs
  roughly 1,000 points.
  """

  @project_prefix "project-"
  @uuid_re ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/

  # Children fetched per page and the page ceiling (bounds a runaway epic).
  @page_size 100
  @max_pages 10

  @doc "Maximum pages a single `search_stories` walk follows."
  @spec max_pages() :: pos_integer()
  def max_pages, do: @max_pages

  # ---- refs ---------------------------------------------------------------

  @doc "`{:ok, uuid}` when `ref` is a `\"project-<uuid>\"` epic ref."
  @spec project_uuid(term()) :: {:ok, String.t()} | :error
  def project_uuid(@project_prefix <> uuid) when uuid != "" do
    if Regex.match?(~r/^[0-9A-Za-z-]+$/, uuid), do: {:ok, uuid}, else: :error
  end

  def project_uuid(_), do: :error

  @spec project_ref?(term()) :: boolean()
  def project_ref?(ref), do: match?({:ok, _}, project_uuid(ref))

  @spec project_ref(String.t()) :: String.t()
  def project_ref(uuid) when is_binary(uuid), do: @project_prefix <> uuid

  @spec uuid?(term()) :: boolean()
  def uuid?(s) when is_binary(s), do: Regex.match?(@uuid_re, s)
  def uuid?(_), do: false

  # ---- inbound derivation -------------------------------------------------

  # Linear's stock labels are Bug / Feature / Improvement. Only types that
  # expect a PR are ever derived (never :task / :research — see
  # `Tracker.extract_issue_type/1`).
  @label_types %{
    "bug" => :bug,
    "feature" => :feature,
    "improvement" => :chore,
    "chore" => :chore
  }

  @doc """
  The Wardmast issue type of a fetched issue: the epic label (the configured
  `epic_label` or `"epic"`) wins, then an explicit Bug / Feature / Improvement
  label, then — structurally — an issue that has sub-issues is an `:epic`.
  """
  @spec issue_type(map(), String.t() | nil) :: {:ok, atom()} | nil
  def issue_type(issue_map, epic_label) when is_map(issue_map) do
    names = label_names(issue_map)
    epic_names = ["epic" | epic_label |> List.wrap() |> Enum.map(&String.downcase/1)]

    cond do
      Enum.any?(names, &(&1 in epic_names)) -> {:ok, :epic}
      type = Enum.find_value(names, &Map.get(@label_types, &1)) -> {:ok, type}
      has_children?(issue_map) -> {:ok, :epic}
      true -> nil
    end
  end

  defp label_names(%{"labels" => %{"nodes" => nodes}}) when is_list(nodes) do
    for %{"name" => name} <- nodes, is_binary(name), do: String.downcase(name)
  end

  defp label_names(_), do: []

  defp has_children?(%{"children" => %{"nodes" => [_ | _]}}), do: true
  defp has_children?(_), do: false

  @doc "The parent-issue epic of a fetched issue, or `nil`."
  @spec parent_epic(map()) :: {:ok, map()} | nil
  def parent_epic(%{"parent" => %{"identifier" => id} = parent}) when is_binary(id) do
    {:ok,
     %{
       ref: id,
       title: non_blank(parent["title"]) || id,
       description: parent["description"] || ""
     }}
  end

  def parent_epic(_), do: nil

  @doc "The project epic (`\"project-<uuid>\"`) of a fetched issue, or `nil`."
  @spec project_epic(map()) :: {:ok, map()} | nil
  def project_epic(%{"project" => %{"id" => uuid} = project}) when is_binary(uuid) do
    {:ok,
     %{
       ref: project_ref(uuid),
       title: non_blank(project["name"]) || project_ref(uuid),
       description: project["description"] || ""
     }}
  end

  def project_epic(_), do: nil

  defp non_blank(s) when is_binary(s) and s != "", do: s
  defp non_blank(_), do: nil

  # ---- projects -----------------------------------------------------------

  # ProjectStatus types → the issue-state vocabulary the adapter's transition
  # helpers (`guard_forward/4`, `resolve_state_id/3`) already speak.
  @project_state_types %{
    "backlog" => "backlog",
    "planned" => "unstarted",
    "started" => "started",
    "paused" => "started",
    "completed" => "completed",
    "canceled" => "cancelled"
  }

  @doc "A ProjectStatus as an issue-shaped workflow state."
  @spec normalize_status(map() | nil) :: map() | nil
  def normalize_status(%{"type" => type} = status) do
    Map.put(status, "type", Map.get(@project_state_types, type, type))
  end

  def normalize_status(_), do: nil

  @doc "A fetched project as the issue-shaped map the `Tracker` callbacks read."
  @spec normalize_project(map()) :: map()
  def normalize_project(%{"id" => uuid} = project) do
    %{
      "id" => uuid,
      "identifier" => project_ref(uuid),
      "title" => project["name"] || "(no title)",
      "description" => project["description"] || "",
      "url" => project["url"],
      "state" => normalize_status(project["status"]),
      "assignees" => %{"nodes" => []},
      "team" => nil
    }
  end

  # ---- GraphQL documents --------------------------------------------------

  def project_query do
    """
    query Project($id: String!) {
      project(id: $id) {
        id
        name
        description
        url
        status {
          id
          name
          type
          position
        }
      }
    }
    """
  end

  def project_statuses_query do
    """
    query ProjectStatuses {
      projectStatuses {
        nodes {
          id
          name
          type
          position
        }
      }
    }
    """
  end

  def project_create_mutation do
    """
    mutation CreateProject($input: ProjectCreateInput!) {
      projectCreate(input: $input) {
        success
        project {
          id
          name
        }
      }
    }
    """
  end

  def project_update_mutation do
    """
    mutation UpdateProject($id: String!, $input: ProjectUpdateInput!) {
      projectUpdate(id: $id, input: $input) {
        success
      }
    }
    """
  end

  def project_comment_mutation do
    """
    mutation CreateProjectUpdate($projectId: String!, $body: String!) {
      projectUpdateCreate(input: { projectId: $projectId, body: $body }) {
        success
      }
    }
    """
  end

  def project_link_mutation do
    """
    mutation CreateProjectLink($projectId: String!, $url: String!, $title: String!) {
      entityExternalLinkCreate(input: { projectId: $projectId, url: $url, label: $title }) {
        success
      }
    }
    """
  end

  def labels_query do
    """
    query EpicLabels($filter: IssueLabelFilter) {
      issueLabels(filter: $filter, first: 20) {
        nodes {
          id
          name
          team {
            id
          }
        }
      }
    }
    """
  end

  def label_create_mutation do
    """
    mutation CreateEpicLabel($input: IssueLabelCreateInput!) {
      issueLabelCreate(input: $input) {
        success
        issueLabel {
          id
        }
      }
    }
    """
  end

  @doc """
  Flat page of an epic's children: the epic is addressed by `filter`
  (`parent.id` / `project.id`), never by nesting `children` under it.
  """
  def epic_children_query do
    """
    query EpicChildren($filter: IssueFilter, $after: String) {
      issues(filter: $filter, first: #{@page_size}, after: $after) {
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
          assignees(first: 5) {
            nodes {
              id
              name
              email
            }
          }
        }
        pageInfo {
          hasNextPage
          endCursor
        }
      }
    }
    """
  end
end
