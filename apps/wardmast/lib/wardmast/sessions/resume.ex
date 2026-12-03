defmodule Wardmast.Sessions.Resume do
  @moduledoc """
  Resume-on-relaunch for browser-hosted coordinator sessions (bd-avph78, HC T12;
  RFC §7.5 / §12.5).

  A coordinator session ends for reasons that have nothing to do with the work
  being finished: a host reboot, the `Wardmast.Sessions.IdleReaper`'s TTL, a
  killed scope. Relaunching it cold throws away the conversation. Claude Code can
  pick it back up (`claude --resume <provider session id>`) as long as the
  session's JSONL is where it looks: `<CLAUDE_CONFIG_DIR>/projects/<slug of
  cwd>/<id>.jsonl`.

  This module decides whether that is possible (`plan/1`) and puts the
  transcript where the new row's CLI will look (`seed/3`). `Wardmast.Sessions.relaunch/2`
  drives both.

  ## What a relaunch resumes

  A relaunch is a **new row** (new id, scope, config dir and cwd — a session is
  scaffolded per id), linked to the one it came from by `resumed_from_id`. The
  provider session id it resumes is the old row's **current** one
  (`Session.provider_session_id`, kept current across `--resume`/compaction
  rollover by `Wardmast.Sessions.Stream`, §7.5): the newest transcript in a
  rollover chain carries its parents' lines, so resuming the newest resumes the
  whole conversation. When the reader never got to persist a rollover, `plan/1`
  also looks at the newest `*.jsonl` in the old config dir and prefers it if it
  is newer than the recorded one.

  The new row is seeded with the resumed id as its own `provider_session_id`;
  the reader then follows any later rollover exactly as it does for a fresh
  session, so a relaunched row is itself relaunchable, and `lineage/1` walks the
  chain of rows.

  ## Where the transcript comes from

    1. the old row's config dir (still on disk after a reboot or an idle reap —
       nothing deletes a session dir when it ends);
    2. the `Wardmast.Worker.SessionArchive` copy `Wardmast.Sessions.mark_ended/2`
       took (the CLI prunes its own store at ~21 days).

  Neither → the provider session is **gone** and the relaunch starts cold.

  ## The cold-start fallback is visible

  Every reason `plan/1` can return `{:cold, reason}` for is a sentence the
  operator reads on the sessions list (`resume_note`): never a silent downgrade.
  """

  alias Wardmast.Sessions
  alias Wardmast.Sessions.Session
  alias Wardmast.Usage.ClaudeSessionFile
  alias Wardmast.Worker.SessionArchive

  @max_lineage 50

  @typedoc "Where a resumable transcript can be read from."
  @type source :: {:file, String.t()} | {:archive, String.t()}

  @type plan ::
          {:resume, %{provider_session_id: String.t(), source: source()}}
          | {:cold, String.t()}

  @doc """
  Whether `session` may be relaunched at all: an ended coordinator session (not a
  pair, refine or login session — those are bound to a ticket or an account
  flow, not to a conversation worth resuming).
  """
  @spec relaunchable?(Session.t()) :: boolean()
  def relaunchable?(%Session{status: :ended, kind: :coordinator, issue_id: nil}), do: true
  def relaunchable?(%Session{}), do: false

  @doc """
  Whether relaunching `session` would **resume** it — what the sessions list
  uses to offer "Resume" rather than a plain relaunch.
  """
  @spec offer?(Session.t()) :: boolean()
  def offer?(%Session{} = session),
    do: relaunchable?(session) and match?({:resume, _}, plan(session))

  @doc """
  Decide how relaunching the (ended) `session` would start: `{:resume, %{...}}`
  with the provider session id and where its transcript is, or `{:cold, reason}`.
  """
  @spec plan(Session.t()) :: plan()
  def plan(%Session{provider: provider}) when provider != :claude_code do
    {:cold, "#{provider} sessions have no resumable provider session; starting cold"}
  end

  def plan(%Session{config_dir: config_dir} = session) do
    case current_provider_session_id(session) do
      nil ->
        {:cold, "the previous session never recorded a provider session id; starting cold"}

      sid ->
        resolve(session, config_dir, sid)
    end
  end

  defp resolve(session, config_dir, sid) do
    with :ok <- plain_id(sid),
         {:ok, source} <- locate(session, config_dir, sid) do
      {:resume, %{provider_session_id: sid, source: source}}
    else
      {:error, :bad_id} ->
        {:cold,
         "the recorded provider session id #{inspect(sid)} is not a plain id; starting cold"}

      :not_found ->
        {:cold,
         "provider session #{sid} is missing or expired (no transcript in the previous " <>
           "session's config dir or archive); starting cold"}
    end
  end

  defp locate(session, config_dir, sid) do
    case ClaudeSessionFile.locate(config_dir, sid) do
      {:ok, path} ->
        {:ok, {:file, path}}

      :not_found ->
        if SessionArchive.archived?(session.id),
          do: {:ok, {:archive, session.id}},
          else: :not_found
    end
  end

  @doc """
  Copy the planned transcript into `config_dir/projects/<slug of cwd>/<sid>.jsonl`
  — where the new row's `claude --resume <sid>` looks it up. An already-present
  copy is left alone. `{:error, reason}` when the source cannot be read or
  written; the caller then starts cold.
  """
  @spec seed(plan(), String.t() | nil, String.t() | nil) :: :ok | {:error, term()}
  def seed({:resume, %{provider_session_id: sid, source: source}}, config_dir, cwd)
      when is_binary(config_dir) and config_dir != "" and is_binary(cwd) and cwd != "" do
    dest =
      Path.join([config_dir, "projects", ClaudeSessionFile.project_slug(cwd), sid <> ".jsonl"])

    if File.regular?(dest) do
      :ok
    else
      with {:ok, bytes} <- read(source),
           :ok <- File.mkdir_p(Path.dirname(dest)),
           :ok <- File.write(dest, bytes) do
        _ = File.chmod(dest, 0o600)
        :ok
      end
    end
  end

  def seed(_plan, _config_dir, _cwd), do: {:error, :no_config_dir}

  defp read({:file, path}), do: File.read(path)
  defp read({:archive, id}), do: SessionArchive.read(id)

  @doc """
  The chain of rows `session` was relaunched through, newest first, starting with
  `session` itself. Bounded, and stops at a missing row.
  """
  @spec lineage(Session.t()) :: [Session.t()]
  def lineage(%Session{} = session), do: lineage(session, [], MapSet.new())

  defp lineage(%Session{id: id} = session, acc, seen) do
    acc = [session | acc]

    with prev when is_binary(prev) <- session.resumed_from_id,
         false <- MapSet.member?(seen, prev),
         true <- length(acc) < @max_lineage,
         {:ok, parent} <- Sessions.get(prev) do
      lineage(parent, acc, MapSet.put(seen, id))
    else
      _ -> Enum.reverse(acc)
    end
  end

  # The recorded id, unless the newest transcript in the row's config dir is a
  # newer rollover the reader never persisted (§7.5's wrinkle).
  defp current_provider_session_id(%Session{config_dir: config_dir} = session) do
    recorded = blank_to_nil(session.provider_session_id)

    case newest_in_dir(config_dir) do
      nil ->
        recorded

      {newest_id, _mtime} when is_nil(recorded) ->
        newest_id

      {newest_id, newest_mtime} ->
        if newest_id != recorded and newest_mtime > recorded_mtime(config_dir, recorded),
          do: newest_id,
          else: recorded
    end
  end

  defp recorded_mtime(config_dir, sid) do
    case ClaudeSessionFile.locate(config_dir, sid) do
      {:ok, path} -> mtime(path)
      :not_found -> 0
    end
  end

  defp newest_in_dir(config_dir) when is_binary(config_dir) and config_dir != "" do
    case Path.wildcard(Path.join([config_dir, "projects", "*", "*.jsonl"])) do
      [] ->
        nil

      paths ->
        path = Enum.max_by(paths, &mtime/1)
        {Path.basename(path, ".jsonl"), mtime(path)}
    end
  end

  defp newest_in_dir(_), do: nil

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      _ -> 0
    end
  end

  defp blank_to_nil(value) when is_binary(value) and value != "", do: value
  defp blank_to_nil(_), do: nil

  defp plain_id(sid) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/, sid),
      do: :ok,
      else: {:error, :bad_id}
  end
end
