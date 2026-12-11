defmodule Wardmast.CrashReporting.Reporter do
  @moduledoc """
  Asynchronous, rate-limited, bounded-retry crash report delivery GenServer.

  Invariants:
    * **Off by default / inert when unconfigured:** refuses to queue, persist,
      or dispatch anything unless both a configured API key and explicit
      opt-in (`enabled == true`) are in force.
    * **Immediate opt-out:** clears the in-memory queue, cancels retries, flips
      the lock-free active flag to `false`, and deletes all unsent report files
      from disk.
    * **Non-blocking & crash-safe:** dispatches HTTP sends under
      `Wardmast.TaskSupervisor` via `async_nolink/2`.
    * **Rate-limited per install:** sliding-window cap prevents crash loops from
      flooding the aggregator.
    * **Bounded retries:** drops and deletes a report after `max_retries`.
  """

  use GenServer

  alias Wardmast.BoundaryMode
  alias Wardmast.CrashReporting.Config
  alias Wardmast.CrashReporting.LoggerHandler
  alias Wardmast.CrashReporting.Payload
  alias Wardmast.CrashReporting.StateFile
  alias Wardmast.Settings

  @active_table :wardmast_crash_reporting_active
  @max_queue_size 50
  # Re-read workspace/repo names this often so one added after boot is known.
  @context_refresh_ms 60_000

  defstruct [
    :name,
    :config,
    :enabled?,
    :install_id,
    :active?,
    :subscribe?,
    :attached?,
    queue: :queue.new(),
    in_flight: nil,
    retry_timer: nil,
    context_timer: nil,
    send_timestamps: []
  ]

  # ---- Client API -----------------------------------------------------------

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @doc "Fast lock-free check whether `server` is currently configured and opted in."
  @spec active?(GenServer.server()) :: boolean()
  def active?(server \\ __MODULE__) do
    active_ets?(server) and BoundaryMode.crash_reporting_allowed?()
  end

  defp active_ets?(server) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         tid when tid != :undefined <- :ets.whereis(@active_table) do
      case :ets.lookup(tid, pid) do
        [{_, true}] -> true
        _ -> false
      end
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  @doc "Enqueue a crash for asynchronous sanitization and delivery. No-op unless active."
  @spec enqueue(GenServer.server(), term(), list()) :: :ok
  def enqueue(server \\ __MODULE__, reason, stacktrace) do
    if active?(server) do
      GenServer.cast(server, {:enqueue, reason, stacktrace, System.os_time(:second)})
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Sync opt-in/install_id state immediately."
  @spec sync(GenServer.server(), boolean(), String.t() | nil) :: :ok
  def sync(server \\ __MODULE__, enabled?, install_id) when is_boolean(enabled?) do
    GenServer.call(server, {:sync, enabled?, install_id})
  catch
    :exit, _ -> :ok
  end

  @doc "Stop sending immediately and delete all unsent reports."
  @spec opt_out(GenServer.server()) :: :ok
  def opt_out(server \\ __MODULE__) do
    GenServer.call(server, :opt_out)
  catch
    :exit, _ -> :ok
  end

  @doc "Current number of queued reports (for tests/diagnostics)."
  @spec queue_size(GenServer.server()) :: non_neg_integer()
  def queue_size(server \\ __MODULE__) do
    GenServer.call(server, :queue_size)
  end

  # ---- Server callbacks -----------------------------------------------------

  @impl true
  def init(opts) do
    ensure_active_table()
    name = Keyword.get(opts, :name, __MODULE__)
    config_overrides = Keyword.get(opts, :config, [])
    config = Config.get(config_overrides)
    subscribe? = Keyword.get(opts, :subscribe?, config.subscribe?)

    if subscribe? do
      Phoenix.PubSub.subscribe(Wardmast.PubSub, Settings.topic())
    end

    {enabled?, install_id} =
      if config.read_persisted_state? do
        {Settings.crash_reporting_enabled?(), Settings.crash_reporting_install_id()}
      else
        {false, nil}
      end

    active? = reporter_active?(enabled?, config)
    set_active_flag(active?)

    if config.read_persisted_state? do
      _ = StateFile.write(config.state_path, enabled?, install_id)
      if not enabled?, do: StateFile.delete_unsent_reports(config.reports_dir)
      refresh_sensitive_context()
    end

    attached? =
      if config.auto_attach and name == __MODULE__ do
        LoggerHandler.attach() == :ok
      else
        false
      end

    state = %__MODULE__{
      name: name,
      config: config,
      enabled?: enabled?,
      install_id: install_id,
      active?: active?,
      subscribe?: subscribe?,
      attached?: attached?
    }

    state = if active?, do: load_persisted_reports(state), else: state
    state = schedule_context_refresh(state)
    {:ok, maybe_dispatch(state)}
  end

  @impl true
  def terminate(_reason, state) do
    delete_active_flag()

    if state.attached? do
      LoggerHandler.detach()
    end

    :ok
  end

  @impl true
  def handle_cast({:enqueue, reason, stacktrace, timestamp}, state) do
    config = current_config(state)
    active? = reporter_active?(state.enabled?, config)
    set_active_flag(active?)

    if active? do
      now_ms = System.monotonic_time(:millisecond)
      {allowed?, timestamps} = check_rate_limit(state.send_timestamps, now_ms, config)

      if allowed? do
        payload =
          Payload.build(
            %{reason: reason, stacktrace: stacktrace, timestamp: timestamp},
            install_id: state.install_id
          )

        state =
          %{state | config: config, active?: true, send_timestamps: timestamps}
          |> enqueue_item(payload)
          |> maybe_dispatch()

        {:noreply, state}
      else
        {:noreply, %{state | config: config, active?: true, send_timestamps: timestamps}}
      end
    else
      {:noreply, %{state | config: config, active?: false}}
    end
  end

  @impl true
  def handle_call({:sync, enabled?, install_id}, _from, state) do
    config = current_config(state)
    active? = reporter_active?(enabled?, config)
    set_active_flag(active?)
    _ = StateFile.write(config.state_path, enabled?, install_id)

    state = %{
      state
      | config: config,
        enabled?: enabled?,
        install_id: install_id,
        active?: active?
    }

    state =
      if active? do
        refresh_context_if_persisted(state)
        maybe_dispatch(state)
      else
        clear_pending(state)
      end

    {:reply, :ok, state}
  end

  def handle_call(:opt_out, _from, state) do
    config = current_config(state)
    set_active_flag(false)
    _ = StateFile.write(config.state_path, false, state.install_id)

    state =
      %{state | config: config, enabled?: false, active?: false}
      |> clear_pending()

    {:reply, :ok, state}
  end

  def handle_call(:queue_size, _from, state) do
    {:reply, :queue.len(state.queue), state}
  end

  @impl true
  def handle_info({:installation_settings_changed, field}, state)
      when field in [:crash_reporting_enabled, :crash_reporting_install_id, :boundary_mode] do
    enabled? = Settings.crash_reporting_enabled?()
    install_id = Settings.crash_reporting_install_id()
    config = current_config(state)
    active? = reporter_active?(enabled?, config)
    set_active_flag(active?)

    _ =
      StateFile.write(
        config.state_path,
        enabled? and BoundaryMode.crash_reporting_allowed?(),
        install_id
      )

    state = %{
      state
      | config: config,
        enabled?: enabled?,
        install_id: install_id,
        active?: active?
    }

    state =
      if active? do
        refresh_context_if_persisted(state)
        maybe_dispatch(state)
      else
        clear_pending(state)
      end

    {:noreply, state}
  end

  def handle_info({:installation_settings_changed, _field}, state), do: {:noreply, state}

  def handle_info(:refresh_context, state) do
    if state.active?, do: refresh_context_if_persisted(state)
    {:noreply, schedule_context_refresh(%{state | context_timer: nil})}
  end

  def handle_info(:retry_dispatch, state) do
    {:noreply, maybe_dispatch(%{state | retry_timer: nil})}
  end

  def handle_info({ref, result}, %{in_flight: %{ref: ref} = item} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, handle_delivery_result(%{state | in_flight: nil}, item, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{in_flight: %{ref: ref} = item} = state) do
    {:noreply,
     handle_delivery_result(%{state | in_flight: nil}, item, {:error, {:transient, reason}})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ---- Internals ------------------------------------------------------------

  defp current_config(state) do
    # Re-read config env on sync/enqueue so runtime/test overrides take effect.
    Config.get(
      reports_dir: state.config.reports_dir,
      state_path: state.config.state_path,
      auto_attach: state.config.auto_attach,
      read_persisted_state?: state.config.read_persisted_state?,
      subscribe?: state.config.subscribe?
    )
  end

  defp enqueue_item(state, payload) do
    if :queue.len(state.queue) >= @max_queue_size do
      state
    else
      path = persist_report(state.config.reports_dir, payload)
      item = %{payload: payload, path: path, attempts: 0}
      %{state | queue: :queue.in(item, state.queue)}
    end
  end

  defp persist_report(reports_dir, payload) do
    File.mkdir_p!(reports_dir)
    name = "server-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}.json"
    path = Path.join(reports_dir, name)
    File.write!(path, Jason.encode!(payload))
    _ = File.chmod(path, 0o600)
    path
  rescue
    _ -> nil
  end

  defp delete_report_file(nil), do: :ok
  defp delete_report_file(path), do: _ = File.rm(path)

  defp clear_pending(state) do
    if state.retry_timer, do: Process.cancel_timer(state.retry_timer)

    state.queue
    |> :queue.to_list()
    |> Enum.each(&delete_report_file(&1.path))

    cancel_in_flight(state.in_flight)
    StateFile.delete_unsent_reports(state.config.reports_dir)

    %{state | queue: :queue.new(), retry_timer: nil, in_flight: nil}
  end

  # Opt-out must stop a send that is already on the wire: kill the task so it
  # cannot complete after the user withdrew consent, and drop its report file.
  defp cancel_in_flight(nil), do: :ok

  defp cancel_in_flight(%{ref: ref, pid: pid, path: path}) do
    Process.demonitor(ref, [:flush])
    _ = Task.Supervisor.terminate_child(Wardmast.TaskSupervisor, pid)
    delete_report_file(path)
  end

  defp load_persisted_reports(state) do
    case File.ls(state.config.reports_dir) do
      {:ok, entries} ->
        items =
          entries
          |> Enum.filter(&(String.starts_with?(&1, "server-") and String.ends_with?(&1, ".json")))
          |> Enum.sort()
          |> Enum.take(@max_queue_size)
          |> Enum.flat_map(fn name ->
            path = Path.join(state.config.reports_dir, name)

            with {:ok, raw} <- File.read(path),
                 {:ok, payload} when is_map(payload) <- Jason.decode(raw) do
              [%{payload: payload, path: path, attempts: 0}]
            else
              _ ->
                delete_report_file(path)
                []
            end
          end)

        %{state | queue: :queue.from_list(items)}

      _ ->
        state
    end
  end

  defp reporter_active?(enabled?, config) do
    enabled? and Config.configured?(config) and BoundaryMode.crash_reporting_allowed?()
  end

  defp maybe_dispatch(%{active?: false} = state), do: state
  defp maybe_dispatch(%{in_flight: %{}} = state), do: state
  defp maybe_dispatch(%{retry_timer: timer} = state) when is_reference(timer), do: state

  defp maybe_dispatch(state) do
    if BoundaryMode.crash_reporting_allowed?() do
      do_maybe_dispatch(state)
    else
      set_active_flag(false)
      clear_pending(%{state | active?: false})
    end
  end

  defp do_maybe_dispatch(state) do
    case :queue.out(state.queue) do
      {:empty, _} ->
        state

      {{:value, item}, rest} ->
        config = state.config

        task =
          Task.Supervisor.async_nolink(Wardmast.TaskSupervisor, fn ->
            config.transport.send_report(item.payload, config)
          end)

        in_flight = item |> Map.put(:ref, task.ref) |> Map.put(:pid, task.pid)
        %{state | queue: rest, in_flight: in_flight}
    end
  end

  defp handle_delivery_result(%{active?: false} = state, item, _result) do
    delete_report_file(item.path)
    state
  end

  defp handle_delivery_result(state, item, :ok) do
    delete_report_file(item.path)
    maybe_dispatch(state)
  end

  defp handle_delivery_result(state, item, {:error, {:permanent, _reason}}) do
    delete_report_file(item.path)
    maybe_dispatch(state)
  end

  defp handle_delivery_result(state, item, {:error, _reason}) do
    next_attempts = item.attempts + 1

    if next_attempts <= state.config.max_retries do
      delay = retry_delay_ms(state.config.retry_backoff_ms, item.attempts)
      requeued = %{item | attempts: next_attempts} |> Map.drop([:ref, :pid])
      queue = :queue.in_r(requeued, state.queue)
      timer = Process.send_after(self(), :retry_dispatch, delay)
      %{state | queue: queue, retry_timer: timer}
    else
      delete_report_file(item.path)
      maybe_dispatch(state)
    end
  end

  defp retry_delay_ms([], _attempt), do: 0

  defp retry_delay_ms(backoffs, attempt) when is_list(backoffs) do
    Enum.at(backoffs, attempt) || List.last(backoffs) || 0
  end

  defp check_rate_limit(timestamps, now_ms, config) do
    cutoff = now_ms - config.rate_limit_window_ms
    recent = Enum.filter(timestamps, &(&1 > cutoff))

    if length(recent) < config.rate_limit_max do
      {true, [now_ms | recent]}
    else
      {false, recent}
    end
  end

  defp ensure_active_table do
    case :ets.whereis(@active_table) do
      :undefined ->
        :ets.new(@active_table, [:named_table, :public, :set, read_concurrency: true])

      tid ->
        tid
    end
  rescue
    ArgumentError -> :ets.whereis(@active_table)
  end

  defp set_active_flag(active?) do
    ensure_active_table()
    :ets.insert(@active_table, {self(), active?})
    :ok
  rescue
    _ -> :ok
  end

  defp delete_active_flag do
    case :ets.whereis(@active_table) do
      :undefined -> :ok
      tid -> :ets.delete(tid, self())
    end

    :ok
  rescue
    _ -> :ok
  end

  defp schedule_context_refresh(%{config: %{read_persisted_state?: true}} = state) do
    timer = Process.send_after(self(), :refresh_context, @context_refresh_ms)
    %{state | context_timer: timer}
  end

  defp schedule_context_refresh(state), do: state

  defp refresh_context_if_persisted(%{config: %{read_persisted_state?: true}}),
    do: refresh_sensitive_context()

  defp refresh_context_if_persisted(_state), do: :ok

  # Populate known workspace/repo names so Sanitizer drops messages carrying them.
  defp refresh_sensitive_context do
    tid =
      case :ets.whereis(:wardmast_crash_reporting_context) do
        :undefined ->
          :ets.new(:wardmast_crash_reporting_context, [
            :named_table,
            :public,
            :set,
            read_concurrency: true
          ])

        existing ->
          existing
      end

    strings =
      case Ash.read(Wardmast.Tasks.Workspace) do
        {:ok, workspaces} ->
          Enum.flat_map(workspaces, fn ws ->
            paths = Map.values(ws.repo_paths || %{})
            basenames = Enum.map(paths, &Path.basename/1)
            [ws.name, ws.tracker_project | paths ++ basenames]
          end)
          |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 3))
          |> Enum.uniq()

        _ ->
          []
      end

    :ets.insert(tid, {:sensitive_strings, strings})
    :ok
  rescue
    _ -> :ok
  end
end
