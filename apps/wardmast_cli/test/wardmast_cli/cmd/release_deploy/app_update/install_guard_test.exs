defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuardTest do
  use WardmastCli.CliCase, async: false

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard

  setup do
    home = Path.join(System.tmp_dir!(), "arb-guard-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)
    System.put_env("WARDMAST_DATA_HOME", home)

    on_exit(fn ->
      System.delete_env("WARDMAST_DATA_HOME")
      File.rm_rf(home)
    end)

    unit_absent()
    {:ok, home: home}
  end

  defp unit_absent do
    Process.put(:bd2_cmd_runner, fn
      "systemctl", ["--user", "cat", "wardmast.service"], _ ->
        {"Unit wardmast.service could not be found.", 1}

      _cmd, _args, _ ->
        {"", 0}
    end)
  end

  defp unit_present do
    Process.put(:bd2_cmd_runner, fn _cmd, _args, _ -> {"", 0} end)
  end

  defp record_kind(home, kind),
    do: File.write!(Path.join(home, "desktop-install.json"), Jason.encode!(%{kind: kind}))

  test "an AppImage and a macOS app are updatable", %{home: home} do
    for kind <- ["appimage", "macos-app"] do
      record_kind(home, kind)
      assert :ok = InstallGuard.check("v2.0.0")
    end
  end

  test "a .deb is never updated in place and is told how to update", %{home: home} do
    record_kind(home, "deb")
    assert {:refused, :deb, msg} = InstallGuard.check("v2.0.0")
    assert msg =~ "sudo apt install ./Arbiter-v2.0.0-linux-x86_64.deb"
    assert msg =~ ".deb"
  end

  test "a systemd-managed server install is refused with `arb server deploy`", %{home: home} do
    record_kind(home, "appimage")
    unit_present()
    assert {:refused, :service, msg} = InstallGuard.check("v2.0.0")
    assert msg =~ "wardmast.service"
    assert msg =~ "arb server deploy"
  end

  test "a managed unit wins even when no desktop record exists" do
    unit_present()
    assert {:refused, :service, _} = InstallGuard.check(nil)
  end

  test "no desktop install record at all is not a desktop app" do
    assert {:refused, :not_desktop, msg} = InstallGuard.check("v2.0.0")
    assert msg =~ "arb server deploy"
  end

  test "an unrecognised kind is refused rather than guessed", %{home: home} do
    record_kind(home, "flatpak")
    assert {:refused, :other, msg} = InstallGuard.check("v2.0.0")
    assert msg =~ "flatpak"
  end

  test "an unreadable record is treated as not desktop", %{home: home} do
    File.write!(Path.join(home, "desktop-install.json"), "{nope")
    assert {:refused, :not_desktop, _} = InstallGuard.check("v2.0.0")
  end

  describe "shell_running?/0 (is a shell supervising the server right now?)" do
    defp record_shell(home, extra) do
      File.write!(
        Path.join(home, "desktop-install.json"),
        Jason.encode!(Map.merge(%{kind: "appimage"}, extra))
      )
    end

    test "a live shell pid is a running shell", %{home: home} do
      record_shell(home, %{shell_pid: String.to_integer(System.pid())})
      assert InstallGuard.shell_running?()
    end

    test "a dead shell pid (a record left behind by an earlier launch) is not", %{home: home} do
      record_shell(home, %{shell_pid: 2_147_483_000})
      refute InstallGuard.shell_running?()
      # …but the install kind is still known, for the updater's own guard.
      assert InstallGuard.install_kind() == "appimage"
    end

    test "a record with no shell pid, or no record, is not", %{home: home} do
      refute InstallGuard.shell_running?()
      record_shell(home, %{})
      refute InstallGuard.shell_running?()
    end

    test "a reused pid (different start time) is not the shell", %{home: home} do
      record_shell(home, %{shell_pid: String.to_integer(System.pid()), shell_start: "1"})
      refute InstallGuard.shell_running?()
    end
  end
end
