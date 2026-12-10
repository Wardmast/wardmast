defmodule Wardmast.BoundaryMode do
  @moduledoc """
  Single source of truth for **boundary mode** (`boundary_mode`, BND-2).

  When `enabled?/0` is true (via `WARDMAST_BOUNDARY_MODE=true|1`,
  `config :wardmast, :boundary_mode, true`, or the `boundary_mode` installation
  setting), Wardmast refuses or disables every egress source outside explicitly
  configured internal endpoints:

    * **Update check** — disabled unless an internal mirror URL
      (`WARDMAST_UPDATE_FEED` non-public URL or `WARDMAST_GITHUB_API` non-public
      URL) is configured.
    * **Crash reporting (AppSignal)** — forced off regardless of opt-in.
    * **Dashboard fonts** — bundled locally under `/fonts/*` (always, regardless
      of boundary mode, with no external CSP entries).
    * **Container registries** — public registries (`ghcr.io`, `docker.io`,
      `quay.io`, `gcr.io`, `registry.k8s.io`, `registry.gitlab.com`, ...)
      are refused unless an internal registry prefix (`boundary.registry_prefix` /
      `WARDMAST_INTERNAL_REGISTRY`) is configured for Wardmast-managed images
      (controller, tailscale sidecar, chart, base layers).
    * **CLI downloads** — npm/GitHub/Google Cloud Storage fetches are refused
      unless an internal mirror (`WARDMAST_NPM_REGISTRY` / `WARDMAST_GITHUB_API`)
      is configured; pre-cached CLIs and pre-baked images keep working.
    * **Provider usage/quota polling** — public endpoints (`api.anthropic.com`,
      `chatgpt.com`, `auth.openai.com`, `agy /usage`) are skipped unless a
      non-public endpoint is configured (coordinating with BND-1).
    * **Tailscale `curl | bash` node join** — `GET /nodes/join`, `GET /join`,
      and `POST /nodes/pair` are refused.
  """

  alias Wardmast.Accounts.Endpoint
  alias Wardmast.Doctor.ForgeReach
  alias Wardmast.Settings
  alias Wardmast.Worker.CliFetcher.Status

  @public_registry_hosts ~w(
    ghcr.io
    docker.io
    index.docker.io
    registry-1.docker.io
    hub.docker.com
    quay.io
    gcr.io
    registry.k8s.io
    k8s.gcr.io
    registry.gitlab.com
    public.ecr.aws
    mcr.microsoft.com
    lscr.io
    cgr.dev
  )

  @public_github_hosts ~w(
    github.com
    api.github.com
    raw.githubusercontent.com
    objects.githubusercontent.com
    release-assets.githubusercontent.com
    codeload.github.com
  )

  @public_npm_hosts ~w(registry.npmjs.org npmjs.org www.npmjs.org)
  @public_agy_hosts ~w(storage.googleapis.com edgedl.me.gvt1.com antigravity.google)
  @public_anthropic_hosts ~w(api.anthropic.com claude.ai claude.com)
  @public_openai_hosts ~w(chatgpt.com api.openai.com auth.openai.com)
  @public_google_quota_hosts ~w(
    oauth2.googleapis.com
    www.googleapis.com
    aiplatform.googleapis.com
    cloudcode-pa.googleapis.com
    play.googleapis.com
    antigravity-unleash.goog
  )

  @truthy ~w(1 true TRUE True yes on)

  # ---- Mode state ------------------------------------------------------------

  @doc "True when boundary mode is forced by environment or app config."
  @spec env_enabled?() :: boolean()
  def env_enabled? do
    Application.get_env(:wardmast, :boundary_mode, false) == true or
      env_get("WARDMAST_BOUNDARY_MODE") in @truthy
  end

  @doc "True when boundary mode is active (env/config or installation setting)."
  @spec enabled?() :: boolean()
  def enabled? do
    env_enabled?() or safe_setting(:boundary_mode) == true
  end

  @doc "Internal registry prefix configured via env/app config alone (`nil` when unset)."
  @spec env_internal_registry_prefix() :: String.t() | nil
  def env_internal_registry_prefix do
    raw =
      Application.get_env(:wardmast, :internal_registry) || env_get("WARDMAST_INTERNAL_REGISTRY")

    normalize_prefix(raw)
  end

  @doc "Resolved internal registry prefix (`opts[:internal_registry]`, env/config, or `boundary.registry_prefix`)."
  @spec internal_registry_prefix(keyword()) :: String.t() | nil
  def internal_registry_prefix(opts \\ []) do
    raw =
      Keyword.get(opts, :internal_registry) ||
        env_internal_registry_prefix() ||
        safe_setting(:boundary_registry_prefix)

    normalize_prefix(raw)
  end

  defp normalize_prefix(val) when is_binary(val) do
    trimmed = val |> String.trim() |> String.trim_trailing("/")
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_prefix(_), do: nil

  # ---- Registry / image checks -----------------------------------------------

  @doc "Extract the normalized registry host from an image ref, chart ref, or registry prefix."
  @spec image_registry_host(String.t() | nil) :: String.t() | nil
  def image_registry_host(nil), do: nil

  def image_registry_host(ref) when is_binary(ref) do
    clean =
      ref
      |> String.trim()
      |> String.replace_prefix("oci://", "")
      |> String.replace_prefix("docker://", "")

    case String.split(clean, "/", parts: 2) do
      ["" | _] -> nil
      [single] -> single_segment_host(single)
      [first, _rest] -> prefix_segment_host(first)
    end
  end

  def image_registry_host(_), do: nil

  defp single_segment_host(single) do
    name = single |> String.split("@", parts: 2) |> List.first()

    if String.contains?(name, ".") or name == "localhost" or
         String.starts_with?(name, "localhost:"),
       do: strip_port(name),
       else: "docker.io"
  end

  defp prefix_segment_host(first) do
    if String.contains?(first, ".") or String.contains?(first, ":") or first == "localhost",
      do: strip_port(first),
      else: "docker.io"
  end

  @doc "True when `host` is a well-known public container registry."
  @spec public_registry_host?(String.t() | nil) :: boolean()
  def public_registry_host?(nil), do: false

  def public_registry_host?(host) when is_binary(host) do
    h = host |> String.downcase() |> String.trim_trailing(".")
    h in @public_registry_hosts or String.ends_with?(h, ".gcr.io")
  end

  @doc "True when `ref` (image, chart ref, or registry prefix) points to a public registry."
  @spec public_image?(String.t() | nil) :: boolean()
  def public_image?(ref) when is_binary(ref), do: public_registry_host?(image_registry_host(ref))
  def public_image?(_), do: false

  @doc """
  Check an operator- or repo-configured registry or image ref under boundary mode.
  Returns `:ok` when boundary mode is off or the ref is not a public registry, or
  `{:error, {:public_registry_forbidden, ref}}` when boundary mode is on and `ref`
  targets a public registry.
  """
  @spec check_registry(String.t() | nil, keyword()) ::
          :ok | {:error, {:public_registry_forbidden, String.t()}}
  def check_registry(ref, _opts \\ [])

  def check_registry(nil, _opts), do: :ok
  def check_registry("", _opts), do: :ok

  def check_registry(ref, _opts) when is_binary(ref) do
    if enabled?() and public_image?(ref) do
      {:error, {:public_registry_forbidden, ref}}
    else
      :ok
    end
  end

  @doc """
  Resolve a Wardmast-managed image or OCI chart reference under boundary mode.
  When boundary mode is off, returns `{:ok, ref}`. When boundary mode is on:
  non-public refs are allowed as-is; public refs are rewritten onto
  `internal_registry_prefix/1` when a non-public prefix is configured, and
  otherwise refused with `{:error, {:public_registry_forbidden, ref}}`.
  """
  @spec resolve_managed_image(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, {:public_registry_forbidden, String.t()}}
  def resolve_managed_image(ref, opts \\ []) when is_binary(ref) do
    if not enabled?() or not public_image?(ref) do
      {:ok, ref}
    else
      case internal_registry_prefix(opts) do
        prefix when is_binary(prefix) ->
          if public_image?(prefix) do
            {:error, {:public_registry_forbidden, ref}}
          else
            {:ok, rewrite_under_prefix(ref, prefix)}
          end

        nil ->
          {:error, {:public_registry_forbidden, ref}}
      end
    end
  end

  defp rewrite_under_prefix("oci://" <> rest, prefix),
    do: "oci://" <> rewrite_under_prefix(rest, prefix)

  defp rewrite_under_prefix("docker://" <> rest, prefix),
    do: "docker://" <> rewrite_under_prefix(rest, prefix)

  defp rewrite_under_prefix(ref, prefix) do
    case String.split(ref, "/", parts: 2) do
      [first, rest] ->
        if String.contains?(first, ".") or String.contains?(first, ":") or first == "localhost",
          do: prefix <> "/" <> rest,
          else: prefix <> "/" <> ref

      [single] ->
        prefix <> "/" <> single
    end
  end

  # ---- URL / egress checks ---------------------------------------------------

  @doc "True when `url`'s host is a known public endpoint for `category`."
  @spec public_url_host?(String.t() | nil, atom()) :: boolean()
  def public_url_host?(nil, _category), do: true
  def public_url_host?("", _category), do: true

  def public_url_host?(url, category) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{host: host} when is_binary(host) and host != "" ->
        h = String.downcase(host)
        h in public_hosts(category)

      _ ->
        true
    end
  end

  defp public_hosts(:github), do: @public_github_hosts
  defp public_hosts(:npm), do: @public_npm_hosts
  defp public_hosts(:agy), do: @public_agy_hosts
  defp public_hosts(:anthropic), do: @public_anthropic_hosts
  defp public_hosts(:openai), do: @public_openai_hosts
  defp public_hosts(:google), do: @public_google_quota_hosts

  defp public_hosts(:cli_public),
    do: @public_npm_hosts ++ @public_github_hosts ++ @public_agy_hosts

  @doc """
  True when `Wardmast.Release.UpdateCheck` may make outbound checks.
  In boundary mode, allowed only when an internal mirror URL (`WARDMAST_UPDATE_FEED`
  or `WARDMAST_GITHUB_API` pointing away from public GitHub) is configured.
  """
  @spec update_check_allowed?(keyword()) :: boolean()
  def update_check_allowed?(opts \\ []) do
    not enabled?() or match?({:ok, _url}, update_mirror_url(opts))
  end

  @doc "Returns `{:ok, mirror_url}` when an internal update mirror is configured, else `:none`."
  @spec update_mirror_url(keyword()) :: {:ok, String.t()} | :none
  def update_mirror_url(opts \\ []) do
    feed_url = Keyword.get(opts, :feed_url)
    feed = Keyword.get_lazy(opts, :feed, fn -> env_get("WARDMAST_UPDATE_FEED") end)
    github_api = Keyword.get_lazy(opts, :github_api, fn -> env_get("WARDMAST_GITHUB_API") end)

    with nil <- non_public_url(feed_url, & &1),
         nil <- non_public_http_url(feed),
         nil <- non_public_url(github_api, &String.trim_trailing(&1, "/")) do
      :none
    else
      url -> {:ok, url}
    end
  end

  defp non_public_url(val, transform) when is_binary(val) and val != "" do
    if public_url_host?(val, :github), do: nil, else: transform.(val)
  end

  defp non_public_url(_, _), do: nil

  defp non_public_http_url(val) do
    if http_url?(val) and not public_url_host?(val, :github), do: String.trim(val), else: nil
  end

  @doc "True when crash reporting may activate or send."
  @spec crash_reporting_allowed?() :: boolean()
  def crash_reporting_allowed?, do: not enabled?()

  @doc """
  `:ok` when a CLI download (`"claude"`, `"codex"`, `"agy"`, `"arb"`, or a URL)
  is allowed; `{:error, {:boundary_mode, reason}}` when refused in boundary mode.
  """
  @spec cli_download_allowed?(String.t(), keyword()) ::
          :ok | {:error, {:boundary_mode, String.t()}}
  def cli_download_allowed?(target, opts \\ [])

  def cli_download_allowed?(target, opts) when is_binary(target) do
    if enabled?() do
      check_cli_target(target, opts)
    else
      :ok
    end
  end

  defp check_cli_target(name, opts) when name in ["claude", "codex"] do
    registry = Keyword.get(opts, :registry) || env_get("WARDMAST_NPM_REGISTRY")

    if is_binary(registry) and registry != "" and not public_url_host?(registry, :npm) do
      :ok
    else
      {:error,
       {:boundary_mode,
        "CLI download for #{name} from public npm is refused in boundary mode (configure an internal npm mirror or pre-cache/pre-bake images)"}}
    end
  end

  defp check_cli_target("agy", opts) do
    agy_url = Keyword.get(opts, :agy_url) || env_get("WARDMAST_AGY_MIRROR_URL")
    agy_releases = Keyword.get(opts, :agy_releases)

    cond do
      is_binary(agy_url) and agy_url != "" and not public_url_host?(agy_url, :agy) ->
        :ok

      is_map(agy_releases) and custom_agy_releases?(agy_releases) ->
        :ok

      true ->
        {:error,
         {:boundary_mode,
          "CLI download for agy from public storage.googleapis.com is refused in boundary mode"}}
    end
  end

  defp check_cli_target("arb", opts) do
    api = Keyword.get(opts, :github_api) || env_get("WARDMAST_GITHUB_API")

    if is_binary(api) and api != "" and not public_url_host?(api, :github) do
      :ok
    else
      {:error,
       {:boundary_mode,
        "CLI download for arb from public GitHub releases is refused in boundary mode"}}
    end
  end

  defp check_cli_target("http" <> _ = url, _opts) do
    if public_url_host?(url, :cli_public) do
      {:error,
       {:boundary_mode, "CLI download from public host #{url} is refused in boundary mode"}}
    else
      :ok
    end
  end

  defp check_cli_target(other, _opts) do
    {:error, {:boundary_mode, "CLI download #{inspect(other)} is refused in boundary mode"}}
  end

  @doc """
  True when at least one internal CLI mirror (`WARDMAST_NPM_REGISTRY`,
  `WARDMAST_GITHUB_API`, `WARDMAST_AGY_MIRROR_URL`, or opts) is configured so the
  CLI fetcher scheduler has a non-public source to check.
  """
  @spec cli_fetcher_allowed?(keyword()) :: boolean()
  def cli_fetcher_allowed?(opts \\ []) do
    not enabled?() or
      Enum.any?(["claude", "agy", "arb"], &(cli_download_allowed?(&1, opts) == :ok))
  end

  defp custom_agy_releases?(table) do
    urls =
      for {_ver, platforms} when is_map(platforms) <- table,
          {_plat, {url, _sha}} when is_binary(url) <- platforms,
          do: url

    urls != [] and Enum.all?(urls, &(not public_url_host?(&1, :agy)))
  end

  @doc """
  True when provider usage/quota polling is allowed under boundary mode.
  Public endpoints (`api.anthropic.com`, `chatgpt.com`, `auth.openai.com`, `agy /usage`)
  are off unless a non-public endpoint is explicitly configured.
  """
  @spec quota_usage_allowed?(atom(), keyword()) :: boolean()
  def quota_usage_allowed?(provider, opts \\ [])

  def quota_usage_allowed?(provider, opts) do
    not enabled?() or configured_usage_endpoint(provider, opts) != nil
  end

  @doc "Returns the configured non-public usage endpoint for `provider`, or `nil`."
  @spec configured_usage_endpoint(atom(), keyword()) :: String.t() | nil
  def configured_usage_endpoint(provider, opts \\ [])

  def configured_usage_endpoint(:claude, opts) do
    url = Keyword.get(opts, :base_url) || env_get("WARDMAST_CLAUDE_USAGE_URL")
    if is_binary(url) and url != "" and not public_url_host?(url, :anthropic), do: url, else: nil
  end

  def configured_usage_endpoint(:codex, opts) do
    cfg_url = Application.get_env(:wardmast, :codex_quota, []) |> Keyword.get(:usage_url)
    url = Keyword.get(opts, :usage_url) || cfg_url || env_get("WARDMAST_CODEX_USAGE_URL")
    if is_binary(url) and url != "" and not public_url_host?(url, :openai), do: url, else: nil
  end

  def configured_usage_endpoint(:codex_refresh, opts) do
    cfg_url = Application.get_env(:wardmast, :codex_quota, []) |> Keyword.get(:refresh_url)
    url = Keyword.get(opts, :refresh_url) || cfg_url || env_get("WARDMAST_CODEX_REFRESH_URL")
    if is_binary(url) and url != "" and not public_url_host?(url, :openai), do: url, else: nil
  end

  def configured_usage_endpoint(:antigravity, opts) do
    cfg_url = Application.get_env(:wardmast, :antigravity_quota, []) |> Keyword.get(:usage_url)
    url = Keyword.get(opts, :usage_url) || cfg_url || env_get("WARDMAST_ANTIGRAVITY_USAGE_URL")
    if is_binary(url) and url != "" and not public_url_host?(url, :google), do: url, else: nil
  end

  @doc "True when `curl | bash` node join (`GET /nodes/join`, `GET /join`, `POST /nodes/pair`) is allowed."
  @spec node_join_script_allowed?() :: boolean()
  def node_join_script_allowed?, do: not enabled?()

  # ---- Doctor report ---------------------------------------------------------

  @doc """
  Structured boundary-mode report for `GET /api/server/boundary_mode` and
  `ward server doctor`: lists every egress source and whether it is disabled,
  refused, bundled locally, or pointed at a configured endpoint.
  """
  @spec doctor_report() :: map()
  def doctor_report do
    on? = enabled?()
    prefix = internal_registry_prefix()
    sources = build_sources(on?, prefix)

    problems =
      if on? do
        Enum.flat_map(sources, fn
          %{state: "misconfigured", id: id, detail: detail} -> ["#{id}: #{detail}"]
          _ -> []
        end)
      else
        []
      end

    %{
      enabled: on?,
      env_forced: env_enabled?(),
      internal_registry_prefix: prefix,
      ok: problems == [],
      problems: problems,
      sources: sources
    }
  end

  defp build_sources(on?, prefix) do
    [
      update_check_source(on?),
      crash_reporting_source(on?),
      dashboard_fonts_source(),
      container_registries_source(on?, prefix),
      cli_downloads_source(on?),
      quota_polling_source(on?),
      node_join_script_source(on?),
      model_endpoints_source(on?),
      forge_hosts_source(on?)
    ]
  end

  defp update_check_source(true) do
    case update_mirror_url() do
      {:ok, url} ->
        %{
          id: "update_check",
          name: "Update check",
          state: "configured",
          endpoint: url,
          detail: "pointed at configured internal mirror (#{url})"
        }

      :none ->
        %{
          id: "update_check",
          name: "Update check",
          state: "disabled",
          endpoint: nil,
          detail: "disabled in boundary mode (public GitHub releases blocked)"
        }
    end
  end

  defp update_check_source(false) do
    state = Wardmast.Release.UpdateCheck.state()

    %{
      id: "update_check",
      name: "Update check",
      state: if(state.enabled, do: "enabled", else: "disabled"),
      endpoint:
        if(state.enabled,
          do: env_get("WARDMAST_UPDATE_FEED") || "https://api.github.com",
          else: nil
        ),
      detail:
        if(state.enabled,
          do: "polling #{env_get("WARDMAST_UPDATE_FEED") || "GitHub releases"}",
          else: "disabled"
        )
    }
  end

  defp crash_reporting_source(true) do
    %{
      id: "crash_reporting",
      name: "Crash reporting (AppSignal)",
      state: "disabled",
      endpoint: nil,
      detail: "forced off in boundary mode"
    }
  end

  defp crash_reporting_source(false) do
    enabled? = Wardmast.CrashReporting.enabled?()

    %{
      id: "crash_reporting",
      name: "Crash reporting (AppSignal)",
      state: if(enabled?, do: "enabled", else: "disabled"),
      endpoint: if(enabled?, do: Wardmast.CrashReporting.Config.get().endpoint, else: nil),
      detail: if(enabled?, do: "opt-in active", else: "opt-in off")
    }
  end

  defp dashboard_fonts_source do
    %{
      id: "dashboard_fonts",
      name: "Dashboard fonts",
      state: "bundled",
      endpoint: "/fonts/*",
      detail: "bundled locally under priv/static/fonts (no Google Fonts / external CSP)"
    }
  end

  defp container_registries_source(true, prefix) do
    nodes_reg = safe_setting(:nodes_registry)
    chart_ref = safe_setting(:nodes_chart_ref)
    public_configured = Enum.filter([nodes_reg, chart_ref], &public_image?/1)

    cond do
      public_configured != [] ->
        %{
          id: "container_registries",
          name: "Container registries",
          state: "misconfigured",
          endpoint: Enum.join(public_configured, ", "),
          detail:
            "public registry configured (#{Enum.join(public_configured, ", ")}) — refused in boundary mode"
        }

      is_binary(prefix) or is_binary(nodes_reg) ->
        endpoint =
          Enum.reject([prefix, nodes_reg, chart_ref], &is_nil/1) |> Enum.uniq() |> Enum.join(", ")

        %{
          id: "container_registries",
          name: "Container registries",
          state: "configured",
          endpoint: endpoint,
          detail:
            "internal registry configured (#{endpoint}); public registries (ghcr.io, docker.io) refused"
        }

      true ->
        %{
          id: "container_registries",
          name: "Container registries",
          state: "disabled",
          endpoint: nil,
          detail:
            "public registries (ghcr.io, ghcr.io/tailscale, docker.io) refused; no internal registry prefix configured"
        }
    end
  end

  defp container_registries_source(false, prefix) do
    nodes_reg = safe_setting(:nodes_registry)
    endpoint = nodes_reg || prefix

    %{
      id: "container_registries",
      name: "Container registries",
      state: if(endpoint, do: "configured", else: "default"),
      endpoint: endpoint,
      detail:
        if(endpoint,
          do: "configured (#{endpoint})",
          else: "default public registries allowed (ghcr.io, docker.io)"
        )
    }
  end

  defp cli_downloads_source(true) do
    npm = env_get("WARDMAST_NPM_REGISTRY")
    gh = env_get("WARDMAST_GITHUB_API")

    mirrors =
      [
        if(is_binary(npm) and npm != "" and not public_url_host?(npm, :npm), do: "npm=#{npm}"),
        if(is_binary(gh) and gh != "" and not public_url_host?(gh, :github), do: "github=#{gh}")
      ]
      |> Enum.reject(&is_nil/1)

    if mirrors == [] do
      %{
        id: "cli_downloads",
        name: "CLI downloads",
        state: "disabled",
        endpoint: nil,
        detail:
          "disabled in boundary mode (requires pre-baked images / cached CLIs or internal mirror)"
      }
    else
      endpoint = Enum.join(mirrors, ", ")

      %{
        id: "cli_downloads",
        name: "CLI downloads",
        state: "configured",
        endpoint: endpoint,
        detail: "mirror configured (#{endpoint}); public npm/GitHub/GCS refused"
      }
    end
  end

  defp cli_downloads_source(false) do
    status = Status.build().scheduler

    %{
      id: "cli_downloads",
      name: "CLI downloads",
      state: if(status.enabled, do: "enabled", else: "disabled"),
      endpoint:
        if(status.enabled,
          do: env_get("WARDMAST_NPM_REGISTRY") || "https://registry.npmjs.org",
          else: nil
        ),
      detail: if(status.enabled, do: "scheduler active", else: "scheduler off")
    }
  end

  defp quota_polling_source(true) do
    endpoints =
      [
        configured_usage_endpoint(:claude, []),
        configured_usage_endpoint(:codex, []),
        configured_usage_endpoint(:antigravity, [])
      ]
      |> Enum.reject(&is_nil/1)

    if endpoints == [] do
      %{
        id: "quota_polling",
        name: "Provider usage/quota polling",
        state: "disabled",
        endpoint: nil,
        detail: "public quota endpoints disabled in boundary mode"
      }
    else
      joined = Enum.join(endpoints, ", ")

      %{
        id: "quota_polling",
        name: "Provider usage/quota polling",
        state: "configured",
        endpoint: joined,
        detail: "public endpoints disabled; configured usage endpoints (#{joined})"
      }
    end
  end

  defp quota_polling_source(false) do
    %{
      id: "quota_polling",
      name: "Provider usage/quota polling",
      state: "enabled",
      endpoint: "api.anthropic.com, chatgpt.com (skipped for BND-1 non-OAuth Claude accounts)",
      detail: "polling enabled for OAuth/Codex/Antigravity accounts"
    }
  end

  defp node_join_script_source(true) do
    %{
      id: "node_join_script",
      name: "Tailscale curl | bash node join",
      state: "refused",
      endpoint: nil,
      detail: "refused in boundary mode (GET /nodes/join, GET /join, POST /nodes/pair)"
    }
  end

  defp node_join_script_source(false) do
    url = safe_setting(:nodes_public_url)

    %{
      id: "node_join_script",
      name: "Tailscale curl | bash node join",
      state: if(url, do: "enabled", else: "disabled"),
      endpoint: url,
      detail: if(url, do: "serving join script for #{url}", else: "nodes.public_url unset")
    }
  end

  defp model_endpoints_source(on?) do
    endpoints = Endpoint.doctor_report()
    non_default = Enum.reject(endpoints, & &1["default"])

    cond do
      endpoints == [] ->
        %{
          id: "model_endpoints",
          name: "Model endpoints",
          state: if(on?, do: "disabled", else: "default"),
          endpoint: nil,
          detail: "no Claude accounts configured"
        }

      non_default != [] ->
        targets = Enum.map_join(non_default, ", ", & &1["effective_endpoint"])

        %{
          id: "model_endpoints",
          name: "Model endpoints",
          state: "configured",
          endpoint: targets,
          detail: "configured enterprise endpoints: #{targets}"
        }

      on? ->
        %{
          id: "model_endpoints",
          name: "Model endpoints",
          state: "default",
          endpoint: "api.anthropic.com:443",
          detail:
            "Claude accounts still target default api.anthropic.com:443 (configure custom_base_url/bedrock/vertex for enclave)"
        }

      true ->
        %{
          id: "model_endpoints",
          name: "Model endpoints",
          state: "default",
          endpoint: "api.anthropic.com:443",
          detail: "default public Anthropic API"
        }
    end
  end

  defp forge_hosts_source(on?) do
    urls =
      try do
        ForgeReach.configured_urls()
      rescue
        _ -> []
      catch
        :exit, _ -> []
      end

    if urls != [] do
      joined = Enum.join(urls, ", ")

      %{
        id: "forges",
        name: "Forge / tracker hosts",
        state: "configured",
        endpoint: joined,
        detail: "configured self-hosted forge(s): #{joined}"
      }
    else
      %{
        id: "forges",
        name: "Forge / tracker hosts",
        state: if(on?, do: "default", else: "default"),
        endpoint: nil,
        detail: "no self-hosted forge host configured"
      }
    end
  end

  # ---- internals -------------------------------------------------------------

  defp strip_port("[" <> _ = host), do: host |> String.split("]") |> hd() |> Kernel.<>("]")
  defp strip_port(host), do: host |> String.split(":", parts: 2) |> hd()

  defp http_url?(val) when is_binary(val) do
    trimmed = String.trim(val)
    String.starts_with?(trimmed, "https://") or String.starts_with?(trimmed, "http://")
  end

  defp http_url?(_), do: false

  defp env_get(name) do
    case Wardmast.Env.get(name) do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  defp safe_setting(fun) do
    apply(Settings, fun, [])
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
