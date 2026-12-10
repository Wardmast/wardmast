defmodule Wardmast.CrashReporting.Transport.AppSignal do
  @moduledoc """
  AppSignal Public Error API transport (`POST <endpoint>?api_key=<frontend_key>`).

  Uses `:req` (`Req.post/1`) with short timeouts, no Req-level automatic retries
  (bounded retries are owned by `Wardmast.CrashReporting.Reporter`), and enforces
  AppSignal's 500 KB JSON body ceiling by trimming backtrace frames and/or the
  optional message if needed.
  """

  @behaviour Wardmast.CrashReporting.Transport

  @max_body_bytes 500 * 1024
  @receive_timeout_ms 5_000
  @connect_timeout_ms 5_000

  @impl true
  def send_report(payload, %{endpoint: endpoint, api_key: api_key} = config)
      when is_map(payload) and is_binary(endpoint) and is_binary(api_key) and api_key != "" do
    if Wardmast.BoundaryMode.crash_reporting_allowed?() do
      do_send_report(payload, endpoint, api_key, config)
    else
      {:error, {:permanent, :boundary_mode}}
    end
  end

  def send_report(_payload, _config), do: {:error, {:permanent, :unconfigured}}

  defp do_send_report(payload, endpoint, api_key, config) do
    bounded = enforce_max_size(payload, @max_body_bytes)

    opts =
      [
        url: endpoint,
        params: [api_key: api_key],
        json: bounded,
        headers: [{"content-type", "application/json"}],
        retry: false,
        receive_timeout: @receive_timeout_ms,
        connect_options: [timeout: @connect_timeout_ms]
      ]
      |> Keyword.merge(Map.get(config, :req_options, []))
      |> Keyword.merge(stub_opts(config))

    case Req.post(opts) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status}} when status in 400..499 and status != 429 ->
        {:error, {:permanent, {:http_status, status}}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:transient, {:http_status, status}}}

      {:error, reason} ->
        {:error, {:transient, reason}}
    end
  rescue
    e -> {:error, {:transient, e}}
  end

  @doc false
  @spec enforce_max_size(map(), pos_integer()) :: map()
  def enforce_max_size(payload, max_bytes \\ @max_body_bytes) do
    case Jason.encode(payload) do
      {:ok, json} when byte_size(json) <= max_bytes ->
        payload

      _ ->
        payload
        |> trim_backtrace(10)
        |> maybe_drop_message(max_bytes)
    end
  end

  defp trim_backtrace(%{"error" => err} = payload, limit) when is_map(err) do
    bt = Map.get(err, "backtrace", [])
    %{payload | "error" => Map.put(err, "backtrace", Enum.take(bt, limit))}
  end

  defp trim_backtrace(payload, _limit), do: payload

  defp maybe_drop_message(%{"error" => err} = payload, max_bytes) when is_map(err) do
    case Jason.encode(payload) do
      {:ok, json} when byte_size(json) <= max_bytes -> payload
      _ -> %{payload | "error" => Map.delete(err, "message")}
    end
  end

  defp maybe_drop_message(payload, _max_bytes), do: payload

  defp stub_opts(%{stub: {env_key, stub_name}}) do
    if Application.get_env(:wardmast, env_key, false) do
      [plug: {Req.Test, stub_name}]
    else
      []
    end
  end

  defp stub_opts(_), do: []
end
