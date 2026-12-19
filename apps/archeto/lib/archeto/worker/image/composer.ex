defmodule Archeto.Worker.Image.Composer do
  @moduledoc """
  The run image of a **pod-mode** server, composed without an image builder (bd-iy285l,
  `docs/kubernetes-pod-mode-images.md`).

  A server in a pod has no podman, skopeo or buildah (bd-yprynn), and on a primary a run
  image is a `podman build` (`Archeto.Worker.Image.Publisher.Pipeline`). But for a
  `:generated` plan with no repo-custom image the run image is the release's
  `archeto-worker-base` plus files: the CLI layers are `COPY` and `LABEL`. So here the
  server writes that image itself, over the registry HTTP API (`RegistryClient`):

    1. the release worker base, **by digest** (`PodImages.worker/1`): its manifest (an
       index is resolved to the CLI set's platform) and config, read anonymously from the
       release registry and checked against their digests;
    2. **one layer** with the pinned, integrity-checked CLI set (`Pipeline.cli_set/1`,
       the files the primary's CLI layers `COPY`), written as a reproducible tar.gz
       (`Composer.Layer`: fixed mtimes, ordering and ownership, each file re-hashed
       against its pin while it is written);
    3. the base's config with the set's labels and that layer's `diff_id`, and a manifest
       of the base's layers plus that one (`Composer.Oci`: user, workdir and entrypoint
       are the base's and the env is the base's plus `MIX_HOME`, exactly what the generated
       Containerfile path gives the same base);
    4. **pushed to `nodes.registry`**, `<registry>/<repo-slug>/worker` (KH11), tag
       `<base12>-cli<set8>`: every base layer the private repository lacks is copied
       from the release registry (one at a time through a scratch file, checked against
       its digest), then the CLI layer, the config and the manifest. A blob the
       repository already has is not sent again, so a CLI update uploads one layer, one
       config and one manifest.

  The run takes the image by digest (`ref`). Same base, same CLI set: same bytes, same
  digest; the publisher's cache key (the plan tag and the CLI set's content hash) decides
  when to compose again.

  ## Private, and the login only in the auth file

  The image holds the real `claude` binary, so it goes only to `nodes.registry`, never
  back to the release registry, and `Publisher.ensure_ready/2` refuses a registry that
  answers anonymous reads unless it sets `public_ok` before this module runs. The
  `nodes.registry` login travels as podman's would: `Registry.with_authfile/3` writes it
  to a 0600 file in a 0700 directory, removed when the compose returns; `RegistryClient`
  reads it from there and sends it only to that registry's token realm (or to the
  registry itself for Basic auth), never to the release registry, a CDN, argv, the
  environment or a log. Error details a registry answered with are scrubbed of the
  token and passed through `Registry.redact/2`.

  ## What the composed image does not have

  No repo toolchain layer (`.tool-versions` versions are not installed: the base's
  Erlang/Elixir/Node are what the run gets), no warm `deps`/`_build` seed, and no agy
  `--version` smoke run (the platform of the base and of the CLI set must match
  instead). A repo that needs its own image (`containerfile`, `prebuilt`, a repo
  `.arbiter/Containerfile`) stays refused in pod mode (`PodImages.no_builder/1`).

  ## Errors

  Those of `PodImages.worker/1` and `Pipeline.cli_set/1`, then
  `{:base_unreadable, base_ref, reason}`, `{:platform_mismatch, platform, "os/arch"}`,
  `{:platform_not_in_base, platform, available}`, the layer's
  (`{:cli_integrity_mismatch, cli, file}`, …), `{:registry_unreachable, host, reason}`,
  `{:registry_denied, repository, status}`, `{:push_failed, tag_ref, status, detail}`
  and `{:scratch_unwritable, reason}`.

  Options: `PodImages.worker/1`'s, the `Archeto.Worker.CliSet` options, `:scratch` (the
  work directory's root) and `:req_options` (every registry request; a `:plug` in tests).
  """

  alias Archeto.Config.Paths
  alias Archeto.Worker.CliSet
  alias Archeto.Worker.Image.Composer.Layer
  alias Archeto.Worker.Image.Composer.Oci
  alias Archeto.Worker.Image.PodImages
  alias Archeto.Worker.Image.Publisher.Pipeline
  alias Archeto.Worker.Image.Registry
  alias Archeto.Worker.Image.RegistryClient

  require Logger

  @config_limit 4 * 1024 * 1024
  @seed_reason "pod mode composes the run image without a builder: no deps seed (cold compile)"

  @doc """
  Compose the run image for `ctx` (`%{plan:, repo:, repo_path:}`) and push it to `cfg`:
  `{:ok, result}` in `Pipeline.result/0`'s shape (`ref` by digest, `layers` the release
  base and the CLI layer, `seed` skipped, `cli_set`, `providers`, `clis`) or
  `{:error, reason}`.
  """
  @spec publish_image(map(), Registry.t(), keyword()) ::
          {:ok, Pipeline.result()} | {:error, term()}
  def publish_image(%{plan: plan} = ctx, %Registry{} = cfg, opts) do
    with {:ok, base} <- PodImages.worker(opts),
         {:ok, set} <- Pipeline.cli_set(opts) do
      sweep(scratch(opts))

      with_authfile(cfg, opts, fn authfile ->
        workdir(opts, fn work ->
          compose(
            %{
              plan: plan,
              base: base,
              set: set,
              cfg: cfg,
              target: Registry.repository(cfg, Pipeline.worker_repository(ctx)),
              authfile: authfile,
              work: work
            },
            opts
          )
        end)
      end)
    end
  end

  defp compose(job, opts) do
    with {:ok, image} <- read_base(job, opts),
         {:ok, layer} <-
           Layer.write(Layer.cli_entries(job.set), Path.join(job.work, "cli-layer.tar.gz")),
         {:ok, composed} <- Oci.compose(image, layer, CliSet.labels(job.set)),
         {:ok, pushed} <- push(job, image, layer, composed, opts) do
      Logger.info(
        "Image.Composer: #{pushed.ref} composed on #{image.ref} with CLI set #{job.set.set8}"
      )

      {:ok, result(job, image, pushed)}
    end
  end

  # -- the release base ------------------------------------------------------------------

  # The base's manifest (an index resolved to the set's platform) and its config, both
  # checked against their digests, and the session they were read with.
  defp read_base(%{base: base, set: set} = job, opts) do
    {host, path, digest} = split_ref(base.ref)

    with {:ok, session} <- open(host, path, job, false, opts),
         {:ok, manifest, digest} <- base_manifest(session, digest, set.platform, 1),
         {:ok, config} <- base_config(session, manifest),
         :ok <- Oci.check_platform(config, set.platform) do
      {:ok,
       %{
         manifest: manifest,
         config: config,
         digest: digest,
         ref: "#{host}/#{path}@#{digest}",
         session: session
       }}
    else
      {:error, {kind, _, _} = reason} when kind in [:platform_mismatch, :platform_not_in_base] ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:base_unreadable, base.ref, reason}}
    end
  end

  defp base_manifest(session, digest, platform, hops) do
    with {:ok, %{body: body, content_type: type}} <- RegistryClient.manifest(session, digest),
         {:ok, parsed} <- Oci.parse_manifest(body, type) do
      case parsed do
        {:manifest, manifest} ->
          {:ok, manifest, digest}

        {:index, entries} when hops > 0 ->
          with {:ok, entry} <- Oci.select_platform(entries, platform),
               do: base_manifest(session, entry["digest"], platform, hops - 1)

        {:index, _entries} ->
          {:error, {:unsupported_manifest, :nested_index}}
      end
    end
  end

  defp base_config(_session, %{config: %{"size" => size, "digest" => digest}})
       when size > @config_limit,
       do: {:error, {:config_too_large, digest, size}}

  defp base_config(session, %{config: %{"digest" => digest, "size" => size}}) do
    with {:ok, bytes} <- RegistryClient.blob(session, digest, size) do
      case Jason.decode(bytes) do
        {:ok, %{} = config} ->
          case Oci.check_config(config) do
            :ok -> {:ok, config}
            {:error, {:bad_config, field}} -> {:error, {:bad_config, digest, field}}
          end

        _ ->
          {:error, {:bad_config, digest}}
      end
    end
  end

  # -- the push --------------------------------------------------------------------------

  defp push(%{cfg: cfg, target: target} = job, image, layer, composed, opts) do
    tag = String.slice(image.digest, 7, 12) <> "-cli" <> job.set.set8
    tag_ref = target <> ":" <> tag

    with {:ok, dst} <- open(cfg.host, repo_path(target, cfg), job, true, opts),
         :ok <- copy_base_layers(image.session, dst, image.manifest.layers, job.work),
         :ok <- ensure_blob(dst, layer.digest, {:file, layer.path, layer.size}),
         :ok <- ensure_blob(dst, composed.config_digest, {:binary, composed.config}),
         {:ok, digest} <-
           RegistryClient.put_manifest(dst, tag, composed.media_type, composed.manifest) do
      {:ok, %{tag: tag, tag_ref: tag_ref, digest: digest, ref: target <> "@" <> digest}}
    else
      {:error, reason} -> {:error, push_error(reason, job, image, tag_ref)}
    end
  end

  # Base layers the private repository lacks, one at a time: download (checked against
  # the digest and size the base manifest pins), upload, delete.
  defp copy_base_layers(src, dst, layers, work) do
    Enum.reduce_while(layers, :ok, fn %{"digest" => digest, "size" => size}, :ok ->
      case copy_missing(src, dst, digest, size, work) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp copy_missing(src, dst, digest, size, work) do
    case RegistryClient.blob_exists?(dst, digest) do
      {:ok, true} -> :ok
      {:ok, false} -> copy_blob(src, dst, digest, size, work)
      {:error, _} = error -> error
    end
  end

  defp copy_blob(src, dst, digest, size, work) do
    file = Path.join(work, "blob-" <> String.replace_prefix(digest, "sha256:", ""))

    try do
      case RegistryClient.download(src, digest, size, file) do
        :ok -> RegistryClient.upload(dst, digest, {:file, file, size})
        {:error, {:unwritable, reason}} -> {:error, {:scratch, reason}}
        {:error, reason} -> {:error, {:base, reason}}
      end
    after
      File.rm(file)
    end
  end

  defp ensure_blob(dst, digest, source) do
    case RegistryClient.blob_exists?(dst, digest) do
      {:ok, true} -> :ok
      {:ok, false} -> RegistryClient.upload(dst, digest, source)
      {:error, _} = error -> error
    end
  end

  defp push_error({:base, reason}, _job, image, _tag_ref),
    do: {:base_unreadable, image.ref, reason}

  defp push_error({:scratch, reason}, _job, _image, _tag_ref), do: {:scratch_unwritable, reason}

  defp push_error({:unreachable, reason}, job, _image, _tag_ref),
    do: {:registry_unreachable, job.cfg.host, reason}

  defp push_error({:denied, status}, job, _image, _tag_ref),
    do: {:registry_denied, job.target, status}

  defp push_error({:http_status, status, detail}, _job, _image, tag_ref),
    do: {:push_failed, tag_ref, status, detail}

  defp push_error(:not_found, _job, _image, tag_ref),
    do: {:push_failed, tag_ref, 404, "the registry has no such repository"}

  defp push_error(reason, _job, _image, tag_ref),
    do: {:push_failed, tag_ref, nil, inspect(reason)}

  # -- helpers ---------------------------------------------------------------------------

  defp open(host, path, job, push?, opts) do
    RegistryClient.open(host, path,
      push: push?,
      authfile: job.authfile,
      insecure?: insecure?(host, job.cfg, opts),
      redact: &Registry.redact(&1, job.cfg),
      req_options: Keyword.get(opts, :req_options, [])
    )
  end

  # nodes.registry's host (and the base, when it is mirrored there) is insecure by
  # nodes.registry's own setting alone. `:insecure?` is what `PodImages` was told about the
  # release registry (a plain-http mirror): it never makes the push session insecure, which
  # would send the login to a plain-http token realm.
  defp insecure?(host, %Registry{host: host} = cfg, _opts), do: cfg.insecure? == true
  defp insecure?(_host, _cfg, opts), do: Keyword.get(opts, :insecure?, false) == true

  defp result(job, image, pushed) do
    [base_layer | _] = job.base.layers

    %{
      ref: pushed.ref,
      tag_ref: pushed.tag_ref,
      tag: job.plan.tag,
      layers: [
        %{base_layer | digest: image.digest, ref: image.ref},
        %{
          layer: :cli,
          tag: pushed.tag,
          tag_ref: pushed.tag_ref,
          digest: pushed.digest,
          ref: pushed.ref
        }
      ],
      seed: %{status: :skipped, reason: @seed_reason, excluded: []},
      cli_set: job.set.set8,
      providers: CliSet.providers(job.set),
      clis: Enum.map(job.set.clis, &%{name: &1.name, version: &1.version})
    }
  end

  # `host/path@sha256:…` -> {host, path, digest}
  defp split_ref(ref) do
    [name, digest] = String.split(ref, "@", parts: 2)
    [host, path] = String.split(name, "/", parts: 2)
    {host, path, digest}
  end

  defp repo_path(target, %Registry{host: host}),
    do: String.replace_prefix(target, host <> "/", "")

  defp scratch(opts),
    do: Keyword.get_lazy(opts, :scratch, fn -> Path.join(Paths.scratch_root(), "images") end)

  # `Registry.with_authfile/3` raises when its directory or file cannot be written (a full
  # disk, a scratch path that is not a directory): typed here, like the work directory.
  defp with_authfile(cfg, opts, fun) do
    Registry.with_authfile(cfg, scratch(opts), fun)
  rescue
    error in File.Error -> {:error, {:scratch_unwritable, error.reason}}
  end

  # A flight the publisher stops at its timeout is killed, so its `after` blocks never run:
  # its auth file (`with_authfile/3`, base64 user:password) and its compose directory stay.
  # What of those is a day old is from such a flight (none lasts that long) and goes.
  @stale_after_s 86_400

  defp sweep(root) do
    cutoff = System.os_time(:second) - @stale_after_s

    for name <- ls(root),
        String.starts_with?(name, ["compose-", "registry-auth-"]),
        path = Path.join(root, name),
        stale?(path, cutoff),
        do: File.rm_rf(path)

    :ok
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp stale?(path, cutoff) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :directory, mtime: mtime}} -> mtime < cutoff
      _ -> false
    end
  end

  defp workdir(opts, fun) do
    root = scratch(opts)

    dir =
      Path.join(
        root,
        "compose-#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}"
      )

    case File.mkdir_p(dir) do
      :ok ->
        try do
          fun.(dir)
        after
          File.rm_rf(dir)
        end

      {:error, reason} ->
        {:error, {:scratch_unwritable, reason}}
    end
  end
end
