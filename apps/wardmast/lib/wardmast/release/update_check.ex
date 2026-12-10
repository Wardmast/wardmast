defmodule Wardmast.Release.UpdateCheck do
  @moduledoc """
  Periodically asks GitHub for the latest published Wardmast release and records
  whether it is newer than the running version. **Check and notify only** — it
  never deploys or restarts anything.

  The result (`state/1`) is `%{enabled, latest, release_url, checked_at,
  update_available?, migrations_pending, error}`, held in memory and served by `GET /api/version`,
  the home page and `arb version`. A failed check (rate limit, network, parse)
  is stored in `:error` and keeps the last good `latest`; it is never logged
  above `:debug` and never crashes the process.

  `migrations_pending` answers the operator's "does this update migrate the
  database?" before they click Update: the release workflow publishes
  `arbiter-<tag>-migrations.txt` (one migration name per line), and the names not
  yet in this database's `schema_migrations` are the pending ones. `nil` means
  unknown (older release without the manifest, or the lookup failed); `[]` means
  none.

  ## "Latest" matches `arb server deploy`

  Both use `GET /repos/<release repo>/releases/latest` (`WARDMAST_RELEASE_REPO`, else
  the repo the build was stamped with — `Wardmast.Version.release_repo/0`), which GitHub
  defines as the newest non-draft, non-prerelease release. `GITHUB_TOKEN` is
  sent when set (needed for a private repo); otherwise the request is
  unauthenticated and conditional (`If-None-Match`) so a 304 does not count
  against the rate limit.

  ## Version comparison

  `newer?/2` compares `major.minor.patch` numerically. A `-published`
  suffix or `git describe` suffix (`-5-gabc1234`) on the running version is
  ignored, i.e. it counts as that release. A latest tag carrying a pre-release
  suffix (`-rc1`) is never reported, and unparseable versions are never an
  update.

  ## Configuration

  `config :wardmast, :update_check` (prod enables it; dev/test leave it off):

    * `:enabled` — master switch. `WARDMAST_UPDATE_CHECK=0` also disables it, for
      air-gapped installs.
    * `:interval_ms` — base interval (default 6h, jittered ±10%);
      `WARDMAST_UPDATE_CHECK_INTERVAL_HOURS` overrides.
    * `:initial_delay_ms` — delay before the first check (default 1 minute).
  """

  use GenServer

  require Logger

  alias Wardmast.BoundaryMode

  @default_interval_ms :timer.hours(6)
  @default_initial_delay_ms :timer.minutes(1)
  @default_manual_interval_ms :timer.seconds(60)
  @default_api "https://api.github.com"

  @empty %{
    enabled: false,
    latest: nil,
    release_url: nil,
    checked_at: nil,
    update_available?: false,
    migrations_pending: nil,
    error: nil
  }

  # ── public API ────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    if enabled?(opts) do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  def child_spec(opts) do
    %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Current result. Reports `enabled: false` when the checker is not running."
  @spec state(GenServer.server()) :: map()
  def state(server \\ __MODULE__) do
    GenServer.call(server, :state)
  catch
    :exit, _ -> @empty
  end

  @doc "Run a check now (synchronously) and return the resulting state."
  @spec check_now(GenServer.server()) :: map()
  def check_now(server \\ __MODULE__), do: GenServer.call(server, :check_now, 60_000)

  @doc """
  The operator-triggered check behind the dashboard button, `arb server
  update-check` and the `update_check` MCP tool. Runs a check unless a manual
  check already ran within `:manual_interval_ms` (default 60 s), in which case
  the cached result is returned at once, so a stuck button cannot hammer the
  GitHub API. Returns `{:fresh | :cached, result}`; `{:disabled, result}` when
  the checker is not running.
  """
  @spec check_limited(GenServer.server()) :: {:fresh | :cached | :disabled, map()}
  def check_limited(server \\ __MODULE__) do
    GenServer.call(server, :check_limited, 60_000)
  catch
    :exit, _ -> {:disabled, @empty}
  end

  @doc """
  True when `latest` is a stable release newer than `running`.
  """
  @spec newer?(String.t() | nil, String.t() | nil) :: boolean()
  def newer?(latest, running) do
    with {:ok, l} <- parse_latest(latest),
         {:ok, r} <- parse_running(running) do
      l > r
    else
      _ -> false
    end
  end

  # ── GenServer ─────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    feed = resolve_feed(opts)

    state = %{
      result: %{@empty | enabled: true},
      etag: nil,
      task: nil,
      waiters: [],
      repo: feed.repo,
      feed_url: feed.url,
      feed_error: feed.error,
      github_api: opts[:github_api],
      boundary_opts: boundary_opts_for(opts, feed),
      running: Keyword.get_lazy(opts, :running_version, &Wardmast.Version.app_version/0),
      applied_migrations: Keyword.get(opts, :applied_migrations, &applied_migrations/0),
      manifest: nil,
      last_manual_at: nil,
      manual_interval_ms: Keyword.get(opts, :manual_interval_ms, @default_manual_interval_ms),
      interval_ms: Keyword.get(opts, :interval_ms, interval_ms()),
      req_options: Keyword.get(opts, :req_options, [])
    }

    case Keyword.get(
           opts,
           :initial_delay_ms,
           config(:initial_delay_ms, @default_initial_delay_ms)
         ) do
      :infinity -> :ok
      ms -> Process.send_after(self(), :check, ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:state, _from, state) do
    result =
      if BoundaryMode.update_check_allowed?(state.boundary_opts),
        do: state.result,
        else: %{@empty | enabled: false}

    {:reply, result, state}
  end

  # The HTTP fetch runs in a separate process so `state/1` stays answerable
  # while GitHub is slow; `check_now/1` callers wait in `:waiters`.
  def handle_call(:check_now, from, state) do
    if BoundaryMode.update_check_allowed?(state.boundary_opts) do
      {:noreply, state |> start_check() |> Map.update!(:waiters, &[from | &1])}
    else
      {:reply, %{@empty | enabled: false}, state}
    end
  end

  def handle_call(:check_limited, from, state) do
    if BoundaryMode.update_check_allowed?(state.boundary_opts) do
      now = System.monotonic_time(:millisecond)

      if state.task == nil and state.last_manual_at != nil and
           now - state.last_manual_at < state.manual_interval_ms do
        {:reply, {:cached, state.result}, state}
      else
        state = %{state | last_manual_at: now}
        {:noreply, state |> start_check() |> Map.update!(:waiters, &[{:fresh, from} | &1])}
      end
    else
      {:reply, {:disabled, %{@empty | enabled: false}}, state}
    end
  end

  @impl true
  def handle_info(:check, state) do
    Process.send_after(self(), :check, jitter(state.interval_ms))

    if BoundaryMode.update_check_allowed?(state.boundary_opts) do
      {:noreply, start_check(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:checked, ref, new_state}, %{task: {_pid, ref, mon}} = state) do
    Process.demonitor(mon, [:flush])
    {:noreply, finish_check(%{state | task: nil}, new_state)}
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, %{task: {_, _, mon}} = state) do
    state = record_error(%{state | task: nil}, "update check exited: " <> inspect(reason))
    {:noreply, finish_check(state, state)}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp start_check(%{task: nil} = state) do
    parent = self()
    ref = make_ref()

    {:ok, pid} =
      Task.start(fn ->
        result =
          if BoundaryMode.update_check_allowed?(state.boundary_opts) do
            run_check(state)
          else
            record_error(state, "update check is disabled in boundary mode")
          end

        send(parent, {:checked, ref, result})
      end)

    %{state | task: {pid, ref, Process.monitor(pid)}}
  end

  defp start_check(state), do: state

  defp finish_check(state, %{result: result, etag: etag}) do
    Enum.each(state.waiters, fn
      {:fresh, from} -> GenServer.reply(from, {:fresh, result})
      from -> GenServer.reply(from, result)
    end)

    %{state | result: result, etag: etag, waiters: []}
  end

  # ── checking ──────────────────────────────────────────────────────────────

  defp run_check(%{feed_error: message} = state) when is_binary(message),
    do: record_error(state, message)

  defp run_check(%{feed_url: url} = state) when is_binary(url) do
    case fetch_feed(state, url) do
      {:ok, tag, prerelease?} ->
        update? = not prerelease? and newer?(tag, state.running)

        result = %{
          state.result
          | latest: tag,
            release_url: nil,
            checked_at: DateTime.utc_now(),
            update_available?: update?,
            migrations_pending: nil,
            error: nil
        }

        %{state | result: result}

      {:error, message} ->
        record_error(state, message)
    end
  rescue
    e -> record_error(state, "update check crashed: " <> Exception.message(e))
  end

  defp run_check(%{repo: repo} = state) when repo in [nil, ""] do
    record_error(state, "WARDMAST_RELEASE_REPO is not set")
  end

  defp run_check(state) do
    case fetch(state) do
      {:ok, tag, url, etag, manifest_url} ->
        update? = newer?(tag, state.running)
        manifest = if update?, do: load_manifest(state, tag, manifest_url)

        result = %{
          state.result
          | latest: tag,
            release_url: url,
            checked_at: DateTime.utc_now(),
            update_available?: update?,
            migrations_pending: pending(manifest, state),
            error: nil
        }

        %{state | result: result, etag: etag, manifest: manifest}

      :not_modified ->
        result = %{
          state.result
          | checked_at: DateTime.utc_now(),
            migrations_pending: pending(state.manifest, state),
            error: nil
        }

        %{state | result: result}

      {:error, message} ->
        record_error(state, message)
    end
  rescue
    e -> record_error(state, "update check crashed: " <> Exception.message(e))
  end

  # A feed URL serves the update manifest (docs/self-update.md, "Feed format");
  # only the tag and the prerelease flag matter for the *notice*. The signature
  # is checked by the updater, which refuses anything unsigned, so a feed that
  # lies here can at worst show a banner for an update that then fails to apply.
  defp fetch_feed(state, url) do
    req =
      [
        method: :get,
        url: url,
        headers: [{"accept", "application/json"}],
        receive_timeout: 15_000,
        retry: false
      ] ++ state.req_options

    case Req.request(req) do
      {:ok, %Req.Response{status: 200, body: %{"tag" => tag} = body}} when is_binary(tag) ->
        {:ok, tag, body["prerelease"] == true}

      {:ok, %Req.Response{status: 200}} ->
        {:error, "the update feed has no \"tag\""}

      {:ok, %Req.Response{status: status}} ->
        {:error, "the update feed returned HTTP #{status}"}

      {:error, reason} ->
        {:error, "could not reach the update feed: " <> inspect(reason)}
    end
  end

  @default_feed_repo "Wardmast/wardmast"

  # Which feed to poll: the `:feed` option / `WARDMAST_UPDATE_FEED`
  # (`github:owner/repo` or an https URL), else the repo this build was stamped
  # with, else — in the desktop app — the public `Wardmast/wardmast` releases. An
  # explicit `:repo` / `:feed_url` option (tests) wins.
  defp resolve_feed(opts) do
    parsed = parse_feed(Keyword.get_lazy(opts, :feed, fn -> env("WARDMAST_UPDATE_FEED") end))

    base =
      case parsed do
        {:github, slug} ->
          %{repo: slug, url: nil, error: nil}

        {:url, url} ->
          %{repo: nil, url: url, error: nil}

        :default ->
          %{repo: default_repo(), url: nil, error: nil}

        :invalid ->
          %{
            repo: nil,
            url: nil,
            error: "WARDMAST_UPDATE_FEED must be github:owner/repo or an https:// URL"
          }
      end

    base
    |> then(fn b -> if Keyword.has_key?(opts, :repo), do: %{b | repo: opts[:repo]}, else: b end)
    |> then(fn b -> if opts[:feed_url], do: %{b | url: opts[:feed_url]}, else: b end)
  end

  defp default_repo do
    Wardmast.Version.release_repo() ||
      if Wardmast.Release.InstallKind.desktop?(), do: @default_feed_repo
  end

  @doc """
  Parse a feed address: `nil`/empty → `:default`, `github:owner/repo`, an `https://`
  URL (or `http://` to a loopback host, for local testing); anything else is
  `:invalid` and surfaces as a check error rather than a silent fallback.
  """
  @spec parse_feed(String.t() | nil) ::
          :default | {:github, String.t()} | {:url, String.t()} | :invalid
  def parse_feed(nil), do: :default
  def parse_feed(""), do: :default

  def parse_feed("github:" <> slug) do
    if Regex.match?(~r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}, slug),
      do: {:github, slug},
      else: :invalid
  end

  def parse_feed(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        {:url, String.trim(url)}

      %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1", "::1"] ->
        {:url, String.trim(url)}

      _ ->
        :invalid
    end
  end

  defp record_error(state, message) do
    Logger.debug("Wardmast.Release.UpdateCheck: #{message}")
    %{state | result: %{state.result | checked_at: DateTime.utc_now(), error: message}}
  end

  defp fetch(state) do
    url = api(state) <> "/repos/" <> state.repo <> "/releases/latest"

    req =
      [
        method: :get,
        url: url,
        headers: headers(state.etag),
        receive_timeout: 15_000,
        retry: false
      ] ++ state.req_options

    case Req.request(req) do
      {:ok, %Req.Response{status: 200, body: %{"tag_name" => tag} = body} = resp}
      when is_binary(tag) and tag != "" ->
        etag = resp |> Req.Response.get_header("etag") |> List.first()
        {:ok, tag, body["html_url"], etag, manifest_url(body, tag)}

      {:ok, %Req.Response{status: 200}} ->
        {:error, "release response had no tag_name"}

      {:ok, %Req.Response{status: 304}} ->
        :not_modified

      {:ok, %Req.Response{status: status}} ->
        {:error, "GitHub Releases API returned HTTP #{status}"}

      {:error, reason} ->
        {:error, "could not reach GitHub: " <> inspect(reason)}
    end
  end

  # The `arbiter-<tag>-migrations.txt` asset's download URL, if the release has one.
  defp manifest_url(%{"assets" => assets}, tag) when is_list(assets) do
    name = "arbiter-#{tag}-migrations.txt"

    Enum.find_value(assets, fn
      %{"name" => ^name, "browser_download_url" => url} when is_binary(url) -> url
      _ -> nil
    end)
  end

  defp manifest_url(_body, _tag), do: nil

  # `{tag, [migration name]}` for the latest release, or nil when it has no
  # manifest or it could not be read. Kept across 304s so the file is fetched
  # once per release, not once per check.
  defp load_manifest(_state, _tag, nil), do: nil

  defp load_manifest(%{manifest: {tag, _names} = cached}, tag, _url), do: cached

  defp load_manifest(state, tag, url) do
    if BoundaryMode.enabled?() and BoundaryMode.public_url_host?(url, :github) do
      nil
    else
      do_load_manifest(state, tag, url)
    end
  end

  defp do_load_manifest(state, tag, url) do
    req =
      [method: :get, url: url, headers: headers(nil), receive_timeout: 15_000, retry: false] ++
        state.req_options

    case Req.request(req) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        names =
          body
          |> String.split("\n", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.filter(&Regex.match?(~r/\A\d+_/, &1))

        if names == [], do: nil, else: {tag, names}

      _ ->
        nil
    end
  end

  # Names in the manifest whose version is not yet applied here; nil = unknown.
  defp pending(nil, _state), do: nil

  defp pending({_tag, names}, state) do
    case state.applied_migrations.() do
      applied when is_list(applied) ->
        applied = MapSet.new(applied)

        Enum.reject(names, fn name ->
          {version, _} = Integer.parse(name)
          MapSet.member?(applied, version)
        end)

      _ ->
        nil
    end
  end

  @doc false
  # The versions recorded in this database's `schema_migrations`, or nil when
  # the read fails (the check must never crash on it).
  def applied_migrations do
    case Ecto.Adapters.SQL.query(Wardmast.Repo, "SELECT version FROM schema_migrations", []) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [v] -> v end)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp headers(etag) do
    base = [{"accept", "application/vnd.github+json"}, {"x-github-api-version", "2022-11-28"}]
    base = if etag, do: [{"if-none-match", etag} | base], else: base

    case Wardmast.SecretRefs.External.env_value("GITHUB_TOKEN") do
      nil -> base
      token -> [{"authorization", "Bearer #{token}"} | base]
    end
  end

  # ── version parsing ───────────────────────────────────────────────────────

  defp parse_latest(tag) when is_binary(tag) do
    case Regex.run(~r/^v?(\d+)\.(\d+)\.(\d+)$/, String.trim(tag)) do
      [_, a, b, c] -> {:ok, {String.to_integer(a), String.to_integer(b), String.to_integer(c)}}
      _ -> :error
    end
  end

  defp parse_latest(_), do: :error

  defp parse_running(v) when is_binary(v) do
    case Regex.run(~r/^v?(\d+)\.(\d+)\.(\d+)(?:-.*)?$/, String.trim(v)) do
      [_, a, b, c] -> {:ok, {String.to_integer(a), String.to_integer(b), String.to_integer(c)}}
      _ -> :error
    end
  end

  defp parse_running(_), do: :error

  # ── config ────────────────────────────────────────────────────────────────

  defp enabled?(opts) do
    configured? =
      Keyword.get_lazy(opts, :enabled, fn ->
        config(:enabled, false) and env("WARDMAST_UPDATE_CHECK") not in ["0", "false"]
      end)

    configured? and BoundaryMode.update_check_allowed?(boundary_opts_for(opts))
  end

  defp boundary_opts_for(opts, feed \\ nil) do
    feed = feed || resolve_feed(opts)

    opts
    |> Keyword.take([:feed, :github_api])
    |> Keyword.put(:feed_url, feed.url)
  end

  defp interval_ms do
    with hours when is_binary(hours) <- env("WARDMAST_UPDATE_CHECK_INTERVAL_HOURS"),
         {h, ""} when h > 0 <- Float.parse(hours) do
      round(h * 3_600_000)
    else
      _ -> config(:interval_ms, @default_interval_ms)
    end
  end

  defp jitter(ms), do: ms + :rand.uniform(max(div(ms, 5), 1)) - div(ms, 10)

  defp api(state) do
    raw =
      (state && Map.get(state, :github_api)) ||
        env("WARDMAST_GITHUB_API") ||
        @default_api

    String.trim_trailing(raw, "/")
  end

  defp config(key, default) do
    :wardmast |> Application.get_env(:update_check, []) |> Keyword.get(key, default)
  end

  defp env(name) do
    case Wardmast.Env.get(name) do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end
end
