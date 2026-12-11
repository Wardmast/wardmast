defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Feed do
  @moduledoc """
  Where the in-app updater looks for the latest release, and how it downloads it.

  The feed address is `WARDMAST_UPDATE_FEED`:

    * unset, or `github:owner/repo` — the public GitHub Releases of that repo
      (default `Wardmast/wardmast`). The newest non-draft, non-prerelease release
      is "latest"; its `arbiter-<tag>-update.json` asset is the manifest and its
      other assets carry the artifacts.
    * an `https://…` URL — a signed manifest (`AppUpdate.Manifest`) served from
      anywhere, e.g. our own site. Its artifacts must carry an absolute or
      feed-relative `url`.

  Nothing a feed returns is trusted by itself: `AppUpdate.plan/3` still demands a
  signature from a key pinned in this build, so replacing the feed by
  configuration changes where updates come from, never who may sign them. No
  credential is ever sent (the feed is public by design).
  """

  alias WardmastCli.Output

  @default_repo "Wardmast/wardmast"
  @github_api "https://api.github.com"

  @type source :: {:github, String.t()} | {:url, String.t()}

  @doc "The configured feed (`WARDMAST_UPDATE_FEED`), or the default."
  @spec source() :: {:ok, source()} | {:error, String.t()}
  def source do
    case System.get_env("WARDMAST_UPDATE_FEED") do
      v when v in [nil, ""] -> {:ok, {:github, @default_repo}}
      v -> parse(String.trim(v))
    end
  end

  @spec parse(String.t()) :: {:ok, source()} | {:error, String.t()}
  def parse("github:" <> slug) do
    if Regex.match?(~r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}, slug),
      do: {:ok, {:github, slug}},
      else: {:error, "WARDMAST_UPDATE_FEED: #{inspect(slug)} is not github:owner/repo"}
  end

  def parse(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        {:ok, {:url, url}}

      %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1", "::1"] ->
        {:ok, {:url, url}}

      _ ->
        {:error,
         "WARDMAST_UPDATE_FEED must be github:owner/repo or an https:// URL (got #{inspect(url)})"}
    end
  end

  @doc "Human-readable form for the output."
  @spec describe(source()) :: String.t()
  def describe({:github, repo}), do: "GitHub Releases of #{repo}"
  def describe({:url, url}), do: url

  @doc """
  Fetch the manifest of the latest stable release (or of `tag`). Returns the
  decoded JSON plus a function resolving an artifact to its download URL.
  Dies with a message when the feed cannot be read.
  """
  @spec fetch!(source(), String.t() | nil) :: {map(), (map() -> String.t() | nil)}
  def fetch!({:github, repo}, tag) do
    path = if tag, do: "releases/tags/#{tag}", else: "releases/latest"
    release = get_json!(api() <> "/repos/#{repo}/" <> path, "the release list of #{repo}")
    rtag = release_tag!(release, repo)
    assets = if is_list(release["assets"]), do: release["assets"], else: []

    manifest_url =
      asset_url(assets, "arbiter-#{rtag}-update.json") ||
        Output.die(
          "release #{rtag} of #{repo} publishes no update manifest (arbiter-#{rtag}-update.json)",
          "Releases built without the signing secret carry no signed update; download the " <>
            "new package from the release page instead."
        )

    manifest = get_json!(manifest_url, "the update manifest of #{rtag}")
    {flag_prerelease(manifest, release), fn art -> art.url || asset_url(assets, art.asset) end}
  end

  def fetch!({:url, url}, _tag) do
    manifest = get_json!(url, "the update feed #{url}")

    {manifest,
     fn art ->
       if art.url, do: url |> URI.merge(art.url) |> URI.to_string()
     end}
  end

  defp release_tag!(release, repo) do
    tag = release["tag_name"]
    unless is_binary(tag), do: Output.die("the release feed of #{repo} returned no release tag")

    if release["draft"] == true,
      do: Output.die("#{tag} is a draft release — refusing to install.")

    tag
  end

  # GitHub's own prerelease flag can only tighten what the signed manifest says.
  defp flag_prerelease(%{} = manifest, %{"prerelease" => true}),
    do: Map.put(manifest, "prerelease", true)

  defp flag_prerelease(manifest, _release), do: manifest

  @doc "Download an artifact's bytes. Dies on any HTTP error."

  @spec download!(String.t()) :: binary()
  def download!(url) do
    unless allowed_url?(url), do: Output.die("refusing to download from #{url}: not an https URL")

    case WardmastCli.BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> Output.die(msg)
    end

    case Req.request(
           [
             method: :get,
             url: url,
             decode_body: false,
             raw: true,
             receive_timeout: 300_000,
             retry: false
           ] ++ test_opts()
         ) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 and is_binary(body) -> body
      {:ok, %Req.Response{status: s}} -> Output.die("download failed: HTTP #{s} for #{url}")
      {:error, reason} -> Output.die("download failed for #{url}", inspect(reason))
    end
  end

  defp allowed_url?(url), do: match?({:ok, _}, parse(url))

  defp get_json!(url, what) do
    case WardmastCli.BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> Output.die(msg)
    end

    case Req.request(
           [
             method: :get,
             url: url,
             headers: [{"accept", "application/json"}],
             decode_body: false,
             raw: true,
             receive_timeout: 30_000,
             retry: false
           ] ++ test_opts()
         ) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        case Jason.decode(body) do
          {:ok, json} -> json
          {:error, _} -> Output.die("#{what} is not valid JSON")
        end

      {:ok, %Req.Response{status: 404}} ->
        Output.die("could not find #{what} (HTTP 404)")

      {:ok, %Req.Response{status: s}} ->
        Output.die("#{what} answered HTTP #{s}")

      {:error, reason} ->
        Output.die("could not reach #{what}", inspect(reason))
    end
  end

  defp asset_url(assets, name) do
    Enum.find_value(assets, fn
      %{"name" => ^name, "browser_download_url" => url} when is_binary(url) -> url
      _ -> nil
    end)
  end

  defp api, do: WardmastCli.BoundaryCheck.github_api(@github_api)

  defp test_opts, do: Process.get(:bd2_req_options, [])
end
