defmodule Wardmast.Test.ProcessCleanupTest do
  use ExUnit.Case, async: true

  alias Wardmast.Test.ProcessCleanup

  defmodule Slow do
    @moduledoc false
    use GenServer
    def init(_), do: {:ok, nil}
    def terminate(_reason, _state), do: Process.sleep(:infinity)
  end

  defmodule Crashy do
    @moduledoc false
    use GenServer
    def init(_), do: {:ok, nil}
    def terminate(_reason, _state), do: exit(:boom)
  end

  test "stops a live process" do
    {:ok, pid} = Agent.start(fn -> 1 end)
    assert :ok = ProcessCleanup.stop(pid)
    refute Process.alive?(pid)
  end

  test "tolerates a process that is already gone (noproc)" do
    {:ok, pid} = Agent.start(fn -> 1 end)
    ref = Process.monitor(pid)
    Agent.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert :ok = ProcessCleanup.stop(pid)
  end

  test "tolerates nil" do
    assert :ok = ProcessCleanup.stop(nil)
  end

  test "still fails on a stop timeout" do
    {:ok, pid} = GenServer.start(Slow, nil)
    Process.flag(:trap_exit, true)
    assert {:timeout, _} = catch_exit(ProcessCleanup.stop(pid, :normal, 50))
    Process.exit(pid, :kill)
  end

  test "still fails on a crash during stop" do
    {:ok, pid} = GenServer.start(Crashy, nil)
    assert catch_exit(ProcessCleanup.stop(pid, :normal, 1_000)) != nil
  end
end
