defmodule Wardmast.CrashReporting do
  @moduledoc """
  Opt-in, allowlist-only crash reporting to an operator-controlled aggregator
  (AppSignal Public Error API).

  Off by default, and hidden and inert whenever no API key is configured.
  """

  alias Wardmast.BoundaryMode
  alias Wardmast.CrashReporting.Config
  alias Wardmast.CrashReporting.Payload
  alias Wardmast.CrashReporting.Reporter
  alias Wardmast.CrashReporting.Schema
  alias Wardmast.CrashReporting.StateFile
  alias Wardmast.Settings

  @doc "True when an API key and valid endpoint are configured."
  @spec configured?(keyword()) :: boolean()
  def configured?(opts \\ []), do: Config.configured?(opts)

  @doc "True when allowed by boundary mode, configured, AND opted in."
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    BoundaryMode.crash_reporting_allowed?() and configured?(opts) and
      Settings.crash_reporting_enabled?()
  end

  @doc "Opt into crash reporting, ensuring a per-install random ID exists."
  @spec opt_in(GenServer.server()) :: {:ok, String.t()} | {:error, term()}
  def opt_in(reporter \\ Reporter) do
    cfg = Config.get()

    cond do
      not BoundaryMode.crash_reporting_allowed?() ->
        {:error, :boundary_mode}

      Config.configured?(cfg) ->
        with {:ok, install_id} <- Settings.ensure_crash_reporting_install_id(),
             {:ok, true} <- Settings.set_crash_reporting_enabled(true) do
          _ = StateFile.write(cfg.state_path, true, install_id)
          Reporter.sync(reporter, true, install_id)
          {:ok, install_id}
        end

      true ->
        {:error, :not_configured}
    end
  end

  @doc "Opt out immediately: stop sending and delete all unsent reports."
  @spec opt_out(GenServer.server()) :: :ok | {:error, term()}
  def opt_out(reporter \\ Reporter) do
    cfg = Config.get()

    with {:ok, false} <- Settings.set_crash_reporting_enabled(false) do
      install_id = Settings.crash_reporting_install_id()
      _ = StateFile.write(cfg.state_path, false, install_id)
      StateFile.delete_unsent_reports(cfg.reports_dir)
      Reporter.opt_out(reporter)
      :ok
    end
  end

  @doc "Current random per-install ID, or `nil` if not yet generated."
  @spec install_id() :: String.t() | nil
  def install_id, do: Settings.crash_reporting_install_id()

  @doc "Rotate the random per-install ID and sync the shared desktop state file."
  @spec reset_install_id(GenServer.server()) :: {:ok, String.t()} | {:error, term()}
  def reset_install_id(reporter \\ Reporter) do
    cfg = Config.get()

    with {:ok, install_id} <- Settings.reset_crash_reporting_install_id() do
      enabled? = enabled?()
      _ = StateFile.write(cfg.state_path, enabled?, install_id)
      Reporter.sync(reporter, enabled?, install_id)
      {:ok, install_id}
    end
  end

  @doc "Real sanitized example payload matching the published schema v1."
  @spec example_report(keyword()) :: map()
  def example_report(opts \\ []), do: Payload.example(opts)

  @doc "Published schema version string."
  @spec schema_version() :: String.t()
  def schema_version, do: Schema.version()

  @doc "Published Markdown schema document."
  @spec schema_markdown() :: String.t()
  def schema_markdown, do: Schema.markdown()

  @doc "Report an exception asynchronously if opted in and configured."
  @spec report_exception(term(), list(), GenServer.server()) :: :ok
  def report_exception(reason, stacktrace, reporter \\ Reporter) do
    Reporter.enqueue(reporter, reason, stacktrace)
  end
end
