defmodule WardmastWeb.AuthPolicy do
  @moduledoc """
  Configurable session / token / lockout policy (bd-699lmv).

  Every knob defaults to today's behaviour: a 7-day dashboard session, no idle
  timeout, no lockout, no banner. Each is read from
  `config :wardmast_web, WardmastWeb.AuthPolicy, ...` first, then from an
  environment variable (seconds unless noted):

  | Config key | Env var | Meaning |
  |---|---|---|
  | `:idle_timeout` | `WARDMAST_SESSION_IDLE_TIMEOUT` | dashboard session rejected after this long without a request (default: off) |
  | `:max_age` | `WARDMAST_SESSION_MAX_AGE` | absolute dashboard session lifetime (default 604800 = 7 days) |
  | `:lockout_max_attempts` | `WARDMAST_AUTH_LOCKOUT_MAX_ATTEMPTS` | failed attempts in the window that trigger a lockout (default: off) |
  | `:lockout_window` | `WARDMAST_AUTH_LOCKOUT_WINDOW` | counting window (default 300) |
  | `:lockout_duration` | `WARDMAST_AUTH_LOCKOUT_DURATION` | lockout length (default 900) |
  | `:banner` | `WARDMAST_LOGIN_BANNER` | system-use notice shown before sign-in (default: none) |
  """

  # `token.default_ttl` lives with the token TTLs: `config :wardmast, Wardmast.MCP,
  # token_default_ttl:` / `WARDMAST_TOKEN_DEFAULT_TTL` (see `Wardmast.MCP.max_age/0`).
  @default_max_age 7 * 86_400
  @default_window 300
  @default_duration 900

  @doc "Idle timeout in seconds, or `nil` when disabled."
  @spec idle_timeout() :: pos_integer() | nil
  def idle_timeout, do: positive(:idle_timeout, "WARDMAST_SESSION_IDLE_TIMEOUT", nil)

  @doc "Absolute dashboard session lifetime in seconds."
  @spec max_age() :: pos_integer()
  def max_age, do: positive(:max_age, "WARDMAST_SESSION_MAX_AGE", @default_max_age)

  @doc "Lockout settings, or `nil` when lockout is disabled."
  @spec lockout() ::
          %{max_attempts: pos_integer(), window: pos_integer(), duration: pos_integer()} | nil
  def lockout do
    case positive(:lockout_max_attempts, "WARDMAST_AUTH_LOCKOUT_MAX_ATTEMPTS", nil) do
      nil ->
        nil

      max ->
        %{
          max_attempts: max,
          window: positive(:lockout_window, "WARDMAST_AUTH_LOCKOUT_WINDOW", @default_window),
          duration:
            positive(:lockout_duration, "WARDMAST_AUTH_LOCKOUT_DURATION", @default_duration)
        }
    end
  end

  @doc "The system-use banner text, or `nil`."
  @spec banner() :: String.t() | nil
  def banner do
    case setting(:banner, "WARDMAST_LOGIN_BANNER") do
      text when is_binary(text) -> if String.trim(text) == "", do: nil, else: text
      _ -> nil
    end
  end

  defp positive(key, env, default) do
    case integer(key, env, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  defp integer(key, env, default) do
    case setting(key, env) do
      n when is_integer(n) ->
        n

      s when is_binary(s) ->
        case Integer.parse(String.trim(s)) do
          {n, ""} -> n
          _ -> default
        end

      _ ->
        default
    end
  end

  defp setting(key, env) do
    case Application.get_env(:wardmast_web, __MODULE__, [])[key] do
      nil -> Wardmast.Env.get(env)
      value -> value
    end
  end
end
