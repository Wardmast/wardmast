defmodule Wardmast.Sessions.SoftBudget do
  @moduledoc """
  The per-session **soft budget** of a hosted coordinator session (bd-cq6kua,
  HC T10; bd-63wggf G4 / §3.3): how much one coordinator session may spend in a
  UTC day, the amber/red thresholds the HUD shows under that cap, and the stop
  note the agent is sent when it gets there.

  This module is the policy and nothing else — every function is pure over an
  explicit config. The actor that reads the live spend and acts on a session is
  `Wardmast.Sessions.BudgetWatch`; the HUD reads `hud/3` off the live `usage`
  event `Wardmast.Sessions.Stream` publishes.

  ## The cap: a share of the installation's daily budget

      cap_usd = daily_budget_usd × session_share

  `daily_budget_usd` is what the operator is willing to spend on coordinator
  sessions per UTC day across the installation; `session_share` is the part of
  it one session may use (default the whole of it — with T9's one coordinator
  per workspace that is "one budget per session"; an install running several
  workspaces' coordinators lowers it). No `daily_budget_usd` means no budget:
  no HUD state, no note, nothing acts.

  Spend is the session's own spend **today** (UTC) — `spent_today/2`, the
  same per-day split of the session's JSONL `Wardmast.Sessions.UsageIngest`
  files ledger rows under. A session that runs past midnight starts the new
  day with a fresh budget, which is what a daily share means.

  ## The HUD states (`level/2`)

  | level | condition |
  |---|---|
  | `:ok` | spend below `amber_at × cap` |
  | `:amber` | `amber_at × cap ≤ spend < red_at × cap` |
  | `:red` | `red_at × cap ≤ spend < cap` |
  | `:capped` | `spend ≥ cap` — the stop note goes out |

  Each boundary is reached, not passed: spend *at* the amber mark is amber, the
  same `utilization >= threshold` reading `Wardmast.Quota.Gate` uses for its
  ceilings. A spend with no price (`nil` — an unpriced model) has no level: a
  missing figure is not a zero.

  ## Configuration

  Via `config :wardmast, :sessions_soft_budget`:

    * `:daily_budget_usd` — the installation's daily coordinator budget, in USD
      (default `nil`: no soft budget).
    * `:session_share` — the fraction of it, in (0, 1], one session may spend
      (default `1.0`).
    * `:amber_at` / `:red_at` — fractions of the cap, in (0, 1], where the HUD
      turns amber / red (defaults `0.5` / `0.8`). An `amber_at` above `red_at`
      is clamped down to it, so amber never comes after red.
    * `:auto_end` — end the session at the cap (default `false`; see
      `Wardmast.Sessions.BudgetWatch` for the policy).
    * `:auto_end_grace_ms` — how long after the stop note an auto-end waits,
      so the agent can act on the note (default `120_000`).
    * `:enabled` — `BudgetWatch`'s own master switch (default `true`).

  A value of the wrong type or out of range falls back to its default rather
  than being trusted.

  ## Scope

  `applies?/1`: a plain coordinator session — `kind: :coordinator` and bound to
  no issue, the same sessions `Wardmast.Sessions.CoordinatorDefaults` (T9)
  governs. A pair session works a ticket and is metered as that ticket's spend;
  a refine session is issue-bound and short; a login session runs no agent.
  """

  @default_session_share 1.0
  @default_amber_at 0.5
  @default_red_at 0.8
  @default_auto_end_grace_ms 120_000

  @type level :: :ok | :amber | :red | :capped

  @type config :: %{
          daily_budget_usd: float() | nil,
          session_share: float(),
          amber_at: float(),
          red_at: float(),
          auto_end: boolean(),
          auto_end_grace_ms: non_neg_integer()
        }

  @typedoc "The `budget` block of a live `usage` event — what the HUD strip renders."
  @type hud :: %{
          level: String.t(),
          spent_usd: float(),
          cap_usd: float(),
          amber_usd: float(),
          red_usd: float()
        }

  @doc """
  The resolved config: `config :wardmast, :sessions_soft_budget` with
  `overrides` (a keyword list) laid over it, each value validated.
  """
  @spec config(keyword()) :: config()
  def config(overrides \\ []) do
    raw =
      :wardmast
      |> Application.get_env(:sessions_soft_budget, [])
      |> Keyword.merge(overrides)

    red_at = fraction(Keyword.get(raw, :red_at), @default_red_at)
    amber_at = min(fraction(Keyword.get(raw, :amber_at), @default_amber_at), red_at)

    %{
      daily_budget_usd: positive_usd(Keyword.get(raw, :daily_budget_usd)),
      session_share: fraction(Keyword.get(raw, :session_share), @default_session_share),
      amber_at: amber_at,
      red_at: red_at,
      auto_end: Keyword.get(raw, :auto_end) == true,
      auto_end_grace_ms: grace_ms(Keyword.get(raw, :auto_end_grace_ms))
    }
  end

  @doc "One session's daily cap in USD, or `nil` when no daily budget is configured."
  @spec cap_usd(config()) :: float() | nil
  def cap_usd(%{daily_budget_usd: nil}), do: nil
  def cap_usd(%{daily_budget_usd: budget, session_share: share}), do: budget * share

  @doc "The HUD state `spent_usd` puts a session in, or `nil` (no budget, or no price)."
  @spec level(number() | nil, config()) :: level() | nil
  def level(spent_usd, config) do
    case cap_usd(config) do
      nil -> nil
      _cap when not is_number(spent_usd) -> nil
      cap -> level_for(spent_usd, cap, config)
    end
  end

  defp level_for(spent, cap, config) do
    cond do
      spent >= cap -> :capped
      spent >= config.red_at * cap -> :red
      spent >= config.amber_at * cap -> :amber
      true -> :ok
    end
  end

  @doc """
  The `budget` block a live `usage` event carries for `session`, or `nil` when
  the budget does not apply to it, none is configured, or the spend has no
  price. Strings and floats only: it goes straight onto the channel.
  """
  @spec hud(map(), number() | nil, config()) :: hud() | nil
  def hud(session, spent_usd, config) do
    with true <- applies?(session),
         level when not is_nil(level) <- level(spent_usd, config) do
      cap = cap_usd(config)

      %{
        level: Atom.to_string(level),
        spent_usd: spent_usd * 1.0,
        cap_usd: cap,
        amber_usd: config.amber_at * cap,
        red_usd: config.red_at * cap
      }
    else
      _ -> nil
    end
  end

  @doc """
  What a session's transcript says it spent on `today` (UTC), from
  `Wardmast.Usage.ClaudeSessionFile.read_totals/2`'s per-day split: `0.0` when
  it has no turn today, `nil` when today's turns carry no price.

  A file whose turns carry no parseable timestamp has no per-day split at all;
  its whole cost counts as today's, the same way `Wardmast.Sessions.UsageIngest`
  dates such a file at the time it reads it.
  """
  @spec spent_today(map(), Date.t()) :: float() | nil
  def spent_today(totals, today \\ Date.utc_today())

  def spent_today(%{by_day: by_day} = totals, _today) when map_size(by_day) == 0,
    do: usd(Map.get(totals, :cost_usd))

  def spent_today(%{by_day: by_day}, today) do
    case Map.fetch(by_day, today) do
      {:ok, bucket} -> usd(Map.get(bucket, :cost_usd))
      :error -> 0.0
    end
  end

  def spent_today(_totals, _today), do: nil

  @doc """
  Whether the soft budget governs `session`: a plain coordinator session (no
  issue binding). A row with no `kind` yet is the column's default,
  `:coordinator`.
  """
  @spec applies?(map()) :: boolean()
  def applies?(session) when is_map(session) do
    Map.get(session, :kind) in [nil, :coordinator] and is_nil(Map.get(session, :issue_id))
  end

  @doc """
  The note typed into the session at the cap: what was spent against what
  cap, what the agent should do now, and — when auto-end is on — when the
  session will be ended. One line, because a newline would submit it early.
  """
  @spec stop_note(number(), config()) :: String.t()
  def stop_note(spent_usd, config) do
    base =
      "[Wardmast] Soft budget reached: this coordinator session has spent " <>
        "#{money(spent_usd)} today against its daily share of #{money(cap_usd(config) || 0.0)}. " <>
        "Stop starting new work: finish or park what is in flight, write a short handoff " <>
        "(what is done, what is next), then stop and wait for the operator."

    if config.auto_end, do: base <> " " <> ending(config.auto_end_grace_ms), else: base
  end

  defp ending(0), do: "This session is being ended now."

  defp ending(grace_ms),
    do: "This session will be ended automatically in about #{duration(grace_ms)}."

  defp duration(ms) when ms < 60_000, do: "#{max(div(ms, 1000), 1)} seconds"
  defp duration(ms) when ms < 120_000, do: "1 minute"
  defp duration(ms), do: "#{div(ms, 60_000)} minutes"

  defp money(usd), do: "$" <> :erlang.float_to_binary(usd * 1.0, decimals: 2)

  # -- validation ---------------------------------------------------------------

  defp positive_usd(value) when is_number(value) and value > 0, do: value * 1.0
  defp positive_usd(_value), do: nil

  defp fraction(value, _default) when is_number(value) and value > 0 and value <= 1,
    do: value * 1.0

  defp fraction(_value, default), do: default

  defp grace_ms(value) when is_integer(value) and value >= 0, do: value
  defp grace_ms(_value), do: @default_auto_end_grace_ms

  defp usd(value) when is_number(value), do: value * 1.0
  defp usd(_value), do: nil
end
