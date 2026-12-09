defmodule Wardmast.Fips do
  @moduledoc """
  FIPS 140-3 runtime enforcement, status reporting, and TLS suite restriction.

  When `WARDMAST_FIPS=1` (or `"true"`), Wardmast requires Erlang/OTP `:crypto`
  to run with OpenSSL's FIPS provider active (`:crypto.info_fips() == :enabled`).
  If FIPS cannot be enabled (for example, on a standard non-FIPS release build
  where `:crypto.info_fips()` returns `:not_supported`), boot fails fast with
  an actionable error.

  When FIPS mode is active, TLS listeners (`WardmastWeb.Endpoint`,
  `Wardmast.NodeAgent.PodChannel.Tls`) and outbound HTTP/WebSocket clients (`Req`,
  `Finch`, `Wardmast.NodeAgent.WsClient`) restrict protocols, cipher suites,
  elliptic curves/groups, and signature algorithms to FIPS-approved primitives
  (TLS 1.3 and TLS 1.2 AES-GCM with ECDHE/DHE-RSA and NIST P-256/P-384/P-521).
  """

  alias Wardmast.Env

  @truthy ~w(1 true TRUE True)
  @falsy [nil, "", "0", "false", "FALSE", "False"]

  @approved_versions [:"tlsv1.3", :"tlsv1.2"]
  @approved_ciphers [:aes_256_gcm, :aes_128_gcm]
  @approved_key_exchanges [:any, :ecdhe_ecdsa, :ecdhe_rsa, :dhe_rsa]
  @approved_curves [:secp384r1, :secp256r1, :secp521r1]

  @approved_sigalgs_tls13 [
    :ecdsa_secp521r1_sha512,
    :ecdsa_secp384r1_sha384,
    :ecdsa_secp256r1_sha256,
    :rsa_pss_pss_sha512,
    :rsa_pss_pss_sha384,
    :rsa_pss_pss_sha256,
    :rsa_pss_rsae_sha512,
    :rsa_pss_rsae_sha384,
    :rsa_pss_rsae_sha256,
    :rsa_pkcs1_sha512,
    :rsa_pkcs1_sha384,
    :rsa_pkcs1_sha256
  ]

  @approved_sigalgs_tls12 [
    {:sha512, :ecdsa},
    {:sha384, :ecdsa},
    {:sha256, :ecdsa},
    :rsa_pss_pss_sha512,
    :rsa_pss_pss_sha384,
    :rsa_pss_pss_sha256,
    :rsa_pss_rsae_sha512,
    :rsa_pss_rsae_sha384,
    :rsa_pss_rsae_sha256,
    {:sha512, :rsa},
    {:sha384, :rsa},
    {:sha256, :rsa}
  ]

  @type fips_status :: %{
          fips_mode: String.t(),
          fips_enabled: boolean(),
          fips_capable: boolean(),
          fips_provider_available: boolean(),
          provider_version: String.t() | nil,
          cryptolib: String.t() | nil,
          env_requested: boolean()
        }

  @doc "True when `WARDMAST_FIPS` asks to enable FIPS mode."
  @spec env_enabled?() :: boolean()
  def env_enabled? do
    parse_flag!(Env.get("WARDMAST_FIPS"))
  end

  @doc "Like `env_enabled?/0`, reading from an explicit environment map."
  @spec env_enabled?(%{optional(String.t()) => String.t()}) :: boolean()
  def env_enabled?(env) when is_map(env) do
    parse_flag!(Env.get_from(env, "WARDMAST_FIPS"))
  end

  defp parse_flag!(val) when val in @truthy, do: true
  defp parse_flag!(val) when val in @falsy, do: false

  defp parse_flag!(other) do
    raise ~s(WARDMAST_FIPS must be "1"/"true" or "0"/"false", got: #{inspect(other)})
  end

  @doc "True when OTP `:crypto` is currently running in FIPS mode."
  @spec enabled?() :: boolean()
  def enabled? do
    :crypto.info_fips() == :enabled
  end

  @doc """
  Enforces FIPS mode at boot when `WARDMAST_FIPS=1` (or `"true"`).

  No-op when `WARDMAST_FIPS` is unset or falsy. Raises `RuntimeError` if
  `WARDMAST_FIPS` is requested but OTP `:crypto` cannot run in FIPS mode.
  """
  @spec enforce_from_env!() :: :ok
  def enforce_from_env!, do: enforce!([])

  @doc """
  Enforces FIPS mode with injectable probes (used by tests).

  Options:
    * `:env` — explicit env map (defaults to OS environment)
    * `:info_fips_fun` — defaults to `&:crypto.info_fips/0`
    * `:enable_fips_fun` — defaults to calling `:crypto.enable_fips_mode/1`
    * `:info_fun` — defaults to `&:crypto.info/0`
  """
  @spec enforce!(keyword()) :: :ok
  def enforce!(opts \\ []) do
    requested? =
      case Keyword.fetch(opts, :env) do
        {:ok, env} -> env_enabled?(env)
        :error -> env_enabled?()
      end

    if requested? do
      info_fips = Keyword.get(opts, :info_fips_fun, &:crypto.info_fips/0)
      enable_fips = Keyword.get(opts, :enable_fips_fun, &enable_fips_mode/1)
      info_fun = Keyword.get(opts, :info_fun, &:crypto.info/0)

      ensure_enabled!(info_fips, enable_fips, info_fun)
    else
      :ok
    end
  end

  defp ensure_enabled!(info_fips, enable_fips, info_fun) do
    case info_fips.() do
      :enabled ->
        verify_provider!(info_fun.())

      :not_enabled ->
        _ = enable_fips.(true)

        case info_fips.() do
          :enabled ->
            verify_provider!(info_fun.())

          other ->
            raise "WARDMAST_FIPS=1 was set, but OpenSSL FIPS mode could not be enabled " <>
                    "(crypto:info_fips() == #{inspect(other)}). " <>
                    "Check OPENSSL_CONF, OPENSSL_MODULES, and the bundled FIPS provider."
        end

      :not_supported ->
        raise "WARDMAST_FIPS=1 was set, but Erlang/OTP :crypto was built without FIPS support " <>
                "(crypto:info_fips() == :not_supported). " <>
                "Use the wardmast-<ver>-fips release build or unset WARDMAST_FIPS."
    end
  end

  defp verify_provider!(info) when is_map(info) do
    if Map.get(info, :fips_provider_available, false) == true do
      :ok
    else
      raise "WARDMAST_FIPS=1 was set and crypto reported :enabled, " <>
              "but the OpenSSL FIPS provider is not available (#{inspect(info)})."
    end
  end

  # Function.capture avoids compile-time deprecation warnings on OTP 29 when
  # falling back from runtime.exs; releases pass `-crypto fips_mode true` via
  # rel/env.sh.eex before the crypto NIF loads.
  defp enable_fips_mode(flag) do
    Function.capture(:crypto, :enable_fips_mode, 1).(flag)
  end

  @doc "Current FIPS mode and OpenSSL provider metadata for `GET /api/server/fips`."
  @spec status(keyword()) :: fips_status()
  def status(opts \\ []) do
    info_fips = Keyword.get(opts, :info_fips_fun, &:crypto.info_fips/0)
    info_fun = Keyword.get(opts, :info_fun, &:crypto.info/0)

    env_requested =
      case Keyword.fetch(opts, :env) do
        {:ok, env} -> env_enabled?(env)
        :error -> env_enabled?()
      end

    mode = info_fips.()
    info = info_fun.()

    %{
      fips_mode: Atom.to_string(mode),
      fips_enabled: mode == :enabled,
      fips_capable: mode in [:enabled, :not_enabled],
      fips_provider_available: Map.get(info, :fips_provider_available, false) == true,
      provider_version: to_str(Map.get(info, :fips_provider_buildinfo)),
      cryptolib: to_str(Map.get(info, :cryptolib_version_linked)),
      env_requested: env_requested
    }
  end

  defp to_str(val) when is_binary(val) and val != "", do: val
  defp to_str(val) when is_list(val) and val != [], do: List.to_string(val)
  defp to_str(_), do: nil

  @doc "Approved TLS protocol versions under FIPS mode."
  @spec fips_versions([atom()] | nil) :: [atom()]
  def fips_versions(nil), do: @approved_versions

  def fips_versions(requested) when is_list(requested) do
    filtered = Enum.filter(requested, &(&1 in @approved_versions))

    if filtered == [] do
      raise "no FIPS-approved TLS versions in #{inspect(requested)} " <>
              "(allowed: #{inspect(@approved_versions)})"
    end

    filtered
  end

  @doc "FIPS-approved TLS cipher suites from OTP `:ssl`."
  @spec fips_ciphers([atom()]) :: [map()]
  def fips_ciphers(versions \\ @approved_versions) do
    top_version = if :"tlsv1.3" in versions, do: :"tlsv1.3", else: :"tlsv1.2"

    :default
    |> :ssl.cipher_suites(top_version)
    |> Enum.filter(fn %{cipher: cipher, key_exchange: kx} ->
      cipher in @approved_ciphers and kx in @approved_key_exchanges
    end)
  end

  @doc "FIPS-approved NIST elliptic curves / groups."
  @spec fips_curves() :: [atom()]
  def fips_curves, do: @approved_curves

  @doc "FIPS-approved TLS signature algorithms for `versions`."
  @spec fips_signature_algs([atom()]) :: [atom() | {atom(), atom()}]
  def fips_signature_algs(versions \\ @approved_versions) do
    if :"tlsv1.3" in versions, do: @approved_sigalgs_tls13, else: @approved_sigalgs_tls12
  end

  @doc "Base `:ssl` client options restricting TLS to FIPS-approved algorithms."
  @spec tls_client_options(keyword()) :: keyword()
  def tls_client_options(opts \\ []) do
    versions =
      if Keyword.get(opts, :tls12_only, false) do
        [:"tlsv1.2"]
      else
        fips_versions(Keyword.get(opts, :versions))
      end

    base = [
      versions: versions,
      ciphers: fips_ciphers(versions),
      eccs: @approved_curves,
      signature_algs: fips_signature_algs(versions)
    ]

    if :"tlsv1.3" in versions do
      Keyword.put(base, :supported_groups, @approved_curves)
    else
      base
    end
  end

  @doc "Base `:ssl` server options restricting TLS to FIPS-approved algorithms."
  @spec tls_server_options(keyword()) :: keyword()
  def tls_server_options(opts \\ []) do
    tls_client_options(opts) ++ [honor_cipher_order: true]
  end

  @doc """
  Merges FIPS-approved client TLS options into existing `:ssl` `transport_opts`,
  preserving caller CA/cert/timeout settings while clamping versions/ciphers/curves.
  """
  @spec merge_tls_client_options(keyword(), keyword()) :: keyword()
  def merge_tls_client_options(transport_opts, opts \\ []) when is_list(transport_opts) do
    versions = resolve_versions(transport_opts, opts)
    fips = tls_client_options(Keyword.put(opts, :versions, versions))

    transport_opts
    |> Keyword.delete(:supported_groups)
    |> Keyword.merge(fips)
  end

  @doc """
  Merges FIPS-approved server TLS options into existing `:ssl` `transport_opts`,
  preserving caller cert/key/CA/verify settings while clamping versions/ciphers/curves.
  """
  @spec merge_tls_server_options(keyword(), keyword()) :: keyword()
  def merge_tls_server_options(transport_opts, opts \\ []) when is_list(transport_opts) do
    versions = resolve_versions(transport_opts, opts)
    fips = tls_server_options(Keyword.put(opts, :versions, versions))

    transport_opts
    |> Keyword.delete(:supported_groups)
    |> Keyword.merge(fips)
  end

  defp resolve_versions(transport_opts, opts) do
    cond do
      Keyword.get(opts, :tls12_only, false) -> [:"tlsv1.2"]
      Keyword.has_key?(opts, :versions) -> Keyword.fetch!(opts, :versions)
      Keyword.has_key?(transport_opts, :versions) -> Keyword.fetch!(transport_opts, :versions)
      true -> nil
    end
  end

  @doc """
  Merges FIPS-approved server TLS options into a Bandit `:https` configuration.
  """
  @spec merge_bandit_https_options(keyword(), keyword()) :: keyword()
  def merge_bandit_https_options(https_opts, opts \\ []) when is_list(https_opts) do
    ti_opts = Keyword.get(https_opts, :thousand_island_options, [])
    transport_opts = Keyword.get(ti_opts, :transport_options, [])
    restricted_transport = merge_tls_server_options(transport_opts, opts)
    updated_ti = Keyword.put(ti_opts, :transport_options, restricted_transport)

    Keyword.put(https_opts, :thousand_island_options, updated_ti)
  end

  @doc """
  Computes FIPS-restricted `:connect_options` for a `Req` request when the URL
  is HTTPS, no `:plug` test stub is set, and FIPS mode is active. Returns
  `{:update, merged_connect_options}` or `:unchanged`.
  """
  @spec req_fips_connect_options(URI.t() | term(), map(), map()) ::
          {:update, keyword()} | :unchanged
  def req_fips_connect_options(%URI{scheme: "https"}, opts, priv)
      when is_map(opts) and is_map(priv) do
    fips? =
      case Map.fetch(priv, :fips_enabled_override) do
        {:ok, v} -> v
        :error -> enabled?()
      end

    if opts[:plug] == nil and fips? do
      connect_opts = Map.get(opts, :connect_options, [])
      transport_opts = Keyword.get(connect_opts, :transport_opts, [])

      {:update,
       Keyword.put(connect_opts, :transport_opts, merge_tls_client_options(transport_opts))}
    else
      :unchanged
    end
  end

  def req_fips_connect_options(_url, _opts, _priv), do: :unchanged

  @doc "Finch `:pools` configuration enforcing FIPS TLS when FIPS mode is active."
  @spec finch_pools(keyword()) :: map()
  def finch_pools(opts \\ []) do
    if Keyword.get(opts, :fips, enabled?()) do
      %{default: [conn_opts: [transport_opts: tls_client_options()]]}
    else
      %{}
    end
  end
end
