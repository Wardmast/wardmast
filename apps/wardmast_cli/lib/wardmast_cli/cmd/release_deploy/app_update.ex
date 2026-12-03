defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate do
  @moduledoc """
  The trust decision of the in-app updater (`arb server deploy --app-update`):
  may this release be installed on this machine?

  Everything here is pure (no network, no disk) so every refusal is testable
  without a feed. The deploy calls `plan/3` once the manifest is fetched and
  `verify_download/2` once the artifact is downloaded; only a `:ok` from both
  lets the shared deploy pipeline (`WardmastCli.Cmd.ReleaseDeploy`) touch disk.

  `plan/3` refuses, in this order, with a stable code and a message meant to be
  shown to the user as is:

    * `:bad_manifest`  — not a manifest this app understands
    * `:prerelease`    — a `-rc` / `prerelease: true` release (never offered)
    * `:wrong_platform`— the release has no artifact for this OS/arch
    * `:no_pinned_key` / `:unknown_key` / `:bad_signature` — the artifact's
      Ed25519 signature does not verify against a key pinned in this build
      (`AppUpdate.Keys`)
    * `:older_version` / `:already_current` — not newer than what is installed

  `verify_download/2` then checks the downloaded bytes against the *signed*
  checksum and size (`:bad_checksum`). The checksum that matters is the one
  inside the signed statement, not a sidecar file next to the download.
  """

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.{Keys, Manifest}

  @type code ::
          :bad_manifest
          | :prerelease
          | :wrong_platform
          | :no_pinned_key
          | :unknown_key
          | :bad_signature
          | :older_version
          | :already_current
          | :bad_checksum

  @spec plan(term(), {atom(), String.t()}, String.t() | nil) ::
          {:ok, %{tag: String.t(), artifact: Manifest.artifact()}}
          | {:error, code(), String.t()}
  def plan(manifest_json, host_platform, installed_version) do
    platform = Manifest.platform_id(host_platform)

    with {:ok, manifest} <- parse(manifest_json),
         :ok <- stable(manifest),
         {:ok, artifact} <- artifact(manifest, platform),
         :ok <- verify_signature(manifest.tag, artifact),
         :ok <- newer(manifest.tag, installed_version) do
      {:ok, %{tag: manifest.tag, artifact: artifact}}
    end
  end

  @doc "Check the downloaded bytes against the signed checksum and size."
  @spec verify_download(Manifest.artifact(), binary()) ::
          :ok | {:error, :bad_checksum, String.t()}
  def verify_download(artifact, bytes) do
    actual = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    cond do
      actual != artifact.sha256 ->
        {:error, :bad_checksum,
         "checksum mismatch for #{artifact.asset} — refusing to install. " <>
           "Expected sha256 #{artifact.sha256}, got #{actual}. " <>
           "The download is corrupt or has been tampered with; nothing was changed."}

      byte_size(bytes) != artifact.size ->
        {:error, :bad_checksum,
         "#{artifact.asset} is #{byte_size(bytes)} bytes but the signed manifest says " <>
           "#{artifact.size} — refusing to install; nothing was changed."}

      true ->
        :ok
    end
  end

  @doc """
  Compare `vX.Y.Z` tags numerically (a leading `v` and a `-5-gabc1234` /
  `-published` suffix are ignored). `:error` when either is unparseable.
  """
  @spec compare(String.t(), String.t()) :: :lt | :eq | :gt | :error
  def compare(a, b) do
    with {:ok, va} <- parse_version(a),
         {:ok, vb} <- parse_version(b) do
      cond do
        va > vb -> :gt
        va < vb -> :lt
        true -> :eq
      end
    else
      _ -> :error
    end
  end

  @doc false
  @spec parse_version(term()) :: {:ok, {integer(), integer(), integer()}} | :error
  def parse_version(v) when is_binary(v) do
    case Regex.run(~r/\Av?(\d+)\.(\d+)\.(\d+)(?:-.*)?\z/, String.trim(v)) do
      [_, x, y, z] -> {:ok, {String.to_integer(x), String.to_integer(y), String.to_integer(z)}}
      _ -> :error
    end
  end

  def parse_version(_), do: :error

  # ---- steps -------------------------------------------------------------------

  defp parse(json) do
    case Manifest.parse(json) do
      {:ok, m} -> {:ok, m}
      {:error, msg} -> {:error, :bad_manifest, msg <> " — refusing to install."}
    end
  end

  defp stable(%{prerelease?: true, tag: tag}),
    do:
      {:error, :prerelease,
       "#{tag} is a pre-release; the in-app updater only installs stable releases."}

  defp stable(_), do: :ok

  defp artifact(manifest, platform) do
    case Manifest.artifact_for(manifest, platform) do
      {:ok, art} ->
        {:ok, art}

      :error ->
        have = manifest.artifacts |> Enum.map(& &1.platform) |> Enum.join(", ")

        {:error, :wrong_platform,
         "#{manifest.tag} has no update for this machine (#{platform}); " <>
           "it publishes: #{if have == "", do: "nothing", else: have}. Nothing was changed."}
    end
  end

  defp verify_signature(tag, artifact) do
    with :ok <- pinned_keys?(),
         {:ok, signature} <- decode_signature(artifact),
         {:ok, key} <- key_for(artifact) do
      if ed25519_valid?(Manifest.statement(tag, artifact), signature, key) do
        :ok
      else
        bad_signature(tag, "the signature does not match the release")
      end
    end
  end

  defp pinned_keys? do
    if Keys.pinned() == [] do
      {:error, :no_pinned_key,
       "this build pins no update-signing key, so no update can be verified — refusing to install. " <>
         "Update by downloading the new package from the release page instead."}
    else
      :ok
    end
  end

  defp decode_signature(%{signature: sig} = art) when is_binary(sig) do
    case Base.decode64(String.trim(sig)) do
      {:ok, raw} when byte_size(raw) == 64 -> {:ok, raw}
      _ -> bad_signature(art.asset, "the signature is not a valid Ed25519 signature")
    end
  end

  defp decode_signature(art), do: bad_signature(art.asset, "the artifact is not signed")

  defp key_for(%{key_id: id}) when is_binary(id) do
    case Keys.fetch(id) do
      {:ok, key} ->
        {:ok, key}

      :error ->
        {:error, :unknown_key,
         "the update is signed with key #{inspect(id)}, which this app does not trust " <>
           "(pinned: #{Keys.pinned() |> Enum.map_join(", ", &elem(&1, 0))}) — refusing to install."}
    end
  end

  defp key_for(art), do: bad_signature(art.asset, "the artifact names no signing key")

  defp bad_signature(what, why),
    do:
      {:error, :bad_signature,
       "signature check failed for #{what}: #{why} — refusing to install."}

  defp ed25519_valid?(message, signature, key) do
    :crypto.verify(:eddsa, :none, message, signature, [key, :ed25519])
  rescue
    _ -> false
  end

  defp newer(tag, installed) do
    case compare(tag, installed || "") do
      :gt ->
        :ok

      :eq ->
        {:error, :already_current, "#{tag} is already installed; there is nothing to update."}

      :lt ->
        {:error, :older_version,
         "#{tag} is older than the installed #{installed} — refusing to downgrade."}

      :error ->
        {:error, :bad_manifest,
         "could not compare #{inspect(tag)} with the installed version #{inspect(installed)} — refusing to install."}
    end
  end
end
