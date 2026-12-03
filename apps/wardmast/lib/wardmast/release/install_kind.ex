defmodule Wardmast.Release.InstallKind do
  @moduledoc """
  How this server was installed, when it runs inside the desktop app.

  The desktop shell records its own install in `<data-home>/desktop-install.json`
  at every launch (`{"kind": "appimage" | "macos-app" | "deb" | …, "release_dir":
  <the release bundled in the app>}`); only the shell knows its executable path
  and `$APPIMAGE`. No record means the server was not started by the shell.

  The in-app updater (`arb server deploy --app-update`, launched by
  `Wardmast.Release.SelfDeploy`) may only touch an install nothing else manages:
  `appimage` and `macos-app`. A `.deb` belongs to apt; any other kind is a
  package we cannot reason about. For those `update_instructions/1` says how to
  update instead, and the dashboard shows that text rather than an Update button.

  The record outlives the shell (it is never removed, and on Linux the shell
  shares `~/.wardmast` with a CLI-started server that `wardmast.service` may
  manage), so a record alone proves nothing about *now*. `kind/0` therefore only
  reports it while the shell that wrote it is still running: the shell stores its
  own pid and that process's start time, and both must still match (a reused pid
  has a different start time). A record without a pid (an older shell) or of a
  dead shell reads as "not a desktop install", which keeps the server-install
  behaviour (`arb server deploy`, the Update button).

  Nor does a live shell make it a desktop install when a service manager owns the
  server: if `wardmast.service` (systemd) or the `com.wardmast.server` launchd job
  is installed, `service_managed?/0` is true and `kind/0` is nil, the same way
  `InstallGuard.check/1` refuses on `service_state == :managed`. The dashboard then
  keeps the server-install Update button (`arb server deploy`, which restarts the
  service) instead of sending the click down a path the CLI would refuse.

  The CLI keeps the same table (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard`)
  because the CLI refuses on its own as well; this is the dashboard's view of it.
  """

  @updatable ["appimage", "macos-app"]

  @doc """
  The recorded install kind, or nil when there is no readable desktop record, the
  shell that wrote it is no longer running, or a service manager owns the server.
  """
  @spec kind() :: String.t() | nil
  def kind do
    case record() do
      %{"kind" => kind} = rec when is_binary(kind) and kind != "" ->
        if shell_running?(rec) and not service_managed?(), do: kind, else: nil

      _ ->
        nil
    end
  end

  @doc """
  Whether a service manager owns the server: the `wardmast.service` systemd unit
  or the `com.wardmast.server` launchd plist is installed. Mirrors the CLI's
  `service_state() == :managed` by file presence (the server cannot shell out to
  `systemctl`/`launchctl` on every page render). The files checked come from
  `config :wardmast, Wardmast.Release.InstallKind, service_files: [...]` when set
  (tests), else the standard unit and plist locations.
  """
  @spec service_managed?() :: boolean()
  def service_managed? do
    Enum.any?(service_files(), &File.exists?/1)
  end

  defp service_files do
    case Application.get_env(:wardmast, __MODULE__, [])[:service_files] do
      files when is_list(files) -> files
      _ -> default_service_files()
    end
  end

  defp default_service_files do
    home = System.user_home!()
    config_home = System.get_env("XDG_CONFIG_HOME") || Path.join(home, ".config")

    unit_dirs = [
      Path.join(config_home, "systemd/user"),
      "/etc/systemd/user",
      "/etc/systemd/system",
      "/usr/lib/systemd/user",
      "/usr/lib/systemd/system"
    ]

    Enum.map(unit_dirs, &Path.join(&1, "wardmast.service")) ++
      [
        Path.join(home, "Library/LaunchAgents/com.wardmast.server.plist"),
        "/Library/LaunchDaemons/com.wardmast.server.plist"
      ]
  end

  @doc "Whether the server was started by the desktop app."
  @spec desktop?() :: boolean()
  def desktop?, do: kind() != nil

  @doc "Whether the in-app updater may replace this install."
  @spec in_app_updatable?() :: boolean()
  def in_app_updatable?, do: kind() in @updatable

  @doc """
  How to update an install the in-app updater will not touch, or nil when it may
  (or when this is not a desktop install, whose way is `arb server deploy`).
  """
  @spec update_instructions(String.t() | nil) :: String.t() | nil
  def update_instructions(tag) do
    case kind() do
      nil ->
        nil

      k when k in @updatable ->
        nil

      "deb" ->
        file =
          if tag,
            do: "Arbiter-#{tag}-linux-x86_64.deb",
            else: "Arbiter-<version>-linux-x86_64.deb"

        "Installed from a .deb, so apt manages it: download #{file} from the release page " <>
          "and run `sudo apt install ./#{file}`."

      other ->
        "Installed as #{inspect(other)}, which the app cannot update itself: download the new " <>
          "package from the release page and install it the way you installed this one."
    end
  end

  @doc """
  The `ward` CLI to run the updater with: the one in `<data-home>/current` when a
  previous update installed a release there, else the one in the app's bundled
  release. nil when neither exists.
  """
  @spec ward_path() :: String.t() | nil
  def ward_path do
    home = Wardmast.Env.data_home()

    [Path.join(home, "current/bin/ward"), bundled_ward()]
    |> Enum.find(&(is_binary(&1) and File.regular?(&1)))
  end

  defp bundled_ward do
    case record() do
      %{"release_dir" => dir} when is_binary(dir) and dir != "" -> Path.join(dir, "bin/ward")
      _ -> nil
    end
  end

  # Mirrors `WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard.shell_running?/0`
  # (the CLI is a separate escript and cannot share this module).
  defp shell_running?(%{"shell_pid" => pid} = rec) when is_integer(pid) do
    pid > 1 and pid_alive?(pid) and same_process?(pid, rec["shell_start"])
  end

  defp shell_running?(_rec), do: false

  # Signal 0 only checks that the process exists.
  defp pid_alive?(pid) do
    match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true))
  rescue
    _ -> false
  end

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
      {out, 0} -> if String.trim(out) == "", do: nil, else: String.trim(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp record do
    with {:ok, body} <- File.read(Path.join(Wardmast.Env.data_home(), "desktop-install.json")),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end
end
