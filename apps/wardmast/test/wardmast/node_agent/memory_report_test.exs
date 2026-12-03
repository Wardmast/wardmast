defmodule Wardmast.NodeAgent.MemoryReportTest do
  @moduledoc """
  bd-alr3zr (GitHub #1717): the controller was OOMKilled with nothing in its log saying what
  held the memory. `MemoryReport` logs one line a minute that does: the VM's memory classes,
  the cgroup's own figure (what the kubelet kills on), and the biggest processes and tables.
  """
  use ExUnit.Case, async: true

  alias Wardmast.NodeAgent.MemoryReport

  describe "snapshot/1" do
    test "names the memory classes, the counts and the biggest holders" do
      hog = spawn_link(fn -> hold(:binary.copy("x", 5_000_000)) end)
      table = :ets.new(:memory_report_hog, [:public, :named_table])
      for i <- 1..50_000, do: :ets.insert(table, {i, {i, i, i}})

      snap = MemoryReport.snapshot(top: 100_000, cgroup_dir: "/nonexistent")

      assert %{total: total, processes: _, binary: _, ets: _, code: _} = snap.memory
      assert total > 0
      assert snap.process_count > 0
      assert length(MemoryReport.snapshot(top: 3).top_processes) == 3
      assert snap.cgroup == nil

      assert length(snap.top_processes) > 3
      sizes = Enum.map(snap.top_processes, & &1.memory)
      assert sizes == Enum.sort(sizes, :desc)
      assert Enum.all?(snap.top_processes, &is_binary(&1.name))

      assert [%{memory: _} | _] = snap.top_ets
      assert Enum.any?(snap.top_ets, &(&1.name == "memory_report_hog"))
      _ = hog
    end

    test "reads the cgroup's current and max when there is one", %{} do
      dir =
        Path.join(System.tmp_dir!(), "memory_report_cgroup_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "memory.current"), "470810624\n")
      File.write!(Path.join(dir, "memory.max"), "536870912\n")

      assert %{current: 470_810_624, max: 536_870_912} =
               MemoryReport.snapshot(cgroup_dir: dir).cgroup

      File.write!(Path.join(dir, "memory.max"), "max\n")
      assert %{max: nil} = MemoryReport.snapshot(cgroup_dir: dir).cgroup
    end
  end

  describe "format/1" do
    test "is one line in MiB with the cgroup figure and the holders" do
      line = MemoryReport.format(MemoryReport.snapshot(top: 2, cgroup_dir: "/nonexistent"))

      refute line =~ "\n"
      assert line =~ "controller memory:"
      assert line =~ "total="
      assert line =~ "binary="
      assert line =~ "procs="
      assert line =~ "top_processes=["
    end
  end

  describe "the process" do
    defp start_report(opts) do
      me = self()
      log = fn level, text -> send(me, {:logged, level, text}) end

      start_supervised!(
        {MemoryReport, opts ++ [name: nil, interval_ms: 3_600_000, cgroup_dir: "/x", log: log]}
      )
    end

    test "logs a report on each tick, at info" do
      pid = start_report([])
      send(pid, :report)
      assert_receive {:logged, :info, "controller memory:" <> _}, 5_000
    end

    test "logs a warning once the cgroup is past the warn level" do
      pid = start_report(warn_ratio: 0.5, cgroup_dir: cgroup(90, 100))
      send(pid, :report)
      assert_receive {:logged, :warning, "controller memory:" <> _ = text}, 5_000
      assert text =~ "cgroup=0.0/0.0MiB"
    end

    test "stays at info below the warn level" do
      pid = start_report(warn_ratio: 0.9, cgroup_dir: cgroup(10, 100))
      send(pid, :report)
      assert_receive {:logged, :info, _}, 5_000
      refute_received {:logged, :warning, _}
    end

    test "an unlimited cgroup never warns" do
      dir = cgroup(10, 100)
      File.write!(Path.join(dir, "memory.max"), "max\n")
      pid = start_report(warn_ratio: 0.0, cgroup_dir: dir)
      send(pid, :report)
      assert_receive {:logged, :info, text}, 5_000
      assert text =~ "/unlimited"
    end

    test "re-arms its timer: a tick schedules the next" do
      me = self()
      log = fn level, text -> send(me, {:logged, level, text}) end
      start_supervised!({MemoryReport, name: nil, interval_ms: 10, cgroup_dir: "/x", log: log})

      assert_receive {:logged, :info, _}, 2_000
      assert_receive {:logged, :info, _}, 2_000
    end
  end

  defp cgroup(current, max) do
    dir =
      Path.join(System.tmp_dir!(), "memory_report_cgroup_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "memory.current"), "#{current}\n")
    File.write!(Path.join(dir, "memory.max"), "#{max}\n")
    dir
  end

  defp hold(term) do
    receive do
      :stop -> term
    end
  end
end
