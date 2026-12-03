defmodule Wardmast.Sessions.IdleReaper do
  @moduledoc """
  RFC §4.6 item 2 (phase 10, bd-3qkbch): terminates coordinator sessions that
  have gone idle past a configured TTL.

  "Idle" is measured from whichever of `last_client_at`, `last_turn_at`, or
  (absent both) `started_at` is most recent — a client attaching and a turn
  actually running are both activity, and a session with neither yet is timed
  from its own launch. `keep_alive` is an unconditional exemption: a session the
  operator pinned (`Wardmast.Sessions.set_keep_alive/2`) is never a candidate
  here, however stale the clock reads.

  This is *routine* housekeeping, distinct from `Wardmast.Sessions.OrphanReaper`
  (§4.6 item 1's kill-after-grace policy for scopes with no row at all) and
  from the in-scope dead-man's switch (§4.6 item 3, the launch wrapper's own
  watchdog) — §4.6 names all three separately because they cover different
  failure modes: a live-but-forgotten session (this one), a live scope
  Wardmast's own model of the host does not recognise (`OrphanReaper`), and
  Wardmast never coming back at all (the wrapper).

  ## Reaped is relaunchable (bd-avph78, HC T12)

  A reaped session is ended through `Wardmast.Sessions.kill/2` like any other, so
  its transcript is archived and its `provider_session_id` kept.
  `Wardmast.Sessions.relaunch/2` then resumes that provider session
  (`Wardmast.Sessions.Resume`) — the reaper needs no resume-specific code, and a
  `keep_alive` pin is unrelated to it.

  ## Configuration

  Via `config :wardmast, :sessions_idle_reaper`:

    * `:enabled`     — master switch (default `true`; `false` in test, where
                       tests drive `reap/1` synchronously).
    * `:interval_ms` — sweep cadence (default 900 000, 15 minutes).
    * `:idle_ttl_ms` — age past last activity before a `:running`,
                       non-`keep_alive` session is reaped (default 21 600 000,
                       6 hours — HC T9, bd-7ppo1r; it was 24 hours, §4.6's
                       suggested figure). See `idle_ttl_ms/0`.
    * `:fetch_limit` — max `:running` sessions scanned per sweep (default 200).
  """

  use GenServer

  require Ash.Query
  require Logger

  alias Wardmast.Sessions
  alias Wardmast.Sessions.Session

  @default_interval_ms 15 * 60_000
  @default_idle_ttl_ms 6 * 60 * 60_000
  @default_fetch_limit 200

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Reap every `:running`, non-`keep_alive` session whose last activity is older
  than `:idle_ttl_ms` (default from config, overridable via opts — mainly for
  tests). Each match is killed through `Wardmast.Sessions.kill/2` with a reason
  naming the deadline. Best-effort: a failure killing one session is logged
  and does not stop the sweep; a read failure is logged and the sweep is
  skipped this cycle.
  """
  @spec reap(keyword()) :: :ok
  def reap(opts \\ []) do
    idle_ttl_ms = Keyword.get(opts, :idle_ttl_ms, idle_ttl_ms())
    fetch_limit = Keyword.get(opts, :fetch_limit, cfg(:fetch_limit, @default_fetch_limit))
    now = Keyword.get(opts, :now, DateTime.utc_now())
    runner = Keyword.get(opts, :runner)

    Session
    |> Ash.Query.filter(status == :running and keep_alive == false)
    |> Ash.Query.limit(fetch_limit)
    |> Ash.read!()
    |> Enum.filter(&idle?(&1, now, idle_ttl_ms))
    |> Enum.each(&reap_one(&1, idle_ttl_ms, runner))

    :ok
  rescue
    e ->
      Logger.error("Wardmast.Sessions.IdleReaper sweep failed: #{Exception.message(e)}")
      :ok
  end

  @doc """
  The configured idle TTL in milliseconds (`config :wardmast,
  :sessions_idle_reaper, idle_ttl_ms: …`, default 6 hours). The one place the
  sweep and the dock's countdown both read it from.
  """
  @spec idle_ttl_ms() :: pos_integer()
  def idle_ttl_ms, do: cfg(:idle_ttl_ms, @default_idle_ttl_ms)

  @doc """
  Milliseconds until `reap/1` would kill `session` (0 once it is due), or `nil`
  when it never will: a `keep_alive` pin exempts it, and only a `:running`
  session is ever a candidate. `now` defaults to the clock.
  """
  @spec remaining_ms(Session.t(), DateTime.t()) :: non_neg_integer() | nil
  def remaining_ms(session, now \\ DateTime.utc_now())
  def remaining_ms(%Session{keep_alive: true}, _now), do: nil
  def remaining_ms(%Session{status: status}, _now) when status != :running, do: nil

  def remaining_ms(%Session{} = session, now) do
    idle = DateTime.diff(now, last_activity(session), :millisecond)
    max(idle_ttl_ms() - idle, 0)
  end

  @doc "The last-activity timestamp `reap/1` measures a session against."
  @spec last_activity(Session.t()) :: DateTime.t()
  def last_activity(%Session{last_client_at: c, last_turn_at: t, started_at: s}) do
    [c, t, s]
    |> Enum.filter(& &1)
    |> Enum.max_by(&DateTime.to_unix(&1, :microsecond))
  end

  defp idle?(session, now, idle_ttl_ms) do
    DateTime.diff(now, last_activity(session), :millisecond) >= idle_ttl_ms
  end

  defp reap_one(session, idle_ttl_ms, runner) do
    reason =
      "idle timeout: no client or turn activity for at least #{idle_ttl_ms}ms " <>
        "(§4.6 item 2) — pin keep_alive to exempt this session"

    kill_opts = if runner, do: [reason: reason, runner: runner], else: [reason: reason]

    case Sessions.kill(session.id, kill_opts) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Wardmast.Sessions.IdleReaper failed to reap #{session.id}: #{inspect(error)}"
        )
    end
  end

  # ---- GenServer callbacks -------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      enabled: cfg_opt(:enabled, opts, true),
      interval_ms: cfg_opt(:interval_ms, opts, @default_interval_ms)
    }

    if state.enabled, do: schedule(self(), state.interval_ms)

    {:ok, state}
  end

  @impl true
  def handle_info(:reap, state) do
    reap()
    schedule(self(), state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule(pid, ms), do: Process.send_after(pid, :reap, ms)

  defp cfg_opt(key, opts, default) do
    case Keyword.fetch(opts, key) do
      {:ok, val} -> val
      :error -> cfg(key, default)
    end
  end

  defp cfg(key, default) do
    case get_in(Application.get_env(:wardmast, :sessions_idle_reaper, []), [key]) do
      nil -> default
      val -> val
    end
  end
end
