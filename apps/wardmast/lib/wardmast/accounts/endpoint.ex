defmodule Wardmast.Accounts.Endpoint do
  @moduledoc """
  Enterprise / government model-endpoint configuration for Claude provider accounts.

  Supported `"kind"` values inside `ProviderAccount.endpoint_config`:

    * `"anthropic_api"` (default when omitted or empty) — public Anthropic API
      (`api.anthropic.com:443`).
    * `"custom_base_url"` — an explicit Anthropic-compatible gateway URL
      (`ANTHROPIC_BASE_URL`), e.g. a government enclave or corporate proxy.
    * `"bedrock"` — AWS Bedrock via the Claude CLI (`CLAUDE_CODE_USE_BEDROCK=1`,
      `AWS_REGION`, optional `ANTHROPIC_BEDROCK_BASE_URL`).
    * `"vertex"` — Google Cloud Vertex AI via the Claude CLI
      (`CLAUDE_CODE_USE_VERTEX=1`, `CLOUD_ML_REGION`, optional
      `ANTHROPIC_VERTEX_PROJECT_ID` and `ANTHROPIC_VERTEX_BASE_URL`).

  Any configured `credential_ref` MUST be a secret pointer (`env:`, `secret:`,
  `aws-sm:`, `aws-ssm:`, `file:`, `keychain:`), never a bare secret literal.
  """

  alias Wardmast.Accounts
  alias Wardmast.Accounts.{ProviderAccount, ProviderCredential, Resolver}
  alias Wardmast.Agents.{CredentialsRef, SecurityPolicy}
  alias Wardmast.SecretRefs.External
  alias Wardmast.Tasks.Workspace

  require Ash.Query
  require Logger

  @kinds ~w(anthropic_api custom_base_url bedrock vertex)
  @keys ~w(kind base_url region project_id model_map credential_ref credential_env_var)
  @clearable_keys @keys -- ["kind"]
  @default_egress ["api.anthropic.com:443"]
  @env_var_re ~r/^[A-Z][A-Z0-9_]*$/
  @pointer_prefixes ~w(env: secret:)

  @doc "Supported endpoint kind strings."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "Allowed top-level keys inside `endpoint_config`."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The canonical endpoint kind for an account or config map."
  @spec kind(ProviderAccount.t() | map() | nil) :: String.t()
  def kind(%ProviderAccount{endpoint_config: cfg}), do: kind(cfg)
  def kind(%{"kind" => k}) when k in @kinds, do: k
  def kind(_), do: "anthropic_api"

  @doc "True when the account uses the default public `anthropic_api` endpoint."
  @spec default?(ProviderAccount.t() | map() | nil) :: boolean()
  def default?(%ProviderAccount{endpoint_config: cfg}), do: default?(cfg)
  def default?(nil), do: true
  def default?(cfg) when cfg == %{}, do: true
  def default?(%{} = cfg), do: kind(cfg) == "anthropic_api" and drop_default_kind(cfg) == %{}

  defp drop_default_kind(%{"kind" => "anthropic_api"} = cfg), do: Map.delete(cfg, "kind")
  defp drop_default_kind(cfg), do: cfg

  @doc """
  Validate an `endpoint_config` map.

  `:set` (default, used on create or full merged state) enforces required fields
  for the active kind. `:patch` (used on update before merging) allows `nil`
  values to clear optional keys and skips cross-field requirement checks until
  the patch is merged into the existing account config.
  """
  @spec validate_config(map(), :set | :patch) ::
          {:ok, map()} | {:error, {:invalid_endpoint_config, String.t()}}
  def validate_config(updates, mode \\ :set)

  def validate_config(updates, mode) when is_map(updates) and mode in [:set, :patch] do
    updates = stringify_keys(updates)

    case Map.keys(updates) -- @keys do
      [] ->
        with {:ok, validated} <- validate_entries(updates, mode),
             :ok <- if(mode == :set, do: validate_complete(validated), else: :ok) do
          {:ok, validated}
        end

      unknown ->
        invalid_endpoint("unknown endpoint_config key(s): #{Enum.join(Enum.sort(unknown), ", ")}")
    end
  end

  def validate_config(other, _mode),
    do: invalid_endpoint("endpoint_config must be a map (got #{inspect(other)})")

  @doc """
  Merge a validated `:patch` map onto an account's existing `endpoint_config`,
  drop `nil` entries, and validate the resulting complete configuration.
  """
  @spec merge_config(ProviderAccount.t(), map()) ::
          {:ok, map()} | {:error, {:invalid_endpoint_config, String.t()}}
  def merge_config(%ProviderAccount{} = account, patch) when is_map(patch) do
    merged =
      (account.endpoint_config || %{})
      |> Map.merge(stringify_keys(patch))
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    validate_config(merged, :set)
  end

  @doc """
  Validate that a non-default `endpoint_config` is only attached to `:claude`.
  """
  @spec validate_provider_support(atom() | String.t(), map() | nil) ::
          :ok | {:error, {:invalid_endpoint_config, String.t()}}
  def validate_provider_support(provider, cfg) do
    if to_string(provider) == "claude" or default?(cfg) do
      :ok
    else
      invalid_endpoint("endpoint_config is only supported for claude accounts")
    end
  end

  defp stringify_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp validate_entries(updates, mode) do
    updates
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case validate_entry(key, value, mode) do
        {:ok, validated} -> {:cont, {:ok, Map.put(acc, key, validated)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_entry(key, nil, :patch) when key in @clearable_keys, do: {:ok, nil}

  defp validate_entry("kind", value, _mode) do
    if value in @kinds do
      {:ok, value}
    else
      invalid_endpoint("kind must be one of #{Enum.join(@kinds, ", ")} (got #{inspect(value)})")
    end
  end

  defp validate_entry("base_url", value, _mode), do: validate_base_url(value)
  defp validate_entry("region", value, _mode), do: validate_non_empty_string("region", value)

  defp validate_entry("project_id", value, _mode),
    do: validate_non_empty_string("project_id", value)

  defp validate_entry("model_map", value, mode), do: validate_model_map(value, mode)
  defp validate_entry("credential_ref", value, _mode), do: validate_credential_ref(value)
  defp validate_entry("credential_env_var", value, _mode), do: validate_env_var(value)

  defp validate_non_empty_string(key, value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" do
      {:ok, trimmed}
    else
      invalid_endpoint("#{key} must be a non-empty string")
    end
  end

  defp validate_non_empty_string(key, value),
    do: invalid_endpoint("#{key} must be a non-empty string (got #{inspect(value)})")

  defp validate_base_url(value) when is_binary(value) do
    trimmed = String.trim(value)
    uri = URI.parse(trimmed)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      {:ok, String.trim_trailing(trimmed, "/")}
    else
      invalid_endpoint("base_url must be an http:// or https:// URL with a host")
    end
  end

  defp validate_base_url(value),
    do: invalid_endpoint("base_url must be an http:// or https:// URL (got #{inspect(value)})")

  defp validate_model_map(value, mode) when is_map(value) do
    value
    |> stringify_keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn
      {k, nil}, {:ok, acc} when mode == :patch ->
        if String.trim(k) != "",
          do: {:cont, {:ok, acc}},
          else: {:halt, invalid_endpoint("model_map keys must be non-empty strings")}

      {k, v}, {:ok, acc} ->
        k_trim = String.trim(k)

        if k_trim != "" and is_binary(v) and String.trim(v) != "" do
          {:cont, {:ok, Map.put(acc, k_trim, String.trim(v))}}
        else
          {:halt, invalid_endpoint("model_map must map non-empty model names to model IDs")}
        end
    end)
  end

  defp validate_model_map(value, _mode),
    do:
      invalid_endpoint(
        "model_map must be a map of model name => model ID (got #{inspect(value)})"
      )

  defp validate_credential_ref(value) when is_binary(value) do
    trimmed = String.trim(value)

    if pointer?(trimmed) do
      {:ok, trimmed}
    else
      invalid_endpoint(
        "credential_ref must be a secret pointer (env:, secret:, aws-sm:, aws-ssm:, file:, or keychain:)"
      )
    end
  end

  defp validate_credential_ref(value),
    do: invalid_endpoint("credential_ref must be a secret pointer string (got #{inspect(value)})")

  @doc "True when `ref` is a supported non-literal secret pointer."
  @spec pointer?(term()) :: boolean()
  def pointer?(ref) when is_binary(ref) do
    External.external?(ref) or
      Enum.any?(@pointer_prefixes, fn prefix ->
        case ref do
          ^prefix <> rest -> String.trim(rest) != ""
          _ -> false
        end
      end)
  end

  def pointer?(_), do: false

  defp validate_env_var(value) when is_binary(value) do
    trimmed = String.trim(value)

    if Regex.match?(@env_var_re, trimmed) do
      {:ok, trimmed}
    else
      invalid_endpoint("credential_env_var must match ^[A-Z][A-Z0-9_]*$ (got #{inspect(value)})")
    end
  end

  defp validate_env_var(value),
    do: invalid_endpoint("credential_env_var must be an env var name (got #{inspect(value)})")

  @required_fields %{
    "anthropic_api" => nil,
    "custom_base_url" => "base_url",
    "bedrock" => "region",
    "vertex" => "region"
  }

  defp validate_complete(cfg) do
    k = kind(cfg)

    case @required_fields[k] do
      nil -> :ok
      field -> require_field(cfg, k, field)
    end
  end

  defp require_field(cfg, kind_name, field) do
    if non_empty_string?(cfg[field]),
      do: :ok,
      else: invalid_endpoint("#{kind_name} endpoint requires #{field}")
  end

  defp non_empty_string?(v), do: is_binary(v) and v != ""

  defp invalid_endpoint(message), do: {:error, {:invalid_endpoint_config, message}}

  # ---- Resolution & Env Construction ----------------------------------------

  @doc """
  Resolve the effective Claude `ProviderAccount` for `opts_or_target`.

  Accepts `%ProviderAccount{}`, `account_id`, a `Keyword` list (checked for
  `:account`, `:account_id`, `:workspace`), or `%Workspace{}`. Returns `nil` when
  no account applies or the database is not available in unit tests.
  """
  @spec resolve_account(ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil) ::
          ProviderAccount.t() | nil
  def resolve_account(nil), do: nil
  def resolve_account(%ProviderAccount{} = acct), do: acct

  def resolve_account(opts) when is_list(opts) do
    cond do
      match?(%ProviderAccount{}, Keyword.get(opts, :account)) ->
        Keyword.get(opts, :account)

      is_binary(Keyword.get(opts, :account_id)) ->
        safe_get_account(Keyword.get(opts, :account_id))

      Keyword.get(opts, :workspace) != nil ->
        resolve_account(Keyword.get(opts, :workspace))

      true ->
        nil
    end
  end

  def resolve_account(%Workspace{} = ws), do: safe_workspace_account(ws)

  def resolve_account(id_or_name) when is_binary(id_or_name) do
    safe_get_account(id_or_name) || safe_workspace_account(id_or_name)
  end

  def resolve_account(_), do: nil

  defp safe_get_account(ref) do
    case Resolver.get(ref) do
      %ProviderAccount{provider: :claude} = acct -> acct
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_workspace_account(%Workspace{id: ws_id}), do: safe_workspace_account(ws_id)

  defp safe_workspace_account(ws_id) when is_binary(ws_id) do
    case Resolver.account(ws_id, :claude) do
      %ProviderAccount{} = acct -> acct
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_workspace_account(_), do: nil

  @doc """
  Non-secret CLI environment variables derived from an account's `endpoint_config`.
  """
  @spec config_env(ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil) ::
          [{String.t(), String.t()}]
  def config_env(target) do
    case resolve_account(target) do
      %ProviderAccount{endpoint_config: cfg} when is_map(cfg) ->
        endpoint_env(cfg) ++ model_map_env(cfg["model_map"])

      _ ->
        []
    end
  end

  defp endpoint_env(cfg) do
    case kind(cfg) do
      "anthropic_api" ->
        []

      "custom_base_url" ->
        maybe_pair("ANTHROPIC_BASE_URL", cfg["base_url"])

      "bedrock" ->
        [{"CLAUDE_CODE_USE_BEDROCK", "1"}] ++
          maybe_pair("AWS_REGION", cfg["region"]) ++
          maybe_pair("ANTHROPIC_BEDROCK_BASE_URL", cfg["base_url"])

      "vertex" ->
        [{"CLAUDE_CODE_USE_VERTEX", "1"}] ++
          maybe_pair("CLOUD_ML_REGION", cfg["region"]) ++
          maybe_pair("ANTHROPIC_VERTEX_PROJECT_ID", cfg["project_id"]) ++
          maybe_pair("ANTHROPIC_VERTEX_BASE_URL", cfg["base_url"])
    end
  end

  defp model_map_env(nil), do: []

  defp model_map_env(%{} = model_map) do
    small_fast =
      model_map["small_fast"] || model_map["haiku"] || model_map["economy"]

    opus = model_map["opus"] || model_map["premium"] || model_map["flagship"]
    sonnet = model_map["sonnet"] || model_map["standard"]
    haiku = model_map["haiku"] || model_map["economy"]

    []
    |> Kernel.++(maybe_pair("ANTHROPIC_MODEL", model_map["default"]))
    |> Kernel.++(maybe_pair("ANTHROPIC_SMALL_FAST_MODEL", small_fast))
    |> Kernel.++(maybe_pair("ANTHROPIC_DEFAULT_OPUS_MODEL", opus))
    |> Kernel.++(maybe_pair("ANTHROPIC_DEFAULT_SONNET_MODEL", sonnet))
    |> Kernel.++(maybe_pair("ANTHROPIC_DEFAULT_HAIKU_MODEL", haiku))
  end

  defp model_map_env(_), do: []

  defp maybe_pair(_key, nil), do: []
  defp maybe_pair(_key, ""), do: []
  defp maybe_pair(key, val), do: [{key, val}]

  @doc "Default env var populated by `endpoint_config[\"credential_ref\"]` for the endpoint kind."
  @spec default_credential_env_var(ProviderAccount.t() | map() | nil) :: String.t()
  def default_credential_env_var(target) do
    case kind(target) do
      "bedrock" -> "AWS_BEARER_TOKEN_BEDROCK"
      _ -> "ANTHROPIC_API_KEY"
    end
  end

  @doc """
  The configured credential env var name for an account or target (used to ensure
  secret splitting, transcript redaction, and worker env allowlisting keep it off
  plain client args and logs).
  """
  @spec credential_env_var(
          ProviderAccount.t()
          | Workspace.t()
          | keyword()
          | map()
          | String.t()
          | nil
        ) ::
          String.t() | nil
  def credential_env_var(nil), do: nil
  def credential_env_var(%ProviderAccount{endpoint_config: cfg}), do: credential_env_var(cfg)

  def credential_env_var(%{"credential_ref" => ref} = cfg) when is_binary(ref) and ref != "" do
    cfg["credential_env_var"] || default_credential_env_var(cfg)
  end

  def credential_env_var(%{"credential_env_var" => var}) when is_binary(var) and var != "",
    do: var

  def credential_env_var(%{}), do: nil

  def credential_env_var(target) do
    case resolve_account(target) do
      %ProviderAccount{} = acct -> credential_env_var(acct)
      nil -> nil
    end
  end

  @doc """
  All distinct `endpoint_config` credential env var names configured across Claude
  provider accounts. Best-effort: returns `[]` if the database is unavailable.
  """
  @spec configured_credential_env_vars() :: [String.t()]
  def configured_credential_env_vars do
    ProviderAccount
    |> Ash.Query.filter(provider == :claude)
    |> Ash.read!()
    |> Enum.flat_map(fn acct ->
      case credential_env_var(acct) do
        var when is_binary(var) and var != "" -> [var]
        _ -> []
      end
    end)
    |> Enum.uniq()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Resolve any `endpoint_config["credential_ref"]` secret values for `target`
  so callers can include them in redaction lists. Returns `[]` on miss or error.
  """
  @spec resolved_credential_values(
          ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil,
          keyword()
        ) :: [String.t()]
  def resolved_credential_values(target, opts \\ []) do
    case credential_env(target, opts) do
      {:ok, pairs} ->
        for {_k, val} <- pairs, is_binary(val) and val != "", do: val

      {:error, _} ->
        []
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Resolve an account's `endpoint_config[\"credential_ref\"]` into `[{env_var, value}]`.
  Returns `{:ok, []}` when no `credential_ref` is configured.
  """
  @spec credential_env(
          ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil,
          keyword()
        ) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def credential_env(target, opts \\ []) do
    ws = target_workspace(target, opts)

    case resolve_account(target) do
      %ProviderAccount{endpoint_config: %{"credential_ref" => ref} = cfg}
      when is_binary(ref) and ref != "" ->
        resolve_ref_pair(ref, cfg, ws)

      _ ->
        {:ok, []}
    end
  end

  defp target_workspace(target, opts) do
    Keyword.get(opts, :workspace) || target_workspace_from_target(target)
  end

  defp target_workspace_from_target(target) when is_list(target),
    do: Keyword.get(target, :workspace) || Keyword.get(target, :workspace_id)

  defp target_workspace_from_target(%Workspace{} = ws), do: ws
  defp target_workspace_from_target(id) when is_binary(id), do: id
  defp target_workspace_from_target(_), do: nil

  defp resolve_ref_pair(ref, cfg, ws) do
    raw = secret_raw_context(ws)
    env_var = cfg["credential_env_var"] || default_credential_env_var(cfg)

    case CredentialsRef.resolve(ref, raw) do
      {:ok, value} -> {:ok, [{env_var, value}]}
      :missing -> {:ok, []}
      reason -> {:error, {:credential_ref_error, ref, reason}}
    end
  end

  defp secret_raw_context(nil), do: %{}

  defp secret_raw_context(%Workspace{} = ws) do
    CredentialsRef.embed_secrets(%{}, Workspace.secrets_map(ws))
  end

  defp secret_raw_context(ws_ref) when is_binary(ws_ref) do
    case Ash.get(Workspace, ws_ref) do
      {:ok, ws} -> secret_raw_context(ws)
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  defp secret_raw_context(_), do: %{}

  @doc """
  All Claude CLI env pairs for the configured endpoint: `config_env` plus the
  resolved `credential_ref` pair when resolvable.
  """
  @spec spawn_env(ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil) ::
          [{String.t(), String.t()}]
  def spawn_env(target) do
    cfg_pairs = config_env(target)

    case credential_env(target) do
      {:ok, cred_pairs} -> merge_pairs(cfg_pairs, cred_pairs)
      {:error, _} -> cfg_pairs
    end
  end

  defp merge_pairs(base, override) do
    merged = Map.merge(Map.new(base), Map.new(override))
    Enum.map(merged, fn {k, v} -> {k, v} end)
  end

  @doc """
  Map a requested model string or alias through the account's `endpoint_config[\"model_map\"]`.
  """
  @spec map_model(
          ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil,
          String.t() | nil
        ) ::
          String.t() | nil
  def map_model(_target, nil), do: nil

  def map_model(target, model) when is_binary(model) do
    case resolve_account(target) do
      %ProviderAccount{endpoint_config: %{"model_map" => %{} = model_map}} ->
        direct = Map.get(model_map, model)
        if direct, do: direct, else: map_model_by_family(model_map, model)

      _ ->
        model
    end
  end

  @family_keys [
    {"opus", ["opus", "premium"]},
    {"sonnet", ["sonnet", "standard"]},
    {"haiku", ["haiku", "economy"]}
  ]

  defp map_model_by_family(model_map, model) do
    lower = String.downcase(model)

    match =
      Enum.find_value(@family_keys, fn {needle, keys} ->
        if String.contains?(lower, needle), do: first_present(model_map, keys)
      end)

    match || model_map[lower] || model
  end

  defp first_present(map, keys), do: Enum.find_value(keys, &Map.get(map, &1))

  @doc """
  Egress allowlist (`[\"host:port\"]`) for a Claude worker using the given account / target.
  Returns `[\"api.anthropic.com:443\"]` when no custom/Bedrock/Vertex endpoint is configured.
  """
  @spec egress_infra(ProviderAccount.t() | Workspace.t() | keyword() | String.t() | nil) ::
          [String.t()]
  def egress_infra(target) do
    case resolve_account(target) do
      %ProviderAccount{endpoint_config: cfg} when is_map(cfg) ->
        egress_infra_for_config(cfg)

      _ ->
        @default_egress
    end
  end

  @doc "Derive `[\"host:port\"]` directly from an `endpoint_config` map."
  @spec egress_infra_for_config(map() | nil) :: [String.t()]
  def egress_infra_for_config(cfg) when not is_map(cfg), do: @default_egress

  def egress_infra_for_config(cfg) do
    case {kind(cfg), non_empty_string?(cfg["base_url"])} do
      {"anthropic_api", _} ->
        @default_egress

      {_, true} ->
        [url_host_port!(cfg["base_url"])]

      {"bedrock", false} ->
        ["bedrock-runtime.#{cfg["region"]}.amazonaws.com:443"]

      {"vertex", false} ->
        [
          vertex_host_port(cfg["region"]),
          "oauth2.googleapis.com:443",
          "www.googleapis.com:443"
        ]
    end
  end

  defp vertex_host_port("global"), do: "aiplatform.googleapis.com:443"
  defp vertex_host_port(region), do: "#{region}-aiplatform.googleapis.com:443"

  defp url_host_port!(url) do
    uri = URI.parse(url)
    port = uri.port || if(uri.scheme == "http", do: 80, else: 443)
    "#{uri.host}:#{port}"
  end

  # ---- Quota & Doctor Classification ----------------------------------------

  @doc """
  True when this Claude account should poll Anthropic's consumer OAuth usage endpoint
  (`/api/oauth/usage` or CLI `get_usage`).

  Returns `false` for non-`anthropic_api` endpoints (`custom_base_url`, `bedrock`, `vertex`),
  and for accounts that configure an explicit `credential_ref` or an `:api_key` credential
  without any OAuth/CLI credentials row. Returns `true` when the account ID cannot be
  found so existing legacy fallbacks degrade safely.
  """
  @spec oauth_account?(String.t() | ProviderAccount.t() | nil) :: boolean()
  def oauth_account?(nil), do: true

  def oauth_account?(%ProviderAccount{} = account) do
    with "anthropic_api" <- kind(account),
         ref when ref in [nil, ""] <- Map.get(account.endpoint_config || %{}, "credential_ref") do
      not api_key_only_account?(account.id)
    else
      _ -> false
    end
  end

  def oauth_account?(account_id) when is_binary(account_id) do
    case safe_get_account(account_id) do
      %ProviderAccount{} = acct -> oauth_account?(acct)
      nil -> true
    end
  end

  defp api_key_only_account?(account_id) do
    creds =
      ProviderCredential
      |> Ash.Query.filter(provider_account_id == ^account_id and active == true)
      |> Ash.read!()

    has_oauth? =
      Enum.any?(creds, &(&1.kind in [:oauth_token, :cli_credentials_file, :cli_credentials_path]))

    has_api_key? = Enum.any?(creds, &(&1.kind == :api_key))
    has_api_key? and not has_oauth?
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc "Human-readable effective endpoint target string for UI, CLI and doctor output."
  @spec describe_target(ProviderAccount.t() | map() | nil) :: String.t()
  def describe_target(target) do
    cfg = extract_config(target)

    case kind(cfg) do
      "anthropic_api" -> "anthropic_api (api.anthropic.com:443)"
      "custom_base_url" -> "custom_base_url (#{cfg["base_url"]})"
      "bedrock" -> "bedrock (#{cfg["region"]}#{via_suffix(cfg)})"
      "vertex" -> "vertex (#{cfg["region"]}#{project_suffix(cfg)}#{via_suffix(cfg)})"
    end
  end

  defp extract_config(%ProviderAccount{endpoint_config: m}), do: m || %{}
  defp extract_config(%{} = m), do: m
  defp extract_config(_), do: %{}

  defp via_suffix(%{"base_url" => url}) when is_binary(url) and url != "", do: " via #{url}"
  defp via_suffix(_), do: ""

  defp project_suffix(%{"project_id" => id}) when is_binary(id) and id != "",
    do: " project=#{id}"

  defp project_suffix(_), do: ""

  @doc """
  Doctor report across enabled Claude accounts: effective endpoint, derived egress
  allowlist, and any linked workspace whose egress policy would leave the configured
  endpoint (e.g. `egress: :open` or non-container sandbox on a non-`anthropic_api`
  account) or whose `credential_ref` fails to resolve.
  """
  @spec doctor_report([Workspace.t()] | nil, keyword()) :: [map()]
  def doctor_report(workspaces \\ nil, opts \\ []) do
    read_workspaces = Keyword.get(opts, :read_workspaces, fn -> Ash.read!(Workspace) end)
    workspaces = workspaces || read_workspaces.()
    accounts = Accounts.list_accounts(provider: :claude)

    Enum.map(accounts, fn acct ->
      links = Enum.filter(workspaces, &workspace_uses_account?(&1, acct.id))
      allowlist = egress_infra(acct)
      default? = default?(acct)
      {egress_confined, egress_issues} = check_workspace_egress(acct, links, default?)
      cred_issue = check_account_credential_ref(acct, links)

      %{
        "account" => "#{acct.provider}:#{acct.slug}",
        "slug" => acct.slug,
        "enabled" => acct.enabled,
        "kind" => kind(acct),
        "default" => default?,
        "effective_endpoint" => describe_target(acct),
        "allowlist" => allowlist,
        "workspaces" => Enum.map(links, & &1.name),
        "egress_confined" => egress_confined,
        "egress_issues" => egress_issues,
        "credential_issue" => cred_issue
      }
    end)
  rescue
    e ->
      Logger.warning("Endpoint.doctor_report/1 failed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("Endpoint.doctor_report/1 exited: #{inspect(reason)}")
      []
  end

  defp workspace_uses_account?(ws, account_id) do
    case safe_workspace_account(ws) do
      %ProviderAccount{id: ^account_id} -> true
      _ -> false
    end
  end

  defp check_workspace_egress(_acct, _links, true), do: {true, []}

  defp check_workspace_egress(acct, links, false) do
    allowlist = egress_infra(acct)

    issues =
      Enum.flat_map(links, fn ws ->
        case workspace_egress_posture(ws, allowlist) do
          :confined -> []
          {:unconfined, reason} -> ["#{ws.name}: #{reason}"]
        end
      end)

    {issues == [], issues}
  end

  @doc false
  @spec workspace_egress_posture(Workspace.t(), [String.t()]) ::
          :confined | {:unconfined, String.t()}
  def workspace_egress_posture(ws, allowlist) do
    policy = SecurityPolicy.resolve(ws)
    egress = SecurityPolicy.egress(policy)
    backend = SecurityPolicy.sandbox_backend(policy)

    cond do
      backend != :podman ->
        {:unconfined, "sandbox.backend is #{backend} (no egress proxy confinement)"}

      not SecurityPolicy.egress_filtered?(egress) ->
        {:unconfined, "sandbox.egress is #{egress} (traffic can leave configured endpoint)"}

      leaked = leaked_allow_host(policy, allowlist) ->
        {:unconfined, "sandbox.allow_hosts permits #{leaked} outside configured endpoint"}

      true ->
        :confined
    end
  end

  defp leaked_allow_host(policy, allowlist) do
    allowed_set = MapSet.new(allowlist)

    case SecurityPolicy.egress_baseline(policy, allowlist) do
      :unfiltered ->
        "*"

      hosts when is_list(hosts) ->
        Enum.find(hosts, fn entry ->
          host = entry |> String.split(":") |> List.first() |> String.downcase()

          not MapSet.member?(allowed_set, entry) and
            (host == "api.anthropic.com" or String.ends_with?(host, ".anthropic.com") or
               host == "*" or String.starts_with?(host, "*."))
        end)
    end
  end

  defp check_account_credential_ref(
         %ProviderAccount{endpoint_config: %{"credential_ref" => ref}} = acct,
         links
       )
       when is_binary(ref) and ref != "" do
    # Try resolving against any linked workspace (for `secret:`), or empty workspace otherwise.
    ws = List.first(links)

    case credential_env(acct, workspace: ws) do
      {:ok, _} -> nil
      {:error, reason} -> describe_credential_error(reason)
    end
  end

  defp check_account_credential_ref(_acct, _links), do: nil

  @doc false
  @spec describe_credential_error(term()) :: String.t()
  def describe_credential_error({:credential_ref_error, _ref, {:external_error, _, _} = ext}),
    do: CredentialsRef.describe_failure(ext)

  def describe_credential_error({:credential_ref_error, ref, {:env_unset, var}}),
    do: "endpoint credential_ref #{inspect(ref)}: environment variable #{var} is unset"

  def describe_credential_error({:credential_ref_error, ref, {:secret_not_found, key}}),
    do: "endpoint credential_ref #{inspect(ref)}: workspace secret #{inspect(key)} is not set"

  def describe_credential_error({:credential_ref_error, ref, reason}),
    do: "endpoint credential_ref #{inspect(ref)} failed: #{inspect(reason)}"

  def describe_credential_error(other),
    do: "endpoint credential_ref failed: #{inspect(other)}"
end
