defmodule Wardmast.Agents.ClaudeEndpointTest do
  use Wardmast.DataCase, async: false

  @moduletag :capture_log

  alias Wardmast.Accounts
  alias Wardmast.Agents.Claude
  alias Wardmast.Agents.Claude.CredentialCheck
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Worker
  alias Wardmast.Worker.{ClaudeSession, SpawnEnv}

  setup do
    prev_env =
      for var <- ~w(
        CLAUDE_CODE_OAUTH_TOKEN
        ANTHROPIC_API_KEY
        ANTHROPIC_BASE_URL
        CLAUDE_CODE_USE_BEDROCK
        AWS_REGION
        AWS_BEARER_TOKEN_BEDROCK
        CLAUDE_CODE_USE_VERTEX
        CLOUD_ML_REGION
        ANTHROPIC_VERTEX_PROJECT_ID
      ),
          into: %{} do
        {var, System.get_env(var)}
      end

    Enum.each(prev_env, fn {k, _} -> System.delete_env(k) end)

    on_exit(fn ->
      Enum.each(prev_env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    :ok
  end

  defp attach_claude_account!(ep_cfg, ws_opts \\ []) do
    uniq = System.unique_integer([:positive])

    {:ok, ws} =
      Ash.create(
        Workspace,
        Keyword.get(ws_opts, :attrs, %{name: "claude-ep-ws-#{uniq}"})
      )

    {:ok, acct} =
      Accounts.create_account(%{
        "provider" => "claude",
        "slug" => "ep-acct-#{uniq}",
        "endpoint_config" => ep_cfg
      })

    {:ok, _} = Accounts.attach_workspace(ws.id, :claude, acct.id)
    {ws, acct}
  end

  describe "Claude.spawn_env/1 and default_argv/2" do
    setup do
      tmp =
        Path.join(
          System.tmp_dir!(),
          "arbiter-claude-ep-stub-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp)
      stub = Path.join(tmp, "claude")
      File.write!(stub, "#!/bin/sh\nexit 0\n")
      File.chmod!(stub, 0o755)

      old_path = System.get_env("PATH") || ""
      System.put_env("PATH", "#{tmp}:#{old_path}")

      on_exit(fn ->
        System.put_env("PATH", old_path)
        File.rm_rf!(tmp)
      end)

      {:ok, claude_stub: stub}
    end

    test "custom_base_url injects ANTHROPIC_BASE_URL, mapped model vars, and resolved credential_ref" do
      System.put_env("EP_CUSTOM_KEY", "custom-api-secret")

      {ws, _acct} =
        attach_claude_account!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://claude-gw.corp.internal:8443/v1",
          "credential_ref" => "env:EP_CUSTOM_KEY",
          "model_map" => %{
            "default" => "corp-claude-sonnet",
            "sonnet" => "corp-claude-sonnet-4-6"
          }
        })

      on_exit(fn -> System.delete_env("EP_CUSTOM_KEY") end)

      env = Claude.spawn_env(workspace: ws) |> Map.new()

      assert env["ANTHROPIC_BASE_URL"] == "https://claude-gw.corp.internal:8443/v1"
      assert env["ANTHROPIC_API_KEY"] == "custom-api-secret"
      assert env["ANTHROPIC_MODEL"] == "corp-claude-sonnet"
      assert env["ANTHROPIC_DEFAULT_SONNET_MODEL"] == "corp-claude-sonnet-4-6"
      refute env["CLAUDE_CODE_OAUTH_TOKEN"] in ["oauth-token", ""]
      assert env["CLAUDE_CODE_OAUTH_TOKEN"] in [nil, false]

      {:ok, argv} = Claude.default_argv("hello", workspace: ws, model: "claude-sonnet-4-6")
      idx = Enum.find_index(argv, &(&1 == "--model"))
      assert idx != nil
      assert Enum.at(argv, idx + 1) == "corp-claude-sonnet-4-6"
    end

    test "bedrock and vertex modes inject provider env vars and bearer token" do
      System.put_env("EP_BEDROCK_TOKEN", "bedrock-secret")
      on_exit(fn -> System.delete_env("EP_BEDROCK_TOKEN") end)

      {ws_b, _acct_b} =
        attach_claude_account!(%{
          "kind" => "bedrock",
          "region" => "us-gov-west-1",
          "credential_ref" => "env:EP_BEDROCK_TOKEN"
        })

      env_b = Claude.spawn_env(workspace: ws_b) |> Map.new()
      assert env_b["CLAUDE_CODE_USE_BEDROCK"] == "1"
      assert env_b["AWS_REGION"] == "us-gov-west-1"
      assert env_b["AWS_BEARER_TOKEN_BEDROCK"] == "bedrock-secret"

      {ws_v, acct_v} =
        attach_claude_account!(%{
          "kind" => "vertex",
          "region" => "us-east5",
          "project_id" => "gov-vertex-1"
        })

      env_v = Claude.spawn_env(workspace: ws_v) |> Map.new()
      assert env_v["CLAUDE_CODE_USE_VERTEX"] == "1"
      assert env_v["CLOUD_ML_REGION"] == "us-east5"
      assert env_v["ANTHROPIC_VERTEX_PROJECT_ID"] == "gov-vertex-1"

      # Also works when passed account / account_id directly
      env_v2 = Claude.spawn_env(account: acct_v) |> Map.new()
      assert env_v2["CLAUDE_CODE_USE_VERTEX"] == "1"
    end
  end

  describe "CredentialCheck with enterprise endpoints" do
    test "allows bedrock / vertex with ambient IAM/WIF or resolved credential_ref" do
      {ws_b, _} = attach_claude_account!(%{"kind" => "bedrock", "region" => "us-gov-west-1"})
      assert CredentialCheck.check(ws_b) == :ok

      {ws_v, _} =
        attach_claude_account!(%{
          "kind" => "vertex",
          "region" => "us-east5",
          "project_id" => "p1"
        })

      assert CredentialCheck.check(ws_v) == :ok

      {ws_c, _} =
        attach_claude_account!(
          %{
            "kind" => "custom_base_url",
            "base_url" => "https://gw.corp.internal",
            "credential_ref" => "secret:gw_key"
          },
          attrs: %{
            name: "credcheck-sec-#{System.unique_integer([:positive])}",
            secrets: %{"gw_key" => "corp-gw-secret"}
          }
        )

      assert CredentialCheck.check(ws_c) == :ok
    end

    test "flags broken credential_ref on enterprise endpoint" do
      {ws_bad, _} =
        attach_claude_account!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://gw.corp.internal",
          "credential_ref" => "env:MISSING_CORP_KEY"
        })

      assert {:missing, detail} = CredentialCheck.check(ws_bad)
      assert detail.summary =~ "endpoint credential_ref"
    end
  end

  describe "Local-sandbox placement env propagation" do
    test "SpawnEnv strips unrelated secrets and preserves AWS_BEARER_TOKEN_BEDROCK for claude" do
      env =
        SpawnEnv.port_env(
          [
            {"CLAUDE_CODE_USE_BEDROCK", "1"},
            {"AWS_REGION", "us-gov-west-1"},
            {"AWS_BEARER_TOKEN_BEDROCK", "bedrock-tok"},
            {"OPENAI_API_KEY", "should-be-stripped"}
          ],
          "claude"
        )
        |> Map.new()

      assert env["CLAUDE_CODE_USE_BEDROCK"] == "1"
      assert env["AWS_REGION"] == "us-gov-west-1"
      assert env["AWS_BEARER_TOKEN_BEDROCK"] == "bedrock-tok"
      refute Map.has_key?(env, "OPENAI_API_KEY")
    end

    @tag :tmp_dir
    test "local sandbox ClaudeSession passes configured endpoint env to spawned process", %{
      tmp_dir: dir
    } do
      System.put_env("LOCAL_EP_KEY", "local-sandbox-secret")
      on_exit(fn -> System.delete_env("LOCAL_EP_KEY") end)

      {ws, _acct} =
        attach_claude_account!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://local-gw.corp.example/v1",
          "credential_ref" => "env:LOCAL_EP_KEY"
        })

      out_file = Path.join(dir, "captured-env.txt")
      script = Path.join(dir, "fake-claude.sh")

      File.write!(script, """
      #!/bin/sh
      env > "#{out_file}"
      echo "arb done"
      """)

      File.chmod!(script, 0o755)

      task_id = "ep-local-#{System.unique_integer([:positive])}"
      {:ok, worker_pid} = Worker.start(task_id: task_id, repo: "arbiter")
      on_exit(fn -> Wardmast.Test.ProcessCleanup.stop(worker_pid, :normal) end)

      sandbox_none =
        Wardmast.Agents.SecurityPolicy.resolve(nil, %{
          "sandbox" => %{"backend" => "none", "egress" => "open"}
        })

      env = Claude.spawn_env(workspace: ws)

      {:ok, _port} =
        ClaudeSession.start(
          owner: worker_pid,
          worktree_path: dir,
          command: [script],
          env: env,
          workspace: ws,
          security_policy: sandbox_none
        )

      deadline = System.monotonic_time(:millisecond) + 3_000

      wait_captured = fn f ->
        cond do
          File.exists?(out_file) and File.read!(out_file) =~ "ANTHROPIC_BASE_URL" ->
            File.read!(out_file)

          System.monotonic_time(:millisecond) >= deadline ->
            flunk("timed out waiting for captured env")

          true ->
            Process.sleep(20)
            f.(f)
        end
      end

      captured = wait_captured.(wait_captured)
      assert captured =~ "ANTHROPIC_BASE_URL=https://local-gw.corp.example/v1"
      assert captured =~ "ANTHROPIC_API_KEY=local-sandbox-secret"
    end

    @tag :tmp_dir
    test "custom credential_env_var is redacted from ClaudeSession output and dropped for non-claude providers",
         %{tmp_dir: dir} do
      secret_val = "corp-gw-secret-redact-1234"
      System.put_env("EP_CUSTOM_VAR_REF", secret_val)
      on_exit(fn -> System.delete_env("EP_CUSTOM_VAR_REF") end)

      {ws, _acct} =
        attach_claude_account!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://gw.corp.example/v1",
          "credential_ref" => "env:EP_CUSTOM_VAR_REF",
          "credential_env_var" => "CORP_GATEWAY_KEY"
        })

      # Non-claude providers drop Claude's custom credential_env_var via SpawnEnv
      codex_env =
        SpawnEnv.drop_foreign_credentials(
          [{"CORP_GATEWAY_KEY", secret_val}, {"OPENAI_API_KEY", "ok"}],
          "codex"
        )

      assert codex_env == [{"OPENAI_API_KEY", "ok"}]

      claude_env =
        SpawnEnv.drop_foreign_credentials(
          [{"CORP_GATEWAY_KEY", secret_val}, {"OPENAI_API_KEY", "nope"}],
          "claude"
        )

      assert claude_env == [{"CORP_GATEWAY_KEY", secret_val}]

      # ClaudeSession redacts the custom credential_env_var value from output lines
      task_id = "ep-custom-redact-#{System.unique_integer([:positive])}"
      {:ok, worker_pid} = Worker.start(task_id: task_id, repo: "arbiter")
      on_exit(fn -> Wardmast.Test.ProcessCleanup.stop(worker_pid, :normal) end)

      sandbox_none =
        Wardmast.Agents.SecurityPolicy.resolve(nil, %{
          "sandbox" => %{"backend" => "none", "egress" => "open"}
        })

      {:ok, _port} =
        ClaudeSession.start(
          owner: worker_pid,
          worktree_path: dir,
          command: ["sh", "-c", ~s(echo "gw=$CORP_GATEWAY_KEY"; echo "arb done")],
          env: Claude.spawn_env(workspace: ws),
          workspace: ws,
          security_policy: sandbox_none
        )

      deadline = System.monotonic_time(:millisecond) + 3_000

      wait_exit = fn f ->
        case Worker.state(worker_pid).meta do
          %{exit_status: s} when not is_nil(s) ->
            s

          _ ->
            if System.monotonic_time(:millisecond) >= deadline do
              flunk("timed out waiting for worker exit")
            else
              Process.sleep(20)
              f.(f)
            end
        end
      end

      _ = wait_exit.(wait_exit)
      lines = Worker.state(worker_pid).meta.output_lines
      refute Enum.any?(lines, &String.contains?(&1, secret_val))
      assert Enum.any?(lines, &String.contains?(&1, "[REDACTED]"))
    end

    @tag :tmp_dir
    test "Loop.Discovery.ClaudeInvoker resolves secret: credential_ref via workspace_id", %{
      tmp_dir: dir
    } do
      {ws, _acct} =
        attach_claude_account!(
          %{
            "kind" => "custom_base_url",
            "base_url" => "https://discover-gw.corp.example/v1",
            "credential_ref" => "secret:discover_key",
            "credential_env_var" => "CORP_GATEWAY_KEY"
          },
          attrs: %{
            name: "discover-sec-#{System.unique_integer([:positive])}",
            secrets: %{"discover_key" => "discover-secret-token"}
          }
        )

      env_dump = Path.join(dir, "invoker-env.txt")
      stub = Path.join(dir, "claude")

      File.write!(stub, """
      #!/bin/sh
      env > "#{env_dump}"
      echo '{"type":"result","subtype":"success","is_error":false,"result":"ok","total_cost_usd":0,"usage":{}}'
      """)

      File.chmod!(stub, 0o755)
      old_path = System.get_env("PATH") || ""
      System.put_env("PATH", "#{dir}:#{old_path}")
      on_exit(fn -> System.put_env("PATH", old_path) end)

      assert {:ok, "ok", _usage} =
               Wardmast.Loop.Discovery.ClaudeInvoker.invoke("hi", workspace_id: ws.id)

      captured = File.read!(env_dump)
      assert captured =~ "ANTHROPIC_BASE_URL=https://discover-gw.corp.example/v1"
      assert captured =~ "CORP_GATEWAY_KEY=discover-secret-token"
    end
  end
end
