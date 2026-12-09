defmodule Wardmast.Quota.QuotaEndpointTest do
  use Wardmast.DataCase, async: false

  @moduletag :capture_log

  alias Wardmast.Accounts
  alias Wardmast.Accounts.ProviderCredential
  alias Wardmast.Messages.Message
  alias Wardmast.Quota
  alias Wardmast.Quota.StalenessWatch
  alias Wardmast.Tasks.Workspace

  require Ash.Query

  defp setup_account!(ep_cfg) do
    uniq = System.unique_integer([:positive])
    {:ok, ws} = Ash.create(Workspace, %{name: "quota-ep-ws-#{uniq}"})

    {:ok, acct} =
      Accounts.create_account(%{
        "provider" => "claude",
        "slug" => "q-ep-#{uniq}",
        "endpoint_config" => ep_cfg
      })

    {:ok, _} = Accounts.attach_workspace(ws.id, :claude, acct.id)
    {ws, acct}
  end

  describe "capture_oauth_usage skips non-OAuth accounts" do
    test "does not call /api/oauth/usage for custom_base_url, bedrock, vertex, or api_key-only accounts" do
      test_pid = self()

      Req.Test.stub(Wardmast.Quota.OAuthUsage.HTTP, fn conn ->
        send(test_pid, :unexpected_oauth_http_call)
        Req.Test.json(conn, %{"five_hour" => %{"utilization" => 99}})
      end)

      control_stub = [
        run: fn _opts ->
          send(test_pid, :unexpected_control_channel_call)
          {:error, :unexpected}
        end
      ]

      for ep <- [
            %{"kind" => "custom_base_url", "base_url" => "https://gw.corp.internal"},
            %{"kind" => "bedrock", "region" => "us-gov-west-1"},
            %{"kind" => "vertex", "region" => "us-east5"}
          ] do
        {_ws, acct} = setup_account!(ep)

        assert {:ok, :skipped} =
                 Quota.capture_oauth_usage(acct.id,
                   plug: {Req.Test, Wardmast.Quota.OAuthUsage.HTTP},
                   control_channel: control_stub
                 )
      end

      {_ws_api, api_acct} = setup_account!(%{})

      Ash.create!(ProviderCredential, %{
        provider_account_id: api_acct.id,
        kind: :api_key,
        env_var: "ANTHROPIC_API_KEY",
        fingerprint: "fp-api-q-#{System.unique_integer([:positive])}",
        secret: "sk-ant-api03-key"
      })

      assert {:ok, :skipped} =
               Quota.capture_oauth_usage(api_acct.id,
                 plug: {Req.Test, Wardmast.Quota.OAuthUsage.HTTP},
                 control_channel: control_stub
               )

      refute_received :unexpected_oauth_http_call
      refute_received :unexpected_control_channel_call
    end

    test "capture_oauth_usage_for_group skips enterprise accounts while still polling OAuth accounts" do
      {ws_b, _} = setup_account!(%{"kind" => "bedrock", "region" => "us-east-1"})
      {ws_o, acct_o} = setup_account!(%{})

      Ash.create!(ProviderCredential, %{
        provider_account_id: acct_o.id,
        kind: :cli_credentials_file,
        env_var: "CLAUDE_CODE_OAUTH_TOKEN",
        fingerprint: "fp-oauth-q-#{System.unique_integer([:positive])}",
        secret: "oauth-tok-q"
      })

      on_exit(fn -> Wardmast.Quota.OAuthUsage.reset_account_cooldown!(acct_o.id) end)

      test_pid = self()

      Req.Test.stub(Wardmast.Quota.OAuthUsage.HTTP, fn conn ->
        send(test_pid, {:polled, Plug.Conn.get_req_header(conn, "authorization")})
        Req.Test.json(conn, %{"five_hour" => %{"utilization" => 12}})
      end)

      assert {:ok, [{:ok, :skipped}, {:ok, quota}]} =
               Quota.capture_oauth_usage_for_group([ws_b.id, ws_o.id],
                 plug: {Req.Test, Wardmast.Quota.OAuthUsage.HTTP}
               )

      assert quota.utilization_5h == 0.12
      assert_received {:polled, ["Bearer oauth-tok-q"]}
      refute_received {:polled, _}
    end

    test "refresh_and_serialize returns without calling OAuth usage API for enterprise account" do
      test_pid = self()

      Req.Test.stub(Wardmast.Quota.OAuthUsage.HTTP, fn conn ->
        send(test_pid, :unexpected_oauth_http_call)
        Req.Test.json(conn, %{})
      end)

      {_ws, acct} = setup_account!(%{"kind" => "bedrock", "region" => "us-east-1"})
      _ = Quota.refresh_and_serialize(acct.id)
      refute_received :unexpected_oauth_http_call
    end
  end

  describe "StalenessWatch ignores non-OAuth accounts" do
    test "does not include bedrock/vertex accounts in stale alert watch" do
      {_ws_b, acct_b} = setup_account!(%{"kind" => "bedrock", "region" => "us-gov-west-1"})

      {:ok, results} = StalenessWatch.check()
      refute Map.has_key?(results, acct_b.id)

      stale_msgs =
        Message
        |> Ash.Query.filter(kind == :escalation)
        |> Ash.read!()
        |> Enum.filter(&String.contains?(&1.subject || "", acct_b.slug))

      assert stale_msgs == []
    end
  end
end
