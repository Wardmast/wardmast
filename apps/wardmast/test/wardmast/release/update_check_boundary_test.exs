defmodule Wardmast.Release.UpdateCheckBoundaryTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Release.UpdateCheck
  alias Wardmast.Settings

  setup do
    prev_env = Application.get_env(:wardmast, :boundary_mode)
    prev_settings = Settings.boundary_mode()

    on_exit(fn ->
      if prev_env == nil,
        do: Application.delete_env(:wardmast, :boundary_mode),
        else: Application.put_env(:wardmast, :boundary_mode, prev_env)

      Settings.set_boundary_mode(prev_settings)
    end)

    :ok
  end

  defp base_opts(name, extra) do
    Keyword.merge(
      [
        name: name,
        enabled: true,
        repo: "acme/arbiter",
        running_version: "0.2.0",
        initial_delay_ms: :infinity,
        req_options: [plug: {Req.Test, name}]
      ],
      extra
    )
  end

  test "ignores startup when boundary_mode is on and no internal mirror is configured" do
    Application.put_env(:wardmast, :boundary_mode, true)
    name = :"uc_bnd_ignore_#{System.unique_integer([:positive])}"

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(name, fn conn ->
      Agent.update(calls, &(&1 + 1))
      Req.Test.json(conn, %{"tag_name" => "v0.3.0"})
    end)

    assert :ignore = UpdateCheck.start_link(base_opts(name, []))
    assert {:disabled, %{enabled: false}} = UpdateCheck.check_limited(name)
    assert Agent.get(calls, & &1) == 0
  end

  test "disables running UpdateCheck dynamically when boundary_mode is enabled via Settings" do
    name = :"uc_bnd_dyn_#{System.unique_integer([:positive])}"
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(name, fn conn ->
      Agent.update(calls, &(&1 + 1))
      Req.Test.json(conn, %{"tag_name" => "v0.3.0", "html_url" => "https://example.invalid"})
    end)

    pid = start_supervised!({UpdateCheck, base_opts(name, manual_interval_ms: 0)})
    Req.Test.allow(name, self(), pid)

    {:ok, _} = Settings.set_boundary_mode(true)

    assert {:disabled, %{enabled: false}} = UpdateCheck.check_limited(name)
    assert %{enabled: false} = UpdateCheck.state(name)

    send(pid, :check)
    _ = :sys.get_state(pid)
    assert Agent.get(calls, & &1) == 0
  end

  test "refuses github.com feed even when passed explicitly in boundary mode" do
    Application.put_env(:wardmast, :boundary_mode, true)
    name = :"uc_bnd_pub_#{System.unique_integer([:positive])}"

    assert :ignore =
             UpdateCheck.start_link(
               base_opts(name, feed: "https://github.com/Wardmast/wardmast/releases/latest")
             )
  end

  test "allows update check in boundary mode when an internal feed mirror is configured" do
    Application.put_env(:wardmast, :boundary_mode, true)
    name = :"uc_bnd_mirror_#{System.unique_integer([:positive])}"

    Req.Test.stub(name, fn conn ->
      assert conn.host == "mirror.internal"
      Req.Test.json(conn, %{"tag" => "v0.3.0", "prerelease" => false})
    end)

    pid =
      start_supervised!(
        {UpdateCheck, base_opts(name, feed: "https://mirror.internal/wardmast/update.json")}
      )

    Req.Test.allow(name, self(), pid)

    assert {:fresh, %{latest: "v0.3.0", update_available?: true, error: nil}} =
             UpdateCheck.check_limited(name)
  end

  test "allows update check in boundary mode when internal WARDMAST_GITHUB_API mirror is configured" do
    Application.put_env(:wardmast, :boundary_mode, true)
    name = :"uc_bnd_gh_mirror_#{System.unique_integer([:positive])}"

    Req.Test.stub(name, fn conn ->
      assert conn.host == "github.internal"

      Req.Test.json(conn, %{
        "tag_name" => "v0.3.0",
        "html_url" => "https://github.internal/acme/arbiter/releases/tag/v0.3.0"
      })
    end)

    pid =
      start_supervised!(
        {UpdateCheck, base_opts(name, github_api: "https://github.internal/api/v3")}
      )

    Req.Test.allow(name, self(), pid)

    assert {:fresh, %{latest: "v0.3.0", update_available?: true, error: nil}} =
             UpdateCheck.check_limited(name)
  end
end
