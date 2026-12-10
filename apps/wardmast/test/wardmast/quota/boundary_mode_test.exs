defmodule Wardmast.Quota.BoundaryModeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Accounts
  alias Wardmast.Quota
  alias Wardmast.Quota.CloudCode
  alias Wardmast.Quota.Codex
  alias Wardmast.Quota.GrantRefresher
  alias Wardmast.Quota.OAuthUsage
  alias Wardmast.Quota.StalenessWatch
  alias Wardmast.Settings
  alias Wardmast.Tasks.Workspace

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_settings_bnd = Settings.boundary_mode()
    prev_codex_stub = Application.get_env(:wardmast, :codex_quota_http_stub)

    on_exit(fn ->
      restore_app_env(:boundary_mode, prev_bnd)
      restore_app_env(:codex_quota_http_stub, prev_codex_stub)
      Settings.set_boundary_mode(prev_settings_bnd)
    end)

    :ok
  end

  defp restore_app_env(k, nil), do: Application.delete_env(:wardmast, k)
  defp restore_app_env(k, v), do: Application.put_env(:wardmast, k, v)

  test "OAuthUsage refuses public Anthropic endpoint in boundary mode and allows internal endpoint" do
    Application.put_env(:wardmast, :boundary_mode, true)
    parent = self()
    stub = :"oauth_bnd_#{System.unique_integer([:positive])}"

    Req.Test.stub(stub, fn conn ->
      send(parent, {:http_hit, conn.host, conn.request_path})

      Req.Test.json(conn, %{
        "five_hour" => %{"utilization" => 12.0, "resets_at" => "2026-12-10T01:00:00Z"},
        "seven_day" => %{"utilization" => 34.0, "resets_at" => "2026-12-15T00:00:00Z"}
      })
    end)

    assert {:error, :boundary_mode} =
             OAuthUsage.fetch(token: "sk-ant-test", plug: {Req.Test, stub})

    refute_receive {:http_hit, _, _}

    assert {:ok, %{utilization_5h: 0.12}} =
             OAuthUsage.fetch(
               token: "sk-ant-test",
               base_url: "https://usage.internal",
               plug: {Req.Test, stub}
             )

    assert_receive {:http_hit, "usage.internal", "/api/oauth/usage"}
  end

  test "Quota.capture_oauth_usage skips OAuth accounts in boundary mode without custom endpoint" do
    uniq = System.unique_integer([:positive])

    {:ok, account} =
      Accounts.create_account(%{
        "provider" => "claude",
        "slug" => "bnd-oauth-#{uniq}"
      })

    Application.put_env(:wardmast, :boundary_mode, true)

    assert {:ok, :skipped} = Quota.capture_oauth_usage(account.id)
  end

  test "Codex.fetch refuses public endpoints in boundary mode and allows internal usage_url" do
    Application.put_env(:wardmast, :boundary_mode, true)
    Application.put_env(:wardmast, :codex_quota_http_stub, true)
    parent = self()

    Req.Test.stub(Wardmast.Quota.Codex.HTTP, fn conn ->
      send(parent, {:codex_http, conn.host, conn.request_path})

      Req.Test.json(conn, %{
        "rate_limit" => %{
          "primary_window" => %{
            "used_percent" => 10,
            "reset_after_seconds" => 600,
            "limit_window_seconds" => 18_000
          }
        }
      })
    end)

    uniq = System.unique_integer([:positive])
    {:ok, ws} = Ash.create(Workspace, %{name: "ws-codex-bnd-#{uniq}"})
    {:ok, acc} = Accounts.create_account(%{"provider" => "codex", "slug" => "codex-bnd-#{uniq}"})
    {:ok, _} = Accounts.attach_workspace(ws.id, :codex, acc.id)

    creds = %{access_token: "tok", account_id: "acct-1"}

    res = Codex.fetch(ws.id, credentials: creds)
    assert res.codex == nil
    assert res.auth_expired == false
    assert res.message =~ "boundary mode"
    refute_receive {:codex_http, _, _}

    ok_res =
      Codex.fetch(ws.id,
        credentials: creds,
        usage_url: "https://codex.internal/backend-api/wham/usage"
      )

    assert ok_res.message == nil
    assert ok_res.codex != nil
    assert_receive {:codex_http, "codex.internal", "/backend-api/wham/usage"}
  end

  test "CloudCode.antigravity skips agy subprocess in boundary mode unless internal usage_url is set" do
    Application.put_env(:wardmast, :boundary_mode, true)
    snap = CloudCode.antigravity(agy_cmd: "false")
    assert snap.message =~ "boundary mode"
  end

  test "GrantRefresher skips refreshing grants when boundary mode disables OAuth polling" do
    Application.put_env(:wardmast, :boundary_mode, true)
    parent = self()

    pid =
      start_supervised!(
        {GrantRefresher,
         name: :"gr_bnd_#{System.unique_integer([:positive])}",
         enabled: true,
         grants_fun: fn ->
           send(parent, :grants_polled)
           []
         end}
      )

    :ok = GrantRefresher.tick(pid)
    refute_receive :grants_polled
  end

  test "StalenessWatch.read_claude_snapshots omits OAuth accounts when boundary mode disables polling" do
    uniq = System.unique_integer([:positive])

    {:ok, acc} =
      Accounts.create_account(%{
        "provider" => "claude",
        "slug" => "bnd-stale-#{uniq}"
      })

    {:ok, ws} = Ash.create(Workspace, %{name: "ws-stale-#{uniq}"})
    {:ok, _} = Accounts.attach_workspace(ws.id, :claude, acc.id)

    Application.put_env(:wardmast, :boundary_mode, true)
    assert {:ok, entries} = StalenessWatch.read_claude_snapshots()
    refute Enum.any?(entries, &(&1.account.id == acc.id))
  end
end
