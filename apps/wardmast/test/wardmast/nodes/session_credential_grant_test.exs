defmodule Wardmast.Nodes.SessionCredentialGrantTest do
  @moduledoc """
  SI9 (`docs/design/remote-workers.md` §21.3.3): the per-run **credential grant** a node's
  `Nodes.Session` holds for a Codex run, which authorizes the node's credential upload
  (`PUT /nodes/runs/:run/credentials/codex`) instead of the checkout context. The checkout
  routes stop accepting a run exactly when its last rotation must still land, so the grant
  is made at assign and kept for 30 minutes past every way a run ends (exit, cancel, owner
  death, quiesce), re-made from the run row after a primary restart, and dropped once the
  run is collected.

  Time is the session's own injected clock (`advance/2`), never a sleep.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Nodes
  alias Wardmast.Nodes.{Registry, Session}
  alias Wardmast.Workers.Run

  @version "1.2.3"
  @ttl_s 30 * 60
  @ctx %{home: "/h", branch: "arbiter/b", base: "main", seeded_paths: [], config_dir: "/c"}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    put_env!(:node_primary_version, @version)
    put_env!(:data_dir, Path.join(tmp, "data"))

    # The operator's real login: where a grant re-made from a row points.
    source_home = Path.join(tmp, "operator-codex")
    File.mkdir_p!(source_home)
    put_env!(:worker_codex_source_home, source_home)

    # Not linked: the test process is the runs' owner, and its exit (a `DOWN` the session
    # answers by reading the clock) must not race the clock's own.
    {:ok, clock} = Agent.start(fn -> 1_000_000 end)

    on_exit(fn ->
      for {pid, _} <- Registry.list(),
          do: Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)

      Agent.stop(clock)
    end)

    mirror_dir = Path.join(tmp, "run-tmp/codex-home")

    credential = %{
      provider: "codex",
      source: Path.join(source_home, "auth.json"),
      mirror: Path.join(mirror_dir, "auth.json")
    }

    %{clock: clock, node: enroll!("grant-node"), credential: credential, source_home: source_home}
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

  defp enroll!(name) do
    {:ok, %{token: token}} = Nodes.mint_join_token([name: name], "operator:test")
    {:ok, %{node: node}} = Nodes.redeem_join_token(token)
    node
  end

  defp advance(clock, seconds), do: Agent.update(clock, &(&1 + seconds * 1000))

  defp hello(overrides \\ %{}) do
    Map.merge(
      %{
        "agent_version" => @version,
        "proto" => 1,
        "arch" => "x86_64",
        "caps" => %{"backend" => "podman", "run_hold" => "quiesce"},
        "capacity" => %{"cpus" => 8, "mem_total" => 16_000_000_000, "suggestion" => 4},
        "runs" => []
      },
      overrides
    )
  end

  defp attach(node, clock, params \\ hello()) do
    Registry.attach(node, self(), params,
      clock: fn -> Agent.get(clock, & &1) end,
      tick_ms: :infinity
    )
  end

  defp place!(pid, run, owner, opts) do
    task = Task.async(fn -> Session.assign(pid, run, %{"run" => run}, owner, opts) end)
    assert_receive {:node_session, {:push, "assign", %{"run" => ^run}}}
    Session.node_event(pid, "run.ready", %{"run" => run})
    assert {:ok, handle} = Task.await(task)
    handle
  end

  # A node event is a cast: the session has applied it (and read its clock) once a call
  # made after it returns, so the test advances time only then.
  defp event!(pid, event, payload) do
    Session.node_event(pid, event, payload)
    _ = Session.snapshot(pid)
    :ok
  end

  defp exit!(pid, run), do: event!(pid, "exit", %{"run" => run, "status" => 0, "size" => 0})

  defp run!(state, node_id, attrs \\ %{}) do
    Ash.create!(
      Run,
      Map.merge(
        %{
          node_id: node_id,
          task_id: "bd-grant-test",
          base_task_id: "bd-grant-test",
          repo: "trib/repo",
          kind: :implement,
          provider: "codex",
          state: state,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp grant(pid, run), do: Session.credential_grant(pid, run, "codex")

  # The grant holds until `@ttl_s` after the end, and not a second longer.
  defp assert_held_for_ttl(pid, clock, run, already_s \\ 0) do
    advance(clock, @ttl_s - already_s - 1)
    assert {:ok, _} = grant(pid, run)
    advance(clock, 2)
    assert :error = grant(pid, run)
  end

  defp stop_session(pid) do
    ref = Process.monitor(pid)
    Wardmast.ProcessTeardown.stop_child(Wardmast.Nodes.SessionSupervisor, pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  describe "made at assign" do
    test "names the node, the run and the paths the primary computed", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)

      assert {:ok, grant} = grant(pid, "run-a")
      assert grant.run == "run-a"
      assert grant.node_id == node.id
      assert grant.provider == "codex"
      assert grant.source == cred.source
      assert grant.mirror == cred.mirror
      assert grant.owner == self()
    end

    test "a run placed with no credential (a Claude run, a keyless login) has none", %{
      node: node,
      clock: c
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-claude", self(), [])
      assert :error = grant(pid, "run-claude")
      assert :error = grant(pid, "never-placed")
    end

    test "a grant is for its own provider only", %{node: node, clock: c, credential: cred} do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      assert :error = Session.credential_grant(pid, "run-a", "claude")
    end

    test "a live run's grant does not run out", %{node: node, clock: c, credential: cred} do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      advance(c, 6 * 3600)
      assert {:ok, %{owner: owner}} = grant(pid, "run-a")
      assert owner == self()
    end

    test "a re-open of the run (the same id, placed again) makes it live again", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      handle = place!(pid, "run-a", self(), credential: cred)
      exit!(pid, "run-a")
      Wardmast.Worker.Executor.Node.release(handle)
      advance(c, @ttl_s - 60)

      place!(pid, "run-a", self(), credential: cred)
      advance(c, 3600)
      assert {:ok, _} = grant(pid, "run-a")
    end
  end

  describe "kept 30 minutes past the run's end, then refused" do
    test "exit", %{node: node, clock: c, credential: cred} do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      exit!(pid, "run-a")
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "exit, and the Worker releasing the ended run does not drop it", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      handle = place!(pid, "run-a", self(), credential: cred)
      exit!(pid, "run-a")
      Wardmast.Worker.Executor.Node.release(handle)
      assert {:ok, %{mirror: mirror}} = grant(pid, "run-a")
      # the Worker lives: an upload still lands in its mirror
      assert mirror == cred.mirror
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "cancel", %{node: node, clock: c, credential: cred} do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      Session.cancel_run(pid, "run-a", "stop")
      assert_receive {:node_session, {:push, "cancel", %{"run" => "run-a"}}}
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "a later end moves the deadline: the exit that follows a cancel", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      Session.cancel_run(pid, "run-a", "stop")
      advance(c, 600)
      exit!(pid, "run-a")
      # 30 minutes past the cancel is not the end: the exit came 10 minutes later
      advance(c, @ttl_s - 600 + 1)
      assert {:ok, _} = grant(pid, "run-a")
      assert_held_for_ttl(pid, c, "run-a", @ttl_s - 600 + 1)
    end

    test "owner death: kept, and no longer pointing at the dead Worker's mirror", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      owner = spawn(fn -> Process.sleep(:infinity) end)
      place!(pid, "run-a", owner, credential: cred)

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
      # the owner's death cancels the run on the node, as before
      assert_receive {:node_session, {:push, "cancel", %{"run" => "run-a"}}}

      assert {:ok, grant} = grant(pid, "run-a")
      assert grant.owner == nil
      assert grant.mirror == nil
      assert grant.source == cred.source
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "owner death after the run had already ended", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      owner = spawn(fn -> Process.sleep(:infinity) end)
      handle = place!(pid, "run-a", owner, credential: cred)
      exit!(pid, "run-a")
      Wardmast.Worker.Executor.Node.release(handle)
      advance(c, 1200)

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
      assert {:ok, %{owner: nil, mirror: nil}} = grant(pid, "run-a")
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "quiesce: the agent retained the run", %{node: node, clock: c, credential: cred} do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      event!(pid, "retained", %{"run" => "run-a", "task" => "bd-1"})
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "a run the agent no longer lists when it reconnects", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      {:ok, %{pid: ^pid}} = attach(node, c, hello(%{"runs" => []}))
      assert_held_for_ttl(pid, c, "run-a")
    end

    test "an expired grant is pruned from the session on its tick", %{
      node: node,
      clock: c,
      credential: cred
    } do
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, "run-a", self(), credential: cred)
      exit!(pid, "run-a")
      advance(c, @ttl_s + 1)
      # keep the node's liveness fresh so the tick does not end the session
      {:ok, _} = Session.heartbeat(pid, %{"free_mem" => 1, "load" => 0.1})
      Session.tick(pid)
      refute Map.has_key?(:sys.get_state(pid).info.grants, "run-a")
    end
  end

  describe "a primary restart (a fresh session): re-made from the run row" do
    test "a live Codex run on this node: the source, no mirror, 30 minutes", %{
      node: node,
      clock: c,
      source_home: source_home
    } do
      row = run!(:working, node.id)
      {:ok, %{pid: pid}} = attach(node, c)

      assert {:ok, grant} = grant(pid, row.id)
      assert grant.source == Path.join(source_home, "auth.json")
      assert grant.mirror == nil
      assert grant.owner == nil
      assert grant.node_id == node.id
      assert_held_for_ttl(pid, c, row.id)
    end

    test "a run that ended before the restart: 30 minutes from its completed_at", %{
      node: node,
      clock: c
    } do
      completed = DateTime.add(DateTime.utc_now(), -600, :second)
      row = run!(:finished, node.id, %{outcome: :succeeded, completed_at: completed})
      {:ok, %{pid: pid}} = attach(node, c)
      assert {:ok, _} = grant(pid, row.id)
      # 20 of its 30 minutes are left (a second's slack for the test's own clock)
      advance(c, @ttl_s - 600 - 5)
      assert {:ok, _} = grant(pid, row.id)
      advance(c, 10)
      assert :error = grant(pid, row.id)
    end

    test "none for a run that ended over 30 minutes ago, or another node's, or not Codex", %{
      node: node,
      clock: c
    } do
      stale = DateTime.add(DateTime.utc_now(), -(@ttl_s + 60), :second)
      old = run!(:finished, node.id, %{outcome: :succeeded, completed_at: stale})
      elsewhere = run!(:working, enroll!("other-node").id)
      claude = run!(:working, node.id, %{provider: "claude"})
      local = run!(:working, nil)

      {:ok, %{pid: pid}} = attach(node, c)

      for row <- [old, elsewhere, claude, local], do: assert(:error = grant(pid, row.id))
    end

    test "the run is then quiesced: 30 minutes past the quiesce", %{node: node, clock: c} do
      row = run!(:working, node.id)
      params = hello(%{"runs" => [%{"id" => row.id, "state" => "running"}]})
      {:ok, %{pid: pid, hello_ok: ok}} = attach(node, c, params)
      assert ok["runs"] == %{row.id => "hold"}

      advance(c, 1200)
      event!(pid, "retained", %{"run" => row.id, "task" => "bd-grant-test"})
      # 50 minutes after the restart, 29 after the quiesce
      advance(c, @ttl_s - 1)
      assert {:ok, _} = grant(pid, row.id)
      advance(c, 2)
      assert :error = grant(pid, row.id)
    end

    test "end to end: placed, ended, the primary restarts, the node comes back", %{
      node: node,
      clock: c,
      credential: cred
    } do
      row = run!(:working, node.id)
      {:ok, %{pid: pid}} = attach(node, c)
      place!(pid, row.id, self(), credential: cred)
      exit!(pid, row.id)

      {:ok, _} =
        Ash.update(
          row,
          %{state: :finished, outcome: :succeeded, completed_at: DateTime.utc_now()},
          action: :update
        )

      stop_session(pid)
      {:ok, %{pid: fresh}} = attach(node, c)
      refute fresh == pid

      assert {:ok, %{mirror: nil, owner: nil, source: source}} = grant(fresh, row.id)
      assert source == cred.source
      advance(c, @ttl_s - 5)
      assert {:ok, _} = grant(fresh, row.id)
      advance(c, 10)
      assert :error = grant(fresh, row.id)
    end
  end

  describe "dropped at collect" do
    test "a run recovery collected has no grant left", %{node: node, clock: c} do
      row = run!(:working, node.id)
      params = hello(%{"runs" => [%{"id" => row.id, "state" => "running"}]})
      {:ok, %{pid: pid}} = attach(node, c, params)
      assert {:ok, _} = grant(pid, row.id)

      id = row.id
      waiter = Task.async(fn -> Session.recover(pid, id, @ctx, 5_000) end)
      assert_receive {:node_session, {:push, "quiesce", %{"run" => ^id}}}
      Session.node_event(pid, "retained", %{"run" => id, "task" => "bd-grant-test"})
      assert_receive {:node_session, {:push, "recover", %{"run" => ^id}}}

      Session.node_event(pid, "recovered", %{
        "run" => id,
        "transcripts" => "none",
        "checkout" => "none"
      })

      assert {:ok, _} = Task.await(waiter)
      assert :error = grant(pid, id)
    end

    test "a recovery that failed keeps it", %{node: node, clock: c} do
      row = run!(:working, node.id)
      params = hello(%{"runs" => [%{"id" => row.id, "state" => "running"}]})
      {:ok, %{pid: pid}} = attach(node, c, params)

      id = row.id
      waiter = Task.async(fn -> Session.recover(pid, id, @ctx, 5_000) end)
      assert_receive {:node_session, {:push, "quiesce", %{"run" => ^id}}}
      Session.node_event(pid, "retained", %{"run" => id, "task" => "bd-grant-test"})
      assert_receive {:node_session, {:push, "recover", %{"run" => ^id}}}

      Session.node_event(pid, "recovered", %{
        "run" => id,
        "transcripts" => "failed",
        "checkout" => "none"
      })

      assert {:error, {:recovery_failed, _}} = Task.await(waiter)
      assert {:ok, _} = grant(pid, id)
    end
  end
end
