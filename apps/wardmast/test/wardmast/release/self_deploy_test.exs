defmodule Wardmast.Release.SelfDeployTest do
  # async: false — GITHUB_TOKEN and the :data_dir / :self_deploy app env are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Wardmast.Release.{DeployStatus, SelfDeploy}

  setup do
    home = Path.join(System.tmp_dir!(), "arb-sd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    arb = Path.join(home, "arb")
    File.write!(arb, "#!/bin/sh\n")
    File.chmod!(arb, 0o755)

    previous_dir = Application.fetch_env(:wardmast, :data_dir)
    previous_cfg = Application.fetch_env(:wardmast, :self_deploy)
    Application.put_env(:wardmast, :data_dir, home)

    on_exit(fn ->
      restore(:data_dir, previous_dir)
      restore(:self_deploy, previous_cfg)
      System.delete_env("GITHUB_TOKEN")
      File.rm_rf(home)
    end)

    {:ok, home: home, arb: arb}
  end

  defp restore(key, {:ok, v}), do: Application.put_env(:wardmast, key, v)
  defp restore(key, :error), do: Application.delete_env(:wardmast, key)

  # A systemctl/systemd-run stand-in that records what it was asked and answers
  # from `responses` (by first matching `{cmd, first_arg_after_--user}`).
  defp stub_cmds(arb, opts \\ []) do
    test_pid = self()
    active = Keyword.get(opts, :active_units, "")

    run =
      Keyword.get(opts, :systemd_run, {"Running as unit: wardmast-deploy-v1.2.3.service\n", 0})

    list = Keyword.get(opts, :list, {active, 0})

    fun = fn cmd, args, run_opts ->
      send(test_pid, {:cmd, cmd, args, run_opts})

      case {cmd, args} do
        {"systemctl", ["--user", "list-units" | _]} -> list
        {"systemd-run", _} -> run
      end
    end

    Application.put_env(:wardmast, :self_deploy, cmd: fun, arb_path: arb, os: {:unix, :linux})
  end

  describe "start/1" do
    test "launches the deploy in its own transient systemd user unit", %{home: home, arb: arb} do
      stub_cmds(arb)

      assert {:ok, %{unit: "wardmast-deploy-v1.2.3", tag: "v1.2.3"}} = SelfDeploy.start("v1.2.3")

      assert_received {:cmd, "systemd-run", args, _opts}

      assert "--user" in args
      assert "--unit=wardmast-deploy-v1.2.3" in args
      # Detached from the server's own cgroup, so the restart it causes can't kill it.
      assert "--collect" in args
      # The service's environment (GITHUB_TOKEN, DATABASE_PATH, PATH) comes from
      # the file, never from argv.
      assert ("--property=EnvironmentFile=-" <> Path.join(home, "wardmast.env")) in args

      assert Enum.take(args, -5) == ["server", "deploy", "--version", "v1.2.3", "--json"]
      assert Enum.at(args, -6) == arb
    end

    test "live_worker_count/0 counts from the supervisor without probing workers" do
      Application.put_env(:wardmast, :self_deploy, [])
      assert SelfDeploy.live_worker_count() == 0
    end

    test "allow_active_workers adds only the live-worker override flag", %{arb: arb} do
      stub_cmds(arb)

      assert {:ok, _} = SelfDeploy.start("v1.2.3", allow_active_workers: true)

      assert_received {:cmd, "systemd-run", args, _opts}

      assert Enum.take(args, -6) ==
               ["server", "deploy", "--version", "v1.2.3", "--allow-active-workers", "--json"]

      refute "--force" in args
    end

    test "passes WARDMAST_DATA_HOME to the unit so a non-default home is honoured", %{
      home: home,
      arb: arb
    } do
      stub_cmds(arb)
      assert {:ok, _} = SelfDeploy.start("v1.2.3")
      assert_received {:cmd, "systemd-run", args, _}
      assert "--setenv=WARDMAST_DATA_HOME=#{home}" in args
      # The not-yet-renamed `arb` CLI reads the pre-rename name.
      assert "--setenv=ARB_DATA_HOME=#{home}" in args
    end

    test "never puts a secret in argv or the logs", %{arb: arb} do
      System.put_env("GITHUB_TOKEN", "ghp_supersecrettokenvalue123")
      stub_cmds(arb)

      log =
        capture_log([level: :debug], fn ->
          assert {:ok, _} = SelfDeploy.start("v1.2.3")
        end)

      assert_received {:cmd, "systemd-run", args, run_opts}
      refute Enum.any?(args, &String.contains?(&1, "ghp_supersecrettokenvalue123"))
      refute inspect(run_opts) =~ "ghp_supersecrettokenvalue123"
      refute log =~ "ghp_supersecrettokenvalue123"
    end

    test "never logs a failing launch's output verbatim if it holds the token", %{arb: arb} do
      System.put_env("GITHUB_TOKEN", "ghp_supersecrettokenvalue123")
      stub_cmds(arb, systemd_run: {"boom ghp_supersecrettokenvalue123", 1})

      log =
        capture_log(fn ->
          assert {:error, {:launch_failed, message}} = SelfDeploy.start("v1.2.3")
          refute message =~ "ghp_supersecrettokenvalue123"
        end)

      refute log =~ "ghp_supersecrettokenvalue123"
    end

    test "only a plain vX.Y.Z release tag is deployable — never a ref, branch or option",
         %{arb: arb} do
      stub_cmds(arb)

      for bad <- [
            "main",
            "v1",
            "v1.2",
            "1.2.3",
            "v1.2.3-rc1",
            "v1.2.3 --force",
            "../x",
            "-h",
            "",
            nil
          ] do
        assert {:error, :invalid_tag} = SelfDeploy.start(bad)
      end

      refute_received {:cmd, "systemd-run", _, _}
    end

    test "refuses a second deploy while a deploy unit is active", %{arb: arb} do
      stub_cmds(arb, active_units: "wardmast-deploy-v1.2.2.service loaded active running x\n")

      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")
      refute_received {:cmd, "systemd-run", _, _}
    end

    @tag :linux
    test "refuses while the deploy's own status says it is running", %{home: home, arb: arb} do
      stub_cmds(arb)
      now = DateTime.utc_now() |> DateTime.to_iso8601()

      File.write!(
        Path.join(home, "deploy-status.json"),
        Jason.encode!(%{
          "state" => "running",
          "tag" => "v1.2.2",
          "pid" => System.pid(),
          "updated_at" => now
        })
      )

      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")
    end

    test "a 'running' record whose process died does not wedge future deploys",
         %{home: home, arb: arb} do
      stub_cmds(arb)

      File.write!(
        Path.join(home, "deploy-status.json"),
        Jason.encode!(%{"state" => "running", "tag" => "v1.2.2", "pid" => "999999999"})
      )

      assert {:ok, _} = SelfDeploy.start("v1.2.3")
    end

    test "systemd-run losing the unit-name race reads as already running", %{arb: arb} do
      stub_cmds(arb,
        systemd_run:
          {"Failed to start transient service unit: Unit wardmast-deploy-v1.2.3.service was already loaded or has a fragment file.\n",
           1}
      )

      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")
    end

    test "an unreachable systemd is a clear error, not a launch", %{arb: arb} do
      stub_cmds(arb, list: {"Failed to connect to bus: No medium found\n", 1})

      assert {:error, :systemd_unavailable} = SelfDeploy.start("v1.2.3")
      refute_received {:cmd, "systemd-run", _, _}
    end

    test "a missing arb CLI is reported with its path", %{home: home} do
      missing = Path.join(home, "no-such-arb")
      stub_cmds(missing)

      assert {:error, {:cli_missing, ^missing}} = SelfDeploy.start("v1.2.3")
      refute_received {:cmd, "systemd-run", _, _}
    end
  end

  # The darwin path: a detached launchd job instead of `systemd-run --user`.
  defp stub_darwin(arb, opts \\ []) do
    test_pid = self()
    list = Keyword.get(opts, :list, {"PID\tStatus\tLabel\n-\t0\tcom.apple.Finder\n", 0})
    bootstrap = Keyword.get(opts, :bootstrap, {"", 0})
    job = Keyword.get(opts, :job, {"Could not find service in domain\n", 113})

    fun = fn cmd, args, run_opts ->
      send(test_pid, {:cmd, cmd, args, run_opts})

      case {cmd, args} do
        {"id", ["-u"]} -> {"501\n", 0}
        {"launchctl", ["list"]} -> list
        {"launchctl", ["list", _label]} -> job
        {"launchctl", ["bootout" | _]} -> {"No such process\n", 3}
        {"launchctl", ["bootstrap" | _]} -> bootstrap
      end
    end

    Application.put_env(:wardmast, :self_deploy, cmd: fun, arb_path: arb, os: {:unix, :darwin})
  end

  describe "start/1 on darwin" do
    test "launches a detached launchd job and never calls systemd", %{home: home, arb: arb} do
      stub_darwin(arb)

      assert {:ok, %{unit: "wardmast-deploy-v1.2.3", tag: "v1.2.3"}} = SelfDeploy.start("v1.2.3")

      refute_received {:cmd, "systemd-run", _, _}
      refute_received {:cmd, "systemctl", _, _}

      plist = Path.join(home, "wardmast-deploy-v1.2.3.plist")
      assert_received {:cmd, "launchctl", ["bootstrap", "gui/501", ^plist], _}

      body = File.read!(plist)
      assert body =~ "<string>wardmast-deploy-v1.2.3</string>"
      assert body =~ "<string>#{arb}</string>"
      assert body =~ "<string>v1.2.3</string>"
      assert body =~ "<string>--json</string>"
      assert body =~ "<key>WARDMAST_DATA_HOME</key>"
      assert body =~ "<key>ARB_DATA_HOME</key>"
      # Runs once; launchd must never respawn a finished deploy.
      refute body =~ "<key>KeepAlive</key>"
    end

    test "the service env file is sourced by the job, never inlined in the plist",
         %{home: home, arb: arb} do
      System.put_env("GITHUB_TOKEN", "ghp_supersecrettokenvalue123")
      stub_darwin(arb)
      assert {:ok, _} = SelfDeploy.start("v1.2.3")

      body = File.read!(Path.join(home, "wardmast-deploy-v1.2.3.plist"))
      assert body =~ Path.join(home, "wardmast.env")
      refute body =~ "ghp_supersecrettokenvalue123"
    end

    test "refuses while a deploy job has a live process", %{arb: arb} do
      stub_darwin(arb, list: {"PID\tStatus\tLabel\n4242\t0\twardmast-deploy-v1.2.2\n", 0})

      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")
      refute_received {:cmd, "launchctl", ["bootstrap" | _], _}
    end

    test "a duplicate request for a label whose job is live is refused without bootout",
         %{home: home, arb: arb} do
      live = {~s({\n\t"Label" = "wardmast-deploy-v1.2.3";\n\t"PID" = 4242;\n};\n), 0}
      stub_darwin(arb, job: live)

      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")

      assert_received {:cmd, "launchctl", ["list", "wardmast-deploy-v1.2.3"], _}
      refute_received {:cmd, "launchctl", ["bootout" | _], _}
      refute_received {:cmd, "launchctl", ["bootstrap" | _], _}
      refute File.exists?(Path.join(home, "wardmast-deploy-v1.2.3.plist"))
    end

    test "a lingering finished job (no PID) is booted out before bootstrap", %{arb: arb} do
      stub_darwin(arb,
        job: {~s({\n\t"Label" = "wardmast-deploy-v1.2.3";\n\t"LastExitStatus" = 0;\n};\n), 0}
      )

      assert {:ok, _} = SelfDeploy.start("v1.2.3")

      assert_received {:cmd, "launchctl", ["bootout", "gui/501/wardmast-deploy-v1.2.3"], _}
      assert_received {:cmd, "launchctl", ["bootstrap", "gui/501", _], _}
    end

    test "losing the bootstrap race reads as already running", %{arb: arb} do
      stub_darwin(arb, bootstrap: {"Bootstrap failed: service already loaded", 5})
      assert {:error, :already_running} = SelfDeploy.start("v1.2.3")
    end

    test "a finished job still listed (no PID) does not block the next deploy", %{arb: arb} do
      stub_darwin(arb, list: {"PID\tStatus\tLabel\n-\t0\twardmast-deploy-v1.2.2\n", 0})
      assert {:ok, _} = SelfDeploy.start("v1.2.3")
    end

    test "a failing bootstrap is a launch failure with the token scrubbed", %{arb: arb} do
      System.put_env("GITHUB_TOKEN", "ghp_supersecrettokenvalue123")
      stub_darwin(arb, bootstrap: {"Bootstrap failed ghp_supersecrettokenvalue123", 5})

      capture_log(fn ->
        assert {:error, {:launch_failed, message}} = SelfDeploy.start("v1.2.3")
        assert message =~ "Bootstrap failed"
        refute message =~ "ghp_supersecrettokenvalue123"
      end)
    end

    test "an unreachable launchd is a clear error, not a launch", %{arb: arb} do
      stub_darwin(arb, list: {"launchctl: boom\n", 1})
      assert {:error, :systemd_unavailable} = SelfDeploy.start("v1.2.3")
      refute_received {:cmd, "launchctl", ["bootstrap" | _], _}
    end

    test "an invalid tag never reaches launchctl", %{arb: arb} do
      stub_darwin(arb)
      assert {:error, :invalid_tag} = SelfDeploy.start("v1.2.3 --force")
      refute_received {:cmd, "launchctl", _, _}
    end
  end

  describe "start/2 for the desktop app (in-app updater)" do
    setup %{home: home} do
      bundle = Path.join(home, "bundle")
      File.mkdir_p!(Path.join(bundle, "bin"))
      ward = Path.join(bundle, "bin/ward")
      File.write!(ward, "#!/bin/sh\n")
      File.chmod!(ward, 0o755)
      {:ok, bundle: bundle, ward: ward}
    end

    defp desktop_record(home, kind, bundle) do
      File.write!(
        Path.join(home, "desktop-install.json"),
        Jason.encode!(%{
          kind: kind,
          release_dir: bundle,
          shell_pid: String.to_integer(System.pid())
        })
      )
    end

    defp stub_desktop_cmds do
      test_pid = self()

      fun = fn cmd, args, run_opts ->
        send(test_pid, {:cmd, cmd, args, run_opts})

        case {cmd, args} do
          {"systemctl", ["--user", "list-units" | _]} -> {"", 0}
          {"systemd-run", _} -> {"Running as unit: wardmast-deploy-v1.2.3.service\n", 0}
        end
      end

      Application.put_env(:wardmast, :self_deploy, cmd: fun, os: {:unix, :linux})
    end

    test "an AppImage runs the bundled ward with --app-update", %{
      home: home,
      bundle: bundle,
      ward: ward
    } do
      desktop_record(home, "appimage", bundle)
      stub_desktop_cmds()

      assert {:ok, %{tag: "v1.2.3"}} = SelfDeploy.start("v1.2.3")

      assert_received {:cmd, "systemd-run", args, _}
      assert Enum.at(args, -7) == ward

      assert Enum.take(args, -6) ==
               ["server", "deploy", "--app-update", "--version", "v1.2.3", "--json"]
    end

    test "the secret *references* reach the unit (never values), so the backup eval can boot",
         %{home: home, bundle: bundle} do
      desktop_record(home, "macos-app", bundle)
      stub_desktop_cmds()
      System.put_env("SECRET_KEY_BASE_REF", "keychain:dev.arbiter.wardmast#secret-key-base")
      System.put_env("WARDMAST_CLOAK_KEY_REF", "keychain:dev.arbiter.wardmast#cloak-key")
      System.put_env("SECRET_KEY_BASE", "rawsecretvalue-should-never-travel")

      on_exit(fn ->
        Enum.each(
          ["SECRET_KEY_BASE_REF", "WARDMAST_CLOAK_KEY_REF", "SECRET_KEY_BASE"],
          &System.delete_env/1
        )
      end)

      assert {:ok, _} = SelfDeploy.start("v1.2.3")
      assert_received {:cmd, "systemd-run", args, _}

      assert "--setenv=SECRET_KEY_BASE_REF=keychain:dev.arbiter.wardmast#secret-key-base" in args
      assert "--setenv=WARDMAST_CLOAK_KEY_REF=keychain:dev.arbiter.wardmast#cloak-key" in args
      refute Enum.any?(args, &String.contains?(&1, "rawsecretvalue"))
    end

    test "a .deb is never updated in place; the answer says how to update", %{
      home: home,
      bundle: bundle
    } do
      desktop_record(home, "deb", bundle)
      stub_desktop_cmds()

      assert {:error, {:managed_elsewhere, message}} = SelfDeploy.start("v1.2.3")
      assert message =~ "sudo apt install ./Arbiter-v1.2.3-linux-x86_64.deb"
      refute_received {:cmd, "systemd-run", _, _}
    end

    test "a stale desktop record (its shell is gone) keeps the server-install behaviour",
         %{home: home, bundle: bundle, arb: arb} do
      for kind <- ["appimage", "deb"] do
        File.write!(
          Path.join(home, "desktop-install.json"),
          Jason.encode!(%{kind: kind, release_dir: bundle, shell_pid: 4_194_999})
        )

        stub_cmds(arb)
        assert {:ok, _} = SelfDeploy.start("v1.2.3")
        assert_received {:cmd, "systemd-run", args, _}
        refute "--app-update" in args
        # the default `arb`, not the bundled `ward`
        assert Path.join(bundle, "bin/ward") not in args
        assert arb in args
      end
    end

    test "a live shell on a server wardmast.service manages keeps the server-install behaviour",
         %{home: home, bundle: bundle, arb: arb} do
      unit = Path.join(home, "wardmast.service")
      File.write!(unit, "[Service]\n")
      previous = Application.fetch_env(:wardmast, Wardmast.Release.InstallKind)

      on_exit(fn ->
        case previous do
          {:ok, v} -> Application.put_env(:wardmast, Wardmast.Release.InstallKind, v)
          :error -> Application.delete_env(:wardmast, Wardmast.Release.InstallKind)
        end
      end)

      Application.put_env(:wardmast, Wardmast.Release.InstallKind, service_files: [unit])

      for kind <- ["appimage", "deb"] do
        desktop_record(home, kind, bundle)
        stub_cmds(arb)
        assert {:ok, _} = SelfDeploy.start("v1.2.3")
        assert_received {:cmd, "systemd-run", args, _}
        refute "--app-update" in args
        assert arb in args
      end
    end

    test "no desktop record keeps the server-install behaviour", %{arb: arb} do
      stub_cmds(arb)
      assert {:ok, _} = SelfDeploy.start("v1.2.3")
      assert_received {:cmd, "systemd-run", args, _}
      refute "--app-update" in args
    end
  end

  describe "resolve_tag/2" do
    test "defaults to the latest release when an update is available" do
      assert SelfDeploy.resolve_tag(nil, %{update_available?: true, latest: "v1.2.3"}) ==
               {:ok, "v1.2.3"}

      assert SelfDeploy.resolve_tag("", %{update_available?: true, latest: "v1.2.3"}) ==
               {:ok, "v1.2.3"}
    end

    test "has nothing to deploy when up to date and no version was asked for" do
      assert SelfDeploy.resolve_tag(nil, %{update_available?: false, latest: "v1.2.3"}) ==
               {:error, :no_update}
    end

    test "an explicit version is used as given, if it is a release tag" do
      assert SelfDeploy.resolve_tag("v1.0.0", %{update_available?: false, latest: "v1.2.3"}) ==
               {:ok, "v1.0.0"}

      assert SelfDeploy.resolve_tag("main", %{update_available?: true, latest: "v1.2.3"}) ==
               {:error, :invalid_tag}
    end
  end

  describe "DeployStatus" do
    test "read/0 is nil with no record, and the record once the CLI wrote one", %{home: home} do
      assert DeployStatus.read() == nil

      File.write!(
        Path.join(home, "deploy-status.json"),
        Jason.encode!(%{"state" => "succeeded", "tag" => "v1.2.3"})
      )

      assert %{"state" => "succeeded", "tag" => "v1.2.3"} = DeployStatus.read()
    end

    test "an unparseable record reads as nil", %{home: home} do
      File.write!(Path.join(home, "deploy-status.json"), "{nope")
      assert DeployStatus.read() == nil
    end

    @tag :linux
    test "running?/1 is false for a dead pid and for finished states" do
      refute DeployStatus.running?(%{"state" => "succeeded"})
      refute DeployStatus.running?(%{"state" => "running", "pid" => "999999999"})
      assert DeployStatus.running?(%{"state" => "running", "pid" => System.pid()})
      refute DeployStatus.running?(nil)
    end
  end
end
