defmodule WardmastCli.Cmd.ReleaseDeployAppUpdateTest do
  # async: false — global env (WARDMAST_DATA_HOME, WARDMAST_UPDATE_FEED) and the
  # shared process-dict seams, like release_deploy_test.exs.
  use WardmastCli.CliCase, async: false

  alias WardmastCli.Cmd.ReleaseDeploy
  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate
  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Hold
  alias WardmastCli.Cmd.ReleaseDeploy.Status

  @green %{"data" => [%{"id" => "ws-1", "name" => "default", "prefix" => "bd"}]}
  @empty %{"data" => []}
  @vtag "v2.1.0"
  @asset "arbiter-v2.1.0-linux.tar.gz"
  @m_old "20260101000000_create_things"
  @m_new "20260202000000_add_flag_to_things"
  @magic "SQLite format 3\0"

  setup do
    home = Path.join(System.tmp_dir!(), "arb-appupd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    System.put_env("WARDMAST_DATA_HOME", home)
    System.delete_env("ARB_DATA_HOME")
    System.delete_env("WARDMAST_UPDATE_FEED")
    System.delete_env("DATABASE_PATH")
    System.delete_env("GITHUB_TOKEN")
    System.delete_env("ARB_WORKER_BEAD_ID")
    System.delete_env("ARB_GITHUB_API")
    System.delete_env("ARB_HOST")
    System.delete_env("WARDMAST_HOST")
    Process.delete(:bd2_deploy_status_path)

    on_exit(fn ->
      System.delete_env("WARDMAST_DATA_HOME")
      System.delete_env("WARDMAST_UPDATE_FEED")
      File.rm_rf(home)
    end)

    Process.put(:bd2_sleep, fn _ms -> :ok end)
    Process.put(:bd2_port_check, fn _port -> true end)
    Process.put(:bd2_host_platform, {:linux, "x86_64"})
    Process.put(:bd2_port_owner, fn _port -> :none end)

    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    Process.put(:arb_update_keys, [{"k1", pub}])

    bundle = make_release(Path.join(home, "app-bundle"), "2.0.0", [@m_old])
    install_record(home, "appimage", bundle)

    {:ok, home: home, priv: priv, bundle: bundle}
  end

  # ---- fixtures ----------------------------------------------------------------

  defp make_release(dir, vsn, migrations) do
    File.mkdir_p!(Path.join(dir, "bin"))
    File.mkdir_p!(Path.join(dir, "releases"))
    File.write!(Path.join(dir, "bin/wardmast"), "#!/bin/sh\necho bundled #{vsn}\n")
    File.write!(Path.join(dir, "releases/start_erl.data"), "14.0 #{vsn}\n")
    mdir = Path.join(dir, "lib/wardmast-#{vsn}/priv/repo/migrations")
    File.mkdir_p!(mdir)
    Enum.each(migrations, &File.write!(Path.join(mdir, &1 <> ".exs"), "defmodule M do end"))
    dir
  end

  # The shell records its own pid; this test process stands in for a live shell.
  defp install_record(home, kind, bundle, shell_pid \\ String.to_integer(System.pid())) do
    File.write!(
      Path.join(home, "desktop-install.json"),
      Jason.encode!(%{kind: kind, release_dir: bundle, shell_pid: shell_pid})
    )
  end

  # A pid no process has (beyond the kernel's pid_max).
  @dead_pid 2_147_483_000

  defp tarball(vsn, migrations) do
    path = Path.join(System.tmp_dir!(), "rel-#{System.unique_integer([:positive])}.tar.gz")
    {:ok, tar} = :erl_tar.open(String.to_charlist(path), [:write, :compressed])
    :ok = :erl_tar.add(tar, "#!/bin/sh\necho #{vsn}\n", ~c"bin/wardmast", [])
    :ok = :erl_tar.add(tar, "14.0 #{vsn}\n", ~c"releases/start_erl.data", [])

    Enum.each(migrations, fn m ->
      :ok =
        :erl_tar.add(
          tar,
          "defmodule M do end",
          String.to_charlist("lib/wardmast-#{vsn}/priv/repo/migrations/#{m}.exs"),
          []
        )
    end)

    :ok = :erl_tar.close(tar)
    bytes = File.read!(path)
    File.rm(path)
    bytes
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp sign(priv, tag, art) do
    :eddsa
    |> :crypto.sign(:none, AppUpdate.Manifest.statement(tag, art), [priv, :ed25519])
    |> Base.encode64()
  end

  defp manifest(priv, bytes, overrides \\ %{}, tag \\ @vtag) do
    art =
      Map.merge(
        %{
          "platform" => "linux-x86_64",
          "asset" => "arbiter-#{tag}-linux.tar.gz",
          "sha256" => sha(bytes),
          "size" => byte_size(bytes),
          "key_id" => "k1"
        },
        overrides
      )

    art = Map.put_new_lazy(art, "signature", fn -> sign(priv, tag, art) end)
    %{"schema" => 1, "tag" => tag, "artifacts" => [art]}
  end

  defp stub_feed(manifest, served_bytes, opts \\ []) do
    repo = Keyword.get(opts, :repo, "Wardmast/wardmast")
    tag = manifest["tag"]
    asset = "arbiter-#{tag}-linux.tar.gz"
    workers = Keyword.get(opts, :workers, %{"data" => []})

    release = %{
      "tag_name" => tag,
      "draft" => false,
      "prerelease" => Keyword.get(opts, :prerelease, false),
      "assets" => [
        %{
          "name" => "arbiter-#{tag}-update.json",
          "browser_download_url" => "https://dl.test/#{tag}/update.json"
        },
        %{"name" => asset, "browser_download_url" => "https://dl.test/#{tag}/#{asset}"}
      ]
    }

    stub_routes([
      {{"get", "/repos/#{repo}/releases/latest"}, {release, 200}},
      {{"get", "/repos/#{repo}/releases/tags/#{tag}"}, {release, 200}},
      {{"get", "/#{tag}/update.json"}, fn c -> raw(c, Jason.encode!(manifest)) end},
      {{"get", "/#{tag}/#{asset}"}, fn c -> raw(c, served_bytes) end},
      {{"get", "/api/workspaces"}, {Keyword.get(opts, :workspaces, @green), 200}},
      {{"get", "/api/repos"},
       {%{"data" => [%{"name" => "tonic", "source" => "acme", "path" => "/srv/tonic"}]}, 200}},
      {{"get", "/api/workers"}, {workers, 200}}
    ])
  end

  defp raw(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/octet-stream")
    |> Plug.Conn.send_resp(200, body)
  end

  defp stub_cmds(opts \\ []) do
    test_pid = self()
    on_restart = Keyword.get(opts, :on_restart, fn -> :ok end)
    unit? = Keyword.get(opts, :unit, false)

    Process.put(:bd2_cmd_runner, fn cmd, args, _opts ->
      send(test_pid, {:cmd, cmd, args})

      case {cmd, args} do
        {"systemctl", ["--user", "cat", "wardmast.service"]} ->
          if unit?, do: {"", 0}, else: {"Unit wardmast.service could not be found.", 1}

        {"systemctl", ["--user", "show", "wardmast.service" | _]} ->
          {"", 0}

        {"lsof", _} ->
          {"4242\n", 0}

        _ ->
          on_restart.()
          {"", 0}
      end
    end)
  end

  defp stub_backup(home) do
    base = Process.get(:bd2_cmd_runner)

    Process.put(:bd2_cmd_runner, fn cmd, args, run_opts ->
      case args do
        ["eval", "Wardmast.Release.Backup.eval_from_env()"] ->
          env = Map.new(run_opts[:env])
          File.mkdir_p!(Path.dirname(env["ARB_BACKUP_DEST"]))
          File.cp!(env["ARB_BACKUP_SRC"], env["ARB_BACKUP_DEST"])
          {Jason.encode!(%{ok: true}), 0}

        _ ->
          _ = home
          base.(cmd, args, run_opts)
      end
    end)
  end

  defp drain(acc \\ []) do
    receive do
      {:cmd, c, a} -> drain([{c, a} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp current(home), do: File.read_link(Path.join(home, "current"))

  defp nothing_changed?(home) do
    refute File.exists?(Path.join(home, "current"))
    refute File.exists?(Path.join(home, "releases"))
    refute Enum.any?(drain(), fn {c, a} -> c == "kill" or "restart" in a end)
  end

  defp run_update(args \\ []) do
    capture(fn -> ReleaseDeploy.run(["--app-update" | args]) end)
  end

  # ---- the flow ----------------------------------------------------------------

  describe "an update from the default feed (public GitHub Releases)" do
    test "verifies, installs beside the bundle, swaps, restarts and reports green",
         %{home: home, priv: priv, bundle: bundle} do
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes)
      stub_cmds()

      {out, _err, code} = run_update()

      assert code == 0
      assert out =~ "Update feed: GitHub Releases of Wardmast/wardmast"
      assert out =~ "Deployed release #{@vtag}"

      assert {:ok, link} = current(home)
      assert Path.basename(link) == @vtag
      assert File.exists?(Path.join(home, "releases/#{@vtag}/bin/wardmast"))

      # The app's own bundle is untouched, it is what a rollback would return to.
      assert File.read!(Path.join(bundle, "bin/wardmast")) =~ "bundled 2.0.0"
    end

    test "the desktop shell relaunches the release: the updater stops it and never starts a second",
         %{priv: priv} do
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes)
      stub_cmds()

      {_out, _err, 0} = run_update()

      cmds = drain()
      assert Enum.any?(cmds, fn {c, _} -> c == "kill" end)
      refute Enum.any?(cmds, fn {c, a} -> c == "sh" and inspect(a) =~ "phx.server" end)
    end

    test "WARDMAST_UPDATE_FEED switches to another GitHub repo", %{priv: priv} do
      System.put_env("WARDMAST_UPDATE_FEED", "github:acme/arbiter")
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes, repo: "acme/arbiter")
      stub_cmds()

      {out, _err, code} = run_update()
      assert code == 0
      assert out =~ "Update feed: GitHub Releases of acme/arbiter"
    end

    test "a feed URL (our own site) replaces GitHub by configuration", %{priv: priv} do
      System.put_env("WARDMAST_UPDATE_FEED", "https://updates.example.test/wardmast/latest.json")
      bytes = tarball("2.1.0", [@m_old])

      m =
        manifest(priv, bytes, %{})
        |> update_in(["artifacts", Access.at(0)], fn art ->
          # `url` is not part of the signed statement; the checksum is.
          Map.put(art, "url", "dl/#{@asset}")
        end)

      stub_routes([
        {{"get", "/wardmast/latest.json"}, fn c -> raw(c, Jason.encode!(m)) end},
        {{"get", "/wardmast/dl/#{@asset}"}, fn c -> raw(c, bytes) end},
        {{"get", "/api/workspaces"}, {@green, 200}},
        {{"get", "/api/repos"}, {%{"data" => []}, 200}},
        {{"get", "/api/workers"}, {%{"data" => []}, 200}}
      ])

      stub_cmds()

      {out, _err, code} = run_update()
      assert code == 0
      assert out =~ "Update feed: https://updates.example.test/wardmast/latest.json"
    end

    test "a non-https, non-loopback feed address is refused" do
      System.put_env("WARDMAST_UPDATE_FEED", "http://evil.example/feed.json")
      stub_cmds()
      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "WARDMAST_UPDATE_FEED"
    end

    test "a prerelease on the feed is ignored", %{home: home, priv: priv} do
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes, prerelease: true)
      stub_cmds()

      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "pre-release"
      nothing_changed?(home)
    end
  end

  describe "what is refused, and that nothing is changed" do
    test "a bad signature", %{home: home, priv: priv} do
      bytes = tarball("2.1.0", [@m_old])
      other = :crypto.generate_key(:eddsa, :ed25519) |> elem(1)

      forged =
        sign(other, @vtag, %{
          "platform" => "linux-x86_64",
          "asset" => @asset,
          "sha256" => sha(bytes),
          "size" => byte_size(bytes)
        })

      stub_feed(manifest(priv, bytes, %{"signature" => forged}), bytes)
      stub_cmds()

      {_out, err, code} = run_update()

      assert code == 1
      assert err =~ "signature check failed"
      assert err =~ "refusing to install"
      nothing_changed?(home)
      assert %{"state" => "failed", "message" => msg} = Status.read()
      assert msg =~ "signature"
    end

    test "a bad checksum (the download differs from what was signed)", %{home: home, priv: priv} do
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes <> "tampered")
      stub_cmds()

      {_out, err, code} = run_update()

      assert code == 1
      assert err =~ "checksum mismatch"
      nothing_changed?(home)
    end

    test "the wrong platform", %{home: home, priv: priv} do
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes, %{"platform" => "darwin-arm64"}), bytes)
      stub_cmds()

      {_out, err, code} = run_update()

      assert code == 1
      assert err =~ "no update for this machine (linux-x86_64)"
      assert err =~ "darwin-arm64"
      nothing_changed?(home)
    end

    test "an older version than the installed one", %{home: home, priv: priv} do
      bytes = tarball("1.9.0", [@m_old])
      stub_feed(manifest(priv, bytes, %{}, "v1.9.0"), bytes)
      stub_cmds()

      {_out, err, code} = run_update()

      assert code == 1
      assert err =~ "older than the installed 2.0.0"
      nothing_changed?(home)
    end

    test "the version that is already installed", %{home: home, priv: priv} do
      bytes = tarball("2.0.0", [@m_old])
      stub_feed(manifest(priv, bytes, %{}, "v2.0.0"), bytes)
      stub_cmds()

      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "already installed"
      nothing_changed?(home)
    end

    test "a build with no pinned key refuses everything", %{home: home, priv: priv} do
      Process.put(:arb_update_keys, [])
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes)
      stub_cmds()

      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "pins no update-signing key"
      nothing_changed?(home)
    end
  end

  describe "installs managed another way are never overwritten" do
    test "a .deb says how to update", %{home: home, bundle: bundle} do
      install_record(home, "deb", bundle)
      stub_cmds()

      {_out, err, code} = run_update(["--version", @vtag])

      assert code == 1
      assert err =~ "sudo apt install ./Arbiter-#{@vtag}-linux-x86_64.deb"
      nothing_changed?(home)
    end

    test "a systemd-managed server install says to use `arb server deploy`", %{home: home} do
      stub_cmds(unit: true)
      {_out, err, code} = run_update()

      assert code == 1
      assert err =~ "wardmast.service"
      assert err =~ "arb server deploy"
      nothing_changed?(home)
    end

    test "no desktop record at all", %{home: home} do
      File.rm!(Path.join(home, "desktop-install.json"))
      stub_cmds()
      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "not started by the Arbiter desktop app"
      nothing_changed?(home)
    end
  end

  describe "live workers" do
    test "are refused without consent (the dashboard's drain prompt asks first)",
         %{home: home, priv: priv} do
      bytes = tarball("2.1.0", [@m_old])

      stub_feed(manifest(priv, bytes), bytes,
        workers: %{
          "data" => [%{"task_id" => "bd-x", "kind" => "implement", "state" => "working"}]
        }
      )

      stub_cmds()
      {_out, err, code} = run_update()
      assert code == 1
      assert err =~ "worker"
      nothing_changed?(home)
    end

    test "--allow-active-workers is the consent the prompt passes on", %{priv: priv} do
      bytes = tarball("2.1.0", [@m_old])

      stub_feed(manifest(priv, bytes), bytes,
        workers: %{
          "data" => [%{"task_id" => "bd-x", "kind" => "implement", "state" => "working"}]
        }
      )

      stub_cmds()
      {_out, _err, code} = run_update(["--allow-active-workers"])
      assert code == 0
    end
  end

  describe "the SelfDeploy backup and rollback (reused, not copied)" do
    defp write_db(home, content),
      do: File.write!(Path.join(home, "arbiter.sqlite3"), @magic <> content)

    defp read_db(home), do: File.read!(Path.join(home, "arbiter.sqlite3"))

    test "an integrity-checked DB backup is taken first, before the swap", %{
      home: home,
      priv: priv
    } do
      write_db(home, "live")
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes)
      stub_cmds()
      stub_backup(home)

      {out, _err, code} = run_update(["--json"])
      assert code == 0
      assert {:ok, payload} = Jason.decode(String.trim(out))
      assert File.read!(payload["backup"]["path"]) == @magic <> "live"
      assert Path.dirname(payload["backup"]["path"]) == Path.join(home, "snapshots")
    end

    test "a new version that never becomes ready is rolled back, database included",
         %{home: home, priv: priv, bundle: bundle} do
      write_db(home, "v2.0.0-data")
      bytes = tarball("2.1.0", [@m_old, @m_new])
      stub_feed(manifest(priv, bytes), bytes, workspaces: @empty)

      stub_cmds(
        on_restart: fn ->
          n = (Process.get(:restarts) || 0) + 1
          Process.put(:restarts, n)
          # What a real shell would see: it only launches the prior release once
          # the hold is gone, so the server stays down while it exists.
          held? = File.exists?(Hold.path())
          Process.put(:holds, (Process.get(:holds) || []) ++ [held?])

          cond do
            # the new release boots and migrates, then never goes green
            n == 1 -> write_db(home, "migrated-by-2.1.0")
            # the prior release comes back only when nothing holds the shell off
            not held? -> stub_feed_green()
            true -> :ok
          end
        end
      )

      stub_backup(home)

      {out, _err, code} = run_update(["--timeout", "1"])

      assert code == 1
      assert out =~ "did not come back green"
      assert out =~ "Rolled back to"
      assert out =~ "Restored the database"

      # The database is the pre-update one, `current` is the bundled release again,
      # and the migrated database was kept aside, not deleted.
      assert read_db(home) == @magic <> "v2.0.0-data"
      assert {:ok, link} = current(home)
      assert link == bundle
      assert [failed] = Path.wildcard(Path.join(home, "snapshots/wardmast-failed-#{@vtag}-*"))
      assert File.read!(failed) == @magic <> "migrated-by-2.1.0"

      # The shell is held off while the database is replaced (the server stop is
      # inside the hold) and let go BEFORE the prior release is restarted and
      # waited on: the last restart command ran with no hold in place, so the
      # shell could launch the prior release and the health wait saw it green.
      holds = Process.get(:holds)
      assert true in holds
      refute List.last(holds)
      refute File.exists?(Hold.path())
      assert out =~ "Rolled back to"
      assert %{"state" => "rolled_back", "restored_database" => true} = Status.read()

      # …and a shell that had given up on the crashing release is told to retry.
      assert %{"at" => at} = Jason.decode!(File.read!(Hold.retry_path()))
      assert_in_delta at, System.os_time(:second), 60
    end

    test "a rollback tells a shell that gave up on a crashing release to launch again",
         %{home: home, priv: priv, bundle: bundle} do
      write_db(home, "v2.0.0-data")
      bytes = tarball("2.1.0", [@m_old])
      # The new release never answers at all (it crashes at boot).
      stub_feed(manifest(priv, bytes), bytes, workspaces: @empty)
      stub_cmds()
      stub_backup(home)

      refute File.exists?(Hold.retry_path())
      {out, _err, code} = run_update(["--timeout", "1"])

      assert code == 1
      assert out =~ "Rolled back to"
      assert {:ok, ^bundle} = current(home)
      assert %{"at" => _} = Jason.decode!(File.read!(Hold.retry_path()))
    end

    test "with no shell running (a stale record) no hold or retry marker is written",
         %{home: home, priv: priv, bundle: bundle} do
      install_record(home, "appimage", bundle, @dead_pid)
      write_db(home, "v2.0.0-data")
      bytes = tarball("2.1.0", [@m_old, @m_new])
      stub_feed(manifest(priv, bytes), bytes, workspaces: @empty)

      stub_cmds(
        on_restart: fn ->
          Process.put(:holds, (Process.get(:holds) || []) ++ [File.exists?(Hold.path())])
        end
      )

      stub_backup(home)

      {out, _err, code} = run_update(["--timeout", "1"])

      assert code == 1
      assert out =~ "Rolled back to"
      refute Enum.any?(Process.get(:holds), & &1)
      refute File.exists?(Hold.path())
      refute File.exists?(Hold.retry_path())
    end

    test "a new release without migrations is rolled back without touching the database",
         %{home: home, priv: priv, bundle: bundle} do
      write_db(home, "v2.0.0-data")
      bytes = tarball("2.1.0", [@m_old])
      stub_feed(manifest(priv, bytes), bytes, workspaces: @empty)
      stub_cmds()
      stub_backup(home)

      {out, _err, code} = run_update(["--timeout", "1"])

      assert code == 1
      assert out =~ "Rolled back to"
      refute out =~ "Restored the database"
      assert read_db(home) == @magic <> "v2.0.0-data"
      assert {:ok, ^bundle} = current(home)
    end
  end

  # After the "new" release fails, the prior one answers green.
  defp stub_feed_green do
    stub_routes([
      {{"get", "/api/workspaces"}, {@green, 200}},
      {{"get", "/api/repos"}, {%{"data" => []}, 200}},
      {{"get", "/api/workers"}, {%{"data" => []}, 200}}
    ])
  end
end
