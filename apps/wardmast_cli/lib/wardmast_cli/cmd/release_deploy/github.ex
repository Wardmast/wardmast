defmodule WardmastCli.Cmd.ReleaseDeploy.Github do
  @moduledoc """
  GitHub Releases API access for `arb server deploy`: resolving a release
  (`latest` or a specific tag), locating its tarball + checksum assets, and
  downloading + verifying them.
  """

  alias WardmastCli.{BoundaryCheck, Cmd.ReleaseDeploy.HostCheck, Output, ReleaseRepo}

  @default_github_api "https://api.github.com"

  # `owner/repo` to pull releases from, and where that came from. Resolved by
  # `WardmastCli.ReleaseRepo` (env, then the running server, then the build); the
  # source is announced on stderr so a deploy never silently picks a repo.
  @spec release_repo() :: {String.t(), ReleaseRepo.source()}
  def release_repo do
    case ReleaseRepo.resolve() do
      {:ok, repo, source} ->
        IO.puts(:stderr, "Release source: #{repo} (#{ReleaseRepo.describe(source)}).")
        {repo, source}

      :error ->
        Output.die(
          "could not determine which GitHub repo publishes Wardmast releases",
          "Set ARB_RELEASE_REPO=owner/repo, or deploy a release-built arb (it carries its own " <>
            "repo), or pass --git-pull to deploy a source checkout the legacy way."
        )
    end
  end

  # Fetch the release metadata for `latest` or a specific tag.
  @spec fetch_release(String.t(), String.t() | nil) :: map()
  def fetch_release(repo, nil), do: github_get!(repo, "releases/latest", "latest")
  def fetch_release(repo, tag), do: github_get!(repo, "releases/tags/#{tag}", tag)

  defp github_get!(repo, path, what) do
    url = github_api() <> "/repos/" <> repo <> "/" <> path

    case BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> Output.die(msg)
    end

    req_opts =
      [
        method: :get,
        url: url,
        headers: github_headers(),
        receive_timeout: 30_000,
        retry: false
      ] ++ test_opts()

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        body

      {:ok, %Req.Response{status: 404}} ->
        Output.die(
          "no #{what} release found in #{repo}",
          "Check `--version` matches a published tag, or publish a release first."
        )

      {:ok, %Req.Response{status: status}} ->
        Output.die("GitHub Releases API returned HTTP #{status} for #{url}")

      {:error, reason} ->
        Output.die(
          "could not reach the GitHub Releases API",
          "Requesting #{url} failed: #{inspect(reason)}"
        )
    end
  end

  @spec release_tag(map()) :: String.t()
  def release_tag(%{"tag_name" => tag}) when is_binary(tag) and tag != "", do: tag

  def release_tag(_),
    do: Output.die("release metadata has no tag_name", "The Releases API response was malformed.")

  # Locate the linux tarball asset and its `.sha256` sidecar in the release's
  # asset list, returning their download URLs.
  @spec release_assets(map(), String.t()) :: {String.t(), String.t()}
  def release_assets(%{"assets" => assets}, tag) when is_list(assets) do
    name = asset_name(tag)
    sha_name = name <> ".sha256"

    tarball_url = asset_url(assets, name)
    sha_url = asset_url(assets, sha_name)

    cond do
      is_nil(tarball_url) ->
        Output.die(
          "release #{tag} has no asset named #{name}",
          "The release workflow should publish it; re-run the build if it's missing."
        )

      is_nil(sha_url) ->
        Output.die(
          "release #{tag} has no checksum asset named #{sha_name}",
          "Refusing to deploy without a checksum to verify the download against."
        )

      true ->
        {tarball_url, sha_url}
    end
  end

  def release_assets(_, tag),
    do: Output.die("release #{tag} has no assets")

  @doc "Download URL of the release asset called `name`, or nil."
  @spec release_asset_url(map(), String.t()) :: String.t() | nil
  def release_asset_url(%{"assets" => assets}, name) when is_list(assets),
    do: asset_url(assets, name)

  def release_asset_url(_release, _name), do: nil

  defp asset_url(assets, name) do
    Enum.find_value(assets, fn
      %{"name" => ^name, "browser_download_url" => url} when is_binary(url) -> url
      _ -> nil
    end)
  end

  # The Linux name is unchanged so older `arb` binaries keep finding it.
  @spec asset_name(String.t(), {atom(), String.t()}) :: String.t()
  def asset_name(tag, platform \\ HostCheck.platform())
  # HostCheck refuses unsupported platforms before any asset is resolved.
  def asset_name(tag, platform) do
    case HostCheck.normalize(platform) do
      {:darwin, "arm64"} -> "arbiter-#{tag}-darwin-arm64.tar.gz"
      {:darwin, "x86_64"} -> "arbiter-#{tag}-darwin-x86_64.tar.gz"
      _ -> "arbiter-#{tag}-linux.tar.gz"
    end
  end

  @spec download_binary(String.t()) :: binary()
  def download_binary(url) do
    case BoundaryCheck.check_url(url) do
      :ok -> :ok
      {:error, msg} -> Output.die(msg)
    end

    req_opts =
      [
        method: :get,
        url: url,
        headers: github_headers(),
        # Asset bodies are opaque bytes (a gzip tarball / a text checksum); never
        # let Req try to JSON-decode or transparently gunzip them.
        decode_body: false,
        raw: true,
        receive_timeout: 120_000,
        retry: false
      ] ++ test_opts()

    case Req.request(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        body

      {:ok, %Req.Response{status: status}} ->
        Output.die("download failed: HTTP #{status} for #{url}")

      {:error, reason} ->
        Output.die("download failed for #{url}", inspect(reason))
    end
  end

  # A `sha256sum` line is `<hex>  <filename>`; take the leading hex token.
  @spec parse_sha256(binary()) :: String.t()
  def parse_sha256(contents) do
    contents
    |> to_string()
    |> String.trim_leading()
    |> String.split(~r/\s+/, parts: 2)
    |> List.first()
    |> case do
      hex when is_binary(hex) and hex != "" -> String.downcase(hex)
      _ -> Output.die("could not parse the published sha256 checksum")
    end
  end

  @spec verify_sha256!(binary(), String.t()) :: :ok
  def verify_sha256!(tarball, expected) do
    actual = :crypto.hash(:sha256, tarball) |> Base.encode16(case: :lower)

    unless actual == expected do
      Output.die(
        "sha256 checksum mismatch — refusing to deploy",
        "expected #{expected}\n             got #{actual}\n" <>
          "The download is corrupt or tampered with. Aborting before touching the symlink."
      )
    end

    :ok
  end

  defp github_api, do: BoundaryCheck.github_api(@default_github_api)

  defp github_headers do
    base = [
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"}
    ]

    case System.get_env("GITHUB_TOKEN") do
      token when is_binary(token) and token != "" ->
        [{"authorization", "Bearer #{token}"} | base]

      _ ->
        base
    end
  end

  # Test hook mirroring `WardmastCli.Client`: a test stuffs Req options (e.g.
  # `plug: {Req.Test, Stub}`) into the process dict to redirect HTTP.
  defp test_opts, do: Process.get(:bd2_req_options, [])
end
