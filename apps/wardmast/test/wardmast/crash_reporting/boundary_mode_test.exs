defmodule Wardmast.CrashReporting.BoundaryModeTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.CrashReporting
  alias Wardmast.CrashReporting.Reporter
  alias Wardmast.CrashReporting.Transport.AppSignal
  alias Wardmast.Settings

  defp start_stub_http_server do
    parent = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :http_bin,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, {_addr, port}} = :inet.sockname(listen)

    pid = spawn_link(fn -> accept_loop(listen, parent) end)

    on_exit(fn ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    port
  end

  defp accept_loop(listen, parent) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        send(parent, :stub_http_hit)
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        :gen_tcp.close(sock)
        accept_loop(listen, parent)

      {:error, _} ->
        :ok
    end
  end

  setup do
    prev_bnd = Application.get_env(:wardmast, :boundary_mode)
    prev_cr = Application.get_env(:wardmast, :crash_reporting)
    prev_settings_bnd = Settings.boundary_mode()
    prev_cr_enabled = Settings.crash_reporting_enabled?()

    dir = Path.join(System.tmp_dir!(), "cr_bnd_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      if prev_bnd == nil,
        do: Application.delete_env(:wardmast, :boundary_mode),
        else: Application.put_env(:wardmast, :boundary_mode, prev_bnd)

      if prev_cr == nil,
        do: Application.delete_env(:wardmast, :crash_reporting),
        else: Application.put_env(:wardmast, :crash_reporting, prev_cr)

      Settings.set_boundary_mode(prev_settings_bnd)
      Settings.set_crash_reporting_enabled(prev_cr_enabled)
      File.rm_rf!(dir)
    end)

    port = start_stub_http_server()

    Application.put_env(:wardmast, :crash_reporting,
      endpoint: "http://127.0.0.1:#{port}/errors",
      api_key: "fe-test-key",
      reports_dir: Path.join(dir, "reports"),
      state_path: Path.join(dir, "state.json"),
      retry_backoff_ms: [0, 0]
    )

    {:ok, port: port}
  end

  test "enabled?/0 is false and opt_in/1 refuses when boundary_mode is on" do
    Application.put_env(:wardmast, :boundary_mode, true)
    assert CrashReporting.configured?()

    {:ok, _} = Settings.set_crash_reporting_enabled(true)
    refute CrashReporting.enabled?()

    reporter =
      start_supervised!(
        {Reporter, name: :"cr_bnd_1_#{System.unique_integer([:positive])}", subscribe?: false}
      )

    assert {:error, :boundary_mode} = CrashReporting.opt_in(reporter)
    refute Reporter.active?(reporter)

    Reporter.enqueue(reporter, %RuntimeError{message: "boom"}, [])
    _ = :sys.get_state(reporter)
    refute_receive :stub_http_hit, 100
  end

  test "enabling boundary_mode dynamically via Settings deactivates running Reporter" do
    reporter =
      start_supervised!(
        {Reporter, name: :"cr_bnd_2_#{System.unique_integer([:positive])}", subscribe?: true}
      )

    assert {:ok, _} = CrashReporting.opt_in(reporter)
    assert Reporter.active?(reporter)

    {:ok, _} = Settings.set_boundary_mode(true)
    _ = :sys.get_state(reporter)

    refute CrashReporting.enabled?()
    refute Reporter.active?(reporter)

    Reporter.enqueue(reporter, %RuntimeError{message: "boom"}, [])
    _ = :sys.get_state(reporter)
    refute_receive :stub_http_hit, 100
  end

  test "AppSignal transport refuses outbound HTTP directly when boundary_mode is on", %{
    port: port
  } do
    Application.put_env(:wardmast, :boundary_mode, true)

    assert {:error, {:permanent, :boundary_mode}} =
             AppSignal.send_report(CrashReporting.example_report(), %{
               endpoint: "http://127.0.0.1:#{port}/errors",
               api_key: "fe-test-key"
             })

    refute_receive :stub_http_hit, 100
  end
end
