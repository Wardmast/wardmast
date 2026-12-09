defmodule WardmastWeb.AuthLockout do
  @moduledoc """
  Failed-authentication lockout (bd-699lmv). Keyed by a caller-chosen string
  (the plugs use `"ip:<peer>"`). When `WardmastWeb.AuthPolicy.lockout/0` is off
  (the default) nothing is counted or refused.

  A lockout is audited: a `Logger.warning` line and a
  `[:wardmast_web, :auth, :lockout]` telemetry event with
  `%{key:, source:, attempts:, duration:}` metadata.
  """

  use GenServer

  require Logger

  alias WardmastWeb.AuthPolicy

  @table __MODULE__

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set])
    {:ok, nil}
  end

  @doc "Key for a conn's source address."
  @spec source_key(Plug.Conn.t()) :: String.t()
  def source_key(%Plug.Conn{remote_ip: ip}), do: "ip:" <> to_string(:inet.ntoa(ip))

  @doc "Seconds left on a lockout for `key`, or `nil` when not locked out."
  @spec locked?(String.t()) :: pos_integer() | nil
  def locked?(key) do
    with %{} <- AuthPolicy.lockout(),
         [{^key, _failures, until}] when is_integer(until) <- :ets.lookup(@table, key),
         left when left > 0 <- until - now() do
      left
    else
      _ -> nil
    end
  end

  @doc "Record a failed attempt; locks `key` out when the window's budget is spent."
  @spec record_failure(String.t(), keyword()) :: :ok
  def record_failure(key, meta \\ []) do
    case AuthPolicy.lockout() do
      nil ->
        :ok

      %{max_attempts: max, window: window, duration: duration} ->
        t = now()
        failures = [t | recent(key, t - window)]

        if length(failures) >= max do
          :ets.insert(@table, {key, [], t + duration})
          audit(key, length(failures), duration, meta)
        else
          :ets.insert(@table, {key, failures, 0})
        end

        :ok
    end
  end

  @doc "A successful attempt clears the failure count."
  @spec clear(String.t()) :: :ok
  def clear(key) do
    :ets.delete(@table, key)
    :ok
  end

  defp recent(key, cutoff) do
    case :ets.lookup(@table, key) do
      [{^key, failures, _until}] -> Enum.filter(failures, &(&1 > cutoff))
      [] -> []
    end
  end

  defp audit(key, attempts, duration, meta) do
    source = Keyword.get(meta, :source, "unknown")

    Logger.warning(
      "auth lockout: #{key} locked out for #{duration}s after #{attempts} failed attempts (#{source})"
    )

    :telemetry.execute([:wardmast_web, :auth, :lockout], %{count: 1}, %{
      key: key,
      source: source,
      attempts: attempts,
      duration: duration
    })
  end

  defp now, do: System.system_time(:second)
end
