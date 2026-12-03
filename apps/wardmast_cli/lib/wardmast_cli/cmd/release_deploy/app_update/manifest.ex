defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Manifest do
  @moduledoc """
  The update manifest the in-app updater trusts, and the exact bytes that are
  signed.

  One manifest describes one release; it is published as the release asset
  `arbiter-<tag>-update.json` (the default feed) or served as-is at a configured
  feed URL:

      {"schema": 1, "tag": "v1.4.0", "prerelease": false,
       "artifacts": [
         {"platform": "linux-x86_64", "asset": "arbiter-v1.4.0-linux.tar.gz",
          "url": "https://…/arbiter-v1.4.0-linux.tar.gz",   // optional on GitHub
          "sha256": "<hex>", "size": 123456789,
          "key_id": "k1", "signature": "<base64 Ed25519>"}]}

  The signature is over `statement/2` — tag, platform, asset name, checksum and
  size, as fixed text — never over JSON, so there is nothing to canonicalise and
  nothing (the tag included) that can be changed without breaking it. Replaying
  an old signed artifact under a newer tag therefore fails verification.
  """

  @schema 1
  @tag_re ~r/\Av\d+\.\d+\.\d+\z/
  @asset_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

  @type artifact :: %{
          platform: String.t(),
          asset: String.t(),
          url: String.t() | nil,
          sha256: String.t(),
          size: non_neg_integer(),
          key_id: String.t() | nil,
          signature: String.t() | nil
        }

  @type t :: %{tag: String.t(), prerelease?: boolean(), artifacts: [artifact()]}

  @doc "The bytes an artifact's signature covers."
  @spec statement(String.t(), artifact() | map()) :: binary()
  def statement(tag, art) do
    [
      "wardmast-update/v#{@schema}",
      "tag=#{tag}",
      "platform=#{field(art, :platform)}",
      "asset=#{field(art, :asset)}",
      "sha256=#{field(art, :sha256)}",
      "size=#{field(art, :size)}"
    ]
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp field(art, key), do: Map.get(art, key) || Map.get(art, Atom.to_string(key))

  @doc "Parse the decoded JSON of a manifest. Nothing in it is trusted yet."
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(%{"schema" => @schema, "tag" => tag, "artifacts" => arts} = map)
      when is_binary(tag) and is_list(arts) do
    with {:ok, parsed} <- parse_artifacts(arts) do
      {:ok,
       %{
         tag: tag,
         prerelease?: prerelease_tag?(tag) or Map.get(map, "prerelease") == true,
         artifacts: parsed
       }}
    end
  end

  def parse(%{"schema" => other}) when other != @schema,
    do:
      {:error,
       "the update manifest uses schema #{inspect(other)}; this app understands #{@schema}"}

  def parse(_), do: {:error, "the update manifest is malformed (needs schema, tag and artifacts)"}

  defp parse_artifacts(arts) do
    arts
    |> Enum.reduce_while({:ok, []}, fn art, {:ok, acc} ->
      case parse_artifact(art) do
        {:ok, a} -> {:cont, {:ok, [a | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp parse_artifact(
         %{"platform" => platform, "asset" => asset, "sha256" => sha, "size" => size} = art
       )
       when is_binary(platform) and is_binary(asset) and is_binary(sha) and is_integer(size) and
              size >= 0 do
    cond do
      not Regex.match?(@asset_re, asset) ->
        {:error, "artifact asset name #{inspect(asset)} is not a plain file name"}

      not Regex.match?(~r/\A[0-9a-f]{64}\z/, sha) ->
        {:error, "artifact #{asset} has no valid sha256"}

      true ->
        {:ok, build_artifact(art, platform, asset, sha, size)}
    end
  end

  defp parse_artifact(_), do: {:error, "an artifact is missing platform, asset, sha256 or size"}

  defp build_artifact(art, platform, asset, sha, size) do
    %{
      platform: platform,
      asset: asset,
      url: string_or_nil(art["url"]),
      sha256: sha,
      size: size,
      key_id: string_or_nil(art["key_id"]),
      signature: string_or_nil(art["signature"])
    }
  end

  defp string_or_nil(v) when is_binary(v), do: v
  defp string_or_nil(_), do: nil

  @doc "A tag with a pre-release suffix (`-rc1`) or no plain `vX.Y.Z` shape is not stable."
  @spec prerelease_tag?(String.t()) :: boolean()
  def prerelease_tag?(tag), do: not Regex.match?(@tag_re, tag)

  @doc "The artifact built for `platform` (`\"linux-x86_64\"`), if any."
  @spec artifact_for(t(), String.t()) :: {:ok, artifact()} | :error
  def artifact_for(%{artifacts: arts}, platform) do
    case Enum.find(arts, &(&1.platform == platform)) do
      nil -> :error
      art -> {:ok, art}
    end
  end

  @doc "The platform id (`linux-x86_64`, `darwin-arm64`) for an `{os, arch}` pair."
  @spec platform_id({atom(), String.t()}) :: String.t()
  def platform_id({:darwin, "aarch64"}), do: "darwin-arm64"
  def platform_id({os, arch}), do: "#{os}-#{arch}"
end
