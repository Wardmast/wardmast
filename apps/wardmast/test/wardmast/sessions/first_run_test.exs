defmodule Wardmast.Sessions.FirstRunTest do
  @moduledoc """
  HC T7 (bd-bn7brt, bd-63wggf §3.2): server-computed `first_run` state,
  trigger conditions, completion marker, and state-driven brief.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Accounts
  alias Wardmast.Sessions.FirstRun
  alias Wardmast.Sessions.Session
  alias Wardmast.Settings
  alias Wardmast.Tasks.Issue
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Test.LeakDenylist

  setup do
    on_exit(fn ->
      Settings.set_coordinator_first_run_completed(nil)
    end)

    :ok
  end

  defp create_workspace!(attrs \\ %{}) do
    defaults = %{name: "ws-#{System.unique_integer([:positive])}", prefix: "ex", config: %{}}
    {:ok, ws} = Ash.create(Workspace, Map.merge(defaults, attrs))
    ws
  end

  defp create_session!(attrs \\ %{}) do
    defaults = %{provider: :claude_code, kind: :coordinator}
    {:ok, session} = Ash.create(Session, Map.merge(defaults, attrs))
    session
  end

  defp repo_config(name \\ "app", path \\ "/srv/example/app"),
    do: %{"repo_paths" => %{name => path}}

  defp tracker_config(type \\ "github"),
    do: %{"tracker" => %{"type" => type, "config" => %{"owner" => "acme", "repo" => "app"}}}

  describe "trigger conditions" do
    test "no workspace -> first_run is true with :no_workspace, :no_repos, :no_tracker, :no_prior_coordinator_session" do
      state = FirstRun.state()

      assert state.first_run?
      assert :no_workspace in state.reasons
      assert :no_repos in state.reasons
      assert :no_tracker in state.reasons
      assert :no_prior_coordinator_session in state.reasons
      refute state.has_workspace?
      refute state.has_repos?
      refute state.has_tracker?
      refute state.has_prior_coordinator_session?
    end

    test "workspace with no repos -> first_run is true with :no_repos" do
      create_workspace!(%{config: tracker_config()})
      create_session!()

      state = FirstRun.state()

      assert state.first_run?
      assert state.has_workspace?
      refute state.has_repos?
      assert state.has_tracker?
      assert state.has_prior_coordinator_session?
      assert state.reasons == [:no_repos]
    end

    test "workspace and repo with no tracker -> first_run is true with :no_tracker" do
      create_workspace!(%{config: repo_config()})
      create_session!()

      state = FirstRun.state()

      assert state.first_run?
      assert state.has_workspace?
      assert state.has_repos?
      refute state.has_tracker?
      assert state.has_prior_coordinator_session?
      assert state.reasons == [:no_tracker]
    end

    test "workspace, repo, and tracker with no prior coordinator session -> first_run is true with :no_prior_coordinator_session" do
      ws = create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      {:ok, pair_issue} = Ash.create(Issue, %{title: "pair target", workspace_id: ws.id})
      {:ok, refine_issue} = Ash.create(Issue, %{title: "refine target", workspace_id: ws.id})

      # Non-coordinator sessions (login, pair, refine) must not satisfy prior coordinator session.
      create_session!(%{kind: :login, login_account: "acct"})
      create_session!(%{kind: :pair, workspace_id: ws.id, issue_id: pair_issue.id})
      create_session!(%{kind: :coordinator, workspace_id: ws.id, issue_id: refine_issue.id})

      state = FirstRun.state()

      assert state.first_run?
      assert state.has_workspace?
      assert state.has_repos?
      assert state.has_tracker?
      refute state.has_prior_coordinator_session?
      assert state.reasons == [:no_prior_coordinator_session]
    end

    test "exclude_session_id ignores the session currently being launched" do
      create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      current = create_session!()

      state = FirstRun.state(exclude_session_id: current.id)

      assert state.first_run?
      refute state.has_prior_coordinator_session?
      assert state.reasons == [:no_prior_coordinator_session]
    end

    test "workspace, repo, tracker, and prior coordinator session -> first_run is false" do
      create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      create_session!()

      state = FirstRun.state()

      refute state.first_run?
      assert state.reasons == []
      assert state.has_workspace?
      assert state.has_repos?
      assert state.has_tracker?
      assert state.has_prior_coordinator_session?
    end

    test "accepts preloaded :workspaces without querying workspaces again" do
      ws = create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      create_session!()

      ref = make_ref()
      parent = self()

      :telemetry.attach(
        ref,
        [:wardmast, :repo, :query],
        fn _event, _m, meta, _c -> send(parent, {:query, ref, meta.source}) end,
        nil
      )

      state =
        try do
          FirstRun.state(workspaces: [ws])
        after
          :telemetry.detach(ref)
        end

      refute state.first_run?
      assert state.has_workspace?
      assert state.workspace_count == 1
      refute_receive {:query, ^ref, "workspaces"}
    end
  end

  describe "completion marker and show again" do
    test "completion marker clears first_run even when trigger conditions remain true" do
      # Empty install: all 4 triggers active.
      assert FirstRun.first_run?()

      assert {:ok, true} = FirstRun.complete()
      assert Settings.coordinator_first_run_completed() == true
      refute FirstRun.first_run?()
      assert FirstRun.state().completed == true
    end

    test "show_again forces first_run on even when all triggers are satisfied" do
      create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      create_session!()
      refute FirstRun.first_run?()

      assert {:ok, false} = FirstRun.show_again()
      assert Settings.coordinator_first_run_completed() == false
      assert FirstRun.first_run?()

      assert {:ok, true} = FirstRun.complete()
      refute FirstRun.first_run?()
    end

    test "reset clears the override back to automatic trigger evaluation" do
      create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      create_session!()

      assert {:ok, false} = FirstRun.show_again()
      assert FirstRun.first_run?()

      assert {:ok, nil} = FirstRun.reset()
      refute FirstRun.first_run?()
    end
  end

  describe "state-driven brief and single source" do
    test "greets, checks doctor/MCP state, offers first workspace/ticket, explains dispatch is off" do
      state = FirstRun.state()
      brief = FirstRun.brief(state)

      assert brief =~ ~r/welcome|first-run/i
      assert brief =~ "ward doctor"
      assert brief =~ "workspace_list"
      assert brief =~ "repo_list"
      assert brief =~ "workspace_config_set"
      assert brief =~ "account_list"
      assert brief =~ "ticket_create"
      assert brief =~ "dispatch"
      assert brief =~ ~r/off/i
      assert brief =~ "coordinator.first_run_completed"
    end

    test "adapts to partial setup (workspace present, account connected, tracker missing)" do
      create_workspace!(%{name: "acme", prefix: "ac", config: repo_config("core")})

      {:ok, _acct} =
        Accounts.create_account(%{
          provider: :claude,
          slug: "main",
          label: "Main",
          enabled: true
        })

      state = FirstRun.state()
      brief = FirstRun.brief(state)

      assert state.has_workspace?
      assert state.has_repos?
      refute state.has_tracker?
      assert state.has_account?

      assert brief =~ "acme"
      assert brief =~ "workspace_config_overview"
      assert brief =~ "No external tracker"
      assert brief =~ "Offer to help create"
    end

    test "reopened intro notes operator requested it again" do
      create_workspace!(%{config: Map.merge(repo_config(), tracker_config())})
      create_session!()
      {:ok, false} = FirstRun.show_again()

      brief = FirstRun.brief(FirstRun.state())
      assert brief =~ ~r/again|reopened/i
    end

    test "template and rendered outputs contain no leak-denylist strings" do
      source = File.read!(FirstRun.template_path())
      assert LeakDenylist.hits(source) == []

      for first_run? <- [true],
          has_ws <- [false, true],
          has_repos <- [false, true],
          has_tracker <- [false, true],
          has_account <- [false, true],
          can_dispatch <- [false, true],
          completed <- [nil, false] do
        state = %{
          first_run?: first_run?,
          reasons: [],
          completed: completed,
          has_workspace?: has_ws,
          workspace_count: if(has_ws, do: 1, else: 0),
          workspaces:
            if(has_ws,
              do: [%{id: "ws-1", name: "example", prefix: "ex", tracker_type: "none", repos: []}],
              else: []
            ),
          has_repos?: has_repos,
          repo_count: if(has_repos, do: 1, else: 0),
          has_tracker?: has_tracker,
          has_prior_coordinator_session?: false,
          has_account?: has_account,
          can_dispatch?: can_dispatch
        }

        assert LeakDenylist.hits(FirstRun.brief(state)) == []
      end
    end
  end
end
