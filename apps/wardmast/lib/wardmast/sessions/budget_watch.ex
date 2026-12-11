defmodule Wardmast.Sessions.BudgetWatch do
  @moduledoc """
  The actor that holds a hosted coordinator session to its **soft budget**
  (bd-cq6kua, HC T10; bd-63wggf G4 / §3.3). The budget itself — the cap, the
  amber/red thresholds, the stop note — is `Wardmast.Sessions.SoftBudget`;
  this process is what acts on a live session when it reaches the cap.

  ## Input: the live usage stream

  One process for every session, subscribed to the fleet-wide
  `Wardmast.Sessions.spend_topic/0`. Two producers report a session's spend
  **today** (UTC) there with `Wardmast.Sessions.report_spend/2`:

    * `Wardmast.Sessions.Stream` — on each live `usage` tick (~2s) while a
      browser is attached, the same read that feeds the HUD;
    * `Wardmast.Sessions.UsageIngest` — on each sweep (every few minutes),
      attached or not, so a session nobody is watching is still held to it.

  ## Policy (D4: acting on a live agent is high-risk)

  Everything below the cap is display only: the HUD turns amber, then red, and
  nothing touches the session. At the cap:

    1. **A stop note, once per UTC day.** The note
       (`Wardmast.Sessions.SoftBudget.stop_note/2`) is typed into the pane as
       one line, then submitted with an Enter of its own `submit_delay_ms`
       later (default 500 ms) — the agent receives it as if the operator
       had typed it. Text and Enter are two writes because a TUI that reads
       one burst of text-plus-CR can take it for a paste and put the CR into
       its input box as a newline, leaving the note unsubmitted
       (`Wardmast.Accounts.LoginRunner` relays a pasted code the same way:
       text, a pause, then Enter). It says what was spent against what cap and
       asks the agent to stop starting new work, park what is in flight and
       write a handoff. `Session.budget_noted_at` records it, so neither a
       report every two seconds nor a restart of this process sends it twice.
       The next UTC day is a new budget and may earn a new note.
    2. **Auto-end only when enabled** (`auto_end: true`; default `false`). The
       note then says the session will be ended, and it is — through
       `Wardmast.Sessions.kill/2`, like any other end, so the transcript is
       archived and the session stays relaunchable/resumable (HC T12) —
       `auto_end_grace_ms` after the note (default 2 minutes), so the agent
       can act on it. A timer covers a session that goes quiet after the note;
       a later spend report past the grace covers a restart that lost the
       timer.
    3. **Never anything else.** No keystroke other than the note and its
       Enter, no interrupt, no model or permission change. A `keep_alive` pin is about
       idleness (`Wardmast.Sessions.IdleReaper`) and does not exempt a session
       from auto-end; leaving `auto_end` off does.

  Only a running session the budget applies to
  (`Wardmast.Sessions.SoftBudget.applies?/1`) is acted on; anything else
  reported — an ended session, a pair or login session, an unknown id — is
  ignored.

  ## Configuration

  `config :wardmast, :sessions_soft_budget` (see `Wardmast.Sessions.SoftBudget`),
  read afresh on every report, so a changed cap applies on the next one. Its
  `:enabled` key (default `true`, `false` in test) decides whether the
  application's instance subscribes at all; tests start their own instance and
  drive `observe/4` synchronously.
  """

  use GenServer

  require Logger

  alias Wardmast.Sessions
  alias Wardmast.Sessions.Session
  alias Wardmast.Sessions.SoftBudget

  @submit_delay_ms 500

  @typedoc "What `observe/4` did about one spend report."
  @type outcome :: :noop | :noted | :already_noted | :ended | {:error, term()}

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @doc """
  Start the watch. Options:

    * `:name` — registered name (default `#{inspect(__MODULE__)}`; `nil` for
      none).
    * `:enabled?` — subscribe to `Wardmast.Sessions.spend_topic/0` (default:
      the config's `:enabled`, else `true`).
    * `:soft_budget` — keyword overrides laid over the application config.
    * `:terminal` / `:runner` — the `Wardmast.Sessions.Terminal` the note is
      typed through and the `Wardmast.Sessions.Runner` both it and an
      auto-end's `kill/2` shell out with (defaults: the configured ones).
    * `:submit_delay_ms` — the pause between the note's text and its Enter
      (default `500`).
  """
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)

    GenServer.start_link(
      __MODULE__,
      Keyword.delete(opts, :id),
      if(name, do: [name: name], else: [])
    )
  end

  @doc """
  Evaluate one spend report synchronously — what a `{:session_spend, …}`
  message on the spend topic does, returning what was done. `opts[:now]` pins
  the clock (default `DateTime.utc_now/0`).
  """
  @spec observe(GenServer.server(), String.t(), number(), keyword()) :: outcome()
  def observe(server, session_id, spent_usd, opts \\ [])
      when is_binary(session_id) and is_number(spent_usd) do
    GenServer.call(server, {:observe, session_id, spent_usd, opts}, 30_000)
  end

  # ---- GenServer -------------------------------------------------------------

  @impl true
  def init(opts) do
    enabled? = Keyword.get_lazy(opts, :enabled?, &enabled_by_config?/0)

    if enabled?, do: Phoenix.PubSub.subscribe(Wardmast.PubSub, Sessions.spend_topic())

    {:ok,
     %{
       overrides: Keyword.get(opts, :soft_budget, []),
       terminal: Keyword.get(opts, :terminal),
       runner: Keyword.get(opts, :runner),
       submit_delay_ms: Keyword.get(opts, :submit_delay_ms, @submit_delay_ms)
     }}
  end

  @impl true
  def handle_call({:observe, session_id, spent_usd, opts}, _from, state) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    {:reply, safely(fn -> evaluate(session_id, spent_usd, now, state) end), state}
  end

  @impl true
  def handle_info({:session_spend, session_id, spent_usd}, state)
      when is_binary(session_id) and is_number(spent_usd) do
    _ = safely(fn -> evaluate(session_id, spent_usd, DateTime.utc_now(), state) end)
    {:noreply, state}
  end

  def handle_info({:auto_end, session_id}, state) do
    _ = safely(fn -> auto_end_due(session_id, state) end)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A failure acting on one session must never take the watch down: a crash
  # would drop the subscription, and with it every other session's budget.
  defp safely(fun) do
    fun.()
  rescue
    e ->
      Logger.warning("Sessions.BudgetWatch: #{Exception.message(e)}")
      {:error, e}
  catch
    :exit, reason ->
      Logger.warning("Sessions.BudgetWatch: exit #{inspect(reason)}")
      {:error, reason}
  end

  # ---- the policy ------------------------------------------------------------

  defp evaluate(session_id, spent_usd, now, state) do
    config = SoftBudget.config(state.overrides)

    with :capped <- SoftBudget.level(spent_usd, config),
         %Session{} = session <- live_session(session_id) do
      if noted_on?(session, DateTime.to_date(now)) do
        end_if_due(session, config, now, state)
      else
        note(session, spent_usd, config, now, state)
      end
    else
      _ -> :noop
    end
  end

  defp note(session, spent_usd, config, now, state) do
    case type_and_submit(session, SoftBudget.stop_note(spent_usd, config), state) do
      :ok ->
        session = record_note(session, now)

        Logger.info(
          "Sessions.BudgetWatch: #{session.id} reached its soft budget " <>
            "(#{format_usd(spent_usd)} of #{format_usd(SoftBudget.cap_usd(config))} today); " <>
            "stop note sent#{if config.auto_end, do: ", auto-end armed", else: ""}"
        )

        after_note(session, config, state)

      {:error, reason} = error ->
        Logger.warning(
          "Sessions.BudgetWatch: could not type the stop note into #{session.id}: " <>
            inspect(reason)
        )

        error
    end
  end

  defp after_note(_session, %{auto_end: false}, _state), do: :noted

  defp after_note(session, %{auto_end_grace_ms: 0} = config, state),
    do: end_session(session, config, state)

  defp after_note(session, %{auto_end_grace_ms: grace_ms}, _state) do
    Process.send_after(self(), {:auto_end, session.id}, grace_ms)
    :noted
  end

  defp end_if_due(session, config, now, state) do
    if config.auto_end and grace_over?(session.budget_noted_at, now, config.auto_end_grace_ms) do
      end_session(session, config, state)
    else
      :already_noted
    end
  end

  # The grace timer firing. Auto-end is re-read (the operator may have turned
  # it off since the note), and so is the row: a session that already ended
  # some other way is left alone.
  defp auto_end_due(session_id, state) do
    config = SoftBudget.config(state.overrides)

    with true <- config.auto_end,
         %Session{budget_noted_at: %DateTime{}} = session <- live_session(session_id) do
      end_session(session, config, state)
    else
      _ -> :noop
    end
  end

  defp end_session(session, config, state) do
    reason =
      "soft budget: reached the #{format_usd(SoftBudget.cap_usd(config))} daily share; " <>
        "ended by auto_end after the stop note"

    case Sessions.kill(session.id, runner_opts(state, reason: reason)) do
      {:ok, _ended} ->
        Logger.info("Sessions.BudgetWatch: ended #{session.id} (#{reason})")
        :ended

      {:error, reason} = error ->
        Logger.warning("Sessions.BudgetWatch: could not end #{session.id}: #{inspect(reason)}")
        error
    end
  end

  # ---- helpers ---------------------------------------------------------------

  defp live_session(session_id) do
    case Sessions.get(session_id) do
      {:ok, %Session{status: :running} = session} ->
        if SoftBudget.applies?(session), do: session

      _ ->
        nil
    end
  end

  defp noted_on?(%Session{budget_noted_at: %DateTime{} = at}, today),
    do: Date.compare(DateTime.to_date(at), today) == :eq

  defp noted_on?(_session, _today), do: false

  defp grace_over?(%DateTime{} = noted_at, now, grace_ms),
    do: DateTime.diff(now, noted_at, :millisecond) >= grace_ms

  defp grace_over?(_noted_at, _now, _grace_ms), do: false

  # Two writes, the Enter `submit_delay_ms` after the text — see the
  # moduledoc's policy, item 1, for why not one.
  defp type_and_submit(session, text, state) do
    with :ok <- type(session, text, state) do
      if state.submit_delay_ms > 0, do: Process.sleep(state.submit_delay_ms)
      type(session, "\r", state)
    end
  end

  defp type(session, bytes, state) do
    terminal = state.terminal || Sessions.terminal()
    terminal.send_input(session, bytes, runner_opts(state, []))
  end

  # The note is already in the pane; failing to stamp it must not make the
  # next report type it again *in this process* — but there is nothing better
  # to do than say so: the stamp is the only durable dedupe there is.
  defp record_note(session, now) do
    case Sessions.record_budget_note(session, now) do
      {:ok, updated} ->
        updated

      {:error, reason} ->
        Logger.warning(
          "Sessions.BudgetWatch: could not record the stop note on #{session.id}: " <>
            inspect(reason)
        )

        %{session | budget_noted_at: now}
    end
  end

  defp runner_opts(%{runner: nil}, opts), do: opts
  defp runner_opts(%{runner: runner}, opts), do: Keyword.put(opts, :runner, runner)

  defp format_usd(nil), do: "n/a"
  defp format_usd(usd), do: "$" <> :erlang.float_to_binary(usd * 1.0, decimals: 2)

  defp enabled_by_config? do
    :wardmast
    |> Application.get_env(:sessions_soft_budget, [])
    |> Keyword.get(:enabled, true) != false
  end
end
