defmodule Wardmast.Worker.ContainerSpawnEndpointTest do
  use Wardmast.DataCase, async: false

  @moduletag :capture_log

  alias Wardmast.Accounts
  alias Wardmast.Agents.SecurityPolicy
  alias Wardmast.NodeAgent.{K8s.PodSpec, RunSpec}
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Test.{GitFixture, K8sPodFixtures}
  alias Wardmast.Worker.{CliSetFixture, ContainerSpawn, PrivateClone}

  @branch "feature/bd-ep-container"
  @image "localhost/arb-test/claude:1"

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    {:ok, clone} = PrivateClone.create(ctx.checkout, @branch, "main")

    dir = Path.join(ctx.root, "scratch")
    File.mkdir_p!(dir)

    proxy = Path.join(dir, "proxy.sock")
    bridge = Path.join(dir, "arb.sock")
    File.write!(proxy, "")
    File.write!(bridge, "")

    cli_opts = CliSetFixture.put(Path.join(dir, "cli"))
    tmp_dir = Path.join(dir, "run-tmp")
    File.mkdir_p!(tmp_dir)

    for {key, value} <- [
          worker_container_available: true,
          worker_container_network_available: true,
          worker_container_image: nil
        ] do
      previous = Application.get_env(:wardmast, key)
      Application.put_env(:wardmast, key, value)

      on_exit(fn ->
        if previous == nil,
          do: Application.delete_env(:wardmast, key),
          else: Application.put_env(:wardmast, key, previous)
      end)
    end

    data_prev = Application.fetch_env(:wardmast, :data_dir)
    Application.put_env(:wardmast, :data_dir, Path.join(dir, "data"))

    on_exit(fn ->
      case data_prev do
        {:ok, v} -> Application.put_env(:wardmast, :data_dir, v)
        :error -> Application.delete_env(:wardmast, :data_dir)
      end
    end)

    test_pid = self()

    egress = fn egress_opts ->
      send(test_pid, {:egress_opts, egress_opts})
      {:ok, [proxy_socket: proxy, proxy_port: 31_299, bridges: [{48_499, bridge}]], "rep"}
    end

    base_opts =
      [
        policy:
          SecurityPolicy.merge(SecurityPolicy.base(), %{"sandbox" => %{"backend" => "podman"}}),
        worktree_path: clone,
        owner: self(),
        task_id: "bd-ep-test",
        arb_token: "arb-secret-token",
        tmp_dir: tmp_dir,
        image: @image,
        podman: "/usr/bin/podman",
        egress: egress
      ] ++ cli_opts

    Map.put(ctx, :base_opts, base_opts)
  end

  defp account_with_endpoint!(ep_cfg) do
    uniq = System.unique_integer([:positive])
    {:ok, ws} = Ash.create(Workspace, %{name: "cs-ep-ws-#{uniq}"})

    {:ok, acct} =
      Accounts.create_account(%{
        "provider" => "claude",
        "slug" => "cs-ep-#{uniq}",
        "endpoint_config" => ep_cfg
      })

    {:ok, _} = Accounts.attach_workspace(ws.id, :claude, acct.id)
    {ws, acct}
  end

  defp env_map(env_pairs), do: Map.new(env_pairs)

  describe "container placement (prepare/1 + wrap_port/1)" do
    test "custom_base_url sets egress infra without api.anthropic.com and passes env to container",
         %{base_opts: base_opts} do
      System.put_env("CONTAINER_EP_KEY", "container-corp-secret")
      on_exit(fn -> System.delete_env("CONTAINER_EP_KEY") end)

      {ws, _acct} =
        account_with_endpoint!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://gw.corp.internal:8443/v1",
          "credential_ref" => "env:CONTAINER_EP_KEY"
        })

      assert {:ok, request} = ContainerSpawn.prepare(Keyword.put(base_opts, :workspace, ws))
      assert_received {:egress_opts, egress_opts}
      infra = Keyword.fetch!(egress_opts, :infra)
      assert infra == ["gw.corp.internal:8443"]
      refute "api.anthropic.com:443" in infra

      port_args = %{
        exec: "/bin/sh",
        argv: [
          "sh",
          "-c",
          ~s(exec "$@" < /dev/null),
          "sh",
          ContainerSpawn.claude_path(),
          "--print",
          "hi"
        ],
        cd: base_opts[:worktree_path],
        env: ContainerSpawn.apply_env([], request),
        sandbox: request
      }

      assert {:ok, wrapped} = ContainerSpawn.wrap_port(port_args)
      wrapped_env = env_map(wrapped.env)
      assert wrapped_env["ANTHROPIC_BASE_URL"] == "https://gw.corp.internal:8443/v1"
      assert wrapped_env["ANTHROPIC_API_KEY"] == "container-corp-secret"
      assert ["-e", "ANTHROPIC_BASE_URL"] |> Enum.all?(&(&1 in wrapped.argv))
      assert "ANTHROPIC_API_KEY" in wrapped.argv
    end

    test "bedrock and vertex set respective egress infra hosts and env vars", %{
      base_opts: base_opts
    } do
      System.put_env("CONTAINER_BEDROCK_TOK", "bedrock-tok-val")
      on_exit(fn -> System.delete_env("CONTAINER_BEDROCK_TOK") end)

      {ws_b, _} =
        account_with_endpoint!(%{
          "kind" => "bedrock",
          "region" => "us-gov-west-1",
          "credential_ref" => "env:CONTAINER_BEDROCK_TOK"
        })

      assert {:ok, req_b} = ContainerSpawn.prepare(Keyword.put(base_opts, :workspace, ws_b))
      assert_received {:egress_opts, opts_b}
      assert Keyword.fetch!(opts_b, :infra) == ["bedrock-runtime.us-gov-west-1.amazonaws.com:443"]
      refute "api.anthropic.com:443" in Keyword.fetch!(opts_b, :infra)

      assert {:ok, wrapped_b} =
               ContainerSpawn.wrap_port(%{
                 exec: "/bin/sh",
                 argv: [
                   "sh",
                   "-c",
                   ~s(exec "$@" < /dev/null),
                   "sh",
                   ContainerSpawn.claude_path(),
                   "--print",
                   "hi"
                 ],
                 cd: base_opts[:worktree_path],
                 env: ContainerSpawn.apply_env([], req_b),
                 sandbox: req_b
               })

      env_b = env_map(wrapped_b.env)
      assert env_b["CLAUDE_CODE_USE_BEDROCK"] == "1"
      assert env_b["AWS_REGION"] == "us-gov-west-1"
      assert env_b["AWS_BEARER_TOKEN_BEDROCK"] == "bedrock-tok-val"

      {ws_v, _} =
        account_with_endpoint!(%{
          "kind" => "vertex",
          "region" => "us-east5",
          "project_id" => "gov-ai-proj"
        })

      assert {:ok, req_v} = ContainerSpawn.prepare(Keyword.put(base_opts, :workspace, ws_v))
      assert_received {:egress_opts, opts_v}

      assert Keyword.fetch!(opts_v, :infra) == [
               "us-east5-aiplatform.googleapis.com:443",
               "oauth2.googleapis.com:443",
               "www.googleapis.com:443"
             ]

      refute "api.anthropic.com:443" in Keyword.fetch!(opts_v, :infra)

      assert {:ok, wrapped_v} =
               ContainerSpawn.wrap_port(%{
                 exec: "/bin/sh",
                 argv: [
                   "sh",
                   "-c",
                   ~s(exec "$@" < /dev/null),
                   "sh",
                   ContainerSpawn.claude_path(),
                   "--print",
                   "hi"
                 ],
                 cd: base_opts[:worktree_path],
                 env: ContainerSpawn.apply_env([], req_v),
                 sandbox: req_v
               })

      env_v = env_map(wrapped_v.env)
      assert env_v["CLAUDE_CODE_USE_VERTEX"] == "1"
      assert env_v["CLOUD_ML_REGION"] == "us-east5"
      assert env_v["ANTHROPIC_VERTEX_PROJECT_ID"] == "gov-ai-proj"
    end

    test "default account preserves api.anthropic.com:443 in egress infra", %{
      base_opts: base_opts
    } do
      {_ws, acct} = account_with_endpoint!(%{})
      assert {:ok, _req} = ContainerSpawn.prepare(Keyword.put(base_opts, :account, acct))
      assert_received {:egress_opts, egress_opts}
      assert Keyword.fetch!(egress_opts, :infra) == ["api.anthropic.com:443"]
    end
  end

  describe "cluster-pod placement (prepare_remote/1 + remote_spec/3 + PodSpec.build/2)" do
    test "bedrock endpoint reaches remote_spec secrets, cluster pod, and egress allowlist", %{
      base_opts: base_opts
    } do
      System.put_env("POD_BEDROCK_TOK", "pod-bedrock-secret")
      on_exit(fn -> System.delete_env("POD_BEDROCK_TOK") end)

      {_ws, acct} =
        account_with_endpoint!(%{
          "kind" => "bedrock",
          "region" => "us-gov-west-1",
          "credential_ref" => "env:POD_BEDROCK_TOK",
          "model_map" => %{"default" => "us-gov.anthropic.claude-sonnet-4-6-v1:0"}
        })

      node = %{id: Ecto.UUID.generate(), kind: :cluster, caps: %{"image" => "registry"}}
      ref = "registry.example/arbiter/claude@sha256:" <> String.duplicate("c", 64)

      remote_opts =
        base_opts
        |> Keyword.put(:node, node)
        |> Keyword.put(:account, acct)
        |> Keyword.put(:publish, stub: fn _ -> {:ok, %{ref: ref}} end)

      assert {:ok, request} = ContainerSpawn.prepare_remote(remote_opts)
      assert_received {:egress_opts, egress_opts}

      assert Keyword.fetch!(egress_opts, :infra) == [
               "bedrock-runtime.us-gov-west-1.amazonaws.com:443"
             ]

      refute "api.anthropic.com:443" in Keyword.fetch!(egress_opts, :infra)

      assert {:ok, spec} =
               ContainerSpawn.remote_spec(
                 request,
                 %{argv: ["claude", "--print", "hi"], env: []},
                 "run-ep-pod"
               )

      assert spec["secrets"]["CLAUDE_CODE_USE_BEDROCK"] == "1"
      assert spec["secrets"]["AWS_REGION"] == "us-gov-west-1"
      assert spec["secrets"]["AWS_BEARER_TOKEN_BEDROCK"] == "pod-bedrock-secret"
      assert spec["secrets"]["ANTHROPIC_MODEL"] == "us-gov.anthropic.claude-sonnet-4-6-v1:0"

      assert {:ok, run_spec} = spec |> Jason.encode!() |> Jason.decode!() |> RunSpec.validate()

      # Image pull ref added by cluster controller; verify PodSpec builds cleanly.
      run_spec = put_in(run_spec.image.ref, ref)

      assert {:ok, pod} =
               PodSpec.build(
                 run_spec,
                 K8sPodFixtures.config(%{
                   namespace: "arbiter",
                   registry: "registry.example/arbiter",
                   install_id: run_spec.install
                 })
               )

      assert pod["kind"] == "Pod"
    end

    test "custom credential_env_var secret stays in spec secrets and is redacted from remote --resume transcripts",
         %{base_opts: base_opts} do
      custom_secret = "corp-gw-secret-value-9988"
      System.put_env("POD_CUSTOM_GW_KEY", custom_secret)
      on_exit(fn -> System.delete_env("POD_CUSTOM_GW_KEY") end)

      {ws, acct} =
        account_with_endpoint!(%{
          "kind" => "custom_base_url",
          "base_url" => "https://gw.corp.internal:8443",
          "credential_ref" => "env:POD_CUSTOM_GW_KEY",
          "credential_env_var" => "CORP_GATEWAY_KEY"
        })

      node = %{id: Ecto.UUID.generate(), kind: :cluster, caps: %{"image" => "registry"}}
      ref = "registry.example/arbiter/claude@sha256:" <> String.duplicate("d", 64)

      sid = "7a2e0c52-3c7a-4a55-9d0e-6b1c1f6a2b11"
      prior_cfg = Path.join(base_opts[:tmp_dir], "prior-cfg")
      prior_path = Path.join([prior_cfg, "projects", "-old-cwd", "#{sid}.jsonl"])
      File.mkdir_p!(Path.dirname(prior_path))

      File.write!(
        prior_path,
        Jason.encode!(%{"type" => "assistant", "message" => "token=#{custom_secret}"}) <> "\n"
      )

      {:ok, task} =
        Ash.create(Wardmast.Tasks.Issue, %{
          title: "remote custom cred redact",
          workspace_id: ws.id
        })

      {:ok, _} =
        Ash.create(Wardmast.Workers.Run, %{
          task_id: task.id,
          task_title: "t",
          repo: "r/r",
          state: :finished,
          outcome: :interrupted,
          started_at: DateTime.utc_now(),
          session_id: sid,
          config_dir: prior_cfg,
          provider: "claude"
        })

      remote_opts =
        base_opts
        |> Keyword.put(:task_id, task.id)
        |> Keyword.put(:node, node)
        |> Keyword.put(:account, acct)
        |> Keyword.put(:publish, stub: fn _ -> {:ok, %{ref: ref}} end)

      assert {:ok, request} = ContainerSpawn.prepare_remote(remote_opts)

      assert {:ok, spec} =
               ContainerSpawn.remote_spec(
                 request,
                 %{argv: ["claude", "--print", "--resume", sid, "continue"], env: []},
                 "run-custom-cred"
               )

      assert spec["secrets"]["CORP_GATEWAY_KEY"] == custom_secret
      refute Map.has_key?(spec["env"], "CORP_GATEWAY_KEY")

      slug = Wardmast.Usage.ClaudeSessionFile.project_slug(request.worktree)
      seeded = File.read!(Path.join([request.config_dir, "projects", slug, "#{sid}.jsonl"]))
      refute seeded =~ custom_secret
      assert seeded =~ "[REDACTED]"
    end
  end
end
