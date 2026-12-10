defmodule Wardmast.Worker.SpawnEnv do
  @moduledoc """
  The one place a worker/agent child process's environment is decided
  (bd-7r0qrj, GitHub #143).

  ## Why

  `Port.open`'s `{:env, pairs}` and `System.cmd/3`'s `:env` **extend** the BEAM's
  own OS environment. The server's environment holds its master secrets
  (`WARDMAST_CLOAK_KEY`, `SECRET_KEY_BASE`, `DATABASE_PATH`, everything in
  `~/.wardmast/wardmast.env`) and operator session handles (`SSH_AUTH_SOCK`,
  `DBUS_SESSION_BUS_ADDRESS`), so an inherit-and-denylist scheme handed every
  one of them to every worker. This module inverts it: the child starts from an
  empty environment and receives **only**

    1. the allowlisted names in `@exact` (below), copied from the server's env,
    2. the `extras` the caller explicitly builds — the adapter's `spawn_env/1`
       (its own provider's credential, isolated `HOME`/`CLAUDE_CONFIG_DIR`),
       the workspace's user-defined `worker_env`, the task-scoped dev-server
       overrides and `ARB_WORKER_BEAD_ID`.

  Because the OS API can only extend, "empty" is implemented by emitting an
  explicit unset (`{name, false}` for a Port, `{name, nil}` for `System.cmd/3`)
  for every inherited name that is not allowlisted.

  ## Credentials

  A worker receives only its own provider's credential. `port_env/2` /
  `cmd_env/2` drop any *other* provider's credential var from `extras` — so an
  agy worker can never get `CLAUDE_CODE_OAUTH_TOKEN` even when its workspace is
  linked to a Claude account as well (`Wardmast.Worker.WorkerEnv` resolves every
  linked account). A `nil` provider is treated as `"claude"`, the historical
  default of the bare `ClaudeSession.start/1` callers.

  The stripped credential names live in one place, `credential_names/0`
  (`@own_credentials` below, plus any `CODEX_*` other than `CODEX_HOME`):
  `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`,
  `OPENAI_API_KEY`, `CODEX_API_KEY`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`,
  `GOOGLE_GENAI_API_KEY`, `ANTIGRAVITY_API_KEY`. Ambient copies are never
  inherited (allowlist); only the selected account's own pairs arrive via
  `extras`.

  ## Spawn backends

  Every backend routes through `port_env/2` / `cmd_env/2`: local
  (`ClaudeSession`), podman (`ContainerSpawn` consumes the port args built by
  `ClaudeSession`), remote/cluster (`NodeAgent.Run` ships those same port args),
  plus the doctor canary, replay, discovery, review and quota helpers.

  ## Deliberate omissions and exceptions

    * `SSH_AUTH_SOCK` — dropped. git over ssh must use a key file in `~/.ssh`
      (same-UID readable, see `docs/worker-security.md`) or https + a
      `GH_TOKEN`/`GITLAB_TOKEN` from the workspace's `worker_env`. A workspace
      that really needs the agent can set `SSH_AUTH_SOCK` in its `worker_env`.
    * `DBUS_SESSION_BUS_ADDRESS` — dropped, **except** for the `gemini` (agy)
      provider when the session bus socket exists: agy keeps its own Google
      grant in the freedesktop Secret Service, so without the bus a keyring
      host's agy worker is unauthenticated
      (`Wardmast.Agents.Gemini.ConfigDir.keyring_available?/0`).
    * `MIX_ENV` — not inherited; the server's own `MIX_ENV` (often `prod`) must
      not steer a worktree's `mix test`.
    * `DATABASE_PATH` / `PORT` — never the server's. `Wardmast.Worker.DevServerEnv`
      supplies task-scoped throwaway values through `extras` so a worker-started
      dev server cannot touch the live database or port.
  """

  alias Wardmast.Accounts.Endpoint
  alias Wardmast.Agents.CredentialStore
  alias Wardmast.Agents.Gemini.ConfigDir, as: GeminiConfigDir
  alias Wardmast.Worker.ReleaseEnv

  require Logger

  # Why each entry is here: a worker runs real toolchains (`mise`-shimmed
  # erlang/elixir/node, git, gh/glab, the agent CLI itself), so it needs a PATH
  # and HOME, a locale/terminal, temp and cache roots, the tool-home overrides,
  # CA/proxy settings for TLS and egress, and the two `arb` CLI endpoints. None
  # of these can unlock another credential by itself.
  @exact MapSet.new(~w(
    PATH HOME USER LOGNAME SHELL
    LANG LANGUAGE TERM COLORTERM NO_COLOR TZ
    TMPDIR TEMP TMP
    XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME
    XDG_CONFIG_DIRS XDG_DATA_DIRS
    MIX_HOME MIX_ARCHIVES HEX_HOME HEX_MIRROR REBAR_CACHE_DIR ERL_AFLAGS
    ELIXIR_ERL_OPTIONS
    MISE_DATA_DIR MISE_CONFIG_DIR MISE_CACHE_DIR MISE_STATE_DIR
    MISE_TRUSTED_CONFIG_PATHS ASDF_DATA_DIR
    CARGO_HOME RUSTUP_HOME GOPATH GOROOT GOMODCACHE NPM_CONFIG_CACHE
    GH_CONFIG_DIR GLAB_CONFIG_DIR GH_HOST
    GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM
    SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE REQUESTS_CA_BUNDLE
    HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY
    http_proxy https_proxy all_proxy no_proxy
    ARB_HOST ARB_WORKSPACE WARDMAST_HOST WARDMAST_WORKSPACE
  ))

  @prefixes ["LC_"]

  # Every provider-credential var Wardmast knows, grouped by the provider whose
  # worker may hold it. `Wardmast.Accounts.Census.credential_keys/0` covers the
  # account-managed subset; the Gemini adapter's API-key names are not in it.
  @own_credentials %{
    "claude" =>
      ~w(CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY AWS_BEARER_TOKEN_BEDROCK),
    "codex" => ~w(OPENAI_API_KEY CODEX_API_KEY),
    "gemini" => ~w(GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_GENAI_API_KEY ANTIGRAVITY_API_KEY)
  }
  @all_credentials @own_credentials |> Map.values() |> List.flatten() |> MapSet.new()

  @type pair :: {String.t(), String.t() | false}

  @doc """
  Every provider-credential variable this module strips, the single source of
  truth (see the moduledoc). Any other `CODEX_*` name except the `CODEX_HOME`
  config dir is also treated as a codex credential.
  """
  @spec credential_names() :: [String.t()]
  def credential_names, do: @all_credentials |> MapSet.to_list() |> Enum.sort()

  # The provider owning `name` as a credential, or `nil` for a non-credential.
  defp credential_owner(name) do
    cond do
      name == "CODEX_HOME" -> nil
      String.starts_with?(name, "CODEX_") -> "codex"
      true -> Enum.find_value(@own_credentials, fn {p, names} -> name in names && p end)
    end
  end

  @doc "Whether `name` is copied from the server's environment into a worker's."
  @spec allowed?(String.t()) :: boolean()
  def allowed?(name) when is_binary(name) do
    MapSet.member?(@exact, name) or Enum.any?(@prefixes, &String.starts_with?(name, &1))
  end

  @doc """
  Env pairs for `Port.open`'s `{:env, …}`: unset every non-allowlisted inherited
  var, apply the release cleanup, then `extras` (minus other providers'
  credentials), which win on a name collision.
  """
  @spec port_env([pair()], String.t() | atom() | nil) :: [pair()]
  def port_env(extras, provider, os \\ :os.type()) when is_list(extras) do
    provider = normalize_provider(provider)

    extras = Wardmast.Forge.Trust.worker_env() ++ extras

    (unset_pairs(provider, os) ++ drop_foreign_credentials(extras, provider))
    |> ReleaseEnv.port_env()
    |> dedupe()
    |> ensure_baseline_path(os, System.get_env("HOME"))
  end

  @doc """
  On darwin, appends the baseline tool dirs (`/opt/homebrew/bin`,
  `/usr/local/bin`, `~/.local/bin`) to `path` when absent; returns
  `{new_path, appended_dirs}`. Other OSes return `path` unchanged. A
  launchd-started server has a minimal PATH without Homebrew.
  """
  @spec darwin_baseline_path(String.t() | nil, {atom(), atom()}, String.t() | nil) ::
          {String.t() | nil, [String.t()]}
  def darwin_baseline_path(path, {:unix, :darwin}, home) do
    local = if home in [nil, ""], do: [], else: [Path.join(home, ".local/bin")]
    present = String.split(path || "", ":", trim: true)
    missing = Enum.reject(["/opt/homebrew/bin", "/usr/local/bin"] ++ local, &(&1 in present))
    {Enum.join(present ++ missing, ":"), missing}
  end

  def darwin_baseline_path(path, _os, _home), do: {path, []}

  defp ensure_baseline_path(pairs, os, home) do
    current =
      case List.keyfind(pairs, "PATH", 0) do
        {_, value} when is_binary(value) -> value
        nil -> System.get_env("PATH")
        _ -> nil
      end

    case darwin_baseline_path(current, os, home) do
      {_, []} ->
        pairs

      {path, missing} ->
        Logger.warning(
          "SpawnEnv: worker PATH lacked darwin baseline dirs; appended #{Enum.join(missing, ", ")}"
        )

        List.keystore(pairs, "PATH", 0, {"PATH", path})
    end
  end

  @doc "`port_env/2` translated to `System.cmd/3`'s `nil`-means-unset convention."
  @spec cmd_env([pair()], String.t() | atom() | nil) :: [{String.t(), String.t() | nil}]
  def cmd_env(extras, provider) when is_list(extras) do
    extras
    |> port_env(provider)
    |> Enum.map(fn
      {name, false} -> {name, nil}
      pair -> pair
    end)
  end

  @doc """
  Drops every credential var belonging to a provider other than `provider` from
  `pairs`. Non-credential pairs pass through.
  """
  @spec drop_foreign_credentials([pair()], String.t() | atom() | nil) :: [pair()]
  def drop_foreign_credentials(pairs, provider) do
    provider = normalize_provider(provider)

    custom_claude_vars =
      if provider == "claude", do: [], else: Endpoint.configured_credential_env_vars()

    Enum.reject(pairs, fn {name, _} ->
      owner = credential_owner(name, custom_claude_vars)
      owner != nil and owner != provider
    end)
  end

  defp credential_owner(name, custom_claude_vars) do
    case credential_owner(name) do
      nil -> if(name in custom_claude_vars, do: "claude", else: nil)
      owner -> owner
    end
  end

  defp unset_pairs(provider, os) do
    bus = bus_names(provider, os)

    System.get_env()
    |> Map.keys()
    |> Enum.reject(&(allowed?(&1) or &1 in bus))
    |> Enum.sort()
    |> Enum.map(&{&1, false})
  end

  # agy's keyring exception — see the moduledoc.
  defp bus_names("gemini", os),
    do: if(bus_reachable?(os), do: ["DBUS_SESSION_BUS_ADDRESS"], else: [])

  defp bus_names(_, _os), do: []

  # A macOS Keychain is not reached over D-Bus: never pass the bus through for it.
  # `os` is the same host the baseline PATH is decided for, so a test can pin it.
  defp bus_reachable?(os),
    do: CredentialStore.secret_service?(os: os) and GeminiConfigDir.keyring_available?(os: os)

  defp normalize_provider(nil), do: "claude"
  defp normalize_provider(provider) when is_atom(provider), do: Atom.to_string(provider)
  defp normalize_provider(provider) when is_binary(provider), do: provider

  # Last write wins, but keep first-seen order so the list stays readable.
  defp dedupe(pairs) do
    last = Map.new(pairs)

    pairs
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.map(&{&1, Map.fetch!(last, &1)})
  end
end
