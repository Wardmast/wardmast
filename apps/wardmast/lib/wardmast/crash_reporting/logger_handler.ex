defmodule Wardmast.CrashReporting.LoggerHandler do
  @moduledoc """
  Erlang `:logger` handler that forwards OTP process, GenServer, Task, and
  Phoenix request crashes to `Wardmast.CrashReporting.Reporter`.

  Fast-path safety:
    * Checks the lock-free active flag (`Reporter.active?/1`) *before* doing any
      sanitization, allocation, or `GenServer.cast/2`. When opted out or
      unconfigured, returns `:ok` immediately.
    * Ignores events originating from `Wardmast.CrashReporting` itself so a
      bug here can never recurse.
    * Wrapped in `try/rescue/catch` so it never crashes the logger or caller.
  """

  alias Wardmast.CrashReporting.Reporter

  @default_handler_id :wardmast_crash_reporting

  @doc "Attach the `:logger` handler."
  @spec attach(atom(), keyword()) :: :ok | {:error, term()}
  def attach(handler_id \\ @default_handler_id, opts \\ []) do
    reporter = Keyword.get(opts, :reporter, Reporter)

    config = %{
      level: :error,
      config: %{reporter: reporter}
    }

    case :logger.add_handler(handler_id, __MODULE__, config) do
      :ok -> :ok
      {:error, {:already_exist, ^handler_id}} -> :ok
      other -> other
    end
  end

  @doc "Detach the `:logger` handler."
  @spec detach(atom()) :: :ok | {:error, term()}
  def detach(handler_id \\ @default_handler_id) do
    case :logger.remove_handler(handler_id) do
      :ok -> :ok
      {:error, {:not_found, ^handler_id}} -> :ok
      other -> other
    end
  end

  @doc false
  def adding_handler(config), do: {:ok, config}

  @doc false
  def removing_handler(_config), do: :ok

  @doc false
  def changing_config(_set_or_update, _old, new), do: {:ok, new}

  @doc false
  def log(%{level: :error, meta: meta} = event, %{config: %{reporter: reporter}}) do
    if Reporter.active?(reporter) and not self_origin?(meta) do
      case extract_crash(event) do
        {:ok, reason, stacktrace} ->
          unless crash_reporting_stack?(stacktrace) do
            Reporter.enqueue(reporter, reason, stacktrace)
          end

        :ignore ->
          :ok
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def log(_event, _config), do: :ok

  defp self_origin?(%{crash_reporting_internal: true}), do: true
  defp self_origin?(%{mfa: {mod, _, _}}), do: crash_reporting_module?(mod)
  defp self_origin?(_), do: false

  defp crash_reporting_stack?(stack) when is_list(stack) do
    Enum.any?(stack, fn
      {mod, _, _, _} -> crash_reporting_module?(mod)
      _ -> false
    end)
  end

  defp crash_reporting_stack?(_), do: false

  @internal_modules [
    Wardmast.CrashReporting,
    Wardmast.CrashReporting.Config,
    Wardmast.CrashReporting.LoggerHandler,
    Wardmast.CrashReporting.Payload,
    Wardmast.CrashReporting.Reporter,
    Wardmast.CrashReporting.Sanitizer,
    Wardmast.CrashReporting.Schema,
    Wardmast.CrashReporting.StateFile,
    Wardmast.CrashReporting.Transport.AppSignal
  ]

  defp crash_reporting_module?(mod) when is_atom(mod), do: mod in @internal_modules
  defp crash_reporting_module?(_), do: false

  defp extract_crash(%{meta: %{crash_reason: {reason, stacktrace}}})
       when is_list(stacktrace) do
    {:ok, reason, stacktrace}
  end

  defp extract_crash(%{meta: %{crash_reason: reason}}) when not is_nil(reason) do
    {:ok, reason, []}
  end

  defp extract_crash(%{msg: {:report, %{label: {:proc_lib, :crash}, report: [info | _]}}})
       when is_list(info) do
    case Keyword.get(info, :error_info) do
      {_kind, reason, stacktrace} when is_list(stacktrace) -> {:ok, reason, stacktrace}
      _ -> :ignore
    end
  end

  defp extract_crash(%{msg: {:report, %{label: {:gen_server, :terminate}, reason: reason}}}) do
    case reason do
      {r, stack} when is_list(stack) -> {:ok, r, stack}
      r -> {:ok, r, []}
    end
  end

  defp extract_crash(_), do: :ignore
end
