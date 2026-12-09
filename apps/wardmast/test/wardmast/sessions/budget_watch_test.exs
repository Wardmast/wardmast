defmodule Wardmast.Sessions.BudgetWatchTest do
  @moduledoc """
  bd-cq6kua (HC T10, bd-63wggf G4 / §3.3, D4): the actor that acts on a live
  coordinator session at its soft-budget cap. At the cap the session receives
  one stop note per UTC day, typed into its pane; it is ended only when
  auto-end is enabled, and then only after the grace the note announces.

  Driven synchronously through `BudgetWatch.observe/4` against a scripted
  terminal (`Wardmast.Test.ScriptedPty` records what is typed) and a stub
  runner, so no tmux or systemd is involved. One test drives the real input —
  a spend report on `Wardmast.Sessions.spend_topic/0`. What a real pane does
  with the note — text in, then submitted by its Enter — is
  `Wardmast.Integration.BudgetWatchTmuxTest`.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Sessions
  alias Wardmast.Sessions.BudgetWatch
  alias Wardmast.Test.ScriptedPty
  alias Wardmast.Test.SessionEnv
  alias Wardmast.Test.SessionRunnerStub

  @cap [daily_budget_usd: 20.0]
  @t0 ~U[2026-12-09 12:00:00.000000Z]

  setup do
    SessionEnv.sandbox("budget-watch")
    SessionRunnerStub.reset()

    previous = Application.fetch_env(:wardmast, :sessions_soft_budget)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:wardmast, :sessions_soft_budget, value)
        :error -> Application.delete_env(:wardmast, :sessions_soft_budget)
      end
    end)

    {:ok, session} = launch()
    %{session: session}
  end

  defp launch(opts \\ []) do
    with {:ok, session} <-
           Sessions.launch(Keyword.merge([runner: SessionRunnerStub, ensure_reader: false], opts)) do
      ScriptedPty.install(session.id)
      {:ok, session}
    end
  end

  defp watch(budget, opts \\ []) do
    start_supervised!(
      {BudgetWatch,
       Keyword.merge(
         [
           name: nil,
           enabled?: false,
           soft_budget: budget,
           terminal: ScriptedPty,
           runner: SessionRunnerStub,
           submit_delay_ms: 0
         ],
         opts
       )}
    )
  end

  defp typed(session), do: ScriptedPty.input(session.id)

  defp reload(session) do
    {:ok, fresh} = Sessions.get(session.id)
    fresh
  end

  describe "below the cap" do
    test "nothing is typed and nothing is recorded, amber or red", %{session: session} do
      watch = watch(@cap)

      BudgetWatch.observe(watch, session.id, 12.0, now: @t0)
      BudgetWatch.observe(watch, session.id, 19.99, now: @t0)

      assert typed(session) == ""
      assert reload(session).budget_noted_at == nil
    end
  end

  describe "at the cap" do
    test "the session receives a stop note, submitted as one line", %{session: session} do
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 20.13, now: @t0) == :noted

      note = typed(session)
      assert note =~ "[Wardmast] Soft budget reached"
      assert note =~ "$20.13"
      assert String.ends_with?(note, "\r")
      assert String.trim_trailing(note, "\r") |> String.contains?(["\r", "\n"]) == false
      assert reload(session).budget_noted_at == @t0
    end

    # A TUI that reads text-plus-CR as one burst can take it for a paste and
    # put the CR into its input box as a newline: the note would sit there
    # unsubmitted. So the Enter is its own write, after the text.
    test "the Enter is a write of its own, after the text", %{session: session} do
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 20.13, now: @t0) == :noted

      writes = for {:send_input, bytes} <- ScriptedPty.calls(session.id), do: bytes

      assert [text, "\r"] = writes
      assert text =~ "[Wardmast] Soft budget reached"
      refute text =~ "\r"
    end

    test "the Enter waits submit_delay_ms after the text", %{session: session} do
      watch = watch(@cap, submit_delay_ms: 150)

      started = System.monotonic_time(:millisecond)
      assert BudgetWatch.observe(watch, session.id, 20.13, now: @t0) == :noted
      assert System.monotonic_time(:millisecond) - started >= 150
    end

    test "it is sent once per day, however often the spend is reported", %{session: session} do
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 20.0, now: @t0) == :noted
      once = typed(session)

      assert BudgetWatch.observe(watch, session.id, 22.0, now: DateTime.add(@t0, 60)) ==
               :already_noted

      assert BudgetWatch.observe(watch, session.id, 30.0, now: DateTime.add(@t0, 3_600)) ==
               :already_noted

      assert typed(session) == once
    end

    test "the once-a-day dedupe survives a restart of the watch", %{session: session} do
      first = watch(@cap, id: :first)
      assert BudgetWatch.observe(first, session.id, 20.0, now: @t0) == :noted
      stop_supervised!(:first)

      second = watch(@cap, id: :second)

      assert BudgetWatch.observe(second, session.id, 21.0, now: DateTime.add(@t0, 60)) ==
               :already_noted

      assert typed(session) |> String.split("\r", trim: true) |> length() == 1
    end

    test "a new UTC day is a new budget, so a new note", %{session: session} do
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 20.0, now: @t0) == :noted
      tomorrow = DateTime.add(@t0, 86_400)
      assert BudgetWatch.observe(watch, session.id, 20.0, now: tomorrow) == :noted

      assert typed(session) |> String.split("\r", trim: true) |> length() == 2
      assert reload(session).budget_noted_at == tomorrow
    end

    test "the cap comes from the application config", %{session: session} do
      Application.put_env(:wardmast, :sessions_soft_budget, daily_budget_usd: 10.0)
      watch = watch([])

      assert BudgetWatch.observe(watch, session.id, 9.0, now: @t0) == :noop
      assert BudgetWatch.observe(watch, session.id, 10.0, now: @t0) == :noted
    end

    test "no configured budget never acts", %{session: session} do
      watch = watch(daily_budget_usd: nil)

      assert BudgetWatch.observe(watch, session.id, 5_000.0, now: @t0) == :noop
      assert typed(session) == ""
    end
  end

  describe "auto-end (D4: only when enabled)" do
    test "is off by default: a capped session keeps running past any grace", %{session: session} do
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 25.0, now: @t0) == :noted

      assert BudgetWatch.observe(watch, session.id, 40.0, now: DateTime.add(@t0, 3_600)) ==
               :already_noted

      session = reload(session)
      assert session.status == :running
      assert session.end_reason == nil
      refute typed(session) =~ "ended automatically"
    end

    test "when enabled, the session is ended once the grace has passed", %{session: session} do
      watch = watch(@cap ++ [auto_end: true, auto_end_grace_ms: 120_000])

      assert BudgetWatch.observe(watch, session.id, 20.0, now: @t0) == :noted
      assert typed(session) =~ "ended automatically in about 2 minutes"
      assert reload(session).status == :running

      assert BudgetWatch.observe(watch, session.id, 20.5, now: DateTime.add(@t0, 60)) ==
               :already_noted

      assert reload(session).status == :running

      assert BudgetWatch.observe(watch, session.id, 21.0, now: DateTime.add(@t0, 120)) == :ended

      ended = reload(session)
      assert ended.status == :ended
      assert ended.end_reason =~ "soft budget"
    end

    test "when enabled, the grace timer ends a session that goes quiet after the note", %{
      session: session
    } do
      Phoenix.PubSub.subscribe(Wardmast.PubSub, Sessions.lifecycle_topic())
      watch = watch(@cap ++ [auto_end: true, auto_end_grace_ms: 10])

      assert BudgetWatch.observe(watch, session.id, 20.0) == :noted

      id = session.id
      assert_receive {:session_ended, ^id}, 2_000
      assert reload(session).end_reason =~ "soft budget"
    end

    test "a zero grace ends the session right after the note", %{session: session} do
      watch = watch(@cap ++ [auto_end: true, auto_end_grace_ms: 0])

      assert BudgetWatch.observe(watch, session.id, 20.0, now: @t0) == :ended
      assert typed(session) =~ "[Wardmast] Soft budget reached"
      assert reload(session).status == :ended
    end
  end

  describe "sessions the budget does not act on" do
    test "a login session is never noted or ended" do
      {:ok, login} = launch(kind: :login, login_account: "x")
      watch = watch(@cap ++ [auto_end: true, auto_end_grace_ms: 0])

      assert BudgetWatch.observe(watch, login.id, 50.0, now: @t0) == :noop
      assert typed(login) == ""
      assert reload(login).status == :running
    end

    test "an ended session is left alone", %{session: session} do
      {:ok, _} = Sessions.kill(session.id, runner: SessionRunnerStub)
      watch = watch(@cap)

      assert BudgetWatch.observe(watch, session.id, 50.0, now: @t0) == :noop
      assert typed(session) == ""
    end

    test "an unknown session id is a no-op" do
      watch = watch(@cap)
      assert BudgetWatch.observe(watch, Ash.UUID.generate(), 50.0, now: @t0) == :noop
    end
  end

  describe "the live usage stream" do
    test "a spend report on the spend topic reaches the watch", %{session: session} do
      watch = watch(@cap, enabled?: true)

      :ok = Sessions.report_spend(session.id, 20.0)
      _ = :sys.get_state(watch)

      assert typed(session) =~ "[Wardmast] Soft budget reached"
    end

    test "a disabled watch does not subscribe", %{session: session} do
      watch = watch(@cap, enabled?: false)

      :ok = Sessions.report_spend(session.id, 20.0)
      _ = :sys.get_state(watch)

      assert typed(session) == ""
    end
  end
end
