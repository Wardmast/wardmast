defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard do
  @moduledoc """
  Whether the in-app updater may touch this install at all.

  The updater replaces the server release under `<data-home>/releases` and
  re-points `<data-home>/current`. That is right for a desktop install nobody
  else manages (a macOS `.app`, an AppImage) and wrong for one a package manager
  or a service manager owns: it would fight them. Those are refused, with the
  command that updates them properly.

  How the app was installed is recorded by the desktop shell itself at every
  launch in `<data-home>/desktop-install.json` (`{"kind": "deb"|"appimage"|
  "macos-app"|…, "exe": …}`), because only the shell knows its own path and
  `$APPIMAGE`. No record means the server was not started by the desktop shell,
  so `arb server deploy` is the way to update it.

  | Install | Result |
  | --- | --- |
  | `wardmast.service` (systemd user unit) or launchd job manages the server | refused, `arb server deploy` |
  | `.deb` (or another package) | refused, `sudo apt install ./Arbiter-<tag>-linux-x86_64.deb` |
  | no desktop record | refused, `arb server deploy` |
  | `appimage`, `macos-app` | allowed |
  """

  alias WardmastCli.Cmd.ReleaseDeploy.ReleaseFiles
  alias WardmastCli.Supervisor

  @updatable ["appimage", "macos-app"]

  @spec check(String.t() | nil) :: :ok | {:refused, atom(), String.t()}
  def check(tag \\ nil) do
    case Supervisor.impl().service_state() do
      :managed ->
        {:refused, :service,
         "This server is managed by #{Supervisor.impl().unit_file_name()} " <>
           "(#{Supervisor.impl().manager_name()}), so the desktop updater will not replace it. " <>
           "Update it with `arb server deploy` (or the dashboard's Update button), which restarts the service."}

      _ ->
        check_kind(install_kind(), tag)
    end
  end

  defp check_kind(kind, _tag) when kind in @updatable, do: :ok

  defp check_kind("deb", tag) do
    file =
      if tag, do: "Arbiter-#{tag}-linux-x86_64.deb", else: "Arbiter-<version>-linux-x86_64.deb"

    {:refused, :deb,
     "Arbiter was installed from a .deb package, which the app does not modify. " <>
       "Download #{file} from the release page and run `sudo apt install ./#{file}` to update."}
  end

  defp check_kind(nil, _tag) do
    {:refused, :not_desktop,
     "This server was not started by the Arbiter desktop app, so the desktop updater does not apply. " <>
       "Update it with `arb server deploy`."}
  end

  defp check_kind(kind, _tag) do
    {:refused, :other,
     "Arbiter was installed as #{inspect(kind)}, which the app cannot update itself. " <>
       "Download the new package from the release page and install it the way you installed this one."}
  end

  @doc "The recorded install kind, or nil when there is no (readable) desktop record."
  @spec install_kind() :: String.t() | nil
  def install_kind do
    with {:ok, body} <- File.read(Path.join(ReleaseFiles.data_home(), "desktop-install.json")),
         {:ok, %{"kind" => kind}} when is_binary(kind) and kind != "" <- Jason.decode(body) do
      kind
    else
      _ -> nil
    end
  end
end
