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

  The CLI keeps the same table (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate.InstallGuard`)
  because the CLI refuses on its own as well; this is the dashboard's view of it.
  """

  @updatable ["appimage", "macos-app"]

  @doc "The recorded install kind, or nil when there is no readable desktop record."
  @spec kind() :: String.t() | nil
  def kind do
    case record() do
      %{"kind" => kind} when is_binary(kind) and kind != "" -> kind
      _ -> nil
    end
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

  defp record do
    with {:ok, body} <- File.read(Path.join(Wardmast.Env.data_home(), "desktop-install.json")),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end
end
