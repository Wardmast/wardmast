defmodule Wardmast.Screenshots.Capture.Booter.CommandReadyTest do
  # bd-b2e1ev: the readiness re-check and the log tail a booted app hands the capture step.
  use ExUnit.Case, async: true

  alias Wardmast.Screenshots.Capture.AppProcess
  alias Wardmast.Screenshots.Capture.Booter.Command
  alias Wardmast.Test.CaptureHostSandbox

  defp handle(script, url) do
    {:ok, process} =
      AppProcess.start_link(%{
        argv: [System.find_executable("sh"), "-c", script],
        cd: System.tmp_dir!(),
        env: []
      })

    on_exit(fn -> AppProcess.stop(process) end)

    %{
      process: process,
      sandbox: CaptureHostSandbox,
      exposed: %{port: 1},
      ready_url: url,
      expect: "below_500"
    }
  end

  test "an app whose process exited is not ready, and its output is the log tail" do
    h = handle("echo crashed-on-purpose; exit 4", "http://127.0.0.1:1/")
    {:exited, 4, _} = AppProcess.await_exit(h.process, 5_000)

    assert {:error, msg} = Command.ready(%{}, h)
    assert msg =~ "status 4"
    assert Command.log_tail(%{}, h) =~ "crashed-on-purpose"
  end

  test "a running app that refuses connections is not ready" do
    h = handle("echo up; sleep 30", "http://127.0.0.1:1/")
    assert {:error, msg} = Command.ready(%{}, h)
    assert msg =~ "GET http://127.0.0.1:1/"
  end

  test "a running app that answers is ready" do
    bandit =
      start_supervised!({Bandit, plug: Wardmast.Test.CdpFixtureApp, port: 0, ip: :loopback})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    h = handle("sleep 30", "http://127.0.0.1:#{port}/login")
    assert :ok = Command.ready(%{}, h)
  end

  describe "diagnose/3" do
    test "reports an exited app process status alongside the host probe" do
      {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(probe)
      :gen_tcp.close(probe)

      h =
        "echo boom >&2; exit 7"
        |> handle("http://127.0.0.1:#{port}/sign-in")
        |> Map.merge(%{base_url: "http://127.0.0.1:#{port}", reach: []})

      {:exited, 7, _} = AppProcess.await_exit(h.process, 5_000)

      diag = Command.diagnose(%{}, h, "/sign-in")
      assert diag =~ "host probe GET /sign-in"
      assert diag =~ "app process exited with status 7"
    end

    test "reports running process state when the app answers from the host" do
      bandit =
        start_supervised!({Bandit, plug: Wardmast.Test.CdpFixtureApp, port: 0, ip: :loopback})

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      h =
        "sleep 30"
        |> handle("http://127.0.0.1:#{port}/login")
        |> Map.merge(%{base_url: "http://127.0.0.1:#{port}", reach: []})

      diag = Command.diagnose(%{}, h, "/login")
      assert diag =~ "host probe GET /login"
      assert diag =~ "status 200"
      assert diag =~ "app process is running"
    end
  end

  describe "stability (bd-dycfy8)" do
    setup do
      old = Application.get_env(:wardmast, :screenshots_ready_stable_ms)
      Application.put_env(:wardmast, :screenshots_ready_stable_ms, 300)

      on_exit(fn ->
        if old,
          do: Application.put_env(:wardmast, :screenshots_ready_stable_ms, old),
          else: Application.delete_env(:wardmast, :screenshots_ready_stable_ms)
      end)
    end

    defp wait(h, timeout_s) do
      Command.wait_ready(
        h.process,
        String.replace(h.ready_url, "/login", ""),
        %{
          "path" => "/login",
          "timeout_seconds" => timeout_s,
          "expect" => "2xx"
        },
        h.sandbox.reach(h.exposed)
      )
    end

    test "a stable server is ready after one extra probe, no more" do
      bandit =
        start_supervised!({Bandit, plug: Wardmast.Test.CdpFixtureApp, port: 0, ip: :loopback})

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      h = handle("sleep 30", "http://127.0.0.1:#{port}/login")

      {us, result} = :timer.tc(fn -> wait(h, 10) end)
      assert result == :ok
      assert us < 1_500_000
    end

    test "a server that answers the probe and is gone before the second probe is not ready" do
      parent = self()

      bandit =
        start_supervised!(
          {Bandit, plug: {Wardmast.Test.NotifyApp, pid: parent}, port: 0, ip: :loopback},
          id: :flaky
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      h = handle("sleep 30", "http://127.0.0.1:#{port}/login")

      task = Task.async(fn -> wait(h, 3) end)
      assert_receive :answered, 5_000
      stop_supervised!(:flaky)
      assert {:error, {:ready, msg}} = Task.await(task, 10_000)
      assert msg =~ "connection refused"
    end

    test "ready/2 waits for a port that went down to come back" do
      {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(probe)
      :gen_tcp.close(probe)

      h =
        "sleep 30"
        |> handle("http://127.0.0.1:#{port}/login")
        |> Map.put(:ready_timeout_ms, 5_000)

      task = Task.async(fn -> Command.ready(%{}, h) end)
      # Let the waiter fail a few probes first; the 5 s deadline makes the timing non-critical.
      Process.sleep(600)

      start_supervised!({Bandit, plug: Wardmast.Test.CdpFixtureApp, port: port, ip: :loopback})

      assert :ok = Task.await(task, 10_000)
    end
  end
end
