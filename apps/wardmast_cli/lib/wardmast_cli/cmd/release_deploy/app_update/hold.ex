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

  Only written for a desktop install (one with a `desktop-install.json`); a
  service-managed server needs nothing.
  """

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard
  alias WardmastCli.Cmd.ReleaseDeploy.ReleaseFiles

  @spec path() :: String.t()
  def path, do: Path.join(ReleaseFiles.data_home(), "desktop-update.hold")

  @doc "Run `fun` with the hold in place (when this is a desktop install); always release it."
  @spec around((-> result)) :: result when result: var
  def around(fun) do
    held? = InstallGuard.install_kind() != nil and acquire() == :ok

    try do
      fun.()
    after
      if held?, do: release()
    end
  end

  defp acquire do
    File.write(path(), Jason.encode!(%{pid: System.pid(), at: System.os_time(:second)}))
  end

  defp release, do: File.rm(path())
end
