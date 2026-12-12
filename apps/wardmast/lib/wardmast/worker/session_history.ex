defmodule Wardmast.Worker.SessionHistory do
  @moduledoc """
  Carry a Claude session's JSONL across runs, so `claude --resume <sid>` finds it.

  `--resume` looks the session up in `$CLAUDE_CONFIG_DIR/projects/<slug>/<sid>.jsonl`.
  A containerised (`sandbox.backend: podman`) run gets its own per-run config dir
  (`Wardmast.Worker.ContainerSpawn`), so the prior run's JSONL is not there and the
  CLI exits with "No conversation found with session ID" (bd-atsde3).

  `find/1` locates the history of one session — in the config dir a prior run
  recorded (`Run.config_dir`), else in that run's `Wardmast.Worker.SessionArchive`
  — and `seed/3` copies exactly that one file into a new config dir. Nothing else
  of the prior config dir (credentials, other sessions) is touched.
  `Wardmast.Worker.Dispatch` uses `available?/1` to fall back to a briefing resume
  when the history is gone (pruned, never archived).

  A resume placed on a node (bd-4ic681) gets `seed_redacted/4` instead: the same
  one file, with every known secret and credential-shaped token taken out, since
  that copy leaves the primary (`Wardmast.Worker.ContainerSpawn.remote_spec/3`).
  """

  require Logger
  require Ash.Query

  alias Wardmast.Agents.Codex
  alias Wardmast.Redaction
  alias Wardmast.Usage.ClaudeSessionFile
  alias Wardmast.Usage.CodexSessionFile
  alias Wardmast.Worker.SessionArchive
  alias Wardmast.Worker.WorkerEnv
  alias Wardmast.Workers.Run

  @max_age_seconds 14 * 86_400

  @type source :: {:file, String.t()} | {:archive, String.t()}

  @doc """
  Directory of the host-side session store: `<output_log_root>/session-history/`,
  one `<session_id>.jsonl` per session.

  A podman run's config dir lives in its run tmp dir and is deleted when the
  worker goes down (a finished run's stop, a server restart, the boot sweep).
  `preserve/1` copies the session out first, so the resume lookup finds it after
  the container and its tmp dir are gone, whether or not the run ever reached
  its completion-time `SessionArchive`.
  """
  @spec store_dir() :: String.t()
  def store_dir, do: Path.join(Wardmast.Worker.OutputLog.root(), "session-history")

  @doc "Absolute path of the stored JSONL for `session_id`."
  @spec store_path(String.t()) :: String.t()
  def store_path(session_id), do: Path.join(store_dir(), session_id <> ".jsonl")

  @doc """
  Copy every session JSONL under `<run_tmp>/claude-config/projects/*/` and
  every Codex rollout under `<run_tmp>/codex-home/sessions/*/*/*/` into
  `store_dir/0` (`0600`, atomically), **redacted** with the run's workspace
  secret values exactly as `Wardmast.Worker.SessionArchive` does — this is a
  second persistence path, and a secret must not escape redaction on it. The
  task is resolved from the `Run` row carrying the session id, else from the
  run tmp dir's label (`RunTmp.create/1`). Returns the session ids kept, and
  prunes entries older than 14 days. Best-effort: never raises, and a dir
  with no session history is a no-op.
  """
  @spec preserve(String.t() | nil) :: [String.t()]
  def preserve(run_tmp) when is_binary(run_tmp) do
    claude_kept =
      run_tmp
      |> Path.join("claude-config/projects/*/*.jsonl")
      |> Path.wildcard()
      |> Enum.flat_map(&preserve_file(&1, run_tmp))

    codex_kept =
      run_tmp
      |> Path.join("codex-home/sessions/*/*/*/rollout-*.jsonl")
      |> Path.wildcard()
      |> Enum.flat_map(&preserve_codex_file(&1, run_tmp))

    kept = claude_kept ++ codex_kept
    if kept != [], do: prune()
    kept
  rescue
    _ -> []
  end

  def preserve(_), do: []

  @doc "Remove the stored copy of `session_id` (it has been seeded into a new run)."
  @spec discard(String.t()) :: :ok
  def discard(session_id) when is_binary(session_id) and session_id != "" do
    _ = File.rm(store_path(session_id))
    :ok
  end

  @doc "Delete store entries older than the retention window. Returns the count."
  @spec prune() :: non_neg_integer()
  def prune do
    cutoff = System.os_time(:second) - @max_age_seconds

    case File.ls(store_dir()) do
      {:ok, entries} ->
        entries
        |> Enum.map(&Path.join(store_dir(), &1))
        |> Enum.count(fn path ->
          case File.stat(path, time: :posix) do
            {:ok, %File.Stat{mtime: mtime}} when mtime < cutoff -> File.rm(path) == :ok
            _ -> false
          end
        end)

      _ ->
        0
    end
  end

  defp preserve_file(path, run_tmp) do
    sid = Path.basename(path, ".jsonl")

    case File.read(path) do
      {:ok, raw} -> preserve_bytes(sid, raw, path, run_tmp)
      {:error, reason} -> log_preserve_error(path, reason)
    end
  end

  defp preserve_codex_file(path, run_tmp) do
    with {:ok, raw} <- File.read(path),
         sid when is_binary(sid) <- codex_thread_id(raw, path),
         :ok <- plain_session_id(sid) do
      preserve_bytes(sid, raw, path, run_tmp)
    else
      {:error, reason} -> log_preserve_error(path, reason)
      _ -> []
    end
  end

  defp preserve_bytes(sid, raw, path, run_tmp) do
    dest = store_path(sid)
    tmp = dest <> ".#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(store_dir()),
         redacted = Redaction.redact(raw, secret_values(sid, run_tmp)),
         :ok <- check_not_stale(dest, redacted),
         :ok <- File.write(tmp, redacted),
         _ = File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, dest) do
      [sid]
    else
      :stale ->
        []

      {:error, reason} ->
        File.rm(tmp)
        log_preserve_error(path, reason)
    end
  end

  defp log_preserve_error(path, reason) do
    Logger.warning("SessionHistory: cannot preserve #{path}: #{inspect(reason)}")
    []
  end

  # The store is keyed by session id alone, and the boot sweep can reap an older
  # run tmp of the same session after a newer run was preserved. A transcript only
  # grows, so a shorter copy is the stale one: keep the stored entry.
  defp check_not_stale(dest, redacted) do
    case File.stat(dest) do
      {:ok, %File.Stat{size: size}} when size > byte_size(redacted) -> :stale
      _ -> :ok
    end
  end

  defp secret_values(sid, run_tmp) do
    task_id =
      case runs_for(sid) do
        [%{task_id: task_id} | _] -> task_id
        [] -> label_task_id(run_tmp)
      end

    WorkerEnv.secret_values(task_id)
  end

  # `RunTmp.create/1` names dirs `<slug>-<unix seconds>-<unique int>`.
  defp label_task_id(run_tmp) do
    case Regex.run(~r/^(.+)-\d+-\d+$/, Path.basename(run_tmp)) do
      [_, slug] -> slug
      _ -> nil
    end
  end

  @doc "Where `session_id`'s JSONL can be read from, or `:not_found`."
  @spec find(String.t() | nil) :: {:ok, source()} | :not_found
  def find(session_id) when is_binary(session_id) and session_id != "" do
    runs = runs_for(session_id)

    with :not_found <- find_live(runs, session_id),
         :not_found <- find_stored(session_id) do
      find_archived(runs)
    end
  end

  def find(_), do: :not_found

  defp find_live(runs, session_id) do
    Enum.find_value(runs, :not_found, fn run ->
      case locate_session_file(run.config_dir, session_id, Map.get(run, :provider)) do
        {:ok, path} -> {:ok, {:file, path}}
        :not_found -> nil
      end
    end)
  end

  defp locate_session_file(config_dir, session_id, "codex"),
    do: CodexSessionFile.locate(config_dir, session_id)

  defp locate_session_file(config_dir, session_id, _provider) do
    case ClaudeSessionFile.locate(config_dir, session_id) do
      {:ok, _} = ok -> ok
      :not_found -> CodexSessionFile.locate(config_dir, session_id)
    end
  end

  defp find_stored(session_id) do
    if File.regular?(store_path(session_id)),
      do: {:ok, {:file, store_path(session_id)}},
      else: :not_found
  end

  defp find_archived(runs) do
    case Enum.find(runs, &SessionArchive.archived?(&1.id)) do
      nil -> :not_found
      run -> {:ok, {:archive, run.id}}
    end
  end

  @spec available?(String.t() | nil) :: boolean()
  def available?(session_id), do: match?({:ok, _}, find(session_id))

  @doc """
  Copy `session_id`'s JSONL into `config_dir` (for Claude:
  `projects/<slug of cwd>/<sid>.jsonl`; for Codex:
  `sessions/YYYY/MM/DD/rollout-<ts>-<sid>.jsonl`). Already present is a
  success. `{:error, :not_found}` when no source holds it.
  """
  @spec seed(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def seed(config_dir, cwd, session_id, opts \\ []) do
    provider = normalize_provider(opts)

    case locate_session_file(config_dir, session_id, provider) do
      {:ok, _} ->
        :ok

      :not_found ->
        with {:ok, source} <- find(session_id),
             {:ok, bytes} <- read(source),
             dest =
               Path.join(config_dir, destination_rel(provider, cwd, session_id, source, bytes)),
             :ok <- File.mkdir_p(Path.dirname(dest)),
             :ok <- File.write(dest, bytes) do
          # Only a store-sourced seed discards the entry. When the live file is
          # read instead and the reaper preserves it afterwards, the entry stays
          # until the 14-day `prune/0`.
          if source == {:file, store_path(session_id)}, do: discard(session_id)
          Logger.info("SessionHistory: seeded session #{session_id} into #{config_dir}")
          :ok
        else
          :not_found -> {:error, :not_found}
          {:error, _} = error -> error
        end
    end
  end

  @doc """
  `seed/4` for a run on **another machine** (a node, bd-4ic681): the copy written
  into `config_dir` is redacted (`redact_transcript/2` with `secret_values`),
  because unlike a local seed it leaves the primary. A copy already there (an
  earlier seed of the same run, or that run's own upload from its node) is used
  as it is.

  `{:ok, %{path, bytes, sha256}}`, `path` relative to `config_dir`;
  `{:error, :not_found}` when no source holds the session, `{:error,
  :bad_session_id}` for an id that is not a plain token.
  """
  @spec seed_redacted(String.t(), String.t(), String.t(), [String.t() | nil], keyword()) ::
          {:ok, %{path: String.t(), bytes: non_neg_integer(), sha256: String.t()}}
          | {:error, term()}
  def seed_redacted(config_dir, cwd, session_id, secret_values, opts \\ []) do
    provider = normalize_provider(opts)

    with :ok <- plain_session_id(session_id),
         {:ok, rel, bytes} <-
           seed_redacted_for_provider(provider, config_dir, cwd, session_id, secret_values) do
      {:ok,
       %{
         path: rel,
         bytes: byte_size(bytes),
         sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
       }}
    end
  end

  defp seed_redacted_for_provider("codex", config_dir, _cwd, session_id, secret_values) do
    case CodexSessionFile.locate(config_dir, session_id) do
      {:ok, existing} ->
        rel = Path.relative_to(existing, config_dir)

        with :ok <- check_no_symlinks(config_dir, rel),
             {:ok, bytes} <- File.read(existing) do
          {:ok, rel, bytes}
        end

      :not_found ->
        with {:ok, source} <- find(session_id),
             {:ok, raw} <- read(source),
             bytes = redact_transcript(raw, secret_values),
             rel = codex_rel_path(source, bytes, session_id),
             dest = Path.join(config_dir, rel),
             :ok <- check_no_symlinks(config_dir, rel),
             :ok <- File.mkdir_p(Path.dirname(dest)),
             :ok <- File.write(dest, bytes) do
          _ = File.chmod(dest, 0o600)
          Logger.info("SessionHistory: seeded session #{session_id}, redacted, into #{dest}")
          {:ok, rel, bytes}
        else
          :not_found -> {:error, :not_found}
          {:error, _} = error -> error
        end
    end
  end

  defp seed_redacted_for_provider(_claude, config_dir, cwd, session_id, secret_values) do
    rel = Path.join(["projects", ClaudeSessionFile.project_slug(cwd), session_id <> ".jsonl"])
    dest = Path.join(config_dir, rel)

    with {:ok, bytes} <- seeded_copy(dest, session_id, secret_values) do
      {:ok, rel, bytes}
    end
  end

  defp check_no_symlinks(root, rel) do
    rel
    |> Path.split()
    |> Enum.reduce_while(root, fn seg, acc ->
      path = Path.join(acc, seg)

      case File.lstat(path) do
        {:ok, %File.Stat{type: :symlink}} -> {:halt, {:error, {:not_a_regular_file, :symlink}}}
        _ -> {:cont, path}
      end
    end)
    |> case do
      {:error, _} = err -> err
      _ -> :ok
    end
  end

  defp plain_session_id(sid) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/, sid),
      do: :ok,
      else: {:error, :bad_session_id}
  end

  # Only a regular file counts as the copy already there: anything else at that path
  # (a link above all) is never read, since what is read here goes to another machine.
  defp seeded_copy(dest, session_id, secret_values) do
    case File.lstat(dest) do
      {:ok, %File.Stat{type: :regular}} ->
        File.read(dest)

      {:ok, %File.Stat{type: type}} ->
        {:error, {:not_a_regular_file, type}}

      {:error, :enoent} ->
        with {:ok, source} <- find(session_id),
             {:ok, raw} <- read(source),
             bytes = redact_transcript(raw, secret_values),
             :ok <- File.mkdir_p(Path.dirname(dest)),
             :ok <- File.write(dest, bytes) do
          _ = File.chmod(dest, 0o600)
          Logger.info("SessionHistory: seeded session #{session_id}, redacted, into #{dest}")
          {:ok, bytes}
        else
          :not_found -> {:error, :not_found}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  @doc """
  A session JSONL with every secret taken out, for a copy that leaves the primary:
  each of `secret_values` verbatim and JSON-escaped (as it appears inside a JSON
  string) and then, line by line so a match cannot span two records, the
  credential shapes `Wardmast.Redaction.redact_patterns/1` knows (a token nobody
  registered). Each line stays one JSON record.
  """
  @spec redact_transcript(binary(), [String.t() | nil]) :: binary()
  def redact_transcript(bytes, secret_values) when is_binary(bytes) do
    values =
      for value <- secret_values,
          is_binary(value) and value != "",
          form <- [value, json_escaped(value)],
          uniq: true,
          do: form

    bytes
    |> Redaction.redact(values)
    |> String.split("\n")
    |> Enum.map_join("\n", &Redaction.redact_patterns/1)
  end

  defp json_escaped(value) do
    encoded = Jason.encode!(value)
    binary_part(encoded, 1, byte_size(encoded) - 2)
  end

  @doc "The session id a claude (`--resume <sid>`) or codex (`exec resume ... -- <sid> <prompt>`) argv resumes, if any."
  @spec resume_session_id([String.t()] | nil) :: String.t() | nil
  def resume_session_id(argv) when is_list(argv) do
    case Enum.drop_while(argv, &(&1 != "--resume")) do
      ["--resume", sid | _] when is_binary(sid) and sid != "" -> sid
      _ -> Codex.resume_thread_id(argv)
    end
  end

  def resume_session_id(_), do: nil

  defp normalize_provider(opts) do
    case Keyword.get(opts, :provider, "claude") do
      p when is_atom(p) and not is_nil(p) -> Atom.to_string(p)
      p when is_binary(p) and p != "" -> p
      _ -> "claude"
    end
  end

  defp destination_rel("codex", _cwd, session_id, source, bytes),
    do: codex_rel_path(source, bytes, session_id)

  defp destination_rel(_claude, cwd, session_id, _source, _bytes),
    do: Path.join(["projects", ClaudeSessionFile.project_slug(cwd), session_id <> ".jsonl"])

  defp codex_rel_path({:file, path}, bytes, sid) do
    case Regex.run(
           ~r/(sessions\/\d{4}\/\d{2}\/\d{2}\/rollout-[A-Za-z0-9_-]+\.jsonl)\z/,
           path
         ) do
      [_, rel] -> rel
      _ -> codex_rel_path_from_bytes(bytes, sid)
    end
  end

  defp codex_rel_path(_source, bytes, sid), do: codex_rel_path_from_bytes(bytes, sid)

  defp codex_rel_path_from_bytes(bytes, sid) do
    dt = codex_timestamp(bytes) || DateTime.utc_now()
    y = dt.year |> Integer.to_string() |> String.pad_leading(4, "0")
    m = dt.month |> Integer.to_string() |> String.pad_leading(2, "0")
    d = dt.day |> Integer.to_string() |> String.pad_leading(2, "0")
    hh = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    mm = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    ss = dt.second |> Integer.to_string() |> String.pad_leading(2, "0")
    "sessions/#{y}/#{m}/#{d}/rollout-#{y}-#{m}-#{d}T#{hh}-#{mm}-#{ss}-#{sid}.jsonl"
  end

  defp codex_timestamp(bytes) when is_binary(bytes) do
    first = bytes |> String.split("\n", parts: 2) |> List.first("")

    with {:ok, %{"type" => "session_meta"} = obj} <- Jason.decode(String.trim(first)),
         ts when is_binary(ts) <- get_in(obj, ["payload", "timestamp"]) || obj["timestamp"],
         {:ok, dt, _} <- DateTime.from_iso8601(ts) do
      DateTime.shift_zone!(dt, "Etc/UTC")
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp codex_thread_id(bytes, path) do
    first = bytes |> String.split("\n", parts: 2) |> List.first("")

    case Jason.decode(String.trim(first)) do
      {:ok, %{"type" => "session_meta", "payload" => payload}} when is_map(payload) ->
        non_empty(payload["session_id"]) || non_empty(payload["id"]) ||
          codex_thread_id_from_path(path)

      _ ->
        codex_thread_id_from_path(path)
    end
  rescue
    _ -> codex_thread_id_from_path(path)
  end

  defp codex_thread_id_from_path(path) do
    base = Path.basename(path, ".jsonl")

    cond do
      match =
          Regex.run(
            ~r/-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\z/i,
            base
          ) ->
        Enum.at(match, 1)

      match = Regex.run(~r/\Arollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-(.+)\z/, base) ->
        Enum.at(match, 1)

      match = Regex.run(~r/\Arollout-(.+)\z/, base) ->
        Enum.at(match, 1)

      true ->
        nil
    end
  end

  defp non_empty(s) when is_binary(s) and s != "", do: s
  defp non_empty(_), do: nil

  # A run's tmp dir is reaped asynchronously when its worker stops, so a `:file`
  # source found a moment ago may be gone by the time it is read; the reaper
  # preserves the session into the store first, so fall back to that.
  defp read({:file, path}) do
    case File.read(path) do
      {:error, :enoent} = error ->
        with {sid, ".jsonl"} <- {Path.basename(path, ".jsonl"), Path.extname(path)},
             {:ok, _} <- File.stat(store_path(sid)) do
          File.read(store_path(sid))
        else
          _ -> error
        end

      other ->
        other
    end
  end

  defp read({:archive, run_id}), do: SessionArchive.read(run_id)

  defp runs_for(session_id) do
    Run
    |> Ash.Query.filter(session_id == ^session_id)
    |> Ash.Query.sort(started_at: :desc)
    |> Ash.read!()
  rescue
    _ -> []
  end
end
