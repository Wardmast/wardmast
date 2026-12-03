defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Bundle do
  @moduledoc """
  The release that ships inside the desktop app, and which release is running.

  A desktop install has no `<data-home>/current` until its first update: the
  shell runs the release bundled in the app. For the shared deploy pipeline to
  have a *prior* release to roll back to (and to read its migrations), the first
  update points `current` at the bundled release (`seed_current!/0`). The shell
  and this module apply the same rule for which release runs: `current`, unless
  its version is older than the bundled one (the app itself was upgraded, e.g. a
  new AppImage), in which case the bundled release wins and `current` is
  re-pointed at it before the next update.

  The shell records where the bundle is in `<data-home>/desktop-install.json`
  (`release_dir`).
  """

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate
  alias WardmastCli.Cmd.ReleaseDeploy.ReleaseFiles

  @spec record() :: map()
  def record do
    with {:ok, body} <- File.read(Path.join(ReleaseFiles.data_home(), "desktop-install.json")),
         {:ok, %{} = map} <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end

  @doc "The bundled release directory, if the shell recorded one that still has a `bin/wardmast`."
  @spec release_dir() :: String.t() | nil
  def release_dir do
    case record()["release_dir"] do
      dir when is_binary(dir) and dir != "" -> if runnable?(dir), do: dir
      _ -> nil
    end
  end

  @doc "Version (`\"2.1.0\"`) of an OTP release directory, from `releases/start_erl.data`."
  @spec dir_version(String.t() | nil) :: String.t() | nil
  def dir_version(nil), do: nil

  def dir_version(dir) do
    with {:ok, body} <- File.read(Path.join([dir, "releases", "start_erl.data"])),
         [_erts, vsn | _] <- String.split(body),
         {:ok, _} <- AppUpdate.parse_version(vsn) do
      vsn
    else
      _ -> nil
    end
  end

  @doc """
  The version that is running now: the newer of the `current` release and the
  bundled one (the version of the release that is not runnable is ignored).
  """
  @spec installed_version() :: String.t() | nil
  def installed_version do
    current = runnable_current()

    [dir_version(current), dir_version(release_dir())]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&AppUpdate.parse_version/1, fn -> nil end)
  end

  @doc """
  Make `current` point at the release that is actually running, so the deploy's
  rollback has the right prior. A `current` that is absent, dangling, or older
  than the bundle is re-pointed at the bundled release.
  """
  @spec seed_current!() :: :ok
  def seed_current! do
    bundled = release_dir()
    current = runnable_current()

    cond do
      is_nil(bundled) ->
        :ok

      is_nil(current) or newer_dir?(bundled, current) ->
        ReleaseFiles.atomic_symlink_swap!(ReleaseFiles.current_link(), bundled)

      true ->
        :ok
    end
  end

  defp newer_dir?(a, b) do
    case {AppUpdate.parse_version(dir_version(a)), AppUpdate.parse_version(dir_version(b))} do
      {{:ok, va}, {:ok, vb}} -> va > vb
      {{:ok, _}, _} -> true
      _ -> false
    end
  end

  defp runnable_current do
    case ReleaseFiles.current_target(ReleaseFiles.current_link()) do
      nil -> nil
      dir -> if runnable?(dir), do: dir
    end
  end

  defp runnable?(dir), do: File.exists?(Path.join(dir, "bin/wardmast"))
end
