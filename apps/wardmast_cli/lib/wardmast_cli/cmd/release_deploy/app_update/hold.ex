defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Hold do
  @moduledoc """
  Tells the desktop shell not to relaunch the release while an update replaces
  the database.

  The shell restarts a release that exits (that is how an update's restart is
  carried out: stop the old BEAM, the shell starts `current`). A rollback that
  restores the pre-update database has to stop the server and *keep it stopped*
  while the file is replaced — SQLite has one writer, and a relaunch in that
  window would open a half-copied database. So the rollback writes
  `<data-home>/desktop-update.hold` (this process's OS pid and the time) first;
  the shell does not launch while the file exists and its pid is alive and
  younger than 15 minutes (`shell-core/src/update_hold.rs`), and the file is
  removed as soon as the restore is done. A crashed updater therefore cannot
  wedge the app for longer than that.

  Only written while a desktop shell is actually running
  (`InstallGuard.shell_running?/0`: the shell records its own pid in
  `desktop-install.json`); a service-managed server, or one the CLI started on a
  host where the app was once launched, needs nothing.

  The hold covers only stop → restore → swap. The prior release is launched
  after it is released: on a desktop install that launch is the shell's, and it
  waits for the hold.

  A release that crashes at boot makes the shell give up and wait for the user to
  click Retry. After any rollback swap the updater therefore also drops
  `<data-home>/desktop-update.retry` (`signal_retry/0`); the shell treats a fresh
  one as a Retry (`update_hold::take_retry`).
  """

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard
  alias WardmastCli.Cmd.ReleaseDeploy.ReleaseFiles

  @spec path() :: String.t()
  def path, do: Path.join(ReleaseFiles.data_home(), "desktop-update.hold")

  @doc "Run `fun` with the hold in place (when this is a desktop install); always release it."
  @spec around((-> result)) :: result when result: var
  def around(fun) do
    held? = InstallGuard.shell_running?() and acquire() == :ok

    try do
      fun.()
    after
      if held?, do: release()
    end
  end

  @spec retry_path() :: String.t()
  def retry_path, do: Path.join(ReleaseFiles.data_home(), "desktop-update.retry")

  @doc "Tell a running desktop shell to launch `current` again (see the moduledoc)."
  @spec signal_retry() :: :ok
  def signal_retry do
    if InstallGuard.shell_running?() do
      File.write(retry_path(), Jason.encode!(%{at: System.os_time(:second)}))
    end

    :ok
  end

  defp acquire do
    File.write(path(), Jason.encode!(%{pid: System.pid(), at: System.os_time(:second)}))
  end

  defp release, do: File.rm(path())
end
