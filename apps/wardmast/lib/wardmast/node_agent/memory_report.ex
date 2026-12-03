defmodule Wardmast.NodeAgent.MemoryReport do
  @moduledoc """
  One log line a minute saying what the node controller's memory is made of
  (bd-alr3zr, GitHub #1717: the k8s controller was OOMKilled at 512Mi and nothing in its
  log said what held the memory).

      controller memory: cgroup=212.0/1024.0MiB total=148.0MiB processes=21.0MiB binary=34.0MiB ets=9.0MiB
      code=31.0MiB system=60.0MiB atom=1.0MiB procs=412 ports=87 top_processes=[...] top_ets=[...]

    * **`cgroup`** is `memory.current` over `memory.max` of the container's cgroup: the number
      the kubelet's OOM kill is made of, and it counts what the VM's own `total` does not (the
      allocators' free carriers, page cache, the sidecar-free rest of the container). A gap
      between it and `total` is the allocator, not a leak in Elixir terms.
    * **`total`, `processes`, `binary`, `ets`, `code`, `system`, `atom`** are `:erlang.memory/0`
      in MiB: whether it is process heaps, refc binaries (a TLS or HTTP relay that has not been
      garbage collected), tables or code that grows.
    * **`top_processes`** and **`top_ets`** name the biggest holders (a registered name, else the
      initial call), with their memory in MiB, message queue and (processes) the binaries they
      reference.

  The line is `info`; it becomes a `warning` once the cgroup is past `:warn_ratio` (default
  0.7) of its limit, so a controller closing in on its limit says so while it still can.
  Options: `:interval_ms` (60 s), `:top` (5), `:warn_ratio`, `:cgroup_dir`
  (`/sys/fs/cgroup`), `:log` (`fun(level, text)`, for tests), `:name` (default the module; `nil` for none).
  """

  use GenServer

  require Logger

  @interval_ms 60_000
  @top 5
  @warn_ratio 0.7
  @cgroup_dir "/sys/fs/cgroup"
  @mib 1_048_576

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  The measurements: `%{memory:, process_count:, port_count:, cgroup:, top_processes:, top_ets:}`.
  `cgroup` is `%{current:, max:}` (`max: nil` for an unlimited cgroup) or `nil` when the
  cgroup files cannot be read.
  """
  @spec snapshot(keyword()) :: map()
  def snapshot(opts \\ []) do
    top = Keyword.get(opts, :top, @top)

    %{
      memory: Map.new(:erlang.memory()),
      process_count: :erlang.system_info(:process_count),
      port_count: :erlang.system_info(:port_count),
      cgroup: cgroup(Keyword.get(opts, :cgroup_dir, @cgroup_dir)),
      top_processes: top_processes(top),
      top_ets: top_ets(top)
    }
  end

  @doc "The one-line form of a `snapshot/1`."
  @spec format(map()) :: String.t()
  def format(snap) do
    m = snap.memory

    classes =
      Enum.map_join([:total, :processes, :binary, :ets, :code, :system, :atom], " ", fn key ->
        "#{key}=#{mib(m[key])}MiB"
      end)

    [
      "controller memory:",
      cgroup_text(snap.cgroup),
      classes,
      "procs=#{snap.process_count} ports=#{snap.port_count}",
      "top_processes=[" <> Enum.map_join(snap.top_processes, ", ", &process_text/1) <> "]",
      "top_ets=[" <> Enum.map_join(snap.top_ets, ", ", &ets_text/1) <> "]"
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  # ---- server ----------------------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      opts: Keyword.take(opts, [:top, :cgroup_dir]),
      warn_ratio: Keyword.get(opts, :warn_ratio, @warn_ratio),
      log: Keyword.get(opts, :log, fn level, text -> Logger.log(level, text) end)
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:report, state) do
    snap = snapshot(state.opts)
    level = if warn?(snap.cgroup, state.warn_ratio), do: :warning, else: :info
    state.log.(level, format(snap))
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(%{interval_ms: ms}), do: Process.send_after(self(), :report, ms)

  defp warn?(%{current: current, max: max}, ratio) when is_integer(max) and max > 0,
    do: current / max >= ratio

  defp warn?(_cgroup, _ratio), do: false

  # ---- measuring ---------------------------------------------------------------------

  defp cgroup(dir) do
    case read_int(Path.join(dir, "memory.current")) do
      {:ok, current} ->
        max =
          case read_int(Path.join(dir, "memory.max")) do
            {:ok, max} -> max
            :error -> nil
          end

        %{current: current, max: max}

      :error ->
        nil
    end
  end

  # `memory.max` reads `max` when unlimited, which is not an integer: nil.
  defp read_int(path) do
    with {:ok, text} <- File.read(path),
         {n, _} <- Integer.parse(String.trim(text)) do
      {:ok, n}
    else
      _ -> :error
    end
  end

  defp top_processes(n) do
    Process.list()
    |> Enum.flat_map(fn pid ->
      case Process.info(pid, [
             :memory,
             :message_queue_len,
             :registered_name,
             :initial_call,
             :binary
           ]) do
        nil -> []
        info -> [process_entry(info)]
      end
    end)
    |> Enum.sort_by(& &1.memory, :desc)
    |> Enum.take(n)
  end

  defp process_entry(info) do
    %{
      name: process_name(info[:registered_name], info[:initial_call]),
      memory: info[:memory],
      queue: info[:message_queue_len],
      binary: info[:binary] |> Enum.map(fn {_id, size, _refs} -> size end) |> Enum.sum()
    }
  end

  defp process_name([], {m, f, a}), do: "#{inspect(m)}.#{f}/#{a}"
  defp process_name(name, _initial) when is_atom(name), do: inspect(name)

  defp top_ets(n) do
    word = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.flat_map(fn table ->
      case :ets.info(table, :memory) do
        :undefined -> []
        words -> [%{name: ets_name(table), memory: words * word, size: :ets.info(table, :size)}]
      end
    end)
    |> Enum.sort_by(& &1.memory, :desc)
    |> Enum.take(n)
  end

  defp ets_name(table) when is_atom(table), do: Atom.to_string(table)
  defp ets_name(table), do: inspect(table)

  # ---- formatting --------------------------------------------------------------------

  defp cgroup_text(nil), do: ""
  defp cgroup_text(%{current: c, max: nil}), do: "cgroup=#{mib(c)}MiB/unlimited"
  defp cgroup_text(%{current: c, max: max}), do: "cgroup=#{mib(c)}/#{mib(max)}MiB"

  defp process_text(p),
    do: "#{p.name} #{mib(p.memory)}MiB bin=#{mib(p.binary)}MiB q=#{p.queue}"

  defp ets_text(t), do: "#{t.name} #{mib(t.memory)}MiB n=#{t.size}"

  defp mib(bytes), do: Float.round(bytes / @mib, 1)
end
