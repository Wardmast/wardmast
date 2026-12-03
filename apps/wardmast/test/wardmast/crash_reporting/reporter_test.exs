defmodule Wardmast.CrashReporting.ReporterTest do
  use Wardmast.DataCase, async: false

  alias Wardmast.CrashReporting
  alias Wardmast.CrashReporting.Reporter
  alias Wardmast.CrashReporting.Schema
  alias Wardmast.Settings

  defmodule StubTransport do
    @behaviour Wardmast.CrashReporting.Transport

    @impl true
    def send_report(payload, config) do
      test_pid = Application.get_env(:wardmast, :crash_reporting_test_pid)
      if is_pid(test_pid), do: send(test_pid, {:transport_send, payload, config})

      case Application.get_env(:wardmast, :crash_reporting_test_reply, :ok) do
        fun when is_function(fun, 2) -> fun.(payload, config)
        reply -> reply
      end
    end
  end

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

    pid =
      spawn_link(fn ->
        accept_loop(listen, parent)
      end)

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
        :inet.setopts(sock, packet: :http_bin)
        req = read_http_request(sock, %{headers: [], method: nil, path: nil})
        send(parent, {:stub_http_request, req})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        :gen_tcp.close(sock)
        accept_loop(listen, parent)

      {:error, _} ->
        :ok
    end
  end

  defp read_http_request(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, {:http_request, method, {:abs_path, path}, _}} ->
        read_http_request(sock, %{acc | method: method, path: to_string(path)})

      {:ok, {:http_header, _, name, _, val}} ->
        read_http_request(sock, %{
          acc
          | headers: [{to_string(name), to_string(val)} | acc.headers]
        })

      {:ok, :http_eoh} ->
        :inet.setopts(sock, packet: :raw)

        len =
          Enum.find_value(acc.headers, 0, fn {k, v} ->
            if String.downcase(k) == "content-length", do: String.to_integer(v)
          end)

        body =
          if len > 0 do
            {:ok, data} = :gen_tcp.recv(sock, len, 2_000)
            data
          else
            ""
          end

        Map.put(acc, :body, body)

      _ ->
        acc
    end
  end

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "arbiter-cr-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    reports_dir = Path.join(tmp_dir, "crash-reports")
    state_path = Path.join(tmp_dir, "crash-reporting.json")

    {:ok, _} = Settings.set_crash_reporting_enabled(nil)
    {:ok, _} = Settings.set_crash_reporting_install_id(nil)

    on_exit(fn ->
      File.rm_rf!(tmp_dir)
      Application.delete_env(:wardmast, :crash_reporting_test_pid)
      Application.delete_env(:wardmast, :crash_reporting_test_reply)
    end)

    %{tmp_dir: tmp_dir, reports_dir: reports_dir, state_path: state_path}
  end

  describe "off by default and inert when unconfigured" do
    test "off by default: nothing sent, queued, or resolved over the network until opt-in", ctx do
      port = start_stub_http_server()

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "http://127.0.0.1:#{port}/errors",
        api_key: "fe-test-key",
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path
      )

      reporter = start_supervised!({Reporter, name: :cr_off_test, subscribe?: false})

      refute CrashReporting.enabled?()
      assert :ok = Reporter.enqueue(reporter, %RuntimeError{message: "boom"}, [])
      _ = :sys.get_state(reporter)

      refute_receive {:stub_http_request, _}, 100
      assert Reporter.queue_size(reporter) == 0
      assert File.ls(ctx.reports_dir) in [{:error, :enoent}, {:ok, []}]
    end

    test "with no key configured the feature is inert even if enabled flag is set", ctx do
      port = start_stub_http_server()

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "http://127.0.0.1:#{port}/errors",
        api_key: nil,
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path
      )

      refute CrashReporting.configured?()
      {:ok, _} = Settings.set_crash_reporting_enabled(true)

      reporter = start_supervised!({Reporter, name: :cr_nokey_test, subscribe?: false})
      assert :ok = Reporter.enqueue(reporter, %RuntimeError{message: "boom"}, [])
      _ = :sys.get_state(reporter)

      refute_receive {:stub_http_request, _}, 100
      assert Reporter.queue_size(reporter) == 0
    end
  end

  describe "opt-in sending to stub endpoint and redaction" do
    test "sends sanitized crash report to stub HTTP endpoint after opt-in", ctx do
      port = start_stub_http_server()

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "http://127.0.0.1:#{port}/errors",
        api_key: "fe-test-key",
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path,
        retry_backoff_ms: [0, 0]
      )

      reporter = start_supervised!({Reporter, name: :cr_stub_test, subscribe?: false})
      assert {:ok, install_id} = CrashReporting.opt_in(reporter)
      assert is_binary(install_id) and byte_size(install_id) > 10

      state_json = File.read!(ctx.state_path) |> Jason.decode!()
      assert state_json["enabled"] == true
      assert state_json["install_id"] == install_id

      token = "ghp_1234567890abcdefghijklmnopqrstuvwxyz"
      home_path = "/home/alice/dev/secret-repo"
      repo_name = "acme/secret-repo"
      ticket_text = "Fix critical payroll bug"
      prompt = "You are an autonomous worker prompt"

      stack = [
        {Wardmast.Worker, :perform, [token, home_path, repo_name, ticket_text, prompt],
         [file: ~c"/home/alice/dev/secret-repo/apps/wardmast/lib/wardmast/worker.ex", line: 77]}
      ]

      :ok =
        Reporter.enqueue(
          reporter,
          %RuntimeError{
            message:
              "Crash in #{repo_name} at #{home_path} with #{token} (#{ticket_text}) #{prompt}"
          },
          stack
        )

      assert_receive {:stub_http_request, req}, 2_000
      assert req.method == :POST
      assert req.path == "/errors?api_key=fe-test-key"

      refute req.body =~ token
      refute req.body =~ "/home/alice"
      refute req.body =~ "secret-repo"
      refute req.body =~ ticket_text
      refute req.body =~ prompt

      decoded = Jason.decode!(req.body)
      assert :ok = Schema.validate_payload(decoded)
      assert decoded["namespace"] == "server"
      assert decoded["tags"]["install_id"] == install_id
      assert decoded["tags"]["component"] == "elixir-server"
      assert decoded["error"]["name"] == "RuntimeError"

      assert decoded["error"]["backtrace"] == [
               "Wardmast.Worker.perform/5 (apps/wardmast/lib/wardmast/worker.ex:77)"
             ]

      refute Map.has_key?(decoded["error"], "message")
    end

    test "plain free text raised as RuntimeError never reaches the request body", ctx do
      port = start_stub_http_server()

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "http://127.0.0.1:#{port}/errors",
        api_key: "fe-test-key",
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path
      )

      reporter = start_supervised!({Reporter, name: :cr_free_text_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      :ok =
        Reporter.enqueue(
          reporter,
          %RuntimeError{message: "cannot dispatch Fix payroll for Acme Corp"},
          [{Wardmast.Worker, :perform, 1, [file: ~c"lib/wardmast/worker.ex", line: 9]}]
        )

      assert_receive {:stub_http_request, req}, 2_000
      refute req.body =~ "payroll"
      refute req.body =~ "Acme"
      refute req.body =~ "cannot dispatch"
      decoded = Jason.decode!(req.body)
      assert decoded["error"]["name"] == "RuntimeError"
      refute Map.has_key?(decoded["error"], "message")
      assert [_ | _] = decoded["error"]["backtrace"]
    end
  end

  describe "opting out stops sending and deletes unsent reports" do
    test "opt_out clears pending reports on disk and stops further sends", ctx do
      put_app_env(:wardmast, :crash_reporting_test_pid, self())
      put_app_env(:wardmast, :crash_reporting_test_reply, {:error, :transient})

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: "fe-test-key",
        transport: StubTransport,
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path,
        retry_backoff_ms: [5_000, 5_000]
      )

      reporter = start_supervised!({Reporter, name: :cr_optout_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      # Also simulate an unsent Rust shell panic file on disk
      File.mkdir_p!(ctx.reports_dir)
      shell_panic = Path.join(ctx.reports_dir, "shell-panic-123.json")
      File.write!(shell_panic, ~s({"error":{"name":"RustPanic"}}))

      :ok = Reporter.enqueue(reporter, %RuntimeError{message: "transient failure"}, [])
      assert_receive {:transport_send, _, _}, 2_000

      # Now opt out while report is queued for retry + shell panic file is on disk
      :ok = CrashReporting.opt_out(reporter)
      refute CrashReporting.enabled?()
      assert Reporter.queue_size(reporter) == 0
      refute File.exists?(shell_panic)
      assert File.ls!(ctx.reports_dir) == []

      state_json = File.read!(ctx.state_path) |> Jason.decode!()
      assert state_json["enabled"] == false

      # Subsequent crash is ignored and not queued
      :ok = Reporter.enqueue(reporter, %RuntimeError{message: "after opt out"}, [])
      _ = :sys.get_state(reporter)
      refute_receive {:transport_send, _, _}, 100
      assert Reporter.queue_size(reporter) == 0
    end
  end

  describe "opt-out cancels the in-flight send" do
    test "the running send task is terminated and its report file deleted", ctx do
      test_pid = self()
      put_app_env(:wardmast, :crash_reporting_test_pid, test_pid)

      put_app_env(:wardmast, :crash_reporting_test_reply, fn _payload, _config ->
        send(test_pid, {:in_flight_task, self()})
        Process.sleep(:infinity)
      end)

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: "fe-test-key",
        transport: StubTransport,
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path
      )

      reporter = start_supervised!({Reporter, name: :cr_inflight_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      :ok = Reporter.enqueue(reporter, %KeyError{key: :a}, [])
      assert_receive {:in_flight_task, task_pid}, 2_000
      ref = Process.monitor(task_pid)

      :ok = CrashReporting.opt_out(reporter)

      assert_receive {:DOWN, ^ref, :process, ^task_pid, _reason}, 2_000
      assert File.ls!(ctx.reports_dir) == []
    end
  end

  describe "rate limiting and bounded retries" do
    test "rate limits per install and drops excess reports", ctx do
      put_app_env(:wardmast, :crash_reporting_test_pid, self())
      put_app_env(:wardmast, :crash_reporting_test_reply, :ok)

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: "fe-test-key",
        transport: StubTransport,
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path,
        rate_limit_max: 2,
        rate_limit_window_ms: 60_000
      )

      reporter = start_supervised!({Reporter, name: :cr_rl_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      for i <- 1..5 do
        Reporter.enqueue(reporter, %RuntimeError{message: "err #{i}"}, [])
      end

      assert_receive {:transport_send, _, _}, 2_000
      assert_receive {:transport_send, _, _}, 2_000
      refute_receive {:transport_send, _, _}, 150
    end

    test "drops report after bounded number of retries on persistent failure", ctx do
      put_app_env(:wardmast, :crash_reporting_test_pid, self())
      put_app_env(:wardmast, :crash_reporting_test_reply, {:error, :server_down})

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "https://appsignal-endpoint.net/errors",
        api_key: "fe-test-key",
        transport: StubTransport,
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path,
        max_retries: 2,
        retry_backoff_ms: [0, 0]
      )

      reporter = start_supervised!({Reporter, name: :cr_retry_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      Reporter.enqueue(reporter, %RuntimeError{message: "failing"}, [])

      # Initial attempt + 2 retries = 3 total attempts
      assert_receive {:transport_send, _, _}, 2_000
      assert_receive {:transport_send, _, _}, 2_000
      assert_receive {:transport_send, _, _}, 2_000
      refute_receive {:transport_send, _, _}, 150

      assert Reporter.queue_size(reporter) == 0
      assert File.ls!(ctx.reports_dir) == []
    end
  end

  describe "logger handler captures real server process crashes" do
    test "captures a crashing Task via Erlang :logger without blocking or crashing caller", ctx do
      port = start_stub_http_server()

      put_app_env(:wardmast, :crash_reporting,
        endpoint: "http://127.0.0.1:#{port}/errors",
        api_key: "fe-test-key",
        reports_dir: ctx.reports_dir,
        state_path: ctx.state_path
      )

      reporter = start_supervised!({Reporter, name: :cr_logger_test, subscribe?: false})
      {:ok, _} = CrashReporting.opt_in(reporter)

      handler_id = :"cr_test_handler_#{System.unique_integer([:positive])}"
      :ok = Wardmast.CrashReporting.LoggerHandler.attach(handler_id, reporter: reporter)
      on_exit(fn -> Wardmast.CrashReporting.LoggerHandler.detach(handler_id) end)

      # Trigger an actual OTP Task crash
      {_pid, ref} =
        spawn_monitor(fn ->
          Task.Supervisor.start_child(Wardmast.TaskSupervisor, fn ->
            raise "boom inside task"
          end)
        end)

      assert_receive {:DOWN, ^ref, :process, _, _}, 2_000
      assert_receive {:stub_http_request, req}, 2_000

      decoded = Jason.decode!(req.body)
      assert decoded["error"]["name"] == "RuntimeError"
      refute Map.has_key?(decoded["error"], "message")
      refute req.body =~ "boom inside task"
      assert :ok = Schema.validate_payload(decoded)
    end
  end
end
