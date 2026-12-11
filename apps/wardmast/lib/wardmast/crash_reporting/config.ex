defmodule Wardmast.CrashReporting.Config do
  @moduledoc """
  Runtime configuration for opt-in crash reporting.

  Endpoint and Front-end API key come from `config :wardmast, :crash_reporting`
  (populated at boot from `WARDMAST_CRASH_REPORTING_ENDPOINT` and
  `WARDMAST_CRASH_REPORTING_API_KEY` in `config/runtime.exs`). With no key
  configured, `configured?/1` is `false` and the feature stays hidden and inert.
  """

  alias Wardmast.Config.Paths
  alias Wardmast.CrashReporting.Transport.AppSignal

  @default_endpoint "https://appsignal-endpoint.net/errors"
  @default_rate_limit_max 10
  @default_rate_limit_window_ms 300_000
  @default_max_retries 3
  @default_retry_backoff_ms [1_000, 5_000, 15_000]

  @type t :: %{
          endpoint: String.t(),
          api_key: String.t() | nil,
          transport: module(),
          stub: {atom(), atom()} | nil,
          req_options: keyword(),
          rate_limit_max: pos_integer(),
          rate_limit_window_ms: pos_integer(),
          max_retries: non_neg_integer(),
          retry_backoff_ms: [non_neg_integer()],
          reports_dir: String.t(),
          state_path: String.t(),
          auto_attach: boolean(),
          read_persisted_state?: boolean(),
          subscribe?: boolean()
        }

  @doc "Default AppSignal public errors endpoint."
  @spec default_endpoint() :: String.t()
  def default_endpoint, do: @default_endpoint

  @doc "Resolve the current crash reporting configuration, merged with `overrides`."
  @spec get(keyword()) :: t()
  def get(overrides \\ []) when is_list(overrides) do
    env_cfg = Application.get_env(:wardmast, :crash_reporting, [])
    merged = Keyword.merge(env_cfg, overrides)

    endpoint =
      Keyword.get(merged, :endpoint) ||
        Wardmast.Env.get("WARDMAST_CRASH_REPORTING_ENDPOINT") ||
        @default_endpoint

    api_key =
      Keyword.get(merged, :api_key) ||
        Wardmast.Env.get("WARDMAST_CRASH_REPORTING_API_KEY")

    %{
      endpoint: normalize_blank(endpoint) || @default_endpoint,
      api_key: normalize_blank(api_key),
      transport: Keyword.get(merged, :transport, AppSignal),
      stub: Keyword.get(merged, :stub),
      req_options: Keyword.get(merged, :req_options, []),
      rate_limit_max: Keyword.get(merged, :rate_limit_max, @default_rate_limit_max),
      rate_limit_window_ms:
        Keyword.get(merged, :rate_limit_window_ms, @default_rate_limit_window_ms),
      max_retries: Keyword.get(merged, :max_retries, @default_max_retries),
      retry_backoff_ms: Keyword.get(merged, :retry_backoff_ms, @default_retry_backoff_ms),
      reports_dir: Keyword.get_lazy(merged, :reports_dir, &Paths.crash_reports_dir/0),
      state_path: Keyword.get_lazy(merged, :state_path, &Paths.crash_reporting_state_path/0),
      auto_attach: Keyword.get(merged, :auto_attach, true),
      read_persisted_state?: Keyword.get(merged, :read_persisted_state?, true),
      subscribe?: Keyword.get(merged, :subscribe?, true)
    }
  end

  @doc """
  True only when an API key and a valid endpoint are configured: `https://`,
  or plain `http://` for a loopback host only.
  When false, crash reporting is hidden from the UI and completely inert.
  """
  @spec configured?(t() | keyword()) :: boolean()
  def configured?(cfg \\ [])
  def configured?(opts) when is_list(opts), do: opts |> get() |> configured?()

  def configured?(%{api_key: api_key, endpoint: endpoint}) do
    is_binary(api_key) and api_key != "" and valid_endpoint?(endpoint)
  end

  def configured?(_), do: false

  # https for any host; plain http only for loopback (local stub/collector).
  defp valid_endpoint?(endpoint) when is_binary(endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> true
      %URI{scheme: "http", host: host} when is_binary(host) and host != "" -> loopback?(host)
      _ -> false
    end
  end

  defp valid_endpoint?(_), do: false

  defp loopback?("localhost"), do: true

  defp loopback?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  defp normalize_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_blank(_), do: nil
end
