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
    case read_record() do
      %{"kind" => kind} when is_binary(kind) and kind != "" -> kind
      _ -> nil
    end
  end

  @doc """
  Whether a desktop shell is running right now and supervises this data home's
  server (it relaunches a release that exits).

  The record outlives the shell (it is never removed, and on Linux the shell
  shares `~/.wardmast` with a CLI-started server), so its existence proves
  nothing about *now*. The shell writes its own pid (and that process's start
  time) into it at every launch; this is true only when that process is still
  alive and is still the same process (a reused pid has a different start time).
  A record without a pid (an older shell) is treated as not supervising.
  """
  @spec shell_running?() :: boolean()
  def shell_running? do
    case read_record() do
      %{"kind" => kind, "shell_pid" => pid} = rec when is_binary(kind) and is_integer(pid) ->
        pid > 1 and pid_alive?(pid) and same_process?(pid, rec["shell_start"])

      _ ->
        false
    end
  end

  defp read_record do
    with {:ok, body} <- File.read(Path.join(ReleaseFiles.data_home(), "desktop-install.json")),
         {:ok, %{} = rec} <- Jason.decode(body) do
      rec
    else
      _ -> nil
    end
  end

  # Signal 0 only checks that the process exists. Straight `kill`, not the
  # command-runner seam: this is a probe of the host, not a step of the update.
  defp pid_alive?(pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true))
  rescue
    _ -> false
  end

  defp same_process?(_pid, nil), do: true

  defp same_process?(pid, recorded) when is_binary(recorded) do
    case start_time(pid) do
      nil -> true
      now -> now == recorded
    end
  end

  defp same_process?(_pid, _other), do: true

  # Mirrors the shell's `release_lock::start_time`: field 22 of /proc/<pid>/stat
  # on Linux, `ps -o lstart=` elsewhere.
  defp start_time(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> proc_start_time(stat)
      {:error, _} -> ps_start_time(pid)
    end
  end

  # `pid (comm) state ppid …`: comm may contain ')', so split on the last one;
  # what follows starts at field 3 (state), so starttime is its 20th word.
  defp proc_start_time(stat) do
    case stat |> String.reverse() |> String.split(")", parts: 2) do
      [rest_rev, _] -> rest_rev |> String.reverse() |> String.split() |> Enum.at(19)
      _ -> nil
    end
  end

  defp ps_start_time(pid) do
    case System.cmd("ps", ["-o", "lstart=", "-p", Integer.to_string(pid)],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {out, 0} -> out |> String.trim() |> presence()
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp presence(""), do: nil
  defp presence(s), do: s
end
