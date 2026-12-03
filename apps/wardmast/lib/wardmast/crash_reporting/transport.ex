defmodule Wardmast.CrashReporting.Transport do
  @moduledoc """
  Behaviour for crash report delivery transports.

  Keeping delivery behind this behaviour allows replacing AppSignal's public
  errors endpoint with another aggregator without changing capture, redaction,
  queueing, or opt-in policy.
  """

  @callback send_report(payload :: map(), config :: map()) ::
              :ok | {:error, {:permanent, term()} | {:transient, term()} | term()}
end
