defmodule Wardmast.Worker.CliFetcher.BoundaryModeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.Settings
  alias Wardmast.Worker.CliFetcher
  alias Wardmast.Worker.CliFetcher.Cache
  alias Wardmast.Worker.CliFetcher.Scheduler
  alias Wardmast.Worker.CliFetcher.Upstream

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_settings_bnd = Settings.boundary_mode()

    root = Path.join(System.tmp_dir!(), "cli_bnd_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    on_exit(fn ->
      if prev_bnd == nil,
        do: Application.delete_env(:wardmast, :boundary_mode),
        else: Application.put_env(:wardmast, :boundary_mode, prev_bnd)

      Settings.set_boundary_mode(prev_settings_bnd)
      File.rm_rf!(root)
    end)

    {:ok, root: root}
  end

  test "Upstream refuses public npm, GitHub, and Google storage downloads in boundary mode", %{
    root: root
  } do
    Application.put_env(:wardmast, :boundary_mode, true)
    parent = self()
    stub = :"cli_bnd_#{System.unique_integer([:positive])}"

    Req.Test.stub(stub, fn conn ->
      send(parent, {:network_call, conn.host, conn.request_path})
      Req.Test.json(conn, %{})
    end)

    opts = [req_options: [plug: {Req.Test, stub}], cache_root: root]

    assert {:error, {:boundary_mode, _}} =
             Upstream.get_json("https://registry.npmjs.org/@openai/codex", opts)

    assert {:error, {:boundary_mode, _}} =
             Upstream.download(
               "https://edgedl.me.gvt1.com/agy.tar.gz",
               Path.join(root, "agy.tar.gz"),
               opts
             )

    assert {:error, {:boundary_mode, _}} =
             Upstream.download(
               "https://api.github.com/repos/a/b/releases/latest",
               Path.join(root, "gh"),
               opts
             )

    refute_receive {:network_call, _, _}
  end

  test "CliFetcher.latest and fetch refuse public endpoints, allow internal mirror, and keep cached hits",
       %{root: root} do
    Application.put_env(:wardmast, :boundary_mode, true)
    stub = :"cli_bnd_fetch_#{System.unique_integer([:positive])}"
    parent = self()

    Req.Test.stub(stub, fn conn ->
      send(parent, {:req, conn.host, conn.request_path})

      case {conn.host, conn.request_path} do
        {"npm.internal", "/-/package/@anthropic-ai/claude-code/dist-tags"} ->
          Req.Test.json(conn, %{"latest" => "2.1.120"})

        _ ->
          Req.Test.json(conn, %{})
      end
    end)

    opts = [cache_root: root, platform: "linux-x64", req_options: [plug: {Req.Test, stub}]]

    assert {:error, {:boundary_mode, _}} = CliFetcher.latest("claude", opts)
    assert {:error, {:boundary_mode, _}} = CliFetcher.fetch("claude", "2.1.114", opts)
    assert {:error, {:boundary_mode, _}} = CliFetcher.fetch("codex", "0.118.0", opts)
    assert {:error, {:boundary_mode, _}} = CliFetcher.fetch("agy", "1.20.5", opts)

    refute_receive {:req, _, _}

    # Internal npm mirror works
    assert {:ok, "2.1.120"} =
             CliFetcher.latest("claude", Keyword.put(opts, :registry, "https://npm.internal"))

    assert_receive {:req, "npm.internal", "/-/package/@anthropic-ai/claude-code/dist-tags"}

    # Pre-cached entry via ensure/3 works with zero network
    staged = Path.join(root, "staged")
    File.mkdir_p!(staged)
    File.write!(Path.join(staged, "claude"), "#!/bin/sh\necho ok\n")

    {:ok, _entry} =
      Cache.put(
        "claude",
        "2.1.114",
        staged,
        [{"claude", 0o755}],
        %{
          source: "local-cache",
          integrity: "sha256-" <> String.duplicate("0", 64),
          main: "claude"
        },
        opts
      )

    assert {:ok, %{name: "claude", version: "2.1.114"}} =
             CliFetcher.ensure("claude", "2.1.114", opts)

    refute_receive {:req, _, _}
  end

  test "Scheduler ignores start in boundary mode without mirror and skips Bump when toggled at runtime",
       %{root: root} do
    parent = self()
    stub = :"cli_bnd_sched_#{System.unique_integer([:positive])}"

    Req.Test.stub(stub, fn conn ->
      send(parent, {:sched_net, conn.host, conn.request_path})
      Req.Test.json(conn, %{"latest" => "2.1.120"})
    end)

    fetch_opts = [cache_root: root, req_options: [plug: {Req.Test, stub}]]

    # When boundary mode already on: start_link returns :ignore
    Application.put_env(:wardmast, :boundary_mode, true)

    assert :ignore =
             Scheduler.start_link(name: :sched_bnd_ign, enabled: true, fetch_opts: fetch_opts)

    # Toggle off, start scheduler, then turn boundary_mode on via Settings
    Application.delete_env(:wardmast, :boundary_mode)

    pid =
      start_supervised!(
        {Scheduler,
         name: :"sched_bnd_dyn_#{System.unique_integer([:positive])}",
         enabled: true,
         initial_delay_ms: :infinity,
         fill_delay_ms: :infinity,
         fetch_opts: fetch_opts}
      )

    Req.Test.allow(stub, self(), pid)
    {:ok, _} = Settings.set_boundary_mode(true)

    report = Scheduler.run_now(pid)
    refute report.enabled
    refute_receive {:sched_net, _, _}
  end
end
