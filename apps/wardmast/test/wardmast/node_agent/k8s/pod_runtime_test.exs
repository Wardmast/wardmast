defmodule Wardmast.NodeAgent.K8s.PodRuntimeTest do
  @moduledoc """
  K7 (bd-dzyclc): the pod's shell runtime against the controller's real `:9444`
  listener, run with the host's `sh` (the image's `/bin/sh` is dash as well):
  `seed` redeems the nonce and builds the tree, the entry wrapper sources and
  deletes the secrets, the `snapshotter` uploads a checkpoint and, on SIGTERM,
  the final snapshot. The same flow inside the real image is
  `pod_runtime_podman_test.exs` (opt-in).
  """
  use ExUnit.Case, async: false

  alias Wardmast.NodeAgent.K8s.PodScripts
  alias Wardmast.NodeAgent.PodChannel.Runs
  alias Wardmast.NodeAgent.PodRuntimeHarness, as: H

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: tmp} = ctx do
    fixture = H.fixture!(tmp)

    fixture =
      case ctx[:session_body] do
        nil ->
          fixture

        body ->
          path = Path.join(tmp, "session.jsonl")
          File.write!(path, body)
          Map.put(fixture, :session, path)
      end

    channel = H.start!(tmp, fixture, ctx[:spec] || %{})

    dirs = %{
      run: Path.join(tmp, "run"),
      work: Path.join(tmp, "work"),
      tmp: Path.join(tmp, "scratch")
    }

    Enum.each(Map.values(dirs), &File.mkdir_p!/1)

    env = [
      {"ARB_RUN_DIR", dirs.run},
      {"ARB_CA_FILE", channel.ca_file},
      {"ARB_WORK_ROOT", dirs.work},
      {"ARB_BRIDGE_ADDR", "localhost"},
      {"ARB_CHANNEL_PORT", Integer.to_string(channel.port)},
      {"ARB_BOOT_NONCE", channel.nonce},
      {"ARB_RUN", H.run_id()},
      {"ARB_SEED_LAYER", Path.join(tmp, "no-seed-layer")},
      # seed calls seed-layer from the image's /opt/arbiter/bin; here, from priv/.
      {"ARB_BIN_DIR", Path.dirname(H.script("seed"))},
      {"TMPDIR", dirs.tmp},
      {"HOME", dirs.tmp}
    ]

    %{fixture: fixture, channel: channel, dirs: dirs, env: env, wt: Path.join(dirs.work, "wt")}
  end

  defp sh(script, env),
    do:
      System.cmd(H.shell(), [H.script(script)],
        env: H.scrub_pod_env() ++ env,
        stderr_to_stdout: true
      )

  test "seed redeems the nonce and builds the private-clone layout", ctx do
    assert {out, 0} = sh("seed", ctx.env)
    assert out =~ "seeded"
    assert_received {:primary, :seed, "run-1"}

    wt = ctx.wt
    assert H.git!(wt, ["rev-parse", "--abbrev-ref", "HEAD"]) == "feature/x\n"
    assert String.trim(H.git!(wt, ["rev-parse", "HEAD"])) == ctx.fixture.head
    assert File.read!(Path.join(wt, "lib/b.ex")) =~ "defmodule B"
    assert H.git!(wt, ["status", "--porcelain"]) == ""

    # the four guard files, as PrivateClone builds them
    assert File.read!(Path.join(wt, ".git/commondir")) == ".\n"
    assert File.read!(Path.join(wt, ".git/objects/info/alternates")) == ""
    assert File.dir?(Path.join(wt, ".git/hooks"))
    assert File.ls!(Path.join(wt, ".git/hooks")) == []
    assert File.regular?(Path.join(wt, ".git/config"))

    # secrets and certificates are in the memory volume, the tree holds neither
    assert File.read!(Path.join(ctx.dirs.run, "env")) =~ "export TOKEN='s3cret'"
    assert File.regular?(Path.join(ctx.dirs.run, "tls/control.key"))
    assert File.regular?(Path.join(ctx.dirs.run, "tls/proxy.crt"))
    refute File.exists?(Path.join(ctx.dirs.run, "boot"))
    refute File.exists?(Path.join(ctx.dirs.run, "boot.tar"))
    refute File.exists?(Path.join(ctx.dirs.work, "seed.bundle"))
    refute File.read!(Path.join(wt, ".git/config")) =~ "s3cret"

    # the base is where PrivateClone puts it
    assert String.trim(H.git!(wt, ["rev-parse", "refs/remotes/origin/main"])) == ctx.fixture.base
    assert String.trim(H.git!(wt, ["rev-parse", "refs/heads/main"])) == ctx.fixture.base

    assert File.read!(Path.join(ctx.dirs.run, "checkout")) ==
             "branch=feature/x\nbase=main\nknown=#{ctx.fixture.head}\nknown=#{ctx.fixture.base}\n"

    assert PodScripts.env_file() == "/run/arb/env"
  end

  test "a replayed nonce is refused and seeds nothing", ctx do
    assert {_, 0} = sh("seed", ctx.env)
    File.rm_rf!(ctx.dirs.work)
    File.mkdir_p!(ctx.dirs.work)

    assert {out, code} = sh("seed", ctx.env)
    assert code == 78
    assert out =~ "refused the boot nonce"
    refute File.exists?(Path.join(ctx.dirs.work, "wt/.git"))
  end

  describe "seed files" do
    @describetag spec: %{
                   "mounts" => [
                     %{
                       "kind" => "worktree",
                       "path" => "/work/tree",
                       "files" => %{".mcp.json" => Base.encode64(~s({"mcpServers":{}}))}
                     },
                     %{
                       "kind" => "config_dir",
                       "path" => "/cfg",
                       "files" => %{"settings.json" => Base.encode64("{}")}
                     },
                     %{
                       "kind" => "prompt",
                       "path" => "/p/prompt.md",
                       "content" => Base.encode64("do the thing")
                     }
                   ]
                 }

    # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags and only run in the Linux worker image
    @tag :linux
    test "land in the tree, the config dir and the run volume; the seed layer is copied in",
         ctx do
      layer = Path.join(ctx.tmp_dir, "layer")
      File.mkdir_p!(Path.join(layer, "deps/foo"))
      File.write!(Path.join(layer, "deps/foo/mix.exs"), "# dep\n")
      env = put_env(ctx.env, "ARB_SEED_LAYER", layer)

      assert {_, 0} = sh("seed", env)
      assert File.read!(Path.join(ctx.wt, ".mcp.json")) == ~s({"mcpServers":{}})
      assert File.read!(Path.join(ctx.wt, "deps/foo/mix.exs")) == "# dep\n"
      assert File.read!(Path.join(ctx.dirs.work, "claude-config/settings.json")) == "{}"
      assert File.read!(Path.join(ctx.dirs.run, "prompt-0")) == "do the thing"
      assert File.dir?(Path.join(ctx.dirs.work, "home"))
    end
  end

  # bd-b2t0kw: agy's file credentials. The key and the MCP config (a bearer agy reads
  # literally) stay on the memory volume for the run's life, 0600; the config dir holds
  # only a link to the MCP config, where agy looks for it.
  @agy_key ~s({"type":"service_account","private_key":"-----BEGIN PRIVATE KEY-----\\nMIIEvPOD\\n"})
  @agy_mcp ~s({"mcpServers":{"wardmast":{"headers":{"Authorization":"Bearer mcp-pod-token"}}}})

  describe "secret files (bd-b2t0kw)" do
    @describetag spec: %{
                   "mounts" => [
                     %{"kind" => "worktree", "path" => "/work/tree"},
                     %{"kind" => "home", "path" => "/work/home"},
                     %{
                       "kind" => "config_dir",
                       "path" => "/work/home/.gemini",
                       "files" => %{"GEMINI.md" => Base.encode64("# worker")}
                     }
                   ],
                   "secret_files" => %{
                     "agy-adc.json" => %{"content" => Base.encode64(@agy_key)},
                     "agy-mcp.json" => %{
                       "content" => Base.encode64(@agy_mcp),
                       "link" => "config/mcp_config.json"
                     }
                   }
                 }

    # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags and only run in the Linux worker image
    @tag :linux
    test "stay on the run volume, 0600; the config dir gets only a link to the MCP config", ctx do
      assert {out, 0} = sh("seed", ctx.env)
      refute out =~ "PRIVATE KEY"
      refute out =~ "mcp-pod-token"

      creds = Path.join(ctx.dirs.run, "creds")
      assert File.read!(Path.join(creds, "agy-adc.json")) == @agy_key
      assert File.read!(Path.join(creds, "agy-mcp.json")) == @agy_mcp

      for name <- ~w(agy-adc.json agy-mcp.json) do
        assert {:ok, %File.Stat{mode: mode}} = File.stat(Path.join(creds, name))
        assert Bitwise.band(mode, 0o777) == 0o600
      end

      assert {:ok, %File.Stat{mode: dir_mode}} = File.stat(creds)
      assert Bitwise.band(dir_mode, 0o777) == 0o700

      link = Path.join(ctx.dirs.work, "claude-config/config/mcp_config.json")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
      assert File.read_link!(link) == Path.join(creds, "agy-mcp.json")
      assert File.read!(link) == @agy_mcp
      assert File.read!(Path.join(ctx.dirs.work, "claude-config/GEMINI.md")) == "# worker"

      # Nothing secret on the work volume: neither the tree, the home nor the config dir
      # holds a file with it (the link above holds a path).
      for {path, :regular} <- walk(ctx.dirs.work) do
        refute File.read!(path) =~ "PRIVATE KEY", path
        refute File.read!(path) =~ "mcp-pod-token", path
      end

      refute File.exists?(Path.join(ctx.dirs.run, "boot"))
    end
  end

  defp walk(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        dir |> File.ls!() |> Enum.flat_map(&walk(Path.join(dir, &1)))

      {:ok, %File.Stat{type: type}} ->
        [{dir, type}]

      _ ->
        []
    end
  end

  # The shape `ContainerSpawn.remote_spec/3` gives a resume's `config_dir` mount (its
  # contract test runs the real builder through `RunSpec` and `PodSpec`): the path is
  # under the slug of the run's worktree, as Claude Code names it.
  @transcript ~s({"type":"user","sessionId":"s1"}\n{"type":"assistant"}\n)
  @session_path Path.join([
                  "projects",
                  Wardmast.Usage.ClaudeSessionFile.project_slug(
                    "/home/arbiter/worktrees/feature-1-6f1e0c52"
                  ),
                  "6f1e0c52-3c7a-4a55-9d0e-6b1c1f6a2b10.jsonl"
                ])

  @transcript_sha Base.encode16(:crypto.hash(:sha256, @transcript), case: :lower)

  describe "a resumed run's session transcript (bd-4ic681)" do
    @describetag session_body: @transcript,
                 spec: H.session_spec(@session_path, byte_size(@transcript), @transcript_sha)

    @tag timeout: 60_000
    test "is fetched through the controller, checked, and lands in the config dir", ctx do
      assert {out, 0} = sh("seed", ctx.env)
      assert out =~ "seeded"
      assert_received {:primary, :session, "run-1"}

      assert File.read!(Path.join([ctx.dirs.work, "claude-config", @session_path])) ==
               @transcript

      assert File.read!(Path.join(ctx.dirs.work, "claude-config/settings.json")) == "{}"
    end
  end

  describe "a long HOME (bd-c609gj)" do
    # curl >= 8.2x (Ubuntu 26.04) refuses to start with `curl: (100) A value or data field
    # grew larger than allowed` when $HOME is about 240 characters or more (it builds its
    # rc/state paths from it, and -q does not skip that). The shim below fails the same way
    # on any curl, so the seed's own curl calls are pinned independent of the host's version.
    setup %{tmp_dir: tmp, env: env} do
      shim_dir = Path.join(tmp, "shim")
      File.mkdir_p!(shim_dir)
      real = System.find_executable("curl")

      File.write!(Path.join(shim_dir, "curl"), """
      #!/bin/sh
      if [ "${#HOME}" -ge 200 ]; then
        echo "curl: (100) A value or data field grew larger than allowed" >&2
        exit 100
      fi
      exec #{real} "$@"
      """)

      File.chmod!(Path.join(shim_dir, "curl"), 0o755)

      long_home = Path.join(tmp, String.duplicate("h", 220))
      File.mkdir_p!(long_home)

      env =
        env
        |> put_env("HOME", long_home)
        |> put_env("PATH", shim_dir <> ":" <> System.get_env("PATH"))

      %{env: env}
    end

    test "seed still redeems the nonce and builds the tree", ctx do
      assert {out, 0} = sh("seed", ctx.env)
      assert out =~ "seeded"
      refute out =~ "curl: (100)"
    end
  end

  describe "a session transcript the pod cannot trust fails the seed fast, with a reason" do
    @describetag session_body: @transcript,
                 spec:
                   H.session_spec(
                     @session_path,
                     byte_size(@transcript),
                     String.duplicate("0", 64)
                   )

    test "a transcript that does not match the digest the spec named is refused and removed",
         ctx do
      assert {out, code} = sh("seed", ctx.env)
      assert code != 0
      assert out =~ "does not match its digest"
      refute File.exists?(Path.join([ctx.dirs.work, "claude-config", @session_path]))
    end
  end

  describe "a session the primary no longer has fails the seed fast, with a reason" do
    # no :session_body: the stand-in primary answers 404 like `NodeCheckoutController.session/2`
    @describetag spec: H.session_spec(@session_path, byte_size(@transcript), @transcript_sha)

    test "the controller relays the refusal and the seed exits 75 naming it", ctx do
      assert {out, 75} = sh("seed", ctx.env)
      assert out =~ "the session transcript was refused (status 404)"
      assert_received {:primary, :session, "run-1"}
    end
  end

  describe "the seed layer's mix_home (bd-5wm92s)" do
    # The deps cache ships `mix_home/` in the seed layer for a podman run's `HOME`; a pod
    # takes Hex from the image's MIX_HOME, so a copy in the checkout is only a stray
    # untracked directory that trips the commit gate.
    # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags and only run in the Linux worker image
    @tag :linux
    test "is not copied into the worktree, and dirs a run points MIX_HOME at are git-excluded",
         ctx do
      layer = Path.join(ctx.tmp_dir, "layer")
      File.mkdir_p!(Path.join(layer, "deps/foo"))
      File.write!(Path.join(layer, "deps/foo/mix.exs"), "# dep\n")
      File.mkdir_p!(Path.join(layer, "mix_home/archives"))
      File.write!(Path.join(layer, "mix_home/archives/hex-2.0.ez"), "hex")
      env = put_env(ctx.env, "ARB_SEED_LAYER", layer)

      assert {_, 0} = sh("seed", env)
      assert File.read!(Path.join(ctx.wt, "deps/foo/mix.exs")) == "# dep\n"
      refute File.exists?(Path.join(ctx.wt, "mix_home"))

      for dir <- ["mix_home", ".mix", ".hex"] do
        File.mkdir_p!(Path.join(ctx.wt, dir))
        File.write!(Path.join([ctx.wt, dir, "x"]), "x")
      end

      # `deps/` is gitignored in a real repo; the fixture repo has no .gitignore.
      File.rm_rf!(Path.join(ctx.wt, "deps"))
      assert H.git!(ctx.wt, ["status", "--porcelain"]) == ""
    end
  end

  describe "the entry wrapper after seed" do
    test "sources the secrets the seed unpacked, then deletes them", ctx do
      assert {_, 0} = sh("seed", ctx.env)
      env_file = Path.join(ctx.dirs.run, "env")
      assert File.exists?(env_file)

      script = Path.join(ctx.tmp_dir, "entry.sh")
      File.write!(script, String.replace(PodScripts.entry(), PodScripts.env_file(), env_file))

      assert {"s3cret\n", 0} =
               System.cmd(H.shell(), [script, "sh", "-c", ~S(echo "$TOKEN")],
                 stderr_to_stdout: true,
                 env: H.scrub_pod_env()
               )

      refute File.exists?(env_file)
    end

    # bd-1wb8k1: on a cluster pod this suite runs *inside* a worker whose own entry wrapper
    # is shipping the agent's event feed (ARB_EVENTS=1, ARB_EVENTS_DIR=...). The wrapper under
    # test inherited that environment, took the event-feed branch and `rm -f`'d, truncated and
    # re-created the REAL pod's events.ndjson and fifo (and posted to its controller).
    test "leaves the real event feed alone when the pod env vars are set", ctx do
      assert {_, 0} = sh("seed", ctx.env)
      env_file = Path.join(ctx.dirs.run, "env")

      real = Path.join(ctx.tmp_dir, "real-pod-events")
      File.mkdir_p!(real)
      ndjson = Path.join(real, "events.ndjson")
      fifo = Path.join(real, "events.fifo")
      File.write!(ndjson, ~s({"type":"real"}\n))
      {_, 0} = System.cmd("mkfifo", [fifo])
      %{inode: fifo_inode} = File.stat!(fifo)

      pod_env = %{
        "ARB_EVENTS" => "1",
        "ARB_EVENTS_DIR" => real,
        "ARB_RUN_DIR" => Path.join(ctx.tmp_dir, "real-run"),
        "ARB_BRIDGE_ADDR" => "203.0.113.1",
        "ARB_EVENTS_FINAL_TRIES" => "1"
      }

      previous = Map.new(pod_env, fn {k, _} -> {k, System.get_env(k)} end)
      System.put_env(pod_env)

      on_exit(fn ->
        for {k, v} <- previous, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      end)

      script = Path.join(ctx.tmp_dir, "entry.sh")
      File.write!(script, String.replace(PodScripts.entry(), PodScripts.env_file(), env_file))

      assert {"s3cret\n", 0} =
               System.cmd(H.shell(), [script, "sh", "-c", ~S(echo "$TOKEN")],
                 stderr_to_stdout: true,
                 env: H.scrub_pod_env()
               )

      assert File.read!(ndjson) == ~s({"type":"real"}\n)
      assert File.stat!(fifo).inode == fifo_inode
    end
  end

  describe "the snapshotter" do
    setup ctx do
      assert {_, 0} = sh("seed", ctx.env)

      # the worker's work: a commit, an untracked file, a transcript
      File.write!(Path.join(ctx.wt, "lib/c.ex"), "defmodule C do\nend\n")
      H.git!(ctx.wt, ["add", "lib/c.ex"])
      H.git!(ctx.wt, ["commit", "-q", "-m", "worker commit"])
      File.write!(Path.join(ctx.wt, "notes.txt"), "uncommitted\n")
      cfg = Path.join(ctx.dirs.work, "claude-config")
      File.mkdir_p!(Path.join(cfg, "projects/p"))
      File.write!(Path.join(cfg, "projects/p/s.jsonl"), ~s({"type":"user"}\n))

      snap_env =
        ctx.env ++
          [
            {"ARB_WORKTREE", ctx.wt},
            {"ARB_CONFIG_DIR", cfg},
            {"ARB_SNAPSHOT_INTERVAL_S", "3600"},
            {"ARB_COMMAND_POLL_S", "1"}
          ]

      %{snap_env: snap_env, worker_tip: String.trim(H.git!(ctx.wt, ["rev-parse", "HEAD"]))}
    end

    test "on SIGTERM takes the final snapshot, uploads it and exits 0", ctx do
      snap = start_snapshotter(ctx.snap_env)
      refute_received {:pod_channel_upload, _, _, _}

      assert {0, _log} = terminate(snap)
      assert_received {:pod_channel_upload, "run-1", :checkpoint, {:ok, 200}}
      assert_received {:pod_channel_upload, "run-1", :transcripts, {:ok, 200}}
      assert_received {:primary, "checkout", "run-1", bundle}
      assert_received {:primary, "transcripts", "run-1", transcripts}

      s = snapshot_of(ctx, bundle)
      # the snapshot is a commit on the worker's tip carrying the untracked file
      assert s.parent == ctx.worker_tip
      assert s.show["notes.txt"] == "uncommitted\n"
      assert s.show["lib/c.ex"] =~ "defmodule C"
      assert s.heads =~ "refs/heads/feature/x"
      assert s.heads =~ "refs/arbiter/snapshot/run-1"

      assert {:ok, [{~c"projects/p/s.jsonl", _}]} =
               :erl_tar.extract({:binary, transcripts}, [:memory, :compressed])
    end

    test "uploads on the interval without being told to", ctx do
      snap = start_snapshotter(put_env(ctx.snap_env, "ARB_SNAPSHOT_INTERVAL_S", "1"))
      assert_receive {:primary, "checkout", "run-1", bundle}, 20_000
      assert snapshot_of(ctx, bundle).parent == ctx.worker_tip
      assert {0, _} = terminate(snap)
    end

    test "uploads when the controller queues a checkpoint command", ctx do
      snap = start_snapshotter(ctx.snap_env)
      :ok = Runs.push_command(ctx.channel.runs, "run-1", %{"op" => "checkpoint"})
      assert_receive {:primary, "checkout", "run-1", _bundle}, 20_000
      assert {0, _} = terminate(snap)
    end

    test "takes an early snapshot when the work volume passes 80 % of its limit", ctx do
      snap = start_snapshotter(put_env(ctx.snap_env, "ARB_WORK_LIMIT_BYTES", "1000"))
      assert_receive {:primary, "checkout", "run-1", _bundle}, 20_000
      assert {0, _} = terminate(snap)
    end

    # Linux-only: the pod init-container scripts (priv/k8s_pod) use GNU coreutils flags and only run in the Linux worker image
    @tag :linux
    test "vetoes a tree with too much untracked payload and exits 1", ctx do
      File.write!(Path.join(ctx.wt, "big.bin"), :binary.copy("x", 5_000))
      snap = start_snapshotter(put_env(ctx.snap_env, "ARB_MAX_UNTRACKED_BYTES", "1000"))
      assert {1, log} = terminate(snap)
      assert log =~ "veto"
      refute_received {:primary, "checkout", _, _}
    end

    # bd-1gtdk3: a controller restart (container restart, BEAM boot, informer sync, the pod
    # channel adopting the run again) takes far longer than the 2 tries a second apart the final
    # upload used to get. Here the channel forgets the run (every PUT is refused), the pod is
    # SIGTERMed, and the channel takes it back from its record a few seconds later, as a
    # restarted controller does.
    test "the final upload retries through a channel that is down for several seconds", ctx do
      {:ok, record} = Runs.channel_record(ctx.channel.runs, "run-1")
      snap = start_snapshotter(put_env(ctx.snap_env, "ARB_TERMINATION_GRACE_S", "60"))
      :ok = Runs.release(ctx.channel.runs, "run-1")

      {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(snap.os_pid)])
      log = await_log(snap.port, "PUT /checkpoint failed", snap.log)
      # well past the old 2 tries a second apart
      Process.sleep(4_000)
      refute_received {:pod_channel_upload, _, _, _}

      assert {:ok, :adopted} = Runs.adopt(ctx.channel.runs, "run-1", record)
      :ok = Runs.bind_pod_ip(ctx.channel.runs, "run-1", {127, 0, 0, 1})

      assert {0, log} = collect(snap.port, log)
      assert log =~ "final snapshot done"
      assert_received {:pod_channel_upload, "run-1", :checkpoint, {:ok, 200}}
      assert_received {:pod_channel_upload, "run-1", :transcripts, {:ok, 200}}
      assert_received {:primary, "checkout", "run-1", _bundle}
    end

    test "exits 1 when the controller refuses the final upload until the termination grace is spent",
         ctx do
      :ok = Runs.release(ctx.channel.runs, "run-1")

      env =
        ctx.snap_env
        |> put_env("ARB_TERMINATION_GRACE_S", "4")
        |> put_env("ARB_FINAL_MARGIN_S", "1")

      snap = start_snapshotter(env)
      started = System.monotonic_time(:second)
      assert {1, log} = terminate(snap)
      assert log =~ "FAILED"

      assert (System.monotonic_time(:second) - started) in 2..15,
             "the window is grace minus margin"
    end
  end

  # SI10: a Codex run. Its `CODEX_HOME` is the pod's `config-home` memory volume (here a
  # directory standing in for it, `ARB_CONFIG_HOME` in the seed, the config dir in the
  # snapshotter); `/boot` delivers the login and the rest of the home as `secret_files`.
  # The logins are stand-ins: no test reads or writes a real Codex login.
  @codex_login ~s({"auth_mode":"chatgpt","tokens":{"refresh_token":"RT-SI10-DELIVERED","account_id":"acct-1"}})
  @codex_config ~s(model = "gpt-5-codex"\n)
  @codex_rules "prefix_rule()\n"

  describe "a Codex run's memory config home (SI10)" do
    # Linux-only: the pod scripts use GNU coreutils (sha256sum) and only run in the Linux worker image
    @describetag :linux
    @describetag spec: %{
                   "mounts" => [
                     %{"kind" => "worktree", "path" => "/work/tree"},
                     %{
                       "kind" => "config_dir",
                       "path" => "/cfg/codex",
                       "files" => %{},
                       "tmpfs" => true
                     }
                   ],
                   "secret_files" => %{
                     "codex-auth" => %{
                       "content" => Base.encode64(@codex_login),
                       "link" => "auth.json"
                     },
                     "codex-config" => %{
                       "content" => Base.encode64(@codex_config),
                       "link" => "config.toml"
                     },
                     "codex-rules" => %{
                       "content" => Base.encode64(@codex_rules),
                       "link" => "rules/arbiter.rules"
                     }
                   },
                   "command" => ["codex", "exec"]
                 }

    setup ctx do
      home = Path.join(ctx.tmp_dir, "config-home")
      File.mkdir_p!(home)

      env =
        ctx.env
        |> put_env("ARB_CONFIG_HOME", home)
        |> put_env("ARB_CREDENTIAL_LINK", "auth.json")

      snap_env =
        env ++
          [
            {"ARB_WORKTREE", Path.join(ctx.dirs.work, "wt")},
            {"ARB_CONFIG_DIR", home},
            {"ARB_SNAPSHOT_INTERVAL_S", "3600"},
            {"ARB_COMMAND_POLL_S", "1"}
          ]

      %{home: home, env: env, snap_env: snap_env}
    end

    test "seed writes the login and the rest of CODEX_HOME into the memory home, owner-only",
         ctx do
      assert {out, 0} = sh("seed", ctx.env)
      refute out =~ "RT-SI10"

      assert File.read!(Path.join(ctx.home, "auth.json")) == @codex_login
      assert File.read!(Path.join(ctx.home, "config.toml")) == @codex_config
      assert File.read!(Path.join(ctx.home, "rules/arbiter.rules")) == @codex_rules

      # regular files the CLI can rewrite in place, never links to another volume
      for file <- ~w(auth.json config.toml rules/arbiter.rules) do
        assert {:ok, %File.Stat{type: :regular, mode: mode}} =
                 File.lstat(Path.join(ctx.home, file))

        assert Bitwise.band(mode, 0o777) == 0o600, file
      end

      assert {:ok, %File.Stat{mode: rules}} = File.stat(Path.join(ctx.home, "rules"))
      assert Bitwise.band(rules, 0o777) == 0o700

      # `sessions/` is on work (the worker mounts that subpath at CODEX_HOME/sessions)
      assert File.dir?(Path.join(ctx.dirs.work, "claude-config/sessions"))

      # the login is nowhere else: not on work, not left in creds, not on the run volume
      assert File.ls!(Path.join(ctx.dirs.run, "creds")) == []

      for {path, :regular} <- walk(ctx.dirs.work) ++ walk(ctx.dirs.run) do
        refute File.read!(path) =~ "RT-SI10", path
      end

      # what the snapshotter compares the live login with: the digest of the bytes delivered
      assert File.read!(Path.join(ctx.dirs.run, "credential.sha256")) ==
               sha256_hex(@codex_login) <> "\n"
    end

    test "the snapshotter carries each rotation back on its next poll, once", ctx do
      assert {_, 0} = sh("seed", ctx.env)
      snap = start_snapshotter(ctx.snap_env)

      # the login as delivered is not sent back
      refute_receive {:primary, "credentials/codex", _, _}, 2_500

      rotate!(ctx.home, rotated(1))
      expected = rotated(1)
      assert_receive {:primary, "credentials/codex", "run-1", ^expected}, 10_000
      assert_receive {:pod_channel_upload, "run-1", :credential, {:ok, 200}}
      log = await_log(snap.port, "login carried back (status 200)", snap.log)

      # the copy it sent was on the run's memory volume, and is gone
      assert [scratch] = Path.wildcard(Path.join(ctx.dirs.run, "cred-scratch.*"))
      assert File.ls!(scratch) == []

      # answered: not sent again
      refute_receive {:primary, "credentials/codex", _, _}, 2_500

      rotate!(ctx.home, rotated(2))
      expected = rotated(2)
      assert_receive {:primary, "credentials/codex", "run-1", ^expected}, 10_000

      # no checkpoint was due: the login rides the poll, not the snapshot
      refute_received {:primary, "checkout", _, _}

      assert {0, log} = collect_after_term(snap, log)
      refute log =~ "RT-SI10"

      for {path, :regular} <- walk(ctx.dirs.tmp) ++ walk(ctx.dirs.run) do
        refute File.read!(path) =~ "RT-SI10", path
      end
    end

    test "on SIGTERM the login goes before the final snapshot, the rollouts with the transcripts",
         ctx do
      assert {_, 0} = sh("seed", ctx.env)
      rollout = Path.join(ctx.home, "sessions/2026/12/04/rollout-1.jsonl")
      File.mkdir_p!(Path.dirname(rollout))
      File.write!(rollout, ~s({"type":"session_meta"}\n))

      # parked in the command long-poll, so only the final path can send the login
      snap = start_snapshotter(put_env(ctx.snap_env, "ARB_COMMAND_POLL_S", "30"))
      rotate!(ctx.home, rotated(1))

      assert {0, log} = terminate(snap)
      assert log =~ "final snapshot done"
      refute log =~ "RT-SI10"

      assert [
               {"credentials/codex", login},
               {"checkout", _bundle},
               {"transcripts", transcripts}
             ] = primary_uploads()

      assert login == rotated(1)

      assert {:ok, files} = :erl_tar.extract({:binary, transcripts}, [:memory, :compressed])
      names = Enum.map(files, fn {name, _} -> to_string(name) end)
      assert "sessions/2026/12/04/rollout-1.jsonl" in names
      refute Enum.any?(names, &(&1 =~ ~r/auth\.json|config\.toml|rules/))
    end

    test "a link or a FIFO at the login's path is never read, and does not stall the loop",
         ctx do
      assert {_, 0} = sh("seed", ctx.env)
      login = Path.join(ctx.home, "auth.json")
      File.rm!(login)
      File.ln_s!(Path.join(ctx.dirs.run, "tls/control.key"), login)

      snap = start_snapshotter(ctx.snap_env)
      refute_receive {:primary, "credentials/codex", _, _}, 2_500

      File.rm!(login)
      {_, 0} = System.cmd("mkfifo", [login])

      :ok = Runs.push_command(ctx.channel.runs, "run-1", %{"op" => "checkpoint"})
      assert_receive {:primary, "checkout", "run-1", _bundle}, 20_000
      refute_received {:primary, "credentials/codex", _, _}

      assert {0, log} = terminate(snap)
      assert log =~ "not a regular file"
      refute log =~ "PRIVATE KEY"
    end

    # A controller restart: the channel forgets the run (every PUT is refused), then takes it
    # back from its record, which names the run's login provider.
    test "a rotation the controller could not take is retried until it lands", ctx do
      assert {_, 0} = sh("seed", ctx.env)
      {:ok, record} = Runs.channel_record(ctx.channel.runs, "run-1")
      snap = start_snapshotter(ctx.snap_env)

      :ok = Runs.release(ctx.channel.runs, "run-1")
      rotate!(ctx.home, rotated(1))
      log = await_log(snap.port, "PUT /credential failed", snap.log)
      refute_received {:primary, "credentials/codex", _, _}

      assert {:ok, :adopted} = Runs.adopt(ctx.channel.runs, "run-1", record)
      :ok = Runs.bind_pod_ip(ctx.channel.runs, "run-1", {127, 0, 0, 1})

      expected = rotated(1)
      assert_receive {:primary, "credentials/codex", "run-1", ^expected}, 10_000
      assert {0, log} = collect_after_term(snap, log)
      refute log =~ "RT-SI10"
    end
  end

  defp rotated(n),
    do:
      ~s({"auth_mode":"chatgpt","tokens":{"refresh_token":"RT-SI10-ROTATED-#{n}","account_id":"acct-1"}})

  # As the CLI writes it: a new file renamed over the old one, inside the home.
  defp rotate!(home, bytes) do
    tmp = Path.join(home, ".auth.json.tmp")
    File.write!(tmp, bytes)
    File.rename!(tmp, Path.join(home, "auth.json"))
  end

  defp sha256_hex(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  # What the stand-in primary was sent, in the order it was sent.
  defp primary_uploads(acc \\ []) do
    receive do
      {:primary, kind, "run-1", body} when is_binary(kind) ->
        primary_uploads([{kind, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_after_term(%{os_pid: os_pid, port: port}, log) do
    {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)])
    collect(port, log)
  end

  defp put_env(env, key, value), do: List.keystore(env, key, 0, {key, value})

  # -- helpers -------------------------------------------------------------------------

  defp start_snapshotter(env) do
    port =
      Port.open({:spawn_executable, H.shell()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [H.script("snapshotter")],
        env: H.port_env(H.scrub_pod_env() ++ env)
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    log = await_log(port, "checkpoint every", "")
    %{port: port, os_pid: os_pid, log: log}
  end

  defp await_log(port, needle, acc) do
    if String.contains?(acc, needle) do
      acc
    else
      receive do
        {^port, {:data, data}} -> await_log(port, needle, acc <> data)
        {^port, {:exit_status, status}} -> flunk("snapshotter exited #{status}: #{acc}")
      after
        10_000 -> flunk("snapshotter never started: #{acc}")
      end
    end
  end

  # SIGTERM to the exact pid (never a pattern), then the exit status and the log.
  defp terminate(%{port: port, os_pid: os_pid, log: log}) do
    {_, 0} = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)])
    collect(port, log)
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, acc <> data)
      {^port, {:exit_status, status}} -> {status, acc}
    after
      60_000 -> flunk("snapshotter did not exit after SIGTERM: #{acc}")
    end
  end

  # Unpack an uploaded bundle on top of the seeded tree's objects: the snapshot
  # commit's parent, the files in its tree, the heads the bundle carries.
  defp snapshot_of(ctx, bundle) do
    path = Path.join(ctx.tmp_dir, "up-#{System.unique_integer([:positive])}.bundle")
    File.write!(path, bundle)
    copy = Path.join(ctx.tmp_dir, "copy-#{System.unique_integer([:positive])}")
    H.git!(ctx.tmp_dir, ["clone", "-q", "--no-hardlinks", ctx.wt, copy])
    H.git!(copy, ["fetch", "-q", path, "refs/arbiter/snapshot/run-1:refs/s/snap"])

    show =
      for file <- ["notes.txt", "lib/c.ex"], into: %{} do
        {file, H.git!(copy, ["show", "refs/s/snap:" <> file])}
      end

    %{
      parent: String.trim(H.git!(copy, ["rev-parse", "refs/s/snap^"])),
      show: show,
      heads: H.git!(copy, ["bundle", "list-heads", path])
    }
  end
end
