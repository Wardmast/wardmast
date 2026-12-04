defmodule Wardmast.NodeAgent.RunCredentialSyncTest do
  @moduledoc """
  SI9a (`docs/design/remote-workers.md` §21.3.3): a Codex run on a machine node carries its
  login's rotations back. `Run` starts a `CredentialWatch` once the container runs, and its
  end path makes the **final upload first**: before the cleanup, the final checkout, the
  removal of the tmpfs config home, the `exit` report and, for a quiesced run, `retain/1`.
  An upload that cannot land then waits on the tmpfs only, retried with backoff.

  The primary is a `Req` plug that journals each request with a snapshot of the node at
  that instant (is the login still there, the secrets file, a retained bundle?), and the
  run's sink journals each push, so the order is read off one journal.
  """
  # async: false: the stub reads STUB_PODMAN_DIR from the process environment.
  use ExUnit.Case, async: false

  alias Wardmast.NodeAgent.{
    Checkout,
    Config,
    CredentialWatch,
    Reaper,
    Retained,
    Run,
    Runs,
    Secrets,
    StubPodman
  }

  @delivered ~s({"auth_mode":"chatgpt","tokens":{"account_id":"acct-1","refresh_token":"rt-delivered"},"last_refresh":"2026-12-04T09:00:00Z"})
  @marker "RT-SI9A-RUN-31c8"
  @rotated ~s({"auth_mode":"chatgpt","tokens":{"account_id":"acct-1","refresh_token":"#{@marker}"},"last_refresh":"2026-12-04T10:00:00Z"})
  @home "/work/codex-home"

  setup do
    root = Path.join(System.tmp_dir!(), "rcs-#{System.unique_integer([:positive])}")
    stub_dir = Path.join(root, "stub")
    home = Path.join(root, "home")
    rt = Path.join(root, "rt")
    File.mkdir_p!(home)
    File.mkdir_p!(rt)
    podman = StubPodman.install(stub_dir)
    # best effort: a stub "container" a test left running may still be exiting (and writing
    # under it) as the run supervisor stops it
    on_exit(fn -> File.rm_rf(root) end)

    test = self()
    journal = start_supervised!({Agent, fn -> [] end}, id: :journal)
    primary = start_supervised!({Agent, fn -> %{script: [], default: 200} end}, id: :primary)

    start_supervised!({Task.Supervisor, name: Wardmast.NodeAgent.TaskSupervisor})
    for spec <- Runs.child_specs(), do: start_supervised!(spec)

    config = %Config{
      node_home: home,
      credential: "arbn_x.y",
      primary_url: "http://primary.test",
      node_id: "n1"
    }

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      ["", "nodes", "runs", run | what] = String.split(conn.request_path, "/")

      snapshot = %{
        login?: File.exists?(Path.join(Secrets.config_home(rt, run), "auth.json")),
        secrets?: File.exists?(Secrets.file(rt, run)),
        retained?: File.exists?(Retained.dir(config, run))
      }

      Agent.update(journal, &[{:put, run, what, snapshot} | &1])

      case what do
        ["credentials", "codex"] ->
          send(test, {:credential, run, body})
          status = next_status(primary)

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(status, Jason.encode!(%{result: "adopted"}))

        _transcripts ->
          Plug.Conn.send_resp(conn, 200, "{}")
      end
    end

    config = %{config | req_options: [plug: plug]}
    sink = spawn_link(fn -> sink(test, journal) end)

    opts = [
      config: config,
      podman: podman,
      runtime_dir: rt,
      require_tmpfs: false,
      sink: sink,
      node_id: "n1",
      image_fun: fn _image, _opts -> :ok end,
      delegated_fun: fn -> ["memory", "pids", "cpu"] end,
      checkout_fun: &fake_checkout/3,
      exit_retention_ms: 60_000,
      # only the end path uploads, unless a test asks for the 5-s poll
      credential_interval_ms: 60_000,
      credential_backoff: [base: 40, max: 160, rand: fn _ -> 0 end]
    ]

    %{
      root: root,
      stub: stub_dir,
      home: home,
      rt: rt,
      opts: opts,
      config: config,
      journal: journal,
      primary: primary
    }
  end

  # The run's sink: journal each push, then hand it to the test.
  defp sink(test, journal) do
    receive do
      {:run_push, run, event, _payload} = push ->
        Agent.update(journal, &[{:push, run, event} | &1])
        send(test, push)
        sink(test, journal)
    end
  end

  defp next_status(primary) do
    Agent.get_and_update(primary, fn
      %{script: [next | rest]} = s -> {next, %{s | script: rest}}
      %{script: []} = s -> {s.default, s}
    end)
  end

  defp primary_answers(primary, script, default),
    do: Agent.update(primary, fn s -> %{s | script: script, default: default} end)

  defp journal(journal, run) do
    journal
    |> Agent.get(&Enum.reverse/1)
    |> Enum.filter(fn entry -> elem(entry, 1) == run end)
  end

  defp fake_checkout(config, _co, shadow) do
    File.mkdir_p!(Path.join(shadow, ".git/info"))
    File.mkdir_p!(Checkout.store_objects(config))
    {:ok, %{known: []}}
  end

  defp codex_spec(run, overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "run" => run,
        "task" => "bd-abc",
        "name" => "arb-#{run}",
        "install" => "inst1",
        "image" => %{
          "tag" => "localhost/arbiter-dev/beam:abc123",
          "ref" => "reg.example/r/worker@sha256:" <> String.duplicate("a", 64)
        },
        "cwd" => "/work/tree",
        "mounts" => [
          %{"kind" => "worktree", "path" => "/work/tree"},
          %{"kind" => "home", "path" => "/work/home"},
          %{"kind" => "config_dir", "path" => @home, "tmpfs" => true},
          %{"kind" => "tmp", "path" => "/work/tmp"}
        ],
        "checkout" => %{"branch" => "feature/x", "read_only" => true},
        "env" => %{"CODEX_HOME" => @home},
        "secrets" => %{"ARB_EXAMPLE_SECRET" => "s3cret"},
        "secret_files" => %{
          "codex-auth" => %{"content" => Base.encode64(@delivered), "link" => "auth.json"},
          "codex-config" => %{
            "content" => Base.encode64("model = \"gpt\"\n"),
            "link" => "config.toml"
          }
        },
        "command" => ["codex", "exec", "x"]
      },
      overrides
    )
  end

  defp start_codex!(ctx, run, opts \\ []) do
    StubPodman.write_mode(ctx.stub, "hang")
    assert {:ok, ^run} = Runs.assign(codex_spec(run), Keyword.merge(ctx.opts, opts))
    wait_event(run, "run.ready")
    assert_receive {:run_push, ^run, "stdout", _}, 5_000
    Secrets.config_home(ctx.rt, run)
  end

  defp wait_event(run, event) do
    assert_receive {:run_push, ^run, ^event, payload}, 10_000
    payload
  end

  # The CLI's refresh, inside the container: a new file renamed over the old one, in the
  # CODEX_HOME bound from the tmpfs.
  defp rotate!(codex_home, bytes) do
    tmp = Path.join(codex_home, ".auth.json.tmp")
    File.write!(tmp, bytes)
    File.rename!(tmp, Path.join(codex_home, "auth.json"))
  end

  # A rollout the CLI wrote, so the final checkout has transcripts to upload.
  defp rollout!(ctx, run) do
    day = Path.join([ctx.home, "runs", run, "config", "sessions", "2026", "12", "04"])
    File.mkdir_p!(day)
    File.write!(Path.join(day, "rollout-2026-12-04T10-00-00-t.jsonl"), ~s({"t":1}\n))
  end

  defp container_exits!(ctx), do: File.write!(Path.join(ctx.stub, "removed"), "")

  defp scan(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))
    |> Enum.map_join("\n", &File.read!/1)
  end

  defp index!(entries, match) do
    Enum.find_index(entries, match) || flunk("no #{inspect(match)} in #{inspect(entries)}")
  end

  defp wait_until(fun, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(20)
        wait_until(fun, deadline)
    end
  end

  test "a rotation in a live run's login is PUT within about 5 s (the watch's own interval)",
       ctx do
    opts = Keyword.delete(ctx.opts, :credential_interval_ms)
    StubPodman.write_mode(ctx.stub, "hang")
    assert {:ok, "s1"} = Runs.assign(codex_spec("s1"), opts)
    wait_event("s1", "run.ready")

    codex_home = Secrets.config_home(ctx.rt, "s1")
    rotate!(codex_home, @rotated)
    rotated_at = System.monotonic_time(:millisecond)

    assert_receive {:credential, "s1", @rotated}, 7_000
    assert System.monotonic_time(:millisecond) - rotated_at <= 6_000

    # the run goes on; nothing more is sent for the same bytes
    refute_receive {:credential, "s1", _}, 300
    assert Runs.run_ids() == ["s1"]
  end

  test "finish/2: the last rotation goes first, before the cleanup, the transcripts, the login's removal and the exit",
       ctx do
    codex_home = start_codex!(ctx, "s2")
    rollout!(ctx, "s2")
    rotate!(codex_home, @rotated)

    container_exits!(ctx)
    wait_event("s2", "exit")
    assert_received {:credential, "s2", @rotated}

    entries = journal(ctx.journal, "s2")
    credential = index!(entries, &match?({:put, _, ["credentials", "codex"], _}, &1))
    transcripts = index!(entries, &match?({:put, _, ["transcripts"], _}, &1))
    exit = index!(entries, &match?({:push, _, "exit"}, &1))
    assert credential < transcripts
    assert transcripts < exit

    # when it went: the container gone, nothing cleaned up yet
    {:put, _, _, at_upload} = Enum.at(entries, credential)
    assert at_upload == %{login?: true, secrets?: true, retained?: false}

    # and by the exit report the login is gone from the tmpfs
    refute File.exists?(codex_home)
    wait_until(fn -> CredentialWatch.run_ids() == [] end)
  end

  test "a cancelled run's last rotation lands before its exit", ctx do
    codex_home = start_codex!(ctx, "s3")
    rotate!(codex_home, @rotated)

    assert :ok = Run.cancel("s3", "test")
    assert %{"cancelled" => true} = wait_event("s3", "exit")
    assert_received {:credential, "s3", @rotated}

    entries = journal(ctx.journal, "s3")

    assert index!(entries, &match?({:put, _, ["credentials", "codex"], _}, &1)) <
             index!(entries, &match?({:push, _, "exit"}, &1))

    refute File.exists?(codex_home)
  end

  test "a quiesced run's last rotation lands before it is retained, and nothing of it is retained",
       ctx do
    codex_home = start_codex!(ctx, "s4")
    rotate!(codex_home, @rotated)

    assert :ok = Run.quiesce("s4")
    wait_event("s4", "retained")
    assert_received {:credential, "s4", @rotated}

    entries = journal(ctx.journal, "s4")
    credential = index!(entries, &match?({:put, _, ["credentials", "codex"], _}, &1))
    assert credential < index!(entries, &match?({:push, _, "retained"}, &1))
    {:put, _, _, at_upload} = Enum.at(entries, credential)
    assert at_upload == %{login?: true, secrets?: true, retained?: false}

    refute File.exists?(codex_home)
    assert File.exists?(Retained.dir(ctx.config, "s4"))
    refute scan(ctx.home) =~ @marker
  end

  test "an upload the route cannot take at the end waits on the tmpfs only, survives the run and the reaper, and lands with backoff",
       ctx do
    primary_answers(ctx.primary, [], 503)
    codex_home = start_codex!(ctx, "s5")
    rotate!(codex_home, @rotated)

    container_exits!(ctx)
    # the exit is reported all the same
    wait_event("s5", "exit")
    assert_received {:credential, "s5", @rotated}
    assert_receive {:credential, "s5", @rotated}, 2_000

    # the login waits where the CLI wrote it, on the tmpfs, past the run's own end
    assert :ok = Run.ack_exit("s5")
    wait_until(fn -> Runs.run_ids() == [] end)
    assert File.read!(Path.join(codex_home, "auth.json")) == @rotated
    assert CredentialWatch.run_ids() == ["s5"]

    # the reaper leaves it alone (the primary's live set no longer has the run)
    Reaper.reap(ctx.config, %{install: "inst1", live_set: []},
      podman: ctx.opts[:podman],
      runtime_dir: ctx.rt
    )

    assert File.read!(Path.join(codex_home, "auth.json")) == @rotated

    # never on disk: not under the node's home, not in anything podman was handed
    refute scan(ctx.home) =~ @marker
    refute StubPodman.recorded(ctx.stub) =~ @marker

    # the route is back: the bytes land, then the home goes
    primary_answers(ctx.primary, [], 200)
    wait_until(fn -> not File.exists?(codex_home) end)
    wait_until(fn -> CredentialWatch.run_ids() == [] end)
    refute File.exists?(Secrets.dir(ctx.rt, "s5"))
  end

  test "a run whose spec delivered no login starts no watch", ctx do
    spec =
      codex_spec("s6", %{
        "mounts" => [
          %{"kind" => "worktree", "path" => "/work/tree"},
          %{"kind" => "config_dir", "path" => "/work/config"}
        ],
        "env" => %{},
        "secret_files" => %{}
      })

    StubPodman.write_mode(ctx.stub, "hang")
    assert {:ok, "s6"} = Runs.assign(spec, ctx.opts)
    wait_event("s6", "run.ready")
    assert CredentialWatch.run_ids() == []

    container_exits!(ctx)
    wait_event("s6", "exit")
    refute_received {:credential, "s6", _}
  end

  test "a new open of the same run takes a held login back: one last try, then its own login",
       ctx do
    primary_answers(ctx.primary, [], 503)
    codex_home = start_codex!(ctx, "s7", credential_backoff: [base: 60_000])
    rotate!(codex_home, @rotated)
    container_exits!(ctx)
    wait_event("s7", "exit")
    assert_received {:credential, "s7", @rotated}
    assert :ok = Run.ack_exit("s7")
    wait_until(fn -> Runs.run_ids() == [] end)
    assert CredentialWatch.run_ids() == ["s7"]

    # the primary re-places the run (a nudge): the held login gets one more try first
    primary_answers(ctx.primary, [], 200)
    File.rm!(Path.join(ctx.stub, "removed"))
    StubPodman.write_mode(ctx.stub, "hang")
    assert {:ok, "s7"} = Runs.assign(codex_spec("s7"), ctx.opts)
    wait_event("s7", "run.ready")
    assert_received {:credential, "s7", @rotated}

    # and the new container has the login its spec delivered, watched afresh
    assert File.read!(Path.join(codex_home, "auth.json")) == @delivered
    assert CredentialWatch.run_ids() == ["s7"]
  end
end
