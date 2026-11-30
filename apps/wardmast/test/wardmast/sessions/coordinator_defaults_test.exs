defmodule Wardmast.Sessions.CoordinatorDefaultsTest do
  @moduledoc """
  bd-7ppo1r (HC T9, bd-63wggf G4 / §3.3): the spend defaults a hosted
  coordinator session launches with — a premium-tier model at normal effort
  (never flagship), at most one running coordinator per workspace, and an idle
  TTL shorter than the old 24h that the reaper honours.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Sessions
  alias Wardmast.Sessions.CoordinatorDefaults
  alias Wardmast.Sessions.IdleReaper
  alias Wardmast.Sessions.Layout
  alias Wardmast.Sessions.Session
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub

  setup do
    SessionEnv.sandbox("coord-defaults")
    SessionRunnerStub.reset()

    previous = Application.get_env(:wardmast, :sessions_coordinator_defaults)
    put_defaults([])
    previous_reaper = Application.get_env(:wardmast, :sessions_idle_reaper)

    on_exit(fn ->
      restore(:sessions_coordinator_defaults, previous)
      restore(:sessions_idle_reaper, previous_reaper)
    end)

    {:ok, ws} = Ash.create(Workspace, %{name: "cd-ws", prefix: "cdw"})
    {:ok, other} = Ash.create(Workspace, %{name: "cd-other", prefix: "cdo"})
    {:ok, ws: ws, other: other}
  end

  # The test config lifts the cap (the session suites launch many coordinators
  # side by side); these tests run with the production default unless they say
  # otherwise.
  defp put_defaults(overrides) do
    Application.put_env(
      :wardmast,
      :sessions_coordinator_defaults,
      Keyword.merge([max_per_workspace: 1], overrides)
    )
  end

  defp restore(key, nil),
    do: Application.delete_env(:wardmast, key)

  defp restore(key, value), do: Application.put_env(:wardmast, key, value)

  defp launch(opts) do
    Sessions.launch(Keyword.merge([runner: SessionRunnerStub, ensure_reader: false], opts))
  end

  defp launch!(opts) do
    {:ok, session} = launch(opts)
    session
  end

  defp script!(session), do: File.read!(Layout.launch_script_path(session.id))

  describe "model and effort" do
    test "a launch with no explicit model passes the premium default at normal effort", %{ws: ws} do
      session = launch!(workspace_id: ws.id)

      script = script!(session)
      assert script =~ "--model opus"
      assert script =~ "--effort medium"
    end

    test "the configured default model and effort are what the CLI gets", %{ws: ws} do
      put_defaults(
        model: "sonnet",
        effort: "low"
      )

      script = script!(launch!(workspace_id: ws.id))
      assert script =~ "--model sonnet"
      assert script =~ "--effort low"
      refute script =~ "--model opus"
    end

    test "a configured tier resolves against the workspace's tier_models", %{ws: ws} do
      {:ok, ws} =
        Ash.update(
          ws,
          %{
            config: %{
              "agent" => %{
                "type" => "claude",
                "config" => %{"tier_models" => %{"premium" => "opus-4-6"}}
              }
            }
          },
          action: :update
        )

      assert script!(launch!(workspace_id: ws.id)) =~ "--model opus-4-6"
    end

    test "flagship is never the default, whatever the config asks for", %{ws: ws} do
      put_defaults(model_tier: "flagship")

      assert CoordinatorDefaults.model_tier() == "premium"
      script = script!(launch!(workspace_id: ws.id))
      assert script =~ "--model opus"
      refute script =~ "flagship"
    end

    test "an explicit model on the launch wins over the default", %{ws: ws} do
      script = script!(launch!(workspace_id: ws.id, model: "haiku"))

      assert script =~ "--model haiku"
      refute script =~ "--model opus"
    end

    test "a login session is not given a model", %{ws: ws} do
      session = launch!(workspace_id: ws.id, kind: :login, login_account: "x")
      refute script!(session) =~ "--model"
    end
  end

  describe "one running coordinator per workspace" do
    test "the built-in default is one per workspace" do
      Application.delete_env(:wardmast, :sessions_coordinator_defaults)
      assert CoordinatorDefaults.max_per_workspace() == 1
    end

    test "a second launch in the same workspace is refused
 with a clear message",
         %{ws: ws} do
      first = launch!(workspace_id: ws.id)

      assert {:error, {:coordinator_cap_reached, details}} = launch(workspace_id: ws.id)
      assert details.cap == 1
      assert details.workspace_id == ws.id
      assert details.running == [first.id]

      message = CoordinatorDefaults.describe_refusal(details)
      assert message =~ "already has 1 running coordinator"
      assert message =~ "limit is 1"
      assert message =~ "sessions_coordinator_defaults"

      # The refused launch wrote no row.
      assert [_only] = Sessions.list(status: :running)
      assert length(Sessions.list()) == 1
    end

    test "another workspace is unaffected", %{ws: ws, other: other} do
      launch!(workspace_id: ws.id)
      assert {:ok, _} = launch(workspace_id: other.id)
    end

    test "raising the cap admits another", %{ws: ws} do
      put_defaults(max_per_workspace: 2)

      launch!(workspace_id: ws.id)
      launch!(workspace_id: ws.id)
      assert {:error, {:coordinator_cap_reached, %{cap: 2}}} = launch(workspace_id: ws.id)
    end

    test "an ended coordinator frees the slot", %{ws: ws} do
      first = launch!(workspace_id: ws.id)
      assert {:error, {:coordinator_cap_reached, _}} = launch(workspace_id: ws.id)

      {:ok, _} = Sessions.kill(first.id, runner: SessionRunnerStub, reason: "done")
      assert {:ok, _} = launch(workspace_id: ws.id)
    end

    test "login and pair sessions neither count toward nor are refused by the cap", %{ws: ws} do
      launch!(workspace_id: ws.id, kind: :login, login_account: "a")
      launch!(workspace_id: ws.id, kind: :login, login_account: "b")
      assert {:ok, _} = launch(workspace_id: ws.id)
    end

    test "an issue-bound (refine) session is exempt", %{ws: ws} do
      {:ok, issue} = Ash.create(Wardmast.Tasks.Issue, %{title: "t", workspace_id: ws.id})
      launch!(workspace_id: ws.id)
      assert {:ok, _} = launch(workspace_id: ws.id, issue_id: issue.id, model: "opus")
    end

    test "a cap of nil lifts the limit", %{ws: ws} do
      put_defaults(max_per_workspace: nil)

      launch!(workspace_id: ws.id)
      assert {:ok, _} = launch(workspace_id: ws.id)
    end
  end

  describe "idle TTL" do
    test "the default is inside the 4-8h window, not the old 24h" do
      Application.delete_env(:wardmast, :sessions_idle_reaper)

      ttl = IdleReaper.idle_ttl_ms()
      assert ttl >= 4 * 3_600_000
      assert ttl <= 8 * 3_600_000
    end

    test "it is configurable" do
      Application.put_env(:wardmast, :sessions_idle_reaper, idle_ttl_ms: 90 * 60_000)
      assert IdleReaper.idle_ttl_ms() == 90 * 60_000
    end

    test "the reaper honours the default TTL: idle past it is killed, inside it is spared" do
      Application.delete_env(:wardmast, :sessions_idle_reaper)
      ttl = IdleReaper.idle_ttl_ms()

      stale = running_session!()
      fresh = running_session!()
      now = DateTime.utc_now()

      backdate(stale, started_at: DateTime.add(now, -(ttl + 60_000), :millisecond))
      backdate(fresh, started_at: DateTime.add(now, -(ttl - 60_000), :millisecond))

      assert :ok = IdleReaper.reap(runner: SessionRunnerStub, now: now)

      assert {:ok, %{status: :ended}} = Sessions.get(stale.id)
      assert {:ok, %{status: :running}} = Sessions.get(fresh.id)
    end

    test "remaining_ms counts down from the last activity; a pinned session has none" do
      Application.put_env(:wardmast, :sessions_idle_reaper, idle_ttl_ms: 3_600_000)
      session = running_session!()
      now = DateTime.add(session.started_at, 10 * 60_000, :millisecond)

      assert IdleReaper.remaining_ms(session, now) == 50 * 60_000
      assert IdleReaper.remaining_ms(%{session | keep_alive: true}, now) == nil

      later = DateTime.add(session.started_at, 2 * 3_600_000, :millisecond)
      assert IdleReaper.remaining_ms(session, later) == 0
    end
  end

  defp running_session! do
    {:ok, session} = Ash.create(Session, %{cwd: "/tmp/work"})
    {:ok, session} = Sessions.mark_running(session)
    session
  end

  defp backdate(session, attrs) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      Wardmast.Repo.update_all(from(s in Session, where: s.id == ^session.id), set: attrs)
  end
end
