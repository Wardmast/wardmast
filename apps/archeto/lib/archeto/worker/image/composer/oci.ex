defmodule Archeto.Worker.Image.Composer.Oci do
  @moduledoc """
  The image manifest and config of a pod-mode run image (bd-iy285l,
  `Archeto.Worker.Image.Composer`): the release worker base plus the one CLI layer.

  ## The config is the base's, plus what the generated layers change

  On a primary the run image is the base, the generated toolchain layer
  (`Archeto.Worker.Image.plan/3`: files copied in, and `ENV MIX_HOME`) and the CLI layers,
  which are `COPY` and `LABEL` instructions
  (`Archeto.Worker.Image.Publisher.Pipeline.cli_layer_containerfile/3`). None of them
  touches `User`, `WorkingDir`, `Entrypoint` or `Cmd`. So the composed config is the base
  config read back field for field, with

    * `MIX_HOME` (`Archeto.Worker.Image.mix_home/0`) set in `Env` as `ENV` sets it, the
      one variable the toolchain layer adds (the k8s pod spec sets the same value, so a
      pod's environment is the same either way);
    * the CLI set's labels (`Archeto.Worker.CliSet.labels/1`) over the base's, and
      `arbiter.base-image`, the digest-pinned base it was composed on;
    * **without** the base's `org.opencontainers.image.source`: the release names its
      public repository there, and GHCR links a package with that label to the
      repository and lets it take the repository's visibility, so a run image pushed
      under the same owner could turn public on its first push (which no anonymous
      probe beforehand can see);
    * the layer's `diff_id` appended to `rootfs.diff_ids`, and one `history` entry for it
      (only when the base has a history, whose entries must match its layers);
    * `created` at the epoch, as `podman build --timestamp 0` writes it.

  `Archeto.Worker.Image.Composer.OciTest` holds this against the generated Containerfile
  path (`Image.plan/3`'s toolchain layer, then the CLI layers), field by field.

  ## The manifest

  The base's flavour is kept: a Docker schema 2 base gives a Docker manifest (config
  `application/vnd.docker.container.image.v1+json`, layer `...rootfs.diff.tar.gzip`), an
  OCI base an OCI one. The base's layer descriptors are copied verbatim and the CLI layer
  appended. A manifest list or OCI index is resolved to the entry of the CLI set's
  platform first (`select_platform/2`).

  Both documents are encoded with sorted keys and no whitespace (`canonical_json/1`), so
  the same base and layer always give the same bytes and so the same digests.

  Refused, as typed errors: anything but schema 2 (`{:unsupported_manifest, type}`), a
  layer type that cannot be pushed to another registry (foreign or non-distributable
  layers, `{:unsupported_layer, type}`), a descriptor without a sha256 digest and a
  size (`{:bad_descriptor, d}`), and a config whose `diff_ids` do not match the
  manifest's layers (`{:base_inconsistent, layers, diff_ids}`).
  """

  alias Archeto.Worker.CliSet
  alias Archeto.Worker.Image

  @docker_manifest "application/vnd.docker.distribution.manifest.v2+json"
  @docker_list "application/vnd.docker.distribution.manifest.list.v2+json"
  @docker_config "application/vnd.docker.container.image.v1+json"
  @docker_layer "application/vnd.docker.image.rootfs.diff.tar.gzip"
  @oci_manifest "application/vnd.oci.image.manifest.v1+json"
  @oci_index "application/vnd.oci.image.index.v1+json"
  @oci_config "application/vnd.oci.image.config.v1+json"
  @oci_layer "application/vnd.oci.image.layer.v1.tar+gzip"

  # Distributable layer types: what can be copied into another registry as it is.
  @layer_types [
    @docker_layer,
    @oci_layer,
    "application/vnd.oci.image.layer.v1.tar",
    "application/vnd.oci.image.layer.v1.tar+zstd"
  ]
  @manifest_types [@docker_manifest, @oci_manifest]
  @index_types [@docker_list, @oci_index]

  @epoch "1970-01-01T00:00:00Z"
  @digest_re ~r/\Asha256:[0-9a-f]{64}\z/
  @base_label "arbiter.base-image"
  @source_label "org.opencontainers.image.source"

  @type flavor :: :docker | :oci
  @type manifest :: %{
          flavor: flavor(),
          media_type: String.t(),
          config: map(),
          layers: [map()]
        }
  # What `compose/3` reads of the release base. Open: the composer's base also carries the
  # digest and the session it was read with, which a closed map type would refuse (dialyzer
  # then reads the call as one that cannot succeed and everything after it as dead code).
  @type base :: %{
          optional(atom()) => term(),
          manifest: manifest(),
          config: map(),
          ref: String.t()
        }
  @type image :: %{
          config: binary(),
          config_digest: String.t(),
          config_media_type: String.t(),
          manifest: binary(),
          manifest_digest: String.t(),
          media_type: String.t()
        }

  @doc "The `Accept` header for a manifest read: every manifest and index type the composer reads."
  @spec accept() :: String.t()
  def accept, do: Enum.join(@index_types ++ @manifest_types, ", ")

  @doc """
  Parse a manifest body: `{:ok, {:manifest, manifest}}`, `{:ok, {:index, entries}}` (the
  index's descriptors, as maps), or `{:error, reason}`. The type is the body's
  `mediaType`, else `content_type` (the response's `Content-Type`), else inferred.
  """
  @spec parse_manifest(binary(), String.t() | nil) ::
          {:ok, {:manifest, manifest()} | {:index, [map()]}} | {:error, term()}
  def parse_manifest(body, content_type) do
    case Jason.decode(body) do
      {:ok, %{"schemaVersion" => 2} = json} ->
        typed(json, json["mediaType"] || bare_type(content_type) || infer(json))

      {:ok, %{} = json} ->
        {:error, {:unsupported_manifest, json["mediaType"] || bare_type(content_type)}}

      _ ->
        {:error, {:unsupported_manifest, :not_json}}
    end
  end

  defp typed(json, media_type) when media_type in @index_types, do: index(json)
  defp typed(json, media_type) when media_type in @manifest_types, do: manifest(json, media_type)
  defp typed(_json, media_type), do: {:error, {:unsupported_manifest, media_type}}

  defp bare_type(nil), do: nil
  defp bare_type(type), do: type |> String.split(";") |> hd() |> String.trim() |> nil_if_blank()

  defp nil_if_blank(""), do: nil
  defp nil_if_blank(value), do: value

  defp infer(%{"manifests" => list}) when is_list(list), do: @oci_index

  defp infer(%{"config" => %{"mediaType" => @docker_config}}), do: @docker_manifest
  defp infer(%{"config" => %{}}), do: @oci_manifest
  defp infer(_json), do: nil

  defp index(%{"manifests" => entries}) when is_list(entries), do: {:ok, {:index, entries}}
  defp index(_json), do: {:error, {:unsupported_manifest, :no_manifests}}

  defp manifest(%{"config" => config, "layers" => layers}, media_type) when is_list(layers) do
    with :ok <- descriptor(config),
         :ok <- each(layers, &layer/1) do
      {:ok,
       {:manifest,
        %{
          flavor: if(media_type == @docker_manifest, do: :docker, else: :oci),
          media_type: media_type,
          config: config,
          layers: layers
        }}}
    end
  end

  defp manifest(_json, media_type), do: {:error, {:unsupported_manifest, media_type}}

  defp layer(%{"mediaType" => type} = d) do
    if type in @layer_types and not Map.has_key?(d, "urls"),
      do: descriptor(d),
      else: {:error, {:unsupported_layer, type}}
  end

  defp layer(d), do: {:error, {:bad_descriptor, d}}

  defp descriptor(%{"digest" => digest, "size" => size, "mediaType" => type} = d)
       when is_binary(digest) and is_integer(size) and size >= 0 and is_binary(type) do
    if Regex.match?(@digest_re, digest), do: :ok, else: {:error, {:bad_descriptor, d}}
  end

  defp descriptor(d), do: {:error, {:bad_descriptor, d}}

  defp each([], _fun), do: :ok

  defp each([item | rest], fun) do
    case fun.(item) do
      :ok -> each(rest, fun)
      error -> error
    end
  end

  @doc """
  The index entry for `platform` (a CLI cache platform, `linux-x64` / `linux-arm64`):
  an image manifest for that OS and architecture with a sha256 digest. Attestation and
  other `unknown` entries never match. `{:error, {:platform_not_in_base, platform,
  available}}` when none does.
  """
  @spec select_platform([map()], String.t()) :: {:ok, map()} | {:error, term()}
  def select_platform(entries, platform) do
    {os, arch} = os_arch(platform)
    # An entry of another shape is skipped, never raised on: the index is the registry's.
    entries = Enum.filter(entries, &is_map/1)

    match =
      Enum.find(entries, fn entry ->
        platform_of(entry) == {os, arch} and
          Map.get(entry, "mediaType", @oci_manifest) in @manifest_types and
          descriptor(Map.put_new(entry, "mediaType", @oci_manifest)) == :ok
      end)

    case match do
      nil ->
        available =
          for entry <- entries,
              {o, a} <- [platform_of(entry)],
              o != "unknown" and a != "unknown",
              do: "#{o}/#{a}"

        {:error, {:platform_not_in_base, platform, available}}

      entry ->
        {:ok, entry}
    end
  end

  defp platform_of(%{"platform" => %{"os" => os, "architecture" => arch}})
       when is_binary(os) and is_binary(arch),
       do: {os, arch}

  defp platform_of(_entry), do: nil

  @doc "`:ok` when the base `config` is for `platform`'s OS and architecture."
  @spec check_platform(map(), String.t()) :: :ok | {:error, term()}
  def check_platform(%{} = config, platform) do
    {os, arch} = os_arch(platform)

    case {config["os"], config["architecture"]} do
      {^os, ^arch} -> :ok
      {o, a} -> {:error, {:platform_mismatch, platform, plain(o) <> "/" <> plain(a)}}
    end
  end

  def check_platform(_config, _platform), do: {:error, {:bad_config, "config"}}

  defp plain(text) when is_binary(text), do: text
  defp plain(other), do: inspect(other)

  @doc """
  `:ok` when a base image config has the shape the composer reads and writes: string `os`
  and `architecture`, `rootfs.diff_ids` a list of strings, and a `config` (if any) whose
  `Env` is a list of strings and whose `Labels` map names to strings. Anything else is
  `{:error, {:bad_config, field}}`, never a crash: the config comes from a registry.
  """
  @spec check_config(term()) :: :ok | {:error, {:bad_config, String.t()}}
  def check_config(%{} = config) do
    inner = Map.get(config, "config")

    cond do
      not (is_nil(inner) or is_map(inner)) ->
        bad_config("config")

      not optional?(field(inner, "Env"), &strings?/1) ->
        bad_config("config.Env")

      not optional?(field(inner, "Labels"), &string_values?/1) ->
        bad_config("config.Labels")

      not optional?(field(config["rootfs"], "diff_ids"), &strings?/1) ->
        bad_config("rootfs.diff_ids")

      not is_binary(config["os"]) ->
        bad_config("os")

      not is_binary(config["architecture"]) ->
        bad_config("architecture")

      true ->
        :ok
    end
  end

  def check_config(_config), do: bad_config("config")

  defp bad_config(field), do: {:error, {:bad_config, field}}

  # A field that may be absent; `:invalid` when what should hold it is not an object.
  defp field(nil, _key), do: nil
  defp field(%{} = object, key), do: Map.get(object, key)
  defp field(_other, _key), do: :invalid

  defp optional?(nil, _check), do: true
  defp optional?(value, check), do: check.(value)

  defp strings?(list) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp strings?(_other), do: false

  defp string_values?(%{} = map), do: Enum.all?(map, fn {_name, value} -> is_binary(value) end)
  defp string_values?(_other), do: false

  # The CLI cache's platform names (`Archeto.Worker.CliFetcher.Cache.platform/1`).
  defp os_arch("linux-x64"), do: {"linux", "amd64"}
  defp os_arch("linux-arm64"), do: {"linux", "arm64"}

  defp os_arch(other) do
    case String.split(other, "-", parts: 2) do
      [os, arch] -> {os, arch}
      _ -> {other, other}
    end
  end

  @doc """
  The composed image for `base` (its parsed manifest, decoded config and digest-pinned
  `ref`) plus `layer` (`Composer.Layer.write/2`'s `digest`, `diff_id`, `size`), labelled
  with `labels`: the config and manifest bytes and their digests.
  """
  @spec compose(base(), map(), [{String.t(), String.t()}]) :: {:ok, image()} | {:error, term()}
  def compose(%{manifest: manifest, config: config, ref: ref}, layer, labels) do
    with :ok <- check_config(config), do: compose_checked(manifest, config, ref, layer, labels)
  end

  defp compose_checked(manifest, config, ref, layer, labels) do
    diff_ids = get_in(config, ["rootfs", "diff_ids"]) || []

    if length(diff_ids) == length(manifest.layers) do
      {config_type, layer_type} = types(manifest)
      config_bytes = config |> composed_config(diff_ids, layer, labels, ref) |> canonical_json()

      manifest_bytes =
        canonical_json(%{
          "schemaVersion" => 2,
          "mediaType" => manifest.media_type,
          "config" => %{
            "mediaType" => config_type,
            "digest" => digest(config_bytes),
            "size" => byte_size(config_bytes)
          },
          "layers" =>
            manifest.layers ++
              [%{"mediaType" => layer_type, "digest" => layer.digest, "size" => layer.size}]
        })

      {:ok,
       %{
         config: config_bytes,
         config_digest: digest(config_bytes),
         config_media_type: config_type,
         manifest: manifest_bytes,
         manifest_digest: digest(manifest_bytes),
         media_type: manifest.media_type
       }}
    else
      {:error, {:base_inconsistent, length(manifest.layers), length(diff_ids)}}
    end
  end

  defp types(%{flavor: :docker}), do: {@docker_config, @docker_layer}
  defp types(%{flavor: :oci}), do: {@oci_config, @oci_layer}

  defp composed_config(config, diff_ids, layer, labels, ref) do
    inner = Map.get(config, "config") || %{}
    base_labels = Map.delete(Map.get(inner, "Labels") || %{}, @source_label)
    labels = Map.merge(base_labels, Map.new(labels ++ [{@base_label, ref}]))
    env = put_env(Map.get(inner, "Env") || [], "MIX_HOME", Image.mix_home())

    config
    |> Map.put("config", inner |> Map.put("Labels", labels) |> Map.put("Env", env))
    |> Map.put("created", @epoch)
    |> Map.put("rootfs", %{"type" => "layers", "diff_ids" => diff_ids ++ [layer.diff_id]})
    |> history()
  end

  # As `ENV` does: a variable already set is replaced where it is, a new one appended.
  defp put_env(env, key, value) do
    entry = key <> "=" <> value

    case Enum.find_index(env, &String.starts_with?(&1, key <> "=")) do
      nil -> env ++ [entry]
      i -> List.replace_at(env, i, entry)
    end
  end

  defp history(%{"history" => entries} = config) when is_list(entries) do
    entry = %{
      "created" => @epoch,
      "created_by" => "COPY <cli set> #{CliSet.cli_dir()}/",
      "comment" => "composed by the Archeto server in pod mode (no image builder)"
    }

    Map.put(config, "history", entries ++ [entry])
  end

  defp history(config), do: Map.delete(config, "history")

  @doc "`term` as JSON with every object's keys sorted and no whitespace: one encoding per value."
  @spec canonical_json(term()) :: binary()
  def canonical_json(term), do: term |> ordered() |> Jason.encode!()

  defp ordered(%{} = map) when not is_struct(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} -> {key, ordered(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(other), do: other

  @doc "`sha256:<hex>` of `bytes`."
  @spec digest(iodata()) :: String.t()
  def digest(bytes),
    do: "sha256:" <> (:crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower))
end
