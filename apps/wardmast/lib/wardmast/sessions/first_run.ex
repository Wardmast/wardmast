defmodule Wardmast.Sessions.FirstRun do
  @moduledoc """
  Server-computed first-run state and state-driven brief for coordinator
  sessions (HC T7, bd-bn7brt; design bd-63wggf §3.2).

  ## Trigger conditions

  When the completion marker (`Wardmast.Settings.coordinator_first_run_completed/0`)
  is `nil`, `first_run?` is `true` if **any** of the following hold:

    * `:no_workspace` — no `Wardmast.Tasks.Workspace` exists;
    * `:no_repos` — no workspace configures `repo_paths` (and `:wardmast, :repo_paths` is empty);
    * `:no_tracker` — no workspace configures a tracker other than `:none`;
    * `:no_prior_coordinator_session` — no prior `:coordinator` session
      (excluding `issue_id`-bound refine sessions and, when passed,
      `:exclude_session_id` for the session currently being provisioned).

  ## Completion marker

  `coordinator.first_run_completed` (`Wardmast.Settings`):

    * `true` — clears `first_run` (`first_run?: false`), even if trigger
      conditions remain true (e.g. intentional local-only `tracker: none`);
    * `false` — forces `first_run` back on (`first_run?: true`, "show intro
      again" in the dock), even when all triggers are satisfied;
    * `nil` — automatic evaluation from the trigger conditions above.

  ## Single source of truth

  `apps/wardmast/priv/first_run_brief.md.eex` backs both the Claude Code
  `SessionStart` hook (`Wardmast.Agents.Claude.ConfigDir.Interactive`) and
  `ward prime` (`GET /api/sessions/first_run` + `WardmastCli.Cmd.Prime` for
  bring-your-own sessions).
  """

  require Ash.Query
  require EEx

  alias Wardmast.Accounts
  alias Wardmast.Accounts.ProviderAccount
  alias Wardmast.Sessions.Session
  alias Wardmast.Settings
  alias Wardmast.Tasks.RepoConfig
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Trackers

  @template_path Path.expand("../../../priv/first_run_brief.md.eex", __DIR__)
  @external_resource @template_path
  EEx.function_from_file(:defp, :render_template, @template_path, [:assigns])

  @type reason ::
          :no_workspace | :no_repos | :no_tracker | :no_prior_coordinator_session

  @type state :: %{
          first_run?: boolean(),
          reasons: [reason()],
          completed: boolean() | nil,
          has_workspace?: boolean(),
          workspace_count: non_neg_integer(),
          workspaces: [map()],
          has_repos?: boolean(),
          repo_count: non_neg_integer(),
          has_tracker?: boolean(),
          has_prior_coordinator_session?: boolean(),
          has_account?: boolean(),
          can_dispatch?: boolean()
        }

  @doc "Path to the single-source EEx brief template."
  @spec template_path() :: Path.t()
  def template_path, do: @template_path

  @doc """
  Compute the installation's coordinator first-run state server-side.

  ## Options

    * `:exclude_session_id` — a session id (typically the session currently
      being provisioned) excluded when checking for a prior coordinator session.
    * `:can_dispatch` — whether the target session has dispatch enabled
      (defaults to `false`).
    * `:workspaces` — pre-loaded `Wardmast.Tasks.Workspace` structs to reuse
      when the caller already read them (avoids a duplicate workspace query).
  """
  @spec state(keyword()) :: state()
  def state(opts \\ []) do
    workspaces =
      case Keyword.fetch(opts, :workspaces) do
        {:ok, list} when is_list(list) -> list
        _ -> Workspace |> Ash.Query.sort(name: :asc) |> Ash.read!()
      end

    ws_summaries = Enum.map(workspaces, &workspace_summary/1)
    repo_count = count_repos(ws_summaries)

    has_workspace? = workspaces != []
    has_repos? = repo_count > 0
    has_tracker? = Enum.any?(ws_summaries, &(&1.tracker_type != "none"))

    has_prior_coordinator_session? =
      prior_coordinator_session?(Keyword.get(opts, :exclude_session_id))

    reasons =
      []
      |> maybe_add(not has_workspace?, :no_workspace)
      |> maybe_add(not has_repos?, :no_repos)
      |> maybe_add(not has_tracker?, :no_tracker)
      |> maybe_add(not has_prior_coordinator_session?, :no_prior_coordinator_session)
      |> Enum.reverse()

    completed = Settings.coordinator_first_run_completed()

    first_run? =
      case completed do
        true -> false
        false -> true
        nil -> reasons != []
      end

    %{
      first_run?: first_run?,
      reasons: reasons,
      completed: completed,
      has_workspace?: has_workspace?,
      workspace_count: length(workspaces),
      workspaces: ws_summaries,
      has_repos?: has_repos?,
      repo_count: repo_count,
      has_tracker?: has_tracker?,
      has_prior_coordinator_session?: has_prior_coordinator_session?,
      has_account?: connected_account?(),
      can_dispatch?: Keyword.get(opts, :can_dispatch, false) == true
    }
  end

  @doc "Whether `first_run` is currently active."
  @spec first_run?(keyword()) :: boolean()
  def first_run?(opts \\ []) do
    case Settings.coordinator_first_run_completed() do
      true -> false
      false -> true
      nil -> state(opts).first_run?
    end
  end

  @doc "Mark the first-run coordinator intro complete (`coordinator.first_run_completed = true`)."
  @spec complete() :: {:ok, boolean()} | {:error, term()}
  def complete, do: Settings.set_coordinator_first_run_completed(true)

  @doc "Force the first-run coordinator intro on (`coordinator.first_run_completed = false`)."
  @spec show_again() :: {:ok, boolean()} | {:error, term()}
  def show_again, do: Settings.set_coordinator_first_run_completed(false)

  @doc "Clear the explicit override so trigger conditions govern `first_run` again."
  @spec reset() :: {:ok, nil} | {:error, term()}
  def reset, do: Settings.set_coordinator_first_run_completed(nil)

  @doc "Render the state-driven first-run brief from the single-source template."
  @spec brief(state() | map()) :: String.t()
  def brief(state \\ state()) when is_map(state) do
    state |> normalize_assigns() |> render_template() |> String.trim()
  end

  # ---- internals ----------------------------------------------------------

  defp workspace_summary(%Workspace{} = ws) do
    repo_paths =
      case get_in(ws.config || %{}, ["repo_paths"]) do
        %{} = map ->
          map
          |> Enum.filter(fn {_name, entry} -> RepoConfig.repo_path_from_config(entry) != nil end)
          |> Enum.map(&elem(&1, 0))
          |> Enum.sort()

        _ ->
          []
      end

    %{
      id: ws.id,
      name: ws.name,
      prefix: ws.prefix,
      tracker_type: ws |> Trackers.workspace_type() |> Atom.to_string(),
      repos: repo_paths
    }
  end

  defp count_repos(ws_summaries) do
    ws_count = Enum.sum(Enum.map(ws_summaries, &length(&1.repos)))

    app_count =
      case Application.get_env(:wardmast, :repo_paths, %{}) do
        %{} = map ->
          Enum.count(map, fn {_name, entry} -> RepoConfig.repo_path_from_config(entry) != nil end)

        _ ->
          0
      end

    ws_count + app_count
  end

  defp prior_coordinator_session?(exclude_id) do
    query =
      Session
      |> Ash.Query.filter(kind == :coordinator and is_nil(issue_id))
      |> maybe_exclude_session(exclude_id)
      |> Ash.Query.limit(1)

    Ash.read!(query) != []
  end

  defp maybe_exclude_session(query, id) when is_binary(id) and id != "",
    do: Ash.Query.filter(query, id != ^id)

  defp maybe_exclude_session(query, _), do: query

  defp connected_account? do
    Accounts.list_accounts()
    |> Enum.any?(fn
      %ProviderAccount{enabled: true, deleted_at: nil, merged_into_id: nil} -> true
      _ -> false
    end)
  end

  defp maybe_add(list, true, reason), do: [reason | list]
  defp maybe_add(list, false, _reason), do: list

  defp normalize_assigns(state) do
    %{
      has_workspace?: Map.get(state, :has_workspace?, false),
      workspace_count: Map.get(state, :workspace_count, 0),
      workspaces: Map.get(state, :workspaces, []),
      has_repos?: Map.get(state, :has_repos?, false),
      repo_count: Map.get(state, :repo_count, 0),
      has_tracker?: Map.get(state, :has_tracker?, false),
      has_account?: Map.get(state, :has_account?, false),
      can_dispatch?: Map.get(state, :can_dispatch?, false),
      completed: Map.get(state, :completed)
    }
  end
end
