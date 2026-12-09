defmodule Wardmast.Forge.Trust do
  @moduledoc """
  The CA bundle a self-hosted forge (GitHub Enterprise Server, self-managed
  GitLab) is trusted with (BND-11).

  Set `WARDMAST_FORGE_CA_BUNDLE` (runtime config -> `:wardmast, :forge_ca_bundle`)
  to a PEM file path. It then applies to:

    * Wardmast's own forge/tracker HTTP clients (`connect_options/0`),
    * every worker placement's env (`worker_env/0`: `SSL_CERT_FILE`,
      `NODE_EXTRA_CA_CERTS`, `GIT_SSL_CAINFO` for git, `CURL_CA_BUNDLE`,
      `REQUESTS_CA_BUNDLE`, read by `gh`/`glab`/git/curl/node), and
    * a container worker's read-only mounts (`readonly_paths/0`).

  The file must be a COMPLETE bundle: it replaces the default trust store (it
  does not add to it), except for `NODE_EXTRA_CA_CERTS` which adds. Supply the
  system roots plus the internal CA (for example a copy of
  `/etc/ssl/certs/ca-certificates.crt` with the internal CA appended), or calls
  to public hosts will fail TLS verification.

  Unset: the system trust store, exactly as before. A per-config
  `ca_cacertfile` still wins over this installation-wide bundle.
  """

  @spec ca_bundle() :: String.t() | nil
  def ca_bundle do
    case Application.get_env(:wardmast, :forge_ca_bundle) do
      path when is_binary(path) -> if String.trim(path) == "", do: nil, else: String.trim(path)
      _ -> nil
    end
  end

  @doc "Req `connect_options` carrying the bundle, or `[]`."
  @spec connect_options() :: keyword()
  def connect_options do
    case ca_bundle() do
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

      path ->
        for name <- ~w(SSL_CERT_FILE NODE_EXTRA_CA_CERTS GIT_SSL_CAINFO CURL_CA_BUNDLE
                       REQUESTS_CA_BUNDLE),
            do: {name, path}
    end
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
  def readonly_paths, do: List.wrap(ca_bundle())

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
