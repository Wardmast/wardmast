defmodule Wardmast.NodeAgent.CredentialWatch do
  @moduledoc """
  The node's half of a Codex run's credential carry-back (SI9a,
  `docs/design/remote-workers.md` §21.3.3): one watch per run whose login lives in its
  tmpfs config home (`Wardmast.NodeAgent.Secrets.config_home/2`), started by
  `Wardmast.NodeAgent.Run` once the container runs.

  The CLI refreshes its ChatGPT token in the run's **live copy**, the only one it touches,
  and the server then retires the refresh token the primary's copies still hold. So every
  `interval_ms` (5 s) the watch compares the live `auth.json` with the bytes it last
  delivered or sent, and `PUT`s a change to `/nodes/runs/:run/credentials/codex`
  (`WardmastWeb.NodeCredentialController`) as `application/octet-stream`, with the node
  credential. The primary stages the bytes and hands them to its unchanged
  `AuthSync.sync/2`, whose answer (`adopted`, `unchanged`, `superseded`, `invalid`) is
  final for those bytes: they are not sent again.

  ## What is read

  Only a regular file in a real directory, as `AuthSync.read_regular/1` reads a run copy:
  the worker controls `CODEX_HOME`, so a link there (to a key the node can read, say) is
  never followed. The file is opened only after `lstat` says it is a regular file, and
  kept only if the opened file is that same file (inode and device) and at most 64 KiB,
  the route's cap (`Wardmast.Nodes.CredentialSync.max_bytes/0`).

  ## Retry, and where pending bytes wait

  What the primary did not answer for (no answer at all, a `5xx`, a `404` while the node's
  session is not there yet after a primary restart, a `408` or `429`) is tried again after
  `Wardmast.NodeAgent.Backoff.delay/2` (1 s doubling to 30 s), and each try **re-reads**
  the file, so only the newest bytes ever go. The watch keeps a sha256 of what it last
  sent, never the bytes: pending bytes stay where the CLI wrote them, on the tmpfs, and
  are never written to a persistent path (`Retained` holds only the disk config dir's
  transcripts).

  ## The end of the run

  `finish/2` is the last upload, which `Run` makes before anything else of its end path
  (cleanup, the final checkout, the `exit` report, `retain`), so a re-open's spec is not
  built from a mirror that lacks the last rotation. From then on the config home is the
  watch's, and it removes it (recursively, following no link) as soon as nothing is left
  to send: `:done`, the home is gone. `:pending` means it could not land: the watch keeps
  the home on the tmpfs and keeps retrying until the primary answers or `give_up_ms` (30
  minutes, the grant's life past the run's end,
  `Wardmast.Nodes.Session.credential_grant_ttl_ms/0`) has gone by, then removes it. The
  `Run` process dying without a `finish/2` is the same end. `release/2` is a new open of
  the same run taking its config home back: one last try, then the home goes, before the
  answer. `run_ids/0` lists every run a watch still holds, which the reaper leaves alone.
  """

  # A shutdown lets an upload already out finish (connect + receive, 20 s) before the
  # watch removes the home it holds; the supervisor stops its watches in parallel.
  use GenServer, restart: :temporary, shutdown: 30_000

  alias Wardmast.NodeAgent.{Backoff, Config, Secrets}

  require Logger

  @registry Wardmast.NodeAgent.CredentialRegistry
  @supervisor Wardmast.NodeAgent.CredentialSupervisor

  @interval_ms 5_000
  @give_up_ms 30 * 60_000
  # The route's cap (`Wardmast.Nodes.CredentialSync.max_bytes/0`).
  @max_bytes 64 * 1024
  @connect_timeout_ms 5_000
  @receive_timeout_ms 15_000
  # An upload already out, then the final one: each at most connect + receive.
  @finish_timeout_ms 2 * (@connect_timeout_ms + @receive_timeout_ms) + 5_000

  # The login file of each provider whose rotation is carried back, relative to the run's
  # config home. What the hello lists as `caps.credential_sync`.
  @files %{"codex" => "auth.json"}

  # ---- client ---------------------------------------------------------------------

  @doc "The registry and supervisor the watches run under (before the run supervisor)."
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    [
      Supervisor.child_spec({Registry, keys: :unique, name: @registry}, id: @registry),
      Supervisor.child_spec(
        {DynamicSupervisor, name: @supervisor, strategy: :one_for_one},
        id: @supervisor
      )
    ]
  end

  @doc "The providers whose login this agent carries back: `caps.credential_sync`."
  @spec providers() :: [String.t()]
  def providers, do: @files |> Map.keys() |> Enum.sort()

  @doc """
  The provider whose login is at `link` (a `secret_files` link under a tmpfs config dir),
  or `nil`: `"auth.json"` is Codex's.
  """
  @spec provider_of(String.t()) :: String.t() | nil
  def provider_of(link) do
    Enum.find_value(@files, fn {provider, file} -> if file == link, do: provider end)
  end

  @doc "The digest a watch compares the live file by (sha256)."
  @spec digest(binary()) :: binary()
  def digest(bytes) when is_binary(bytes), do: :crypto.hash(:sha256, bytes)

  @doc """
  Watch run `run`'s login in its config home under `:runtime_dir`. Options: `:provider`
  (default `"codex"`), `:delivered` (the `digest/1` of the bytes the spec delivered, or
  `nil`), `:config` (the agent's `Wardmast.NodeAgent.Config`: the primary's URL, the node
  credential), `:owner` (default the caller), `:interval_ms` (5 s), `:backoff`
  (`Backoff.delay/2` options) and `:give_up_ms` (30 minutes).
  """
  @spec start(String.t(), keyword()) :: DynamicSupervisor.on_start_child()
  def start(run, opts) when is_binary(run) do
    opts = Keyword.put_new(opts, :owner, self())
    DynamicSupervisor.start_child(@supervisor, {__MODULE__, {run, opts}})
  end

  @doc false
  def start_link({run, opts}), do: GenServer.start_link(__MODULE__, {run, opts}, name: via(run))

  @doc """
  The run is over (its container is gone): upload the last rotation now, and from then on
  the config home is the watch's. `:done` when nothing is left to send (the home is gone),
  `:pending` when it could not land, or no answer came in `timeout` (the watch keeps the
  home and removes it when it is done; see the moduledoc), `:none` when no watch runs for
  `run` (the home is the run's to remove).
  """
  @spec finish(String.t(), timeout()) :: :done | :pending | :none
  def finish(run, timeout \\ @finish_timeout_ms) do
    GenServer.call(via(run), :finish, timeout)
  catch
    :exit, {:timeout, _} -> :pending
    :exit, _ -> :none
  end

  @doc """
  A new open of `run` takes its config home: what a watch still holds gets one last try,
  then the watch removes the home and ends, before it answers. `:ok` once no watch holds
  it (or none ran): the old watch is gone, so the new open may watch the run under the
  same name at once. `{:error, :busy}` when the watch did not answer, or end, in
  `timeout`, so the home may still go under a new one: the open is refused rather than
  raced.
  """
  @spec release(String.t(), timeout()) :: :ok | {:error, :busy}
  def release(run, timeout \\ @finish_timeout_ms) do
    case GenServer.whereis(via(run)) do
      nil -> :ok
      pid -> release_watch(pid, timeout)
    end
  end

  # The watch ends as it answers, but a registry frees its name only once it is dead.
  defp release_watch(pid, timeout) do
    ref = Process.monitor(pid)

    with :ok <- call_release(pid, timeout),
         :ok <- await_down(ref, pid, timeout) do
      :ok
    else
      :busy ->
        Process.demonitor(ref, [:flush])
        {:error, :busy}
    end
  end

  defp call_release(pid, timeout) do
    GenServer.call(pid, :release, timeout)
  catch
    :exit, {:timeout, _} -> :busy
    # already ending, or gone: its `DOWN` follows
    :exit, _ -> :ok
  end

  defp await_down(ref, pid, timeout) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      timeout -> :busy
    end
  end

  @doc "The runs a watch is held for (the reaper leaves their secrets directory alone)."
  @spec run_ids() :: [String.t()]
  def run_ids do
    Registry.select(@registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  defp via(run), do: {:via, Registry, {@registry, run}}

  # ---- server ---------------------------------------------------------------------

  @impl true
  def init({run, opts}) do
    # A shutdown of the agent reaches `terminate/2`, which removes a home still held.
    Process.flag(:trap_exit, true)
    provider = Keyword.get(opts, :provider, "codex")
    runtime_dir = Keyword.fetch!(opts, :runtime_dir)

    state = %{
      run: run,
      provider: provider,
      runtime_dir: runtime_dir,
      file: Path.join(Secrets.config_home(runtime_dir, run), Map.fetch!(@files, provider)),
      config: Keyword.fetch!(opts, :config),
      owner: Process.monitor(Keyword.fetch!(opts, :owner)),
      # the digest of the bytes last delivered or answered for: never the bytes
      sent: Keyword.get(opts, :delivered),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      backoff: Keyword.get(opts, :backoff, []),
      give_up_ms: Keyword.get(opts, :give_up_ms, @give_up_ms),
      # failed uploads in a row: the backoff's exponent
      failures: 0,
      timer: nil,
      # Whose the config home is: the run's while it runs (`:run`), the watch's from the
      # run's end (`:held`) until it removes it (`:removed`), whatever way it ends.
      home: :run,
      # while `:held` with an upload pending: the monotonic time it is given up at
      deadline: nil,
      # the last read refusal logged, so a link is reported once, not every poll
      refused: nil
    }

    {:ok, schedule(state, state.interval_ms)}
  end

  # The home is removed before any reply: the caller may write a new one at once (`release/2`).
  @impl true
  def handle_call(:finish, _from, state) do
    case attempt(take_home(state)) do
      {:failed, state} -> {:reply, :pending, pending(state)}
      {_sent_or_nothing, state} -> {:stop, :normal, :done, remove_home(state)}
    end
  end

  def handle_call(:release, _from, state) do
    {_result, state} = attempt(take_home(state))
    {:stop, :normal, :ok, remove_home(state)}
  end

  @impl true
  def handle_info(:poll, %{home: :run} = state) do
    case attempt(%{state | timer: nil}) do
      {:failed, state} -> {:noreply, schedule(state, backoff(state))}
      {_sent_or_nothing, state} -> {:noreply, schedule(state, state.interval_ms)}
    end
  end

  def handle_info(:poll, state) do
    case attempt(%{state | timer: nil}) do
      {:failed, state} -> retry_or_give_up(state)
      {_sent_or_nothing, state} -> {:stop, :normal, remove_home(state)}
    end
  end

  # The run's process ended without a `finish/2` (it was killed): its end, all the same.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner: ref, home: :run} = state) do
    case attempt(take_home(state)) do
      {:failed, state} -> {:noreply, pending(state)}
      {_sent_or_nothing, state} -> {:stop, :normal, remove_home(state)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Stopped while it held the home (the agent shutting down mid-retry): the login goes.
  @impl true
  def terminate(_reason, %{home: :held} = state) do
    remove_home(state)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # ---- one try -----------------------------------------------------------------------

  # `{:sent, state}` (the primary answered), `{:nothing, state}` (no change, or no file a
  # watch may read) or `{:failed, state}` (not answered: try again later).
  defp attempt(state) do
    case read(state.file) do
      {:ok, bytes} ->
        digest = digest(bytes)
        if digest == state.sent, do: {:nothing, state}, else: upload(state, bytes, digest)

      {:skip, reason} ->
        {:nothing, note_refusal(state, reason)}
    end
  end

  defp upload(state, bytes, digest) do
    case put(state, bytes) do
      {:answered, result} ->
        Logger.info(
          "node agent: run #{state.run}'s #{state.provider} login carried back: #{result}"
        )

        {:sent, %{state | sent: digest, failures: 0}}

      {:retry, reason} ->
        failures = state.failures + 1

        if failures == 1 do
          Logger.warning(
            "node agent: run #{state.run}'s #{state.provider} login was not carried back " <>
              "(#{describe(reason)}); retrying"
          )
        end

        {:failed, %{state | failures: failures}}
    end
  end

  defp put(state, bytes) do
    config = state.config

    request =
      Req.new(
        [
          url: Config.http_url(config, "/nodes/runs/#{state.run}/credentials/#{state.provider}"),
          method: :put,
          headers: [
            {"authorization", "Bearer " <> config.credential},
            {"content-type", "application/octet-stream"},
            {"content-length", Integer.to_string(byte_size(bytes))}
          ],
          body: bytes,
          retry: false,
          connect_options: [timeout: @connect_timeout_ms],
          receive_timeout: @receive_timeout_ms
        ] ++ (config.req_options || [])
      )

    case Req.request(request) do
      {:ok, %Req.Response{status: 200, body: %{"result" => result}}} when is_binary(result) ->
        {:answered, result}

      {:ok, %Req.Response{status: 200}} ->
        {:answered, "ok"}

      {:ok, %Req.Response{status: 422}} ->
        {:answered, "invalid"}

      # Not an answer about these bytes: nobody to ask yet (a 404 while the node's session is
      # not back after a primary restart), or the primary could not take them now.
      {:ok, %Req.Response{status: status}} when status in [404, 408, 429] or status >= 500 ->
        {:retry, {:http, status}}

      {:ok, %Req.Response{status: status}} ->
        {:answered, "refused (#{status})"}

      {:error, exception} ->
        {:retry, {:transport, exception}}
    end
  end

  defp describe({:http, status}), do: "HTTP #{status}"
  defp describe({:transport, %{reason: reason}}), do: inspect(reason, limit: 5)
  defp describe({:transport, other}), do: inspect(other, limit: 5)

  # ---- the end -----------------------------------------------------------------------

  # The run is over: its container is gone, so the file is final, and the home is the watch's.
  defp take_home(state), do: %{cancel_timer(state) | home: :held}

  defp pending(state) do
    deadline = System.monotonic_time(:millisecond) + state.give_up_ms
    schedule(%{state | deadline: deadline}, backoff(state))
  end

  defp retry_or_give_up(state) do
    if System.monotonic_time(:millisecond) >= state.deadline do
      Logger.warning(
        "node agent: run #{state.run}'s last #{state.provider} login rotation could not be " <>
          "carried back in #{div(state.give_up_ms, 1000)} s; it is dropped (if the primary's " <>
          "login then fails to refresh, run `codex login` there)"
      )

      {:stop, :normal, remove_home(state)}
    else
      {:noreply, schedule(state, backoff(state))}
    end
  end

  # `Secrets.remove_config_home/2`: recursive, following no link; idempotent.
  defp remove_home(state) do
    :ok = Secrets.remove_config_home(state.runtime_dir, state.run)
    %{state | home: :removed}
  end

  # ---- reading the live file ---------------------------------------------------------

  # A regular file in a real directory, at most the route's cap, read from the very file
  # `lstat` saw (a link swapped in between is refused, not followed).
  defp read(file) do
    with :ok <- real_dir(Path.dirname(file)),
         {:ok, stat} <- regular(file),
         {:ok, fd} <- open(file) do
      try do
        with :ok <- same_file(fd, stat), do: read_capped(fd, <<>>)
      after
        :file.close(fd)
      end
    end
  end

  defp real_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{type: type}} -> {:skip, {:home_not_a_directory, type}}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp regular(file) do
    case File.lstat(file) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > @max_bytes ->
        {:skip, {:too_large, size}}

      {:ok, %File.Stat{type: :regular} = stat} ->
        {:ok, stat}

      {:ok, %File.Stat{type: type}} ->
        {:skip, {:not_a_regular_file, type}}

      {:error, reason} ->
        {:skip, reason}
    end
  end

  defp open(file) do
    case :file.open(file, [:read, :raw, :binary]) do
      {:ok, fd} -> {:ok, fd}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp same_file(fd, %File.Stat{inode: inode, major_device: device}) do
    case :file.read_file_info(fd) do
      {:ok, info} ->
        case File.Stat.from_record(info) do
          %File.Stat{type: :regular, inode: ^inode, major_device: ^device} -> :ok
          _other -> {:skip, :replaced_while_read}
        end

      {:error, reason} ->
        {:skip, reason}
    end
  end

  defp read_capped(fd, acc) do
    case :file.read(fd, @max_bytes + 1 - byte_size(acc)) do
      {:ok, data} ->
        acc = acc <> data
        if byte_size(acc) > @max_bytes, do: {:skip, :too_large}, else: read_capped(fd, acc)

      :eof ->
        {:ok, acc}

      {:error, reason} ->
        {:skip, reason}
    end
  end

  # A missing file is not worth a word (a keyless login, or the CLI mid-rename); anything
  # else the worker put there is, once.
  defp note_refusal(state, :enoent), do: state
  defp note_refusal(%{refused: reason} = state, reason), do: state

  defp note_refusal(state, reason) do
    Logger.warning(
      "node agent: run #{state.run}'s #{state.provider} login is not read: " <>
        inspect(reason, limit: 5)
    )

    %{state | refused: reason}
  end

  # ---- timers ------------------------------------------------------------------------

  defp schedule(state, ms), do: %{state | timer: Process.send_after(self(), :poll, ms)}

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(state) do
    Process.cancel_timer(state.timer)
    %{state | timer: nil}
  end

  defp backoff(state), do: Backoff.delay(max(state.failures - 1, 0), state.backoff)
end
