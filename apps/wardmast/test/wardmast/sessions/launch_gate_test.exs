defmodule Wardmast.Sessions.LaunchGateTest do
  @moduledoc """
  bd-cq6kua (HC T10, bd-63wggf G4 / §3.3): the quota-aware launch gate. A
  coordinator launch reads what `Wardmast.Quota` reports for the account the
  session will spend from — the same `Wardmast.Quota.Gate.gating_window/3`
  verdict the dispatch gate and `quota_get` give — and, when the account is
  near its limit, warns (the default) or refuses, per policy.
  """
  use Wardmast.DataCase, async: false

  # The gate logs every warn/refuse verdict; keep the run quiet.
  @moduletag :capture_log

  alias Wardmast.Quota.AnthropicQuota
  alias Wardmast.Sessions
  alias Wardmast.Sessions.LaunchGate
  alias Wardmast.Sessions.Session
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub

  require Ash.Query

  setup do
    SessionEnv.sandbox("launch-gate")
    SessionRunnerStub.reset()

    previous = Application.fetch_env(:wardmast, :sessions_launch_gate)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:wardmast, :sessions_launch_gate, value)
        :error -> Application.delete_env(:wardmast, :sessions_launch_gate)
      end
    end)

    {:ok, ws} = Ash.create(Workspace, %{name: "lg-ws", prefix: "lgw"})
    %{ws: ws}
  end

  defp put_policy(nil), do: Application.delete_env(:wardmast, :sessions_launch_gate)

  defp put_policy(policy),
    do: Application.put_env(:wardmast, :sessions_launch_gate, policy: policy)

  defp seed_quota(ws, attrs) do
    Ash.create!(
      AnthropicQuota,
      Map.merge(
        %{
          provider_account_id: quota_account_id!(ws.id),
          provider: "claude",
          captured_at: DateTime.utc_now() |> DateTime.truncate(:second)
        },
        attrs
      )
    )
  end

  # 92% of the 5h window against the default 85% ceiling.
  defp near_limit(ws), do: seed_quota(ws, %{status_5h: "allowed", utilization_5h: 0.92})
  defp headroom(ws), do: seed_quota(ws, %{status_5h: "allowed", utilization_5h: 0.10})

  defp launch(opts) do
    Sessions.launch(Keyword.merge([runner: SessionRunnerStub, ensure_reader: false], opts))
  end

  defp sessions_in(ws) do
    Session
    |> Ash.Query.filter(workspace_id == ^ws.id)
    |> Ash.read!()
  end

  describe "policy" do
    test "defaults to warn" do
      put_policy(nil)
      assert LaunchGate.policy() == :warn
    end

    test "is configurable, and a nonsense value reads as the default" do
      put_policy(:refuse)
      assert LaunchGate.policy() == :refuse
      put_policy(:off)
      assert LaunchGate.policy() == :off
      put_policy("refuse")
      assert LaunchGate.policy() == :refuse
      put_policy(:explode)
      assert LaunchGate.policy() == :warn
    end
  end

  describe "warn (the default)" do
    test "the launch goes ahead and the session carries the warning", %{ws: ws} do
      put_policy(nil)
      near_limit(ws)

      assert {:ok, session} = launch(workspace_id: ws.id)
      assert session.status == :running
      assert session.launch_warning =~ "near its quota limit"
      assert session.launch_warning =~ "92%"

      {:ok, persisted} = Sessions.get(session.id)
      assert persisted.launch_warning == session.launch_warning
    end

    test "an account with headroom launches with no warning", %{ws: ws} do
      put_policy(nil)
      headroom(ws)

      assert {:ok, session} = launch(workspace_id: ws.id)
      assert session.launch_warning == nil
    end

    test "no quota reading yet fails open, even under refuse", %{ws: ws} do
      put_policy(:refuse)

      assert {:ok, session} = launch(workspace_id: ws.id)
      assert session.launch_warning == nil
    end

    test "the long window counts as well as the 5h one", %{ws: ws} do
      put_policy(nil)
      seed_quota(ws, %{status_5h: "allowed", utilization_5h: 0.10, utilization_7d: 0.95})

      assert {:ok, session} = launch(workspace_id: ws.id)
      assert session.launch_warning =~ "7d"
    end
  end

  describe "refuse" do
    test "the launch is refused with the reason, and nothing is launched", %{ws: ws} do
      put_policy(:refuse)
      near_limit(ws)

      assert {:error, {:quota_near_limit, details}} = launch(workspace_id: ws.id)
      assert details.window == "5h"
      assert details.utilization == 0.92
      assert details.threshold == 0.85
      assert details.reason =~ "92%"

      assert SessionRunnerStub.calls("systemd-run") == []
      assert sessions_in(ws) == []

      message = LaunchGate.describe_refusal(details)
      assert message =~ "near its quota limit"
      assert message =~ ":sessions_launch_gate"
    end

    test "a provider already refusing requests is near its limit too", %{ws: ws} do
      put_policy(:refuse)
      seed_quota(ws, %{status_5h: "rejected", utilization_5h: 1.0})

      assert {:error, {:quota_near_limit, %{signal: :status}}} = launch(workspace_id: ws.id)
    end

    test "an account with headroom is not refused", %{ws: ws} do
      put_policy(:refuse)
      headroom(ws)

      assert {:ok, _session} = launch(workspace_id: ws.id)
    end
  end

  describe "off" do
    test "launches without consulting the quota", %{ws: ws} do
      put_policy(:off)
      near_limit(ws)

      assert {:ok, session} = launch(workspace_id: ws.id)
      assert session.launch_warning == nil
    end
  end

  describe "scope" do
    test "only a plain coordinator launch is gated", %{ws: ws} do
      put_policy(:refuse)
      near_limit(ws)

      assert {:ok, login} = launch(workspace_id: ws.id, kind: :login, login_account: "x")
      assert login.launch_warning == nil
    end

    test "an explicitly named account is the one whose quota is read", %{ws: ws} do
      put_policy(:refuse)
      near_limit(ws)
      account_id = quota_account_id!(ws.id)

      # No workspace in play: the account alone decides.
      assert {:error, {:quota_near_limit, %{account_id: ^account_id}}} =
               LaunchGate.check(account: account_id)
    end

    # The index's default launch: no workspace, no account. Its spend is
    # metered under the install-wide account (`UsageIngest`'s hop), so that is
    # the one whose quota is read.
    test "a cross-workspace launch reads the install-wide account" do
      put_policy(:refuse)

      account =
        Ash.create!(Wardmast.Accounts.ProviderAccount, %{provider: :claude, slug: "personal"})

      Ash.create!(AnthropicQuota, %{
        provider_account_id: account.id,
        provider: "claude",
        captured_at: DateTime.utc_now() |> DateTime.truncate(:second),
        status_5h: "allowed",
        utilization_5h: 0.92
      })

      account_id = account.id

      assert {:error, {:quota_near_limit, %{account_id: ^account_id, account: "claude:personal"}}} =
               launch([])
    end
  end
end
