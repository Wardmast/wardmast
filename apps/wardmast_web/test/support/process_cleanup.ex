defmodule WardmastWeb.Test.ProcessCleanup do
  @moduledoc """
  Teardown helpers for processes that may stop themselves mid-test.

  A Watchdog (or similar) that has merged its PR terminates on its own. The
  usual `if Process.alive?(pid), do: GenServer.stop(pid)` cleanup is a
  check-then-act race against that: the pid can exit between the two calls and
  `GenServer.stop/3` then exits with `:noproc`, failing the test from its
  `on_exit` callback (the `watchdog_baseline_carry_test` and
  `watchdog_ci_rerun_cap_test` flakes). `apps/wardmast/test/wardmast/test_support/
  no_bare_alive_stop_test.exs` keeps the bare shape from coming back.
  """

  @default_timeout 5_000

  @doc """
  Stop `pid` and wait until it is down. Returns `:ok` whether this call stopped
  it or it had already exited on its own — the postcondition ("the process is
  gone") is all a teardown needs.

  Tolerated: `:noproc`, and the process exiting normally (`:normal`,
  `:shutdown`, `{:shutdown, _}`) while the stop is in flight. Still raised: a
  stop `:timeout`, and a crash (any other exit reason), so a real failure is
  not swallowed.
  """
  @spec stop(pid() | nil, term(), timeout()) :: :ok
  def stop(pid, reason \\ :normal, timeout \\ @default_timeout)

  def stop(nil, _reason, _timeout), do: :ok

  def stop(pid, reason, timeout) when is_pid(pid) do
    ref = Process.monitor(pid)

    try do
      GenServer.stop(pid, reason, timeout)
    catch
      :exit, exit_reason ->
        unless tolerated?(exit_reason), do: exit(exit_reason)
    end

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        exit({:timeout, {__MODULE__, :stop, [pid]}})
    end
  end

  defp tolerated?(:noproc), do: true
  defp tolerated?({:noproc, _}), do: true
  defp tolerated?(:normal), do: true
  defp tolerated?({:normal, _}), do: true
  defp tolerated?(:shutdown), do: true
  defp tolerated?({:shutdown, _}), do: true
  defp tolerated?(_), do: false
end
