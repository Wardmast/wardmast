defmodule Wardmast.Sessions.LayoutLegacyRootTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Wardmast.Config.Paths
  alias Wardmast.Sessions.Layout

  @id "0197abcd-0000-7000-8000-000000000002"

  setup %{tmp_dir: tmp} do
    prior_home = System.get_env("HOME")
    prior_cfg = Application.get_env(:wardmast, :sessions_root)
    prior_env = System.get_env("WARDMAST_SESSIONS_ROOT")
    System.put_env("HOME", tmp)
    System.delete_env("WARDMAST_SESSIONS_ROOT")
    Application.delete_env(:wardmast, :sessions_root)

    on_exit(fn ->
      if prior_home, do: System.put_env("HOME", prior_home), else: System.delete_env("HOME")
      if prior_env, do: System.put_env("WARDMAST_SESSIONS_ROOT", prior_env)
      if prior_cfg, do: Application.put_env(:wardmast, :sessions_root, prior_cfg)
    end)
  end

  test "the default root is wardmast-sessions; legacy is arbiter-sessions", %{tmp_dir: tmp} do
    assert Paths.sessions_root() == Path.join(tmp, "dev/wardmast-sessions")
    assert Paths.legacy_sessions_root() == Path.join(tmp, "dev/arbiter-sessions")
  end

  test "new sessions resolve under the wardmast root", %{tmp_dir: tmp} do
    assert Layout.session_dir(@id) == Path.join(tmp, "dev/wardmast-sessions/#{@id}")
  end

  test "a session scaffolded under the legacy root keeps resolving there", %{tmp_dir: tmp} do
    legacy = Path.join(tmp, "dev/arbiter-sessions/#{@id}")
    File.mkdir_p!(legacy)
    assert Layout.session_dir(@id) == legacy
    assert Layout.workspace_dir(@id) == Path.join(legacy, "workspace")
  end

  test "an explicit sessions_root disables the legacy shim", %{tmp_dir: tmp} do
    Application.put_env(:wardmast, :sessions_root, Path.join(tmp, "custom"))
    on_exit(fn -> Application.delete_env(:wardmast, :sessions_root) end)
    assert Paths.legacy_sessions_root() == nil
  end
end
