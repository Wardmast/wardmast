defmodule Wardmast.Forge.Trust do
  @moduledoc """
  The CA a self-hosted forge (GitHub Enterprise Server, self-managed GitLab) is
  trusted with (BND-11).

  Set `WARDMAST_FORGE_CA_BUNDLE` (runtime config -> `:wardmast, :forge_ca_bundle`)
  to the PEM file holding the internal CA. The setting is ADDITIVE: Wardmast
  builds a combined bundle (the system trust store from
  `:public_key.cacerts_get/0` plus the configured PEM) at
  `<data home>/forge-ca-bundle.pem` and uses that file wherever a bundle
  *replaces* the default store, so supplying only the internal CA never breaks
  public hosts. It applies to:

    * Wardmast's own forge/tracker HTTP clients (`connect_options/0`),
    * every worker placement's env (`worker_env/0`): `SSL_CERT_FILE`,
      `GIT_SSL_CAINFO`, `CURL_CA_BUNDLE` and `REQUESTS_CA_BUNDLE` point at the
      combined bundle; `NODE_EXTRA_CA_CERTS` (which already adds to the default
      store) points at the configured CA, and
    * a container worker's read-only mounts (`readonly_paths/0`, both files).

  Unset: the system trust store, exactly as before. A per-config
  `ca_cacertfile` still wins over this installation-wide bundle. If the
  configured file cannot be read, the configured path is used as-is (the
  doctor `forge_reach` check reports a missing file).
  """

  @combined_name "forge-ca-bundle.pem"

  @doc "The configured (internal CA) PEM path, or nil."
  @spec ca_bundle() :: String.t() | nil
  def ca_bundle do
    case Application.get_env(:wardmast, :forge_ca_bundle) do
      path when is_binary(path) -> if String.trim(path) == "", do: nil, else: String.trim(path)
      _ -> nil
    end
  end

  @doc """
  The bundle to hand to anything that replaces its trust store: system roots
  plus the configured CA, written (idempotently) under the data home. Falls
  back to the configured path when it cannot be built. Nil when unset.
  """
  @spec effective_bundle() :: String.t() | nil
  def effective_bundle do
    with path when is_binary(path) <- ca_bundle(),
         {:ok, extra} <- File.read(path),
         {:ok, dest} <- write_combined(extra) do
      dest
    else
      _ -> ca_bundle()
    end
  end

  @doc "PEM text of the system trust store followed by `extra` (a PEM string)."
  @spec combined_pem(String.t()) :: String.t()
  def combined_pem(extra) do
    system =
      :public_key.cacerts_get()
      |> Enum.map_join(fn {:cert, der, _otp} ->
        :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
      end)

    system <> "\n" <> extra
  end

  defp write_combined(extra) do
    dest =
      Application.get_env(:wardmast, :forge_ca_combined_path) ||
        Path.join(Wardmast.Env.data_home(), @combined_name)

    pem = combined_pem(extra)

    with :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- write_if_changed(dest, pem) do
      {:ok, dest}
    end
  end

  defp write_if_changed(dest, pem) do
    case File.read(dest) do
      {:ok, ^pem} ->
        :ok

      _ ->
        tmp = dest <> ".tmp"

        with :ok <- File.write(tmp, pem), do: File.rename(tmp, dest)
    end
  end

  @doc "Req `connect_options` carrying the bundle, or `[]`."
  @spec connect_options() :: keyword()
  def connect_options do
    case effective_bundle() do
      nil -> []
      path -> [transport_opts: [cacertfile: path]]
    end
  end

  @doc "Worker env pairs naming the bundle for git, gh, glab, curl, node and python."
  @spec worker_env() :: [{String.t(), String.t()}]
  def worker_env do
    case ca_bundle() do
      nil ->
        []

      configured ->
        combined = effective_bundle()

        [{"NODE_EXTRA_CA_CERTS", configured}] ++
          for name <- ~w(SSL_CERT_FILE GIT_SSL_CAINFO CURL_CA_BUNDLE REQUESTS_CA_BUNDLE),
              do: {name, combined}
    end
  end

  @doc """
  The bundles a remote/cluster node needs, which cannot see this host's paths:
  `files` (config_dir-relative name => PEM text) and `paths` (primary path =>
  in-container path under `dir`) so the worker env can be rewritten to match.
  """
  @spec remote_bundle(String.t()) :: %{files: map(), paths: map()}
  def remote_bundle(dir) when is_binary(dir) do
    [{ca_bundle(), "forge-ca-configured.pem"}, {effective_bundle(), "forge-ca-bundle.pem"}]
    |> Enum.reduce(%{files: %{}, paths: %{}}, fn
      {nil, _}, acc ->
        acc

      {path, name}, acc ->
        case File.read(path) do
          {:ok, pem} ->
            %{
              files: Map.put(acc.files, name, pem),
              paths: Map.put(acc.paths, path, Path.join(dir, name))
            }

          _ ->
            acc
        end
    end)
  end

  @doc "`connect_options/0` as top-level Req options."
  @spec req_options() :: keyword()
  def req_options do
    case connect_options() do
      [] -> []
      co -> [connect_options: co]
    end
  end

  @doc "Paths a container worker must mount read-only for the bundle to exist inside it."
  @spec readonly_paths() :: [String.t()]
  def readonly_paths, do: Enum.uniq(Enum.reject([ca_bundle(), effective_bundle()], &is_nil/1))

  @doc """
  The web (browser) base for a GitHub config: `https://github.com` only for the
  public API host, otherwise the configured Enterprise root without `/api/v3`.
  """
  @spec web_base(map()) :: String.t()
  def web_base(%{base_url: url}) when is_binary(url) do
    if url |> URI.parse() |> Map.get(:host) == "api.github.com" do
      "https://github.com"
    else
      url |> String.trim_trailing("/") |> String.replace_suffix("/api/v3", "")
    end
  end

  def web_base(_), do: "https://github.com"
end
