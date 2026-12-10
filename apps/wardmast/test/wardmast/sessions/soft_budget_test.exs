defmodule Wardmast.Sessions.SoftBudgetTest do
  @moduledoc """
  bd-cq6kua (HC T10, bd-63wggf G4 / §3.3): the per-session soft budget's
  policy — the cap a coordinator session's spend today is read against (its
  share of the installation's daily budget), the amber/red HUD thresholds
  under it, and the stop note typed at the cap.

  Every function here is pure over an explicit config, so these run async;
  `Wardmast.Sessions.BudgetWatchTest` covers the application-env path and
  the actor that acts on a live session.
  """
  use ExUnit.Case, async: true

  alias Wardmast.Sessions.Session
  alias Wardmast.Sessions.SoftBudget

  defp cfg(overrides), do: SoftBudget.config(overrides)

  describe "cap_usd/1 — the session's share of the installation's daily budget" do
    test "is the daily budget times the session share" do
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: 100.0, session_share: 0.25)) == 25.0
    end

    test "a share defaults to the whole daily budget" do
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: 40)) == 40.0
    end

    test "no daily budget means no cap at all" do
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: nil)) == nil
      assert SoftBudget.cap_usd(cfg([])) == nil
    end

    test "a nonsense budget or share is ignored rather than trusted" do
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: -5)) == nil
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: "20")) == nil
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: 20.0, session_share: 3)) == 20.0
      assert SoftBudget.cap_usd(cfg(daily_budget_usd: 20.0, session_share: 0)) == 20.0
    end
  end

  describe "level/2 — the HUD state" do
    setup do
      # cap $20: amber from $10 (50%), red from $16 (80%), capped from $20.
      %{cfg: cfg(daily_budget_usd: 20.0)}
    end

    test "below amber is ok", %{cfg: cfg} do
      assert SoftBudget.level(0.0, cfg) == :ok
      assert SoftBudget.level(9.99, cfg) == :ok
    end

    test "crossing amber turns amber, and reaching it counts as crossing", %{cfg: cfg} do
      assert SoftBudget.level(10.0, cfg) == :amber
      assert SoftBudget.level(15.99, cfg) == :amber
    end

    test "crossing red turns red", %{cfg: cfg} do
      assert SoftBudget.level(16.0, cfg) == :red
      assert SoftBudget.level(19.99, cfg) == :red
    end

    test "reaching the cap is capped", %{cfg: cfg} do
      assert SoftBudget.level(20.0, cfg) == :capped
      assert SoftBudget.level(250.0, cfg) == :capped
    end

    test "the thresholds are configurable" do
      cfg = cfg(daily_budget_usd: 20.0, amber_at: 0.25, red_at: 0.5)

      assert SoftBudget.level(4.99, cfg) == :ok
      assert SoftBudget.level(5.0, cfg) == :amber
      assert SoftBudget.level(10.0, cfg) == :red
      assert SoftBudget.level(20.0, cfg) == :capped
    end

    test "amber can never sit above red" do
      cfg = cfg(daily_budget_usd: 20.0, amber_at: 0.9, red_at: 0.6)

      assert cfg.amber_at == 0.6
      assert SoftBudget.level(12.0, cfg) == :red
    end

    test "a threshold outside (0, 1] falls back to its default" do
      cfg = cfg(daily_budget_usd: 20.0, amber_at: 0, red_at: 1.5)

      assert cfg.amber_at == 0.5
      assert cfg.red_at == 0.8
    end

    test "no budget, or no spend figure, is no level" do
      assert SoftBudget.level(1_000.0, cfg(daily_budget_usd: nil)) == nil
      assert SoftBudget.level(nil, cfg(daily_budget_usd: 20.0)) == nil
    end
  end

  describe "hud/3 — the budget block of a live usage event" do
    test "carries the level and the figures the strip prints" do
      session = %Session{kind: :coordinator}

      assert SoftBudget.hud(session, 12.5, cfg(daily_budget_usd: 20.0)) == %{
               level: "amber",
               spent_usd: 12.5,
               cap_usd: 20.0,
               amber_usd: 10.0,
               red_usd: 16.0
             }
    end

    test "is nil when no budget is configured" do
      assert SoftBudget.hud(%Session{kind: :coordinator}, 12.5, cfg([])) == nil
    end

    test "is nil when the spend has no price" do
      assert SoftBudget.hud(%Session{kind: :coordinator}, nil, cfg(daily_budget_usd: 20.0)) ==
               nil
    end

    test "is nil for a session the budget does not apply to" do
      cfg = cfg(daily_budget_usd: 20.0)

      assert SoftBudget.hud(%Session{kind: :pair, issue_id: "bd-1"}, 12.5, cfg) == nil
      assert SoftBudget.hud(%Session{kind: :coordinator, issue_id: "bd-1"}, 12.5, cfg) == nil
      assert SoftBudget.hud(%Session{kind: :login}, 12.5, cfg) == nil
    end
  end

  describe "spent_today/2" do
    @today ~D[2026-12-09]

    defp totals(by_day, cost_usd \\ 9.0), do: %{cost_usd: cost_usd, by_day: by_day}

    test "is today's apportioned share of the session's cost" do
      by_day = %{
        ~D[2026-12-08] => %{cost_usd: 6.0},
        @today => %{cost_usd: 3.0}
      }

      assert SoftBudget.spent_today(totals(by_day), @today) == 3.0
    end

    test "is zero for a session that has not spent anything today" do
      assert SoftBudget.spent_today(totals(%{~D[2026-12-08] => %{cost_usd: 6.0}}), @today) ==
               0.0
    end

    test "is nil when today's turns carry no price" do
      assert SoftBudget.spent_today(totals(%{@today => %{cost_usd: nil}}, nil), @today) == nil
    end

    test "a file whose turns carry no timestamps is all today's, as the ingest dates it" do
      assert SoftBudget.spent_today(totals(%{}, 4.5), @today) == 4.5
    end
  end

  describe "applies?/1" do
    test "a plain coordinator session is subject to the budget" do
      assert SoftBudget.applies?(%Session{kind: :coordinator, issue_id: nil})
      assert SoftBudget.applies?(%{id: "x"})
    end

    test "pair, refine and login sessions are not" do
      refute SoftBudget.applies?(%Session{kind: :pair, issue_id: "bd-1"})
      refute SoftBudget.applies?(%Session{kind: :coordinator, issue_id: "bd-1"})
      refute SoftBudget.applies?(%Session{kind: :login})
    end
  end

  describe "stop_note/2" do
    test "names the spend and the cap, says what to do, and is one line" do
      note = SoftBudget.stop_note(20.13, cfg(daily_budget_usd: 20.0))

      assert note =~ "[Wardmast]"
      assert note =~ "$20.13"
      assert note =~ "$20.00"
      assert note =~ "handoff"
      refute note =~ "\n"
      refute note =~ "ended automatically"
    end

    test "says the session will be ended when auto-end is on" do
      note =
        SoftBudget.stop_note(
          20.13,
          cfg(daily_budget_usd: 20.0, auto_end: true, auto_end_grace_ms: 120_000)
        )

      assert note =~ "ended automatically in about 2 minutes"
      refute note =~ "\n"
    end
  end
end
