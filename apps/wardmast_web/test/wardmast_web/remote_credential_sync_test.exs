defmodule WardmastWeb.RemoteCredentialSyncTest do
  @moduledoc """
  SI9a (`docs/design/remote-workers.md` §21.3.3), end to end across the real halves: the
  **real agent** (`Connection`, `Runs`, `Run` and its `CredentialWatch`, driving a stand-in
  `podman` through a real `Port`) carries a Codex run's rotated login back over real HTTP
  to the primary's **real route** (`PUT /nodes/runs/:run/credentials/codex`: `NodeAuth`,
  the node session's credential grant, `Nodes.CredentialSync` and the unchanged
  `AuthSync.sync/2`).

  A *rotation* is what the Codex CLI does on a token refresh: it rewrites `auth.json` in
  its `CODEX_HOME`, which for a remote run is the run's config home on the node's tmpfs,
  with a new refresh token and a newer `last_refresh`. The stand-in `podman` runs no CLI,
  so the test writes the rotation there itself.

  The operator's login (the **source**) is a temporary home made for each test, and the
  setup asserts it is neither `~/.codex` nor `$CODEX_HOME`: this suite never reads or
  writes a real Codex login.
  """
  use WardmastWeb.ChannelCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Wardmast.Agents.Codex.ConfigDir, as: CodexConfigDir
  alias Wardmast.NodeAgent.{Config, Connection, CredentialWatch, Retained, Runs, Secrets, Status}
  alias Wardmast.Nodes
  alias Wardmast.Nodes.{CredentialSync, Placement, RateLimit, Registry, Session}
  alias Wardmast.Worker.Executor.Node, as: Executor
  alias Wardmast.Workers.Run
  alias WardmastWeb.{NodeTestEndpoint, StubPodman}
  alias WardmastWeb.Test.Timing

  @version "1.2.3"
  @marker "RT-SI9A-E2E-7f2d"
  @codex_home "/work/codex-home"

  setup %{tmp_dir: tmp_dir} = ctx do
    # Short, comma-free: `Container` refuses a mount path with `,` or `:`, and a `:tmp_dir`
    # is named after the test.
    root = Path.join(System.tmp_dir!(), "rcs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    # best effort: a node-side process may still be writing under it as the test exits
    on_exit(fn -> File.rm_rf(root) end)
    WardmastWeb.NodeFixtures.use_data_home!(Path.join(tmp_dir, "data"))
    put_env_restoring(:wardmast, :node_primary_version, @version)
    put_env_restoring(:wardmast_web, :node_session_opts, tick_ms: :infinity)
    RateLimit.reset()
    on_exit(&RateLimit.reset/0)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)
    end)

    # The operator's login: a temporary source home, never the real one.
    source_home = Path.join(tmp_dir, "operator-codex")
    File.mkdir_p!(source_home)
    put_env_restoring(:wardmast, :worker_codex_source_home, source_home)
    source = CredentialSync.source("codex")
    assert CodexConfigDir.source_home() == source_home
    assert source == Path.join(source_home, "auth.json")
    assert String.starts_with?(source, tmp_dir <> "/")
    refute source in real_logins()
    seeded = auth("rt-0", ago(3600))
    File.write!(source, seeded)

    # The run's mirror on the primary (`<run tmp>/codex-home/auth.json`), as
    # `ContainerSpawn` seeds it from the source.
    mirror = Path.join(tmp_dir, "run-tmp/codex-home/auth.json")
    File.mkdir_p!(Path.dirname(mirror))
    File.write!(mirror, seeded)

    Phoenix.PubSub.subscribe(Wardmast.PubSub, Nodes.topic())
    NodeTestEndpoint.configure()
    start_supervised!(NodeTestEndpoint)

    {:ok, %{token: join}} = Nodes.mint_join_token([name: "codex-node"], "operator:test")
    {:ok, %{node: node, credential: credential}} = Nodes.redeem_join_token(join)

    stub = Path.join(root, "stub")
    podman = StubPodman.install(stub)
    home = Path.join(root, "node-home")
    rt = Path.join(root, "rt")
    File.mkdir_p!(home)
    File.mkdir_p!(rt)

    {:ok, config} =
      Config.load(
        env: %{},
        primary_url: "http://127.0.0.1:#{NodeTestEndpoint.port()}",
        node_home: home,
        read_credential: fn _ -> {:ok, credential} end,
        version: @version,
        hb_interval_ms: 200,
        fence_after_ms: 60_000,
        backoff: [base: 20, max: 80],
        readiness_fun: fn -> %{ready: true, installed: true, checks: []} end,
        live_runs_fun: &Runs.inventory/0,
        run_opts:
          [
            podman: podman,
            runtime_dir: rt,
            require_tmpfs: false,
            image_fun: fn _image, _opts -> :ok end,
            delegated_fun: fn -> ["memory", "pids", "cpu"] end
          ] ++ credential_opts(ctx)
      )

    start_supervised!({Task.Supervisor, name: Wardmast.NodeAgent.TaskSupervisor})
    start_supervised!({Status, path: config.status_path})
    for spec <- Runs.child_specs(), do: start_supervised!(spec)
    start_supervised!({Connection, config: config})

    assert_receive {:node_state, id, :online}, Timing.scale(10_000)
    assert id == node.id

    %{
      node: node,
      stub: stub,
      rt: rt,
      home: home,
      agent_config: config,
      source: source,
      mirror: mirror,
      seeded: seeded
    }
  end

  # Only the run's end path uploads unless a test asks for the poll; `:default` is the
  # agent's own 5-s interval.
  defp credential_opts(ctx) do
    backoff = [credential_backoff: [base: 50, max: 200]]

    case Map.get(ctx, :credential_interval_ms, 60_000) do
      :default -> backoff
      ms -> [credential_interval_ms: ms] ++ backoff
    end
  end

  # The logins a developer's or CI's own Codex uses. Nothing is read: these are paths.
  defp real_logins do
    [Path.expand("~/.codex"), System.get_env("CODEX_HOME")]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.map(&Path.join(Path.expand(&1), "auth.json"))
  end

  defp put_env_restoring(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(app, key, v)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp auth(refresh, last_refresh, account \\ "acct") do
    Jason.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => "id",
        "access_token" => "access-" <> refresh,
        "refresh_token" => refresh,
        "account_id" => account
      },
      "last_refresh" => last_refresh
    })
  end

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.to_iso8601()

  # What `ContainerSpawn.remote_spec/3` sends for a Codex run: the login (the mirror's
  # bytes) as a secret file linked into the tmpfs `CODEX_HOME`.
  defp codex_spec(ctx, run) do
    %{
      "version" => 1,
      "run" => run,
      "task" => "bd-e2e",
      "name" => "arb-#{run}",
      "install" => Nodes.InstallId.get(),
      "image" => %{
        "tag" => "localhost/arbiter-dev/beam:abc123",
        "ref" => "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
      },
      "cwd" => "/work/tree",
      "mounts" => [
        %{"kind" => "worktree", "path" => "/work/tree"},
        %{"kind" => "home", "path" => "/work/home"},
        %{"kind" => "config_dir", "path" => @codex_home, "tmpfs" => true},
        %{"kind" => "tmp", "path" => "/work/tmp"}
      ],
      "env" => %{"CODEX_HOME" => @codex_home},
      "secrets" => %{},
      "secret_files" => %{
        "codex-auth" => %{"content" => Base.encode64(ctx.seeded), "link" => "auth.json"}
      },
      "limits" => %{"memory" => "1g"},
      "command" => ["codex", "exec", "x"]
    }
  end

  # SI9's grant, as `ContainerSpawn.credential_grant/1` makes it for a Codex run.
  defp grant(ctx), do: %{provider: "codex", source: ctx.source, mirror: ctx.mirror}

  # Place a Codex run owned by the caller and wait until it runs with its watch on.
  defp start_codex!(ctx, run) do
    StubPodman.write_mode(ctx.stub, "hang")

    assert {:ok, prepared} =
             Executor.prepare(ctx.node.id, codex_spec(ctx, run),
               owner: self(),
               credential: grant(ctx)
             )

    assert {:ok, handle} = Executor.open(prepared)
    assert_receive {^handle, {:data, {:eol, "line-1"}}}, Timing.scale(10_000)
    watching!(ctx, run)
    handle
  end

  # The delivered login is on the node's tmpfs config home, and the run's watch is on it.
  defp watching!(ctx, run) do
    assert File.read!(live_login(ctx, run)) == ctx.seeded
    assert_eventually(fn -> run in CredentialWatch.run_ids() end)
  end

  defp live_login(ctx, run), do: Path.join(Secrets.config_home(ctx.rt, run), "auth.json")

  # The CLI's refresh: a whole new file in the run's `CODEX_HOME`.
  defp rotate!(ctx, run, body) do
    path = live_login(ctx, run)
    tmp = path <> ".tmp"
    File.write!(tmp, body)
    File.rename!(tmp, path)
  end

  # What the primary recorded for the run's carry-backs (`credential_synced`), in order.
  defp results(ctx, run) do
    for %{detail: %{"run" => ^run, "provider" => "codex", "result" => result}} <-
          Nodes.events(node_id: ctx.node.id, kind: :credential_synced),
        do: result
  end

  defp stop!(ctx, handle, run) do
    assert :ok = Executor.stop(handle)
    assert [{:outcome, %{cancelled?: true}}, {:exit, 137}] = collect(handle)
    refute File.exists?(Secrets.config_home(ctx.rt, run))
  end

  defp collect(handle, acc \\ []) do
    receive do
      {^handle, {:data, {_kind, line}}} -> collect(handle, [{:line, line} | acc])
      {^handle, {:outcome, outcome}} -> collect(handle, [{:outcome, outcome} | acc])
      {^handle, {:exit_status, status}} -> Enum.reverse([{:exit, status} | acc])
    after
      Timing.scale(10_000) ->
        flunk("no exit_status for #{inspect(handle)}; got #{inspect(Enum.reverse(acc))}")
    end
  end

  defp calls(stub) do
    case File.read(Path.join(stub, "calls")) do
      {:ok, calls} -> calls
      {:error, :enoent} -> ""
    end
  end

  # The primary restarting: every session is gone with its run table and its grants, and
  # the new BEAM draws a new boot_epoch.
  defp restart_primary! do
    old = Nodes.boot_epoch()

    for {pid, _} <- Registry.list(),
        do: Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)

    :persistent_term.erase({Nodes, :boot_epoch})
    refute Nodes.boot_epoch() == old
  end

  defp codex_row!(node) do
    Ash.create!(Run, %{
      task_id: "bd-si9a-e2e",
      base_task_id: "bd-si9a-e2e",
      repo: "trib/repo",
      kind: :implement,
      provider: "codex",
      state: :working,
      node_id: node.id,
      config_dir: nil,
      started_at: DateTime.utc_now()
    })
  end

  # The node's own disk: no file holds the login, and no bundle carries an `auth.json`.
  defp disk_holds_login?(dir) do
    files =
      dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))

    Enum.any?(files, &(File.read!(&1) =~ @marker)) or Enum.any?(files, &bundles_login?/1)
  end

  defp bundles_login?(path) do
    with true <- String.ends_with?(path, ".tar.gz"),
         {:ok, names} <- :erl_tar.table(String.to_charlist(path), [:compressed]) do
      Enum.any?(names, &(Path.basename(to_string(&1)) == "auth.json"))
    else
      _ -> false
    end
  end

  defp assert_eventually(fun, timeout_ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + Timing.scale(timeout_ms)
    wait_until(fun, deadline)
  end

  defp wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition never held")

      true ->
        receive do
        after
          25 -> wait_until(fun, deadline)
        end
    end
  end

  test "the agent's hello advertises the Codex carry-back, so placement may send it a Codex run",
       ctx do
    caps = Session.snapshot(ctx.node.id).caps

    assert caps["credential_sync"] == ["codex"]
    assert Placement.credential_synced?(%{caps: caps}, "codex")
  end

  describe "while the run is live" do
    @tag credential_interval_ms: :default
    test "a rotation on the node lands in the operator's login and the run's mirror within the 5-s poll",
         ctx do
      handle = start_codex!(ctx, "c1")
      rotated = auth(@marker, ago(5))
      rotated_at = System.monotonic_time(:millisecond)

      rotate!(ctx, "c1", rotated)

      # The event is the last thing the primary does for an upload before it answers (after
      # the source, then the mirror), so the files are read once it is there.
      assert_eventually(fn -> results(ctx, "c1") == ["adopted"] end, 8_000)
      assert System.monotonic_time(:millisecond) - rotated_at <= Timing.scale(6_500)
      assert File.read!(ctx.source) == rotated
      assert File.read!(ctx.mirror) == rotated

      # the run's end finds nothing newer to send
      stop!(ctx, handle, "c1")
      assert results(ctx, "c1") == ["adopted"]
    end

    @tag credential_interval_ms: 100
    test "an older rotation is superseded: the operator's newer login stays, and the run's mirror takes nothing",
         ctx do
      handle = start_codex!(ctx, "c2")
      # meanwhile the operator's own Codex (or a sibling run) refreshed the source
      newer = auth("rt-operator", ago(30))
      File.write!(ctx.source, newer)
      older = auth(@marker, ago(600))

      rotate!(ctx, "c2", older)

      assert_eventually(fn -> results(ctx, "c2") == ["superseded"] end)
      assert File.read!(ctx.source) == newer
      # only an adopted or unchanged login reaches the mirror (bd-ahodw3): a re-open's
      # `pull` replaces it with the source's newer login instead
      assert File.read!(ctx.mirror) == ctx.seeded

      stop!(ctx, handle, "c2")
      assert results(ctx, "c2") == ["superseded"]
    end

    @tag credential_interval_ms: 100
    test "a forged rotation for another account is refused and changes neither the operator's login nor the run's mirror",
         ctx do
      handle = start_codex!(ctx, "c3")
      forged = auth("rt-forged", ago(5), "another-account")

      rotate!(ctx, "c3", forged)

      assert_eventually(fn -> results(ctx, "c3") == ["superseded"] end)
      assert File.read!(ctx.source) == ctx.seeded
      assert File.read!(ctx.mirror) == ctx.seeded

      # the run's own next rotation still lands in both
      rotated = auth(@marker, ago(1))
      rotate!(ctx, "c3", rotated)

      assert_eventually(fn -> results(ctx, "c3") == ["superseded", "adopted"] end)
      assert File.read!(ctx.source) == rotated
      assert File.read!(ctx.mirror) == rotated

      stop!(ctx, handle, "c3")
    end
  end

  # The poll is 60 s here: only the run's end path can carry the rotation.
  describe "the run's end carries the last rotation" do
    test "a cancel: it lands before the owner hears the exit", ctx do
      handle = start_codex!(ctx, "c4")
      rotated = auth(@marker, ago(5))
      rotate!(ctx, "c4", rotated)
      assert results(ctx, "c4") == []

      assert :ok = Executor.stop(handle)
      assert [{:outcome, %{cancelled?: true}}, {:exit, 137}] = collect(handle)

      # no waiting: the final upload was answered before the exit was reported
      assert File.read!(ctx.source) == rotated
      assert File.read!(ctx.mirror) == rotated
      assert results(ctx, "c4") == ["adopted"]
      refute File.exists?(Secrets.config_home(ctx.rt, "c4"))
      assert_eventually(fn -> CredentialWatch.run_ids() == [] end)
    end

    test "the owner's death: the session cancels the run, and the rotation lands through the orphaned grant",
         ctx do
      StubPodman.write_mode(ctx.stub, "hang")
      test = self()

      owner =
        spawn(fn ->
          {:ok, prepared} =
            Executor.prepare(ctx.node.id, codex_spec(ctx, "c5"),
              owner: self(),
              credential: grant(ctx)
            )

          send(test, {:placed, prepared.handle})
          Process.sleep(:infinity)
        end)

      assert_receive {:placed, _handle}, Timing.scale(10_000)
      watching!(ctx, "c5")
      rotated = auth(@marker, ago(5))
      rotate!(ctx, "c5", rotated)

      Process.exit(owner, :kill)

      assert_eventually(fn -> results(ctx, "c5") == ["adopted"] end)
      assert File.read!(ctx.source) == rotated
      # the dead Worker's mirror goes with its run tmp dir: left alone
      assert File.read!(ctx.mirror) == ctx.seeded
      assert calls(ctx.stub) =~ "rm --force --ignore --time 0 arb-c5"
      assert_eventually(fn -> not File.exists?(Secrets.config_home(ctx.rt, "c5")) end)
    end

    test "a quiesce after a primary restart: the rotation lands through the grant re-made from the run's row, before the run is retained",
         ctx do
      put_env_restoring(:wardmast_web, :node_session_opts, tick_ms: :infinity, hold_ms: 200)
      %Run{id: run} = codex_row!(ctx.node)
      _handle = start_codex!(ctx, run)
      rotated = auth(@marker, ago(5))
      rotate!(ctx, run, rotated)

      restart_primary!()

      # the agent comes back, its run is held, nobody asks for it, and the hold runs out:
      # the agent quiesces it, uploading the rotation first, then retains its work
      assert_eventually(fn -> match?([%{}], Retained.list(ctx.agent_config)) end, 20_000)
      assert results(ctx, run) == ["adopted"]
      assert File.read!(ctx.source) == rotated
      # no Worker holds the run after a restart: the re-made grant has no mirror
      assert File.read!(ctx.mirror) == ctx.seeded

      assert calls(ctx.stub) =~ "rm --force --ignore --time 0 arb-#{run}"
      refute File.exists?(Secrets.config_home(ctx.rt, run))
      refute disk_holds_login?(ctx.home)
      assert_eventually(fn -> CredentialWatch.run_ids() == [] end)
    end
  end
end
