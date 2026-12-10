defmodule WardmastWeb.Api.SessionFirstRunController do
  @moduledoc """
  Server-computed first-run state and brief for coordinator sessions
  (HC T7, bd-bn7brt). Backs `ward prime` for bring-your-own sessions so the
  CLI and the hosted `SessionStart` hook read from one server-side source.
  """

  use WardmastWeb, :controller

  alias Wardmast.Sessions.FirstRun

  def show(conn, _params) do
    scope = conn.assigns[:mcp_scope]

    state =
      FirstRun.state(
        exclude_session_id: scope && scope.session_id,
        can_dispatch: (scope && scope.can_dispatch) == true
      )

    json(conn, %{
      first_run: state.first_run?,
      reasons: Enum.map(state.reasons, &Atom.to_string/1),
      state: %{
        first_run: state.first_run?,
        reasons: Enum.map(state.reasons, &Atom.to_string/1),
        has_workspace: state.has_workspace?,
        workspace_count: state.workspace_count,
        workspaces: state.workspaces,
        has_repos: state.has_repos?,
        repo_count: state.repo_count,
        has_tracker: state.has_tracker?,
        has_prior_coordinator_session: state.has_prior_coordinator_session?,
        has_account: state.has_account?,
        completed: state.completed,
        can_dispatch: state.can_dispatch?
      },
      brief: if(state.first_run?, do: FirstRun.brief(state), else: nil)
    })
  end
end
