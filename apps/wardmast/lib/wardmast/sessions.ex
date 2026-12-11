defmodule Wardmast.Sessions do
  @moduledoc """
  Ash domain + lifecycle API for browser-hosted coordinator sessions
  (`docs/browser-hosted-coordinator-sessions.md`, phase 1 / bd-bpt0ag).

  ## The one load-bearing property

  **Wardmast holds no long-lived handle to the PTY.** Not a `Port`, not a pid,
  not a file descriptor, not a linked process. A session is launched as

      systemd-run --user --scope --unit=wardmast-session-<id> --collect \\
        tmux -S $XDG_RUNTIME_DIR/arbiter/session-<id>.sock \\
             new-session -d -s coord -x <cols> -y <rows> -e … "<agent command>"

  and from then on every control operation — kill, enumerate, adopt — shells
  out to `tmux` or `systemctl --user` and exits. The session's processes live
  in a transient systemd **scope**, which is a *sibling* cgroup of
  `wardmast.service`, so `systemctl --user restart wardmast` cannot reach them
  (§4.1: `wardmast.service` has no `KillMode`, so systemd's default
  `KillMode=control-group` signals every process in the unit's cgroup — and
  `setsid`, daemonising and double-forking do **not** move a process between
  cgroups, which is why the intuitive "detach it" answer was measured dead).

  Restart survival is therefore true *by construction* rather than by careful
  coding: there is no supervision link to sever. `Wardmast.Sessions.Adoption`
  rediscovers sessions after a restart by listing scope units and sockets.

  ## API

    * `launch/1` — create the row, then start the scope. Returns the row with
      `status: :running`.
    * `list/0,1` — every session, newest first; `list(status: :running)` for the
      live ones.
    * `get/1` — one session by id.
    * `kill/2` — tmux `kill-session` then `systemctl --user stop` the scope, and
      record `ended_at` + a reason. Refuses to kill the **caller's own** session
      (§10.1; see `Wardmast.Sessions.Guards`).
    * `usage_events/1` — the ledger rows attributable to a session, joined by
      string on the *provider* session id (§7.4 item 4).

  ## Provisioning (phase 3)

  `launch/1` now **provisions before it launches**
  (`Wardmast.Sessions.Provisioning`): the §9.1 directory tree, an interactive
  `CLAUDE_CONFIG_DIR` with the three §9.2 onboarding gates pre-answered, a
  generated `CLAUDE.md`, and a `.mcp.json` carrying a per-session revocable
  coordinator token. A provisioning failure aborts the launch and ends the row
  — a session launched against an unseeded config dir does not fail, it hangs
  on a wizard nobody can click through.

  ## Phase boundaries

  The browser transport and UI, Remote Control, and the memory layers
  themselves are later phases; phase 3 leaves only the §9.4 mount points.

  ## Secrets

  Nothing secret goes on a command line. `/proc/<pid>/cmdline` is world-readable
  on this host and this repo has an incident class around exactly that (§10.3),
  so the only env reaching the pane through `tmux -e` is non-secret
  (`ARB_SESSION_ID`, `CLAUDE_CONFIG_DIR`). Mode A's OAuth token is written to a
  mode-`0600` file the launch wrapper sources; mode B's credential is a copy
  inside the session's config dir. Neither is ever an argv token, and neither
  is ever written to the row.
  """

  use Ash.Domain

  alias Wardmast.Accounts.Credentials
  alias Wardmast.Sessions.AccountCredentials
  alias Wardmast.Sessions.BridgeVerification
  alias Wardmast.Sessions.CoordinatorDefaults
  alias Wardmast.Sessions.Guards
  alias Wardmast.Sessions.LaunchGate
  alias Wardmast.Sessions.Naming
  alias Wardmast.Sessions.Provider
  alias Wardmast.Sessions.Provisioning
  alias Wardmast.Sessions.RepoCheckout
  alias Wardmast.Sessions.Resume
  alias Wardmast.Sessions.Runner
  alias Wardmast.Sessions.Session
  alias Wardmast.Sessions.Terminal
  alias Wardmast.Usage.Event

  require Ash.Query
  require Logger

  resources do
    resource Wardmast.Sessions.Session
  end

  @default_cols 200
  @default_rows 50
  @default_bridge_verify_timeout_ms 15_000
  @default_bridge_verify_poll_interval_ms 500

  @type launch_opts :: [
          provider: atom(),
          workspace_id: String.t() | nil,
          config_dir: String.t() | nil,
          cwd: String.t(),
          name: String.t() | nil,
          auth_mode: atom(),
          account: String.t() | nil,
          remote_control: boolean(),
          can_dispatch: boolean(),
          provision: boolean(),
          skills: [String.t()],
          resume_from: Session.t(),
          command: String.t(),
          cols: pos_integer(),
          rows: pos_integer(),
          runner: module(),
          ensure_reader: boolean(),
          verify_bridge: boolean(),
          bridge_verify_fun: (String.t(), keyword() -> :ok | {:error, :bridge_unavailable}),
          bridge_verify_timeout_ms: pos_integer(),
          bridge_verify_poll_interval_ms: pos_integer()
        ]

  @doc """
  Launch a session: write the row, then start its systemd scope.

  The row comes first because the scope's *name* is derived from the session id
  (`Wardmast.Sessions.Naming`) — so a scope can never exist that no row points
  at, which is the invariant the adoption sweep relies on to tell "mine" from
  "somebody else's". A launch that fails leaves the row behind marked `:ended`
  with the failure as its reason, rather than deleting it: a failed launch is
  something an operator wants to see, and the sweep must not confuse it with a
  live session.

  ## Options

    * `:cwd` — the agent's working directory. **Optional since phase 3**: the
      default is the scaffolded `<sessions_root>/<id>/workspace`, because
      decision 4 / §10.2 layer 1 is that a session is scaffolded rather than
      pointed at an existing checkout.
    * `:provider` — `:claude_code` (default) or `:agy` (bd-7xuvfl; see
      `Wardmast.Sessions.Provider.Agy`). An agy session has no config dir, is
      mode B only and never carries Remote Control.
    * `:workspace_id` — `nil` (default) means cross-workspace.
    * `:issue_id` — binds the session to one issue, which makes it a **refine
      session** (bd-1lszsc): its MCP token is minted at the `:refine` tier
      bound to that issue rather than at the coordinator tier, and at most one
      live session may carry a given `issue_id`. Set by
      `Wardmast.Sessions.Refine.open/2`, which is the supported way in.
    * `:config_dir` — override the session's `CLAUDE_CONFIG_DIR`; defaults to
      the scaffolded one. Ignored (the row stores `nil`) for a provider with
      no config dir.
    * `:name` — an operator-supplied display name (bd-o2vtsz). Passed through
      as `claude --name`, shell-quoted, in the generated `launch.sh`
      (`Wardmast.Sessions.Provisioning`). `nil` (default) leaves `launch.sh`
      exec'ing a bare `claude`, unchanged from before this option existed.
    * `:auth_mode` — `:seeded_credentials` (default, mode B — Amendment 2) or
      `:oauth_token` (mode A).
    * `:account` — a provider-account ref (slug, `claude:slug` or id) for a
      Claude session (bd-oqkeso). The session authenticates with that account's
      setup token (mode A, `Wardmast.Sessions.AccountCredentials`) — never a
      copy of its rotating login (bd-6y4pj6) — and the launch is refused with a
      message naming the fix when the account has no setup token. Ignored with
      `remote_control: true`, which needs a login of its own (mode B).
      Without `:auth_mode` or `:account`, a workspace whose account carries a
      setup token also gets mode A.
    * `:model` / `:thinking` / `:thinking_argv` — the Claude model and effort the
      pane runs. A plain coordinator launch that passes none gets
      `Wardmast.Sessions.CoordinatorDefaults`' premium-tier model at normal
      effort (bd-7ppo1r); such a launch is also refused with
      `{:error, {:coordinator_cap_reached, details}}` while the workspace
      already has `max_per_workspace` running coordinators. It also passes
      `Wardmast.Sessions.LaunchGate` first (bd-cq6kua, HC T10): with the
      account near its quota limit it is refused with
      `{:error, {:quota_near_limit, details}}` under the `:refuse` policy, or
      launched carrying `launch_warning` under `:warn` (the default).
    * `:can_dispatch` — default `false` (§10.1).
    * `:remote_control` — recorded; phase 8 acts on it.
    * `:resume_from` — the ended `Wardmast.Sessions.Session` this launch relaunches
      (bd-avph78; set by `relaunch/2`, which is the supported way in). The new row
      records it and, when its provider session is still on disk, resumes it.
    * `:provision` — `false` skips provisioning (the phase-1 shape, used by the
      lifecycle tests that assert only the command). Default `true`.
    * `:command` — the pane's shell-command string, in place of the provider's
      payload (`Wardmast.Sessions.Provider.command/1`). The login relay
      (`Wardmast.Accounts.LoginRunner`, bd-c99hys) uses it to run a provider
      CLI's own login instead of an agent.
    * `:cols` / `:rows` — initial pane geometry (default #{@default_cols}x#{@default_rows}).
    * `:runner` — command runner module, for tests. See `Wardmast.Sessions.Runner`.
    * `:ensure_reader` — `false` skips the eager `Wardmast.Sessions.Stream.ensure_reader/2`
      call this function otherwise makes right after `mark_running/1` (§11's
      raw-transcript capture, bd-5pelo2 round 5 finding 1). Default `true`.
      A test that needs precise, deterministic control over exactly when and
      under what terminal the *first* `open_stream/1` happens — driving that
      race itself rather than racing an eager background start — wants
      `false` here (see `WardmastWeb.SessionChannelTest`'s `on_start_stream`
      hook, which only fires once, on whichever call opens the reader first).
    * `:verify_bridge` — `false` skips the §8.3 bridge-verification poll this
      function otherwise starts (in the background, via `Wardmast.TaskSupervisor`)
      when `remote_control: true`. Default `true`. A row with `remote_control:
      false` never starts one regardless of this option — there is no bridge
      to verify.
    * `:bridge_verify_fun` — override for `Wardmast.Sessions.BridgeVerification.verify/2`,
      for tests that want to control the outcome without waiting on a poll.
    * `:bridge_verify_timeout_ms` / `:bridge_verify_poll_interval_ms` — passed
      straight through to the verifier (defaults
      #{@default_bridge_verify_timeout_ms}ms / #{@default_bridge_verify_poll_interval_ms}ms).
      A test asserting the timeout path wants both small.
  """
  @spec launch(launch_opts()) :: {:ok, Session.t()} | {:error, term()}
  def launch(opts \\ []) do
    opts = CoordinatorDefaults.apply_defaults(opts)

    with {:ok, opts} <- LaunchGate.check(opts),
         {:ok, opts} <- plan_auth(opts),
         {:ok, _socket_dir} <- Naming.ensure_socket_dir(),
         {:ok, session} <- create_capped_row(opts),
         {:ok, session, opts} <- prepare_resume(session, opts),
         {:ok, session} <- provision(session, opts) do
      start_scope(session, opts)
    end
  end

  @doc """
  Relaunch an ended coordinator session (bd-avph78, HC T12; RFC §7.5/§12.5),
  **resuming its provider session** where it can.

  A host reboot, an idle reap or a killed scope ends a session without ending the
  conversation. This launches a new row (a session is scaffolded per id) linked to
  the old one by `resumed_from_id`, with the old row's launch shape (provider,
  workspace, name, auth mode, dispatch and Remote Control flags), and:

    * when the old row's **current** provider session (`Session.provider_session_id`,
      kept current across rollover) still has a transcript — in its config dir or
      its `Wardmast.Worker.SessionArchive` copy — seeds it into the new config dir
      and launches `claude --resume <id>`: `resume_mode: :resumed`;
    * otherwise starts **cold** and says why on the row (`resume_mode: :cold`,
      `resume_note`) — never a silent downgrade. See `Wardmast.Sessions.Resume`.

  Refused with `{:error, :not_found}`, `{:error, :still_running}` (not ended yet —
  kill it or let the reaper do so first), `{:error, :not_relaunchable}` (a pair,
  refine or login session) and `{:error, {:already_relaunched, child_id}}` while an
  earlier relaunch of the same row is still live (two coordinators would be
  resuming one conversation).

  Takes `launch/1`'s options, which override the carried-over shape.
  """
  @spec relaunch(String.t(), launch_opts()) :: {:ok, Session.t()} | {:error, term()}
  def relaunch(id, opts \\ []) when is_binary(id) do
    with {:ok, old} <- get(id),
         :ok <- check_ended(old),
         :ok <- check_relaunchable(old),
         :ok <- check_not_relaunched(old) do
      old
      |> relaunch_defaults()
      |> Keyword.merge(opts)
      |> Keyword.put(:resume_from, old)
      |> launch()
    end
  end

  defp check_ended(%Session{status: :ended}), do: :ok
  defp check_ended(%Session{}), do: {:error, :still_running}

  defp check_relaunchable(session),
    do: if(Resume.relaunchable?(session), do: :ok, else: {:error, :not_relaunchable})

  defp check_not_relaunched(%Session{id: id}) do
    live =
      Session
      |> Ash.Query.filter(resumed_from_id == ^id and status != :ended)
      |> Ash.Query.limit(1)
      |> Ash.read!()

    case live do
      [] -> :ok
      [child | _] -> {:error, {:already_relaunched, child.id}}
    end
  end

  defp relaunch_defaults(%Session{} = old) do
    [
      provider: old.provider,
      workspace_id: old.workspace_id,
      name: old.name,
      kind: old.kind,
      auth_mode: old.auth_mode,
      remote_control: old.remote_control,
      can_dispatch: old.can_dispatch
    ]
  end

  # A relaunch's resume decision is made *before* provisioning, because
  # `launch.sh` bakes the argv in: `--resume` is only emitted once the old
  # transcript is actually seeded where the new row's CLI will look, and a seed
  # that fails degrades to a cold start instead of a launch that dies on "No
  # conversation found". The decision and its reason are recorded on the row.
  defp prepare_resume(session, opts) do
    case Keyword.get(opts, :resume_from) do
      %Session{} = old ->
        record_resume_decision(session, old, resume_decision(session, old), opts)

      _ ->
        {:ok, session, opts}
    end
  end

  defp resume_decision(session, old) do
    case Resume.plan(old) do
      {:resume, %{provider_session_id: sid}} = plan ->
        case Resume.seed(plan, session.config_dir, session.cwd) do
          :ok ->
            {:resumed, sid, "Resumed provider session #{sid} from the previous session."}

          {:error, reason} ->
            {:cold, nil,
             "Could not seed provider session #{sid} (#{describe(reason)}); starting cold."}
        end

      {:cold, reason} ->
        {:cold, nil, cold_note(reason)}
    end
  end

  defp cold_note(reason) do
    note = String.upcase(String.first(reason)) <> String.slice(reason, 1..-1//1)
    if String.ends_with?(note, "."), do: note, else: note <> "."
  end

  defp record_resume_decision(session, old, {mode, sid, note}, opts) do
    attrs = %{
      resumed_from_id: old.id,
      resume_mode: mode,
      resume_note: note,
      provider_session_id: sid
    }

    case Ash.update(session, attrs, action: :record_resume) do
      {:ok, session} ->
        opts = if sid, do: Keyword.put(opts, :resume_session_id, sid), else: opts
        {:ok, session, opts}

      {:error, reason} ->
        message = "recording the relaunch lineage failed: #{describe(reason)}"
        Logger.error("Wardmast.Sessions.relaunch/2 #{session.id}: #{message}")
        _ = mark_ended(session, message)
        {:error, {:resume_record_failed, reason}}
    end
  end

  # bd-6y4pj6: which credential a Claude session authenticates with. A session
  # never gets a *copy* of a rotating OAuth grant — that races the original on
  # refresh and invalidates it — so:
  #
  #   * `account:` names a provider account → mode A with that account's setup
  #     token (`AccountCredentials.resolve/3`; a missing token refuses the
  #     launch with the fix), unless Remote Control is asked for;
  #   * no explicit `:auth_mode` and the workspace's account carries a setup
  #     token → mode A with it (what workers already use);
  #   * otherwise mode B, whose session owns whatever login it makes itself in
  #     its own config dir (`ConfigDir.Interactive` copies nothing).
  #
  # Remote Control only works under a real login (§8.3), so it stays mode B and
  # ignores the account: the token cannot carry it.
  defp plan_auth(opts) do
    account = Keyword.get(opts, :account)

    cond do
      Keyword.get(opts, :provider, :claude_code) != :claude_code ->
        {:ok, opts}

      Keyword.get(opts, :remote_control, false) ->
        {:ok, opts}

      Keyword.has_key?(opts, :oauth_token) ->
        {:ok, opts}

      is_binary(account) and account != "" ->
        with {:ok, token} <- account_token(account) do
          {:ok, opts |> Keyword.put(:auth_mode, :oauth_token) |> Keyword.put(:oauth_token, token)}
        end

      Keyword.has_key?(opts, :auth_mode) ->
        {:ok, opts}

      true ->
        {:ok, default_token_auth(opts)}
    end
  end

  defp account_token(ref) do
    case AccountCredentials.resolve(:claude, ref) do
      {:ok, token} ->
        {:ok, token}

      {:error, reason} ->
        Logger.error(
          "Wardmast.Sessions.launch/1 refused account #{inspect(ref)}: #{describe(reason)}"
        )

        {:error, {:provisioning_failed, reason}}
    end
  end

  defp default_token_auth(opts) do
    with ws_id when is_binary(ws_id) and ws_id != "" <- Keyword.get(opts, :workspace_id),
         {:ok, token} <- Credentials.workspace_credential(ws_id, "CLAUDE_CODE_OAUTH_TOKEN") do
      opts |> Keyword.put(:auth_mode, :oauth_token) |> Keyword.put(:oauth_token, token)
    else
      _ -> opts
    end
  end

  # Provisioning failures end the row the same way a failed spawn does: an
  # operator wants to see *why* a launch never happened, and the adoption sweep
  # must not mistake a half-provisioned row for a live session.
  defp provision(session, opts) do
    if Keyword.get(opts, :provision, true) do
      case Provisioning.provision(session, opts) do
        {:ok, _provisioned} ->
          {:ok, session}

        {:error, reason} ->
          message = "provisioning failed: #{describe(reason)}"
          Logger.error("Wardmast.Sessions.launch/1 #{session.id}: #{message}")
          _ = mark_ended(session, message)
          {:error, {:provisioning_failed, reason}}
      end
    else
      {:ok, session}
    end
  end

  @doc """
  Mint this session's MCP scope token (§9.3).

  Coordinator tier, `can_dispatch` from the row (off by default), bound to the
  session's workspace or cross-workspace when it has none — and **revocable**:
  the token carries the session id, and `Wardmast.MCP.Scope.from_token/1`
  refuses it once the row is ended or revoked.
  """
  @spec mint_mcp_token(Session.t(), keyword()) :: String.t()
  defdelegate mint_mcp_token(session, opts \\ []), to: Provisioning, as: :mint_token

  @doc """
  Revoke the session's MCP token without ending the session (§9.3).

  Ending or killing a session revokes its token automatically; this is the
  leaked-token path, where the session itself is fine and only the credential
  needs replacing.
  """
  @spec revoke_mcp_token(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def revoke_mcp_token(%Session{} = session),
    do: Ash.update(session, %{}, action: :revoke_mcp_token)

  @doc """
  Whether the MCP token minted for `session_id` has been revoked (§9.3).

  `Wardmast.MCP.Scope.from_token/1` calls this for every token carrying a
  `session_id` claim. A session with **no row** is revoked: the row is the
  authority, and its absence cannot mean "allow".
  """
  @spec mcp_token_revoked?(String.t()) :: boolean()
  def mcp_token_revoked?(session_id) when is_binary(session_id) do
    case get(session_id) do
      {:ok, %Session{mcp_token_revoked_at: nil}} -> false
      {:ok, %Session{}} -> true
      {:error, :not_found} -> true
    end
  end

  @doc """
  Every session, newest first. `list(status: :running)` filters by status.

  `:login` sessions (bd-98oj3s) are **excluded** unless asked for:
  `include_kinds:` names the kinds to return and defaults to
  `visible_kinds/0` — coordinator and pair sessions (bd-7p6a9o) — so every
  list surface (Sessions page, dock, usage sweep) hides login sessions without
  knowing they exist, and shows a pair session like any other.
  """
  @spec list(keyword()) :: [Session.t()]
  def list(opts \\ []) do
    kinds = Keyword.get(opts, :include_kinds, visible_kinds())
    query = Session |> Ash.Query.filter(kind in ^kinds) |> Ash.Query.sort(started_at: :desc)

    query =
      case Keyword.get(opts, :status) do
        nil -> query
        status -> Ash.Query.filter(query, status == ^status)
      end

    Ash.read!(query)
  end

  @doc """
  The session kinds every ordinary surface shows: coordinator sessions and
  pair sessions (bd-7p6a9o). Only the unprivileged `:login` relay is hidden.
  """
  @spec visible_kinds() :: [atom()]
  def visible_kinds, do: [:coordinator, :pair]

  @doc "One session by id."
  @spec get(String.t()) :: {:ok, Session.t()} | {:error, :not_found}
  def get(id) when is_binary(id) do
    case Ash.get(Session, id) do
      {:ok, session} -> {:ok, session}
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc """
  Kill a session: `tmux kill-session`, then stop the scope, then record the end.

  ## Options

    * `:caller_session_id` — the session id of the *caller*, when the call
      arrives from inside a session (its scope exports `ARB_SESSION_ID`).
      Killing your own session is refused — it would terminate the caller
      mid-call (§10.1). Pass `nil`/omit for an operator-originated kill.
    * `:reason` — recorded in `end_reason`. Defaults to `"killed"`.
    * `:runner` — command runner module, for tests.

  Both commands are best-effort and by **exact** name: a session whose tmux
  server is already gone still gets its scope stopped and its row ended, so a
  half-dead session can always be cleaned up. Never a pattern-matching kill —
  the unit name and socket path are exact strings derived from the id.
  """
  @spec kill(String.t(), keyword()) :: {:ok, Session.t()} | {:error, term()}
  def kill(id, opts \\ []) when is_binary(id) do
    with :ok <- Guards.check_self_kill(id, Keyword.get(opts, :caller_session_id)),
         {:ok, session} <- get(id) do
      runner = runner(opts)

      run(runner, "tmux", [
        "-S",
        session.tmux_socket,
        "kill-session",
        "-t",
        Naming.tmux_session(session)
      ])

      run(runner, "systemctl", ["--user", "stop", session.scope_unit])

      mark_ended(session, Keyword.get(opts, :reason, "killed"))
    end
  end

  @doc """
  Mark a session ended, recording why (§4.6 requires the reason).

  Idempotent — re-ending an already-ended row keeps its original `ended_at`
  and `end_reason` (bd-bsdeb2: an exit racing an operator's Kill must not let
  the loser overwrite the winner's reason).

  Every path that ends a session — Kill, a payload exiting on its own, the
  adoption/orphan sweep finding a vanished scope — runs through here, so this
  is also the single place that tells `WardmastWeb.SessionIndexLive` (and any
  other subscriber) to refresh (bd-bsdeb2, `lifecycle_topic/0`), and the
  single place that archives the session's own JSONL (§11, phase 9) — the
  CLI prunes its session store at ~21 days, so this is the last reliable
  moment to copy it out.

  It is also where a refine session's read-only repo checkout goes
  (bd-1lszsc). Putting it here rather than beside the Kill button is what
  makes "removed when the session ends" true for *every* way a session ends,
  including the ones nobody clicked: the idle reaper, the adoption sweep
  finding a vanished scope, and the agent simply exiting.
  """
  @spec mark_ended(Session.t(), String.t()) :: {:ok, Session.t()} | {:error, term()}
  def mark_ended(%Session{} = session, reason) when is_binary(reason) do
    # bd-bsdeb2: the caller's struct can be stale (e.g. the Stream's copy from
    # `init/1`, never refreshed). Re-read the persisted row first so the
    # idempotence guard in the `:mark_ended` action sees the *real* `ended_at`
    # — otherwise a stale "still running" struct lets a loser (an exit racing
    # an operator's Kill) overwrite the winner's `end_reason`/`ended_at`.
    current =
      case get(session.id) do
        {:ok, fresh} -> fresh
        {:error, :not_found} -> session
      end

    with {:ok, ended} <- Ash.update(current, %{end_reason: reason}, action: :mark_ended) do
      Phoenix.PubSub.broadcast(Wardmast.PubSub, lifecycle_topic(), {:session_ended, ended.id})
      _ = final_usage_ingest(ended)
      _ = archive_session_jsonl(ended)
      _ = purge_transcript_pipe(ended)
      _ = RepoCheckout.teardown(ended)
      {:ok, ended}
    end
  end

  # One last synchronous sweep of just this session's own JSONL (bd-9mrzti) —
  # the periodic `Wardmast.Sessions.UsageIngest` sweep only looks at non-ended
  # sessions, so without this a session's final turns (up to its
  # `interval_ms`) would sit unswept on a row nothing will read again, and
  # `/sessions` would show a stale total for an ended session forever.
  # Best-effort, same reasoning as `archive_session_jsonl/1`: a metering
  # hiccup must never block a session from ending.
  defp final_usage_ingest(%Session{} = session) do
    Wardmast.Sessions.UsageIngest.ingest(dirs: [], sessions: [session])
  rescue
    e ->
      Logger.warning(
        "Sessions.mark_ended: final usage ingest raised for #{session.id}: " <>
          Exception.message(e)
      )

      :ok
  end

  # Best-effort: `archive_session/4` already reduces every failure mode to
  # `{:ok, report}` (see its moduledoc), so this can only fail by raising,
  # which is exactly what the `rescue` is for — a session ending must never
  # be blocked by its own archival. Synchronous by design, not "never on the
  # caller's critical path" as an earlier revision of this comment claimed:
  # it runs inline inside `mark_ended/2`, which is on the Kill path, the
  # adoption/orphan sweeps, and (§11's own reader) `Stream`'s `:alive`
  # handler.
  defp archive_session_jsonl(%Session{} = session) do
    Wardmast.Worker.SessionArchive.archive_coordinator_session(session)
  rescue
    e ->
      Logger.warning(
        "Sessions.mark_ended: archive_coordinator_session raised for #{session.id}: " <>
          Exception.message(e)
      )

      :ok
  end

  # The tmux pipe file (`Naming.pipe_path/1`) lives on tmpfs and is no longer
  # closed when the last client detaches (`Stream`'s moduledoc, bd-5pelo2
  # finding 1) — nothing else deletes it once a session is truly over, so
  # without this it sits in RAM for the whole `TranscriptRetention` window
  # even though the durable, redacted `<id>.raw` already holds its content
  # (bd-5pelo2 round 5 finding 5). Safe here: every path that reaches
  # `mark_ended/2` (Kill, the `:alive` exit handler, the adoption/orphan
  # sweeps) has already established the pane's writer is gone before calling
  # it. Best-effort — a missing or unremovable file must never block the row
  # from ending.
  defp purge_transcript_pipe(%Session{id: id}) do
    case Naming.pipe_path(id) do
      {:ok, path} ->
        case File.rm(path) do
          :ok ->
            :ok

          {:error, :enoent} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Sessions.mark_ended: pipe purge failed path=#{path}: #{inspect(reason)}"
            )

            :ok
        end

      {:error, _reason} ->
        :ok
    end
  end

  @doc """
  The PubSub topic session lifecycle changes (`mark_ended/2`, and
  `request_open/1`'s open request) are published on — the fleet-wide
  counterpart to `usage_topic/1`'s per-session one (bd-bsdeb2).
  """
  @spec lifecycle_topic() :: String.t()
  def lifecycle_topic, do: "sessions:lifecycle"

  @doc """
  Ask whatever session docks are listening to open `session_id` and expand it
  (bd-1lszsc).

  The dock is a **sticky nested LiveView** with its own process, and the pages
  that need to put something in it — the issue detail page's Refine button, the
  board card's — are separate processes holding no reference to it. A page
  cannot `send/2` the dock, and `send_update/2` is for LiveComponents, not
  LiveViews. So the request goes over the same lifecycle topic the dock is
  already subscribed to for its own reasons.

  Broadcast rather than addressed: the dashboard is loopback-only and
  single-operator (§10.4), so "every dock this operator has open" and "the dock
  that asked" differ only if they have two tabs up — in which case both showing
  the session they just asked for is the right answer, not a bug.

  Advisory, not a command. `WardmastWeb.SessionDockLive` re-validates the id
  against the sessions that actually exist before opening anything, exactly as
  it does with the `localStorage` payload a browser hands it.
  """
  @spec request_open(String.t()) :: :ok | {:error, term()}
  def request_open(session_id) when is_binary(session_id) do
    Phoenix.PubSub.broadcast(
      Wardmast.PubSub,
      lifecycle_topic(),
      {:session_open_requested, session_id}
    )
  end

  @doc "Mark a session's scope confirmed live (launch, or re-adoption)."
  @spec mark_running(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def mark_running(%Session{} = session), do: Ash.update(session, %{}, action: :mark_running)

  @doc """
  Record a rollover onto a new provider-side session id (§7.5).

  A long session that hits `--resume` or compaction moves onto a new
  `<sid>.jsonl`, and the ledger is keyed on that string — so the row has to
  track the *current* id, not the one it launched with.
  """
  @spec record_provider_session(Session.t(), String.t()) ::
          {:ok, Session.t()} | {:error, term()}
  def record_provider_session(%Session{} = session, provider_session_id)
      when is_binary(provider_session_id) do
    Ash.update(session, %{provider_session_id: provider_session_id},
      action: :record_provider_session
    )
  end

  @doc "Note that a client is attached — the idle-deadline input (§4.6 item 2)."
  @spec touch_client(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def touch_client(%Session{} = session), do: Ash.update(session, %{}, action: :touch_client)

  @doc "Note that a turn happened — the other idle-deadline input (§4.6 item 2, phase 10)."
  @spec touch_turn(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def touch_turn(%Session{} = session), do: Ash.update(session, %{}, action: :touch_turn)

  @doc """
  Stamp that the soft-budget stop note was typed into the session at `at`
  (bd-cq6kua, `Wardmast.Sessions.BudgetWatch`).
  """
  @spec record_budget_note(Session.t(), DateTime.t()) :: {:ok, Session.t()} | {:error, term()}
  def record_budget_note(%Session{} = session, %DateTime{} = at) do
    Ash.update(session, %{budget_noted_at: at}, action: :record_budget_note)
  end

  @doc """
  Pin (or unpin) a session against the idle-TTL sweep (§4.6 item 2, phase 10).

  A `keep_alive` session is never a candidate for `Wardmast.Sessions.IdleReaper`,
  however long it has gone without a client or a turn.
  """
  @spec set_keep_alive(Session.t(), boolean()) :: {:ok, Session.t()} | {:error, term()}
  def set_keep_alive(%Session{} = session, keep_alive?) when is_boolean(keep_alive?) do
    Ash.update(session, %{keep_alive: keep_alive?}, action: :set_keep_alive)
  end

  @doc """
  Change a session's operator-supplied display name (bd-o2vtsz).

  Wardmast-side only: a session already running keeps whatever `--name` gave it
  at launch (or none), because there is no safe way to rewrite a live
  session's own `sessions/<pid>.json` from outside — see the `name` attribute
  doc on `Wardmast.Sessions.Session`. `nil` clears an operator name, dropping
  display back to the `ai-title` rung of `Wardmast.Sessions.DisplayName`.
  """
  @spec rename(Session.t(), String.t() | nil) :: {:ok, Session.t()} | {:error, term()}
  def rename(%Session{} = session, name) when is_binary(name) or is_nil(name) do
    Ash.update(session, %{name: name}, action: :rename)
  end

  @doc """
  Persist that §8.3's bridge-verification poll never found a `bridge-session`
  record (bd-cdretj).

  `verify_bridge/2` already calls `broadcast_error/2` on this outcome, but
  that is fire-and-forget over `Phoenix.PubSub`: a session with no attached
  client at that moment never sees it, and the usual case is exactly that —
  verification runs in the ~15s right after launch, before an operator has
  opened the session. This gives a client that attaches *after* the fact
  something durable to check instead of a plain terminal indistinguishable
  from a healthy one.
  """
  @spec mark_bridge_unavailable(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def mark_bridge_unavailable(%Session{} = session) do
    Ash.update(session, %{}, action: :mark_bridge_unavailable)
  end

  @doc """
  Clear a `bridge_status: :unavailable` once a `bridge-session` record is
  actually observed (bd-cdretj round 2) — an operator who fixed the bridge
  by hand after the fact (`/remote-control` retried in the session) leaves
  no other trace on this row, so the badge and list label would otherwise
  keep reporting a failure that already resolved itself.
  """
  @spec mark_bridge_available(Session.t()) :: {:ok, Session.t()} | {:error, term()}
  def mark_bridge_available(%Session{} = session) do
    Ash.update(session, %{}, action: :mark_bridge_available)
  end

  @doc """
  The usage-ledger rows attributable to a session, oldest first.

  Joined **by string** on the provider session id, not by foreign key (§7.4
  item 4: "`Usage.Event` references it by the existing `session_id` string; no
  FK churn"). That is the id `Wardmast.Sessions.UsageIngest` already stamps on
  every `source: :coordinator_session` row it writes, so the rows the metering
  phase has been writing since bd-be804c join to a session row the moment one
  exists for them.

  Returns `[]` for a session that has not yet been assigned a provider session
  id — with no key there is nothing to join on, which is not the same as "no
  spend", and phase 7's HUD is where that distinction gets surfaced.
  """
  @spec usage_events(Session.t() | String.t() | nil) :: [Event.t()]
  def usage_events(%Session{provider_session_id: sid}), do: usage_events(sid)
  def usage_events(nil), do: []

  def usage_events(provider_session_id) when is_binary(provider_session_id) do
    Event
    |> Ash.Query.filter(session_id == ^provider_session_id)
    |> Ash.Query.sort(occurred_at: :asc)
    |> Ash.read!()
  end

  @doc """
  The PubSub topic a session's live `usage` events are published on (§7.5).

  Phase 4 wires the **transport** for the HUD feed — `WardmastWeb.SessionChannel`
  subscribes on join and forwards anything published here as a `usage` event —
  without deciding what goes in it. Phase 7 is the producer; until then the
  topic simply has no publisher, which is the cheapest possible placeholder.
  """
  @spec usage_topic(String.t()) :: String.t()
  def usage_topic(session_id) when is_binary(session_id), do: "session_usage:" <> session_id

  @doc "Publish a live usage payload to a session's attached clients (§7.5)."
  @spec broadcast_usage(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_usage(session_id, payload) when is_binary(session_id) and is_map(payload) do
    Phoenix.PubSub.broadcast(
      Wardmast.PubSub,
      usage_topic(session_id),
      {:session_usage, session_id, payload}
    )
  end

  @doc """
  The fleet-wide PubSub topic a session's spend **today** is reported on
  (bd-cq6kua, HC T10) — the input `Wardmast.Sessions.BudgetWatch` acts on.

  Fleet-wide rather than per session (`usage_topic/1`), because the watch is
  one process for every session: it must hear a session nobody is attached to
  as well as one with a browser open. See `report_spend/2`.
  """
  @spec spend_topic() :: String.t()
  def spend_topic, do: "sessions:spend"

  @doc """
  Report what a session has spent today (UTC), in USD, to the soft-budget
  watch (bd-cq6kua). Two producers: `Wardmast.Sessions.Stream`'s live usage
  tick (~2s, while a client is attached) and `Wardmast.Sessions.UsageIngest`'s
  sweep (every few minutes, attached or not). Fire-and-forget.
  """
  @spec report_spend(String.t(), number()) :: :ok | {:error, term()}
  def report_spend(session_id, spent_usd) when is_binary(session_id) and is_number(spent_usd) do
    Phoenix.PubSub.broadcast(
      Wardmast.PubSub,
      spend_topic(),
      {:session_spend, session_id, spent_usd}
    )
  end

  @doc """
  Publish an out-of-band error to a session's attached clients — currently
  just §8.3's `bridge_unavailable` (`verify_bridge/2`).

  On the same topic `broadcast_usage/2` uses: `usage_topic/1`'s doc already
  says it is "the transport for the HUD feed… without deciding what goes in
  it", and `WardmastWeb.SessionChannel` already subscribes there on join, so a
  second producer needs no new subscription. `WardmastWeb.SessionChannel`
  forwards this as the channel's own `error` event (`%{code, detail}`),
  which is the one already wired end-to-end to the terminal's error surface
  — no client-side change needed.

  A session with no attached client when this fires never sees it: there is
  nothing to persist to (§8.3's verification is a best-effort live signal),
  and an operator opening the session page later gets a working terminal —
  same as any other channel-only notification this transport already has.
  """
  @spec broadcast_error(String.t(), map()) :: :ok | {:error, term()}
  def broadcast_error(session_id, payload) when is_binary(session_id) and is_map(payload) do
    Phoenix.PubSub.broadcast(
      Wardmast.PubSub,
      usage_topic(session_id),
      {:session_error, session_id, payload}
    )
  end

  @doc """
  The command runner module in force: `:runner` option, then application
  config, then the real one for this OS — `Runner.Darwin` on macOS (no
  systemd), `Runner.Host` elsewhere.
  """
  @spec runner(keyword()) :: module()
  def runner(opts \\ []) do
    Keyword.get(opts, :runner) ||
      Application.get_env(:wardmast, :sessions_runner) ||
      default_runner(Naming.os())
  end

  defp default_runner(:darwin), do: Runner.Darwin
  defp default_runner(_os), do: Runner.Host

  @doc """
  The terminal back end in force: `:terminal` option, then application config,
  then the real one (phase 4 — `Wardmast.Sessions.Terminal`).

  Same resolution order as `runner/1`, and the same purpose: the transport is
  tested headlessly against a scripted PTY rather than a tmux server.
  """
  @spec terminal(keyword()) :: module()
  def terminal(opts \\ []) do
    Keyword.get(opts, :terminal) ||
      Application.get_env(:wardmast, :sessions_terminal) ||
      Terminal.Tmux
  end

  # -- launch internals -------------------------------------------------------

  # bd-7ppo1r: the one-coordinator-per-workspace cap. The check and the insert
  # run under one node-wide lock per workspace so two simultaneous launches
  # cannot both read "none running" — the row the first writes (`:starting`)
  # is what the second then counts.
  defp create_capped_row(opts) do
    lock = {{:coordinator_cap, Keyword.get(opts, :workspace_id)}, self()}

    :global.trans(lock, fn ->
      with :ok <- CoordinatorDefaults.check_cap(opts), do: create_row(opts)
    end)
  end

  defp create_row(opts) do
    Ash.create(Session, %{
      provider: Keyword.get(opts, :provider, :claude_code),
      workspace_id: Keyword.get(opts, :workspace_id),
      issue_id: Keyword.get(opts, :issue_id),
      config_dir: Keyword.get(opts, :config_dir),
      cwd: Keyword.get(opts, :cwd),
      name: Keyword.get(opts, :name),
      auth_mode: Keyword.get(opts, :auth_mode, :seeded_credentials),
      remote_control: Keyword.get(opts, :remote_control, false),
      can_dispatch: Keyword.get(opts, :can_dispatch, false),
      kind: Keyword.get(opts, :kind, :coordinator),
      login_account: Keyword.get(opts, :login_account),
      launch_warning: Keyword.get(opts, :launch_warning)
    })
  end

  defp start_scope(session, opts) do
    {command, args} = launch_argv(session, opts)

    case run(runner(opts), command, args, env: Provider.env(session)) do
      {_out, 0} ->
        with {:ok, running} <- mark_running(session) do
          # Starts §11's raw-transcript capture up front instead of waiting
          # on a browser's first `attach/2` — a session nobody ever opens
          # would otherwise never be captured at all (bd-5pelo2 round 5
          # finding 1). Fire-and-forget: `ensure_reader/2` logs and swallows
          # its own failures, and a session whose eager start failed still
          # gets a reader from the first real `attach/2`. Skippable via
          # `:ensure_reader` (see `launch/1`'s doc) for a test that needs to
          # drive the first `open_stream/1` itself.
          if Keyword.get(opts, :ensure_reader, true) do
            _ = Wardmast.Sessions.Stream.ensure_reader(running, opts)
          end

          if running.remote_control do
            verify_bridge(running, opts)
          end

          {:ok, running}
        end

      {out, status} ->
        reason = "launch failed (#{command} exited #{status}): #{summarize(out)}"
        Logger.error("Wardmast.Sessions.launch/1 #{session.id}: #{reason}")
        _ = mark_ended(session, reason)
        {:error, {:launch_failed, status, out}}
    end
  end

  @doc """
  The exact argv `launch/1` spawns — RFC §4.3's shape, verbatim.

  Public so a test can assert the command shape without launching anything,
  and so `arb`/the dashboard can *show* an operator what would run.
  """
  @spec launch_argv(Session.t(), keyword()) :: {String.t(), [String.t()]}
  def launch_argv(%Session{} = session, opts \\ []) do
    cols = Keyword.get(opts, :cols, @default_cols)
    rows = Keyword.get(opts, :rows, @default_rows)

    env_args =
      session
      |> Provider.env()
      |> Enum.flat_map(fn {name, value} -> ["-e", "#{name}=#{value}"] end)

    args =
      [
        "--user",
        "--scope",
        "--quiet",
        "--collect",
        "--unit=#{Naming.unit_arg(session.id)}",
        "tmux",
        "-S",
        session.tmux_socket,
        "new-session",
        "-d",
        "-s",
        Naming.tmux_session(session),
        "-x",
        to_string(cols),
        "-y",
        to_string(rows),
        "-c",
        session.cwd
      ] ++ env_args ++ [Keyword.get(opts, :command) || Provider.command(session)]

    {"systemd-run", args}
  end

  defp run(runner, command, args, opts \\ []) do
    runner.run(command, args, Keyword.put_new(opts, :stderr_to_stdout, true))
  end

  # §8.3 design consequence 2: never report "reachable remotely" on the
  # strength of having passed `--remote-control` — poll the JSONL for the
  # bridge-session record instead. Backgrounded so a launch that requested
  # Remote Control does not block the caller for up to
  # `:bridge_verify_timeout_ms`; `broadcast_error/2` is how the result reaches
  # an already-attached client, same transport `broadcast_usage/2` uses.
  defp verify_bridge(session, opts) do
    if Keyword.get(opts, :verify_bridge, true) do
      verify_fun = Keyword.get(opts, :bridge_verify_fun, &BridgeVerification.verify/2)
      verify_opts = bridge_verify_opts(opts)

      Task.Supervisor.start_child(Wardmast.TaskSupervisor, fn ->
        handle_bridge_verification(
          session,
          verify_fun.(session.config_dir, verify_opts),
          verify_opts
        )
      end)
    end

    :ok
  end

  # `:bridge_verify_timeout_ms` / `:bridge_verify_poll_interval_ms` fall
  # through to application config — same resolution `Provisioning`'s
  # `agent_command/2` uses for `:sessions_agent_command` — so a caller
  # that never sees `launch/1`'s opts (a LiveView `handle_event`) can
  # still pin this down for a test without threading options through it.
  defp bridge_verify_opts(opts) do
    [
      timeout_ms:
        Keyword.get(opts, :bridge_verify_timeout_ms) ||
          Application.get_env(
            :wardmast,
            :sessions_bridge_verify_timeout_ms,
            @default_bridge_verify_timeout_ms
          ),
      poll_interval_ms:
        Keyword.get(opts, :bridge_verify_poll_interval_ms) ||
          Application.get_env(
            :wardmast,
            :sessions_bridge_verify_poll_interval_ms,
            @default_bridge_verify_poll_interval_ms
          )
    ]
  end

  defp handle_bridge_verification(_session, :ok, _verify_opts), do: :ok

  defp handle_bridge_verification(session, {:error, :bridge_unavailable}, verify_opts) do
    Logger.warning("Wardmast.Sessions: remote control bridge never came up for #{session.id}")

    case mark_bridge_unavailable(session) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Wardmast.Sessions: could not persist bridge_status for #{session.id}: #{inspect(reason)}"
        )
    end

    broadcast_error(session.id, %{
      code: "bridge_unavailable",
      detail: "no bridge-session record within #{verify_opts[:timeout_ms]}ms"
    })
  end

  defp summarize(out) when is_binary(out) do
    out |> String.trim() |> String.split("\n") |> Enum.take(3) |> Enum.join(" / ")
  end

  defp summarize(out), do: inspect(out)

  # Provisioning errors carry their own operator-facing message where they have
  # one (§10.2's refusal, mode A's missing token); everything else is a
  # filesystem tuple and inspects fine.
  defp describe({_tag, _path, message}) when is_binary(message), do: message
  defp describe({_tag, message}) when is_binary(message), do: message
  defp describe(reason), do: inspect(reason)
end
