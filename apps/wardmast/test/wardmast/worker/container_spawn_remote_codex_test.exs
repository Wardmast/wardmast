defmodule Wardmast.Worker.ContainerSpawnRemoteCodexTest do
  @moduledoc """
  SI8 (`docs/design/remote-workers.md` §21.3.3, §21.9): the primary's half of a Codex run
  placed on a machine node. `prepare_remote/1` seeds the *mirror* (`<run tmp>/codex-home`)
  with `Codex.ConfigDir.seed_run_home/2`, exactly where a local run keeps its copy, and
  `remote_spec/3` carries the mirror's generated files (never the operator's history) as the
  spec's `secret_files` against a `"tmpfs": true` `config_dir`. The login must appear nowhere
  but there: not in the spec's env or secrets, not in a log.

  SI9 (§21.3.3, the primary side of the carry-back): the mirror is the run's copy on the
  primary. A re-open syncs it into the operator's login and pulls a newer login back into it
  before the spec is built, so the spec carries the mirror as it is then; a teardown syncs a
  remote run's mirror as it does a local run's copy; `AuthSync.Reaper` syncs it when the
  owner dies; and the run is assigned with its credential grant.

  SI9a: the agent advertises `caps.credential_sync: ["codex"]` in its hello, so placement may
  send Codex to a machine node whose agent carries the rotations back, and still not to one
  whose (older) agent does not: the last test pins both.
  """
  use Wardmast.DataCase, async: false

  import ExUnit.CaptureLog

  alias Wardmast.Agents.SecurityPolicy
  alias Wardmast.NodeAgent.RunSpec
  alias Wardmast.Nodes.Placement
  alias Wardmast.Test.GitFixture
  alias Wardmast.Worker.CliSetFixture
  alias Wardmast.Worker.ContainerSpawn
  alias Wardmast.Worker.PrivateClone

  @branch "feature/bd-si8-codex"
  @image "localhost/arb-test/codex:1"
  @refresh "rt-SI8-PRIMARY-5c2e"

  defp auth(refresh) do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => "acct"
      },
      "last_refresh" => "2026-10-01T00:00:00Z"
    })
  end

  defp podman_policy do
    SecurityPolicy.merge(SecurityPolicy.base(), %{"sandbox" => %{"backend" => "podman"}})
  end

  defp put_env!(key, value) do
    previous = Application.fetch_env(:wardmast, key)
    Application.put_env(:wardmast, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:wardmast, key, v)
        :error -> Application.delete_env(:wardmast, key)
      end
    end)
  end

  setup do
    ctx = GitFixture.forge_and_checkout(%{"README.md" => "readme\n"})
    {:ok, clone} = PrivateClone.create(ctx.checkout, @branch, "main")

    dir = Path.join(ctx.root, "scratch")
    File.mkdir_p!(dir)
    proxy = Path.join(dir, "proxy.sock")
    bridge = Path.join(dir, "arb.sock")
    File.write!(proxy, "")
    File.write!(bridge, "")

    # The operator's codex home: the login, a config with a personal profile, and history
    # that no remote run may be sent.
    source_home = Path.join(dir, "operator-codex")
    File.mkdir_p!(source_home)
    File.write!(Path.join(source_home, "auth.json"), auth(@refresh))
    File.write!(Path.join(source_home, "config.toml"), ~s(model = "personal"\n))
    File.write!(Path.join(source_home, "state_5.sqlite"), "HISTORY-MUST-STAY")

    cli_opts = CliSetFixture.put(Path.join(dir, "cli"))
    tmp_dir = Path.join(dir, "run-tmp")
    File.mkdir_p!(tmp_dir)

    put_env!(:worker_container_available, true)
    put_env!(:worker_container_network_available, true)
    put_env!(:worker_container_image, nil)

    test_pid = self()

    egress = fn opts ->
      send(test_pid, {:egress, opts})
      {:ok, [proxy_socket: proxy, proxy_port: 41_001, bridges: [{41_002, bridge}]], "rtest"}
    end

    ref = "registry.example.com/arb/beam@sha256:" <> String.duplicate("b", 64)
    node = %{id: Ecto.UUID.generate(), kind: "machine", caps: %{"image" => "registry"}}

    opts =
      [
        provider: "codex",
        policy: podman_policy(),
        worktree_path: clone,
        owner: self(),
        task_id: "bd-si8test",
        arb_token: "arb-secret-token",
        tmp_dir: tmp_dir,
        image: @image,
        podman: "/usr/bin/podman",
        codex_source_home: source_home,
        egress: egress,
        node: node,
        publish: [stub: fn _ -> {:ok, %{ref: ref}} end]
      ] ++ cli_opts

    Map.merge(ctx, %{clone: clone, source_home: source_home, tmp_dir: tmp_dir, opts: opts})
  end

  defp wire_spec!(ctx, request) do
    port_args = %{
      argv: [ContainerSpawn.provider_path("codex"), "exec", "the prompt"],
      cd: ctx.clone,
      env: ContainerSpawn.apply_env([], request)
    }

    {:ok, spec} = ContainerSpawn.remote_spec(request, port_args, "run-si8-1")
    spec |> Jason.encode!() |> Jason.decode!()
  end

  test "prepare_remote/1 seeds the mirror where a local run keeps its copy", ctx do
    assert {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)

    assert request.provider == "codex"
    assert request.config_dir == Path.join(ctx.tmp_dir, "codex-home")
    assert File.read!(Path.join(request.config_dir, "auth.json")) == auth(@refresh)
    assert File.read!(Path.join(request.config_dir, "AGENTS.md")) =~ "arb done"
    assert File.exists?(Path.join(request.config_dir, "config.toml"))
    assert File.exists?(Path.join(request.config_dir, "rules/arbiter.rules"))
    # the operator's history is not part of a run's home
    refute File.exists?(Path.join(request.config_dir, "state_5.sqlite"))
    # nothing is mounted as a file seed: the files are secret_files
    assert request.config_files == %{}
  end

  test "the mirror's four files ride secret_files, linked at allowlisted paths", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)

    links = for {_name, %{"link" => link}} <- wire["secret_files"], do: link
    assert Enum.sort(links) == ["AGENTS.md", "auth.json", "config.toml", "rules/arbiter.rules"]

    by_link =
      Map.new(wire["secret_files"], fn {_n, f} -> {f["link"], Base.decode64!(f["content"])} end)

    assert by_link["auth.json"] == File.read!(Path.join(request.config_dir, "auth.json"))
    assert by_link["config.toml"] == File.read!(Path.join(request.config_dir, "config.toml"))
    assert by_link["AGENTS.md"] == File.read!(Path.join(request.config_dir, "AGENTS.md"))

    assert by_link["rules/arbiter.rules"] ==
             File.read!(Path.join(request.config_dir, "rules/arbiter.rules"))

    # a spec the agent will accept
    assert {:ok, %RunSpec{secret_files: files}} = RunSpec.validate(wire)
    assert map_size(files) == 4
  end

  test "the config_dir mount says tmpfs, at the primary's own path, with no file seed", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)

    mount = Enum.find(wire["mounts"], &(&1["kind"] == "config_dir"))
    assert mount["tmpfs"] == true
    assert mount["path"] == request.config_dir
    assert mount["files"] == %{}
    # like CLAUDE_CONFIG_DIR, the config-dir variable rides the run's env file
    assert Map.merge(wire["env"], wire["secrets"])["CODEX_HOME"] == request.config_dir
  end

  test "the login is in secret_files and nowhere else of the spec", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)

    outside = wire |> Map.delete("secret_files") |> Jason.encode!()
    refute outside =~ @refresh
    refute outside =~ Base.encode64(auth(@refresh))
    refute Map.values(wire["secrets"]) |> Enum.join() =~ @refresh
    refute Jason.encode!(wire["env"]) =~ @refresh
    assert Jason.encode!(wire["secret_files"]) =~ Base.encode64(auth(@refresh))
  end

  test "preparing and building the spec logs no secret_files content", ctx do
    log =
      capture_log([level: :debug], fn ->
        {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
        wire = wire_spec!(ctx, request)
        {:ok, _} = RunSpec.validate(wire)
        _ = inspect(RunSpec.redact(wire))
      end)

    refute log =~ @refresh
    refute log =~ Base.encode64(auth(@refresh))
  end

  test "the spec's redacted form names the files and none of their bytes", ctx do
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)
    redacted = inspect(RunSpec.redact(wire), limit: :infinity, printable_limit: :infinity)

    refute redacted =~ @refresh
    refute redacted =~ Base.encode64(auth(@refresh))
    assert redacted =~ "[redacted]"
  end

  test "a Claude spec is unchanged: no secret_files, no tmpfs", ctx do
    opts = Keyword.put(ctx.opts, :provider, "claude")
    {:ok, request} = ContainerSpawn.prepare_remote(opts)

    port_args = %{argv: ["claude", "--print"], cd: ctx.clone, env: []}
    {:ok, spec} = ContainerSpawn.remote_spec(request, port_args, "run-si8-claude")

    refute Map.has_key?(spec, "secret_files")
    mount = Enum.find(spec["mounts"], &(&1["kind"] == "config_dir"))
    refute Map.has_key?(mount, "tmpfs")
  end

  test "a source with no login still places: an empty mirror, no auth.json to carry", ctx do
    File.rm!(Path.join(ctx.source_home, "auth.json"))
    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)

    links = for {_name, %{"link" => link}} <- wire["secret_files"], do: link
    refute "auth.json" in links
    assert "config.toml" in links
  end

  # The production call path: the wire spec `remote_spec/3` builds, handed to the real agent
  # (`Runs.assign/2`, a stub `podman`, a tmpfs runtime dir). The login reaches the container
  # as files of the tmpfs CODEX_HOME, appears nowhere on disk under the node's home, and the
  # directory is gone when the run ends.
  test "the primary's spec runs on the agent: login on tmpfs only, removed at the end", ctx do
    alias Wardmast.NodeAgent.{Checkout, Config, Run, Runs, Secrets, StubPodman}

    {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
    wire = wire_spec!(ctx, request)

    root = Path.join(ctx.root, "agent")
    node_home = Path.join(root, "home")
    rt = Path.join(root, "rt")
    stub = Path.join(root, "stub")
    File.mkdir_p!(node_home)
    File.mkdir_p!(rt)
    podman = StubPodman.install(stub)
    StubPodman.write_mode(stub, "hang")

    mountinfo = Path.join(root, "mountinfo")

    File.write!(
      mountinfo,
      "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n2 1 0:30 / #{rt} rw - tmpfs tmpfs rw\n"
    )

    start_supervised!({Task.Supervisor, name: Wardmast.NodeAgent.TaskSupervisor})
    for spec <- Runs.child_specs(), do: start_supervised!(spec)

    config = %Config{
      node_home: node_home,
      credential: "arbn_x.y",
      primary_url: "http://127.0.0.1:1",
      node_id: "n1",
      req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end]
    }

    opts = [
      config: config,
      podman: podman,
      runtime_dir: rt,
      require_tmpfs: true,
      mountinfo: mountinfo,
      sink: self(),
      node_id: "n1",
      image_fun: fn _image, _opts -> :ok end,
      bridges_fun: fn run, bridges ->
        paths = Enum.map(bridges, &Path.join([root, "bridges", run, &1.name]))

        for path <- paths,
            do:
              (
                File.mkdir_p!(Path.dirname(path))
                File.write!(path, "")
              )

        {:ok, paths}
      end,
      delegated_fun: fn -> ["memory", "pids", "cpu"] end,
      checkout_fun: fn cfg, _co, shadow ->
        File.mkdir_p!(Path.join(shadow, ".git/info"))
        File.mkdir_p!(Checkout.store_objects(cfg))
        {:ok, %{known: []}}
      end,
      exit_retention_ms: 60_000
    ]

    assert {:ok, "run-si8-1"} = Runs.assign(wire, opts)
    assert_receive {:run_push, "run-si8-1", "run.ready", _}, 5_000
    assert_receive {:run_push, "run-si8-1", "stdout", _}, 5_000

    live = Path.join(Secrets.config_home(rt, "run-si8-1"), "auth.json")
    assert File.read!(live) == auth(@refresh)

    on_disk =
      node_home
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))
      |> Enum.map_join("\n", &File.read!/1)

    refute on_disk =~ @refresh

    argv = File.read!(Path.join(stub, "run.argv"))
    assert argv =~ "#{Secrets.config_home(rt, "run-si8-1")}:#{request.config_dir}:rw"
    refute argv =~ @refresh

    assert :ok = Run.cancel("run-si8-1", "test")
    assert_receive {:run_push, "run-si8-1", "exit", _}, 5_000
    refute File.exists?(Secrets.config_home(rt, "run-si8-1"))
  end

  describe "SI9: the mirror is the run's copy on the primary" do
    # The same login, refreshed at `stamp` (the seeded copy says 2026-10-01).
    defp auth_at(refresh, stamp) do
      refresh |> auth() |> Jason.decode!() |> Map.put("last_refresh", stamp) |> Jason.encode!()
    end

    defp login_in(spec) do
      Enum.find_value(spec["secret_files"], fn
        {_name, %{"link" => "auth.json", "content" => content}} -> Base.decode64!(content)
        _ -> nil
      end)
    end

    defp source(ctx), do: Path.join(ctx.source_home, "auth.json")
    defp mirror(request), do: Path.join(request.config_dir, "auth.json")

    test "a re-open syncs the mirror into the operator's login, then carries it", ctx do
      {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
      # what a node's carry-back left in the mirror
      rotated = auth_at("rt-SI9-node", "2026-10-02T00:00:00Z")
      File.write!(mirror(request), rotated)

      wire = wire_spec!(ctx, request)

      assert File.read!(source(ctx)) == rotated
      assert login_in(wire) == rotated
    end

    test "a re-open pulls a newer login a sibling rotated into the mirror, and carries that",
         ctx do
      {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
      sibling = auth_at("rt-SI9-sibling", "2026-10-03T00:00:00Z")
      File.write!(source(ctx), sibling)

      wire = wire_spec!(ctx, request)

      assert File.read!(mirror(request)) == sibling
      assert login_in(wire) == sibling
      refute Jason.encode!(wire) =~ @refresh
    end

    test "teardown of a remote run syncs its mirror into the operator's login", ctx do
      {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)
      rotated = auth_at("rt-SI9-final", "2026-10-02T00:00:00Z")
      File.write!(mirror(request), rotated)

      port_args = %{
        argv: [ContainerSpawn.provider_path("codex"), "exec", "the prompt"],
        cd: ctx.clone,
        env: [],
        remote: %{node: ctx.opts[:node], request: request, run_id: "run-si9", prepared: nil}
      }

      assert :ok = ContainerSpawn.teardown(port_args)
      assert File.read!(source(ctx)) == rotated
    end

    test "AuthSync.Reaper syncs the mirror when the run's owner dies", ctx do
      owner = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, request} = ContainerSpawn.prepare_remote(Keyword.put(ctx.opts, :owner, owner))
      rotated = auth_at("rt-SI9-reaped", "2026-10-02T00:00:00Z")
      File.write!(mirror(request), rotated)

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
      # the reaper handles its own DOWN; a call after it is ordered behind it
      _ = :sys.get_state(Wardmast.Agents.Codex.AuthSync.Reaper)

      assert File.read!(source(ctx)) == rotated
    end

    test "the grant a run asks its node's session for: the login and the mirror", ctx do
      {:ok, request} = ContainerSpawn.prepare_remote(ctx.opts)

      assert ContainerSpawn.credential_grant(request) == %{
               provider: "codex",
               source: source(ctx),
               mirror: mirror(request)
             }

      {:ok, claude} = ContainerSpawn.prepare_remote(Keyword.put(ctx.opts, :provider, "claude"))
      assert ContainerSpawn.credential_grant(claude) == nil

      File.rm!(source(ctx))
      {:ok, keyless} = ContainerSpawn.prepare_remote(ctx.opts)
      assert ContainerSpawn.credential_grant(keyless) == nil
    end

    # The production re-open path (`ClaudeSession.place_reopen/2` -> `place_remote`) against a
    # real node session: the spec the node is assigned carries the pulled mirror, and the
    # session holds the run's credential grant from the assign on.
    test "a re-open placed on a node: the spec carries the mirror, the grant is made", ctx do
      alias Wardmast.Nodes
      alias Wardmast.Nodes.{Registry, Session}
      alias Wardmast.Worker.ClaudeSession

      put_env!(:node_primary_version, "1.2.3")
      {:ok, %{token: token}} = Nodes.mint_join_token([name: "si9-node"], "operator:test")
      {:ok, %{node: enrolled}} = Nodes.redeem_join_token(token)

      on_exit(fn ->
        for {pid, _} <- Registry.list(),
            do: Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)
      end)

      {:ok, %{pid: session}} =
        Registry.attach(
          enrolled,
          self(),
          %{
            "agent_version" => "1.2.3",
            "proto" => 1,
            "arch" => "x86_64",
            "caps" => %{"backend" => "podman"},
            "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 4},
            "runs" => []
          },
          tick_ms: :infinity
        )

      node = %{
        id: enrolled.id,
        name: enrolled.name,
        kind: "machine",
        caps: %{"image" => "registry"}
      }

      {:ok, request} = ContainerSpawn.prepare_remote(Keyword.put(ctx.opts, :node, node))
      sibling = auth_at("rt-SI9-sibling", "2026-10-03T00:00:00Z")
      File.write!(source(ctx), sibling)

      run = Ecto.UUID.generate()

      port_args = %{
        argv: [ContainerSpawn.provider_path("codex"), "exec", "the prompt"],
        cd: ctx.clone,
        env: ContainerSpawn.apply_env([], request),
        remote: %{node: node, request: request, run_id: run, prepared: nil}
      }

      owner = self()
      task = Task.async(fn -> ClaudeSession.place_reopen(port_args, owner) end)
      assert_receive {:node_session, {:push, "assign", %{"run" => ^run, "spec" => spec}}}, 10_000
      Session.node_event(session, "run.ready", %{"run" => run})
      assert {:ok, %{remote: %{prepared: {:remote, _}}}} = Task.await(task, 10_000)

      assert login_in(spec) == sibling

      assert {:ok, grant} = Session.credential_grant(session, run, "codex")
      assert grant.source == source(ctx)
      assert grant.mirror == mirror(request)
      assert grant.owner == owner
    end
  end

  # SI10: the same primary-side spec, for a cluster node, through the controller's two gates
  # (`RunSpec.validate/1`, `PodSpec.build/2`): the pod holds `CODEX_HOME` on its memory
  # volume, with `sessions/` on `work`, and the login is nowhere in the pod object.
  test "a cluster node's pod puts the run's CODEX_HOME on its memory volume (SI10)", ctx do
    alias Wardmast.NodeAgent.K8s.PodSpec
    alias Wardmast.Test.K8sPodFixtures, as: Fx

    node = %{id: Ecto.UUID.generate(), kind: "cluster", caps: %{"image" => "registry"}}
    {:ok, request} = ContainerSpawn.prepare_remote(Keyword.put(ctx.opts, :node, node))
    wire = wire_spec!(ctx, request)

    assert {:ok, run_spec} = RunSpec.validate(wire)
    assert RunSpec.login(run_spec) == %{provider: "codex", link: "auth.json"}

    assert {:ok, pod} =
             PodSpec.build(Fx.put_ref(run_spec), Fx.config(%{install_id: run_spec.install}))

    home = request.config_dir

    # the CLI finds its home where the memory volume is: CODEX_HOME rides the secrets file
    # the entry wrapper sources, and names the config dir the pod mounts `config-home` at
    assert wire["secrets"]["CODEX_HOME"] == home

    assert %{"emptyDir" => %{"medium" => "Memory", "sizeLimit" => "8Mi"}} =
             Enum.find(pod["spec"]["volumes"], &(&1["name"] == "config-home"))

    assert %{"name" => "config-home", "mountPath" => ^home} =
             Enum.find(Fx.worker(pod)["volumeMounts"], &(&1["mountPath"] == home))

    assert %{"name" => "work", "subPath" => "claude-config/sessions"} =
             Enum.find(Fx.worker(pod)["volumeMounts"], &(&1["mountPath"] == home <> "/sessions"))

    assert %{"name" => "ARB_CREDENTIAL_LINK", "value" => "auth.json"} in Fx.container(
             pod,
             "snapshotter"
           )["env"]

    text = Jason.encode!(pod)
    refute text =~ @refresh
    refute text =~ Base.encode64(auth(@refresh))
  end

  test "placement sends Codex only to a node whose agent carries its login back (SI9a)" do
    config = %Wardmast.NodeAgent.Config{node_id: "n1", version: "1.0.0"}
    caps = Wardmast.NodeAgent.Protocol.hello(config, %{})["caps"]
    synced = %{id: "n1", kind: :machine, caps: caps, status: :online}

    assert Placement.credential_synced?(synced, "codex")
    assert Placement.credential_synced?(synced, :codex)

    # an agent from before SI9a says nothing, and gets no Codex run
    older = %{synced | caps: Map.delete(caps, "credential_sync")}
    refute Placement.credential_synced?(older, "codex")
    refute Placement.credential_synced?(older, :codex)
    assert Placement.credential_synced?(older, "claude")
  end
end
