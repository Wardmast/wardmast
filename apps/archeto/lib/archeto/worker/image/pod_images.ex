defmodule Archeto.Worker.Image.PodImages do
  @moduledoc """
  The images a **pod-mode** server hands a cluster node (bd-yprynn, K8S-15 drill; design
  option (b) of the ticket). `Archeto.Worker.Image.Publisher` builds and pushes with
  podman and resolves base images with skopeo or podman; the published
  `archeto-server` image has neither (it runs as uid 10001 with no setuid binary, and
  the chart's restricted PodSecurity profile rules out a rootless builder), so there a
  controller publish failed with `podman exited 127` and the node never passed its
  network check (its canary had no image).

  A server in a pod **is** a release, and release CI (`publish-oci`) already published
  that release's images to GHCR. So in pod mode nothing is built: this module asks the
  registry for the digest of

    * the **controller** image, `ghcr.io/<owner>/archeto-controller:<version>`, which is
      also the NetworkPolicy **canary**'s image (`Archeto.Nodes.ClusterInstall.controller_facts/1`
      falls back to it: it only needs `sh`), and
    * the **worker base** image, `ghcr.io/<owner>/archeto-worker-base:<version>` (the
      release job also tags the content-hash tag with the version): the shared
      toolchain base every run image is built on, with `tini`, `socat`, uid 10001 and
      the runtime contract label,

  and returns digest-pinned references in the shape `Publisher` returns for a build
  (`ref`, `tag_ref`, `tag`, `layers`, `seed`). The lookup is a `HEAD
  /v2/<name>/manifests/<tag>` (`Registry.manifest_digest/4`), plain HTTP through Req:
  no binary at all. A node pulls the image from where release CI put it, by that
  digest; the node needs the release namespace among its registry prefixes
  (`registries`, KH13), which `docs/kubernetes-pod-mode-images.md` shows.

  ## The run image, and what pod mode does not do

  On a primary a run image adds the CLI layers (`claude`, `arb`, …), and for a repo the
  toolchain and deps seed layers, to this base with `podman build`. In pod mode
  `Publisher.ensure_ready/2` instead **composes** it without a builder
  (`Archeto.Worker.Image.Composer`, bd-iy285l): this base by digest plus one layer with
  the pinned CLIs, pushed to the private `nodes.registry`. Without a registry to push
  it to, that is `{:error, {:pod_mode_no_builder, %{needs: :registry}}}` (see
  `no_builder/1`). A repo's own image (`image.source: containerfile`, a repo
  `.arbiter/Containerfile`, or `prebuilt`, whose CLI overlay is a build) is refused,
  with `detail.repo_custom?` set and the reason in `describe_error/1`.

  ## Options

  `:version` (default `Archeto.Version.app_version/0`), `:controller_repository` and
  `:worker_repository` (`config :archeto, #{inspect(__MODULE__)}` supplies defaults),
  `:auth` (`{user, password}` for a private mirror), `:insecure?` and `:req_options`
  (a `:plug` in tests). Under boundary mode the default repositories are rewritten to the
  internal mirror (`Archeto.BoundaryMode.resolve_managed_image/1`).
  """

  alias Archeto.BoundaryMode
  alias Archeto.Nodes.ClusterInstall
  alias Archeto.Worker.Image.Registry

  @default_worker_repository "ghcr.io/archeto/archeto-worker-base"
  @digest_ref ~r/@sha256:[0-9a-f]{64}\z/

  @type kind :: :controller | :worker
  @type image :: %{
          ref: String.t(),
          tag_ref: String.t(),
          tag: String.t(),
          layers: [map()],
          seed: map()
        }
  @type error ::
          :no_release_version
          | {:image_not_published, String.t()}
          | {:registry_unreachable, String.t(), term()}
          | {:registry_denied, String.t(), pos_integer()}
          | {:registry_status, String.t(), pos_integer()}
          | {:no_digest, String.t()}
          | {:public_registry_forbidden, String.t()}

  @doc "The release's controller image (and the canary's), by digest."
  @spec controller(keyword()) :: {:ok, image()} | {:error, error()}
  def controller(opts \\ []), do: resolve(:controller, opts)

  @doc "The release's worker base image, by digest."
  @spec worker(keyword()) :: {:ok, image()} | {:error, error()}
  def worker(opts \\ []), do: resolve(:worker, opts)

  @doc """
  Both images, each `{:ok, image}` or `{:error, reason}`: what the doctor shows (which
  exist, by digest, and which are missing).
  """
  @spec report(keyword()) :: %{controller: {:ok, image()} | {:error, error()}, worker: term()}
  def report(opts \\ []), do: %{controller: controller(opts), worker: worker(opts)}

  @doc "The repository (`host/path`) of a kind, without a tag or digest."
  @spec repository(kind(), keyword()) :: {:ok, String.t()} | {:error, error()}
  def repository(kind, opts \\ []) do
    {configured, default} =
      case kind do
        :controller ->
          {Keyword.get(opts, :controller_repository, setting(:controller_repository)),
           ClusterInstall.default_controller_image()}

        :worker ->
          {Keyword.get(opts, :worker_repository, setting(:worker_repository)),
           @default_worker_repository}
      end

    if is_binary(configured),
      do: {:ok, configured},
      else: BoundaryMode.resolve_managed_image(default)
  end

  @doc """
  Whether `ref` is a digest-pinned reference to one of the release repositories: what the
  canary check accepts besides refs under `nodes.registry`.
  """
  @spec release_ref?(term(), keyword()) :: boolean()
  def release_ref?(ref, opts \\ [])

  def release_ref?(ref, opts) when is_binary(ref) do
    Regex.match?(@digest_ref, ref) and
      Enum.any?([:controller, :worker], fn kind ->
        case repository(kind, opts) do
          {:ok, repo} -> String.starts_with?(ref, repo <> "@")
          {:error, _} -> false
        end
      end)
  end

  def release_ref?(_ref, _opts), do: false

  @doc """
  The answer for work that needs a builder, in pod mode: `{:error, {:pod_mode_no_builder,
  detail}}`. `detail` is `%{needs: :worker_image | :controller_image | :base_pin |
  :registry | :local_build, repo_custom?: boolean, worker_base: ref | nil}`: `:registry`
  when the composed run image has no `nodes.registry` to go to (bd-iy285l),
  `:local_build` for a podman build on the server itself (`arb image build`).
  """
  @spec no_builder(keyword()) :: {:error, {:pod_mode_no_builder, map()}}
  def no_builder(detail \\ []) do
    {:error,
     {:pod_mode_no_builder,
      %{
        needs: Keyword.get(detail, :needs, :worker_image),
        repo_custom?: Keyword.get(detail, :repo_custom?, false),
        worker_base: Keyword.get(detail, :worker_base)
      }}}
  end

  @doc "One sentence for an operator, for every error this module and `Publisher` return."
  @spec describe_error(term()) :: String.t()
  def describe_error(:no_release_version),
    do: "this server does not know its release version, so it cannot name the release images"

  def describe_error({:image_not_published, ref}),
    do:
      "#{ref} is not published (a development build has no release images; " <>
        "run a released server version, or mirror the images and set the repository)"

  def describe_error({:registry_unreachable, host, reason}),
    do: "the registry #{host} cannot be reached from this pod (#{inspect(reason)})"

  def describe_error({:registry_denied, ref, status}),
    do: "the registry refused #{ref} (HTTP #{status}); a private mirror needs a credential"

  def describe_error({:registry_status, ref, status}),
    do: "the registry answered HTTP #{status} for #{ref}"

  def describe_error({:no_digest, ref}),
    do: "the registry answered for #{ref} without a content digest"

  def describe_error({:public_registry_forbidden, ref}),
    do: "boundary mode refuses the public registry image #{ref}"

  def describe_error({:pod_mode_no_builder, %{repo_custom?: true}}),
    do:
      "this server runs in a pod and has no image builder (no podman, skopeo or buildah in " <>
        "the server image), so a repo's own image (Containerfile or prebuilt) cannot be " <>
        "built or overlaid with the provider CLIs here: use worker.repos.<repo>.image.source " <>
        "generated on a primary with a builder, or set `worker.placement: local_only`"

  def describe_error({:pod_mode_no_builder, %{needs: :registry}}),
    do:
      "nodes.registry is not set: a server in a pod has no image builder, so it composes " <>
        "each run image from the release worker base plus the provider CLIs and pushes it " <>
        "to nodes.registry (a private registry the cluster can pull from), and there is " <>
        "none to push to (`arb settings set nodes.registry <host/path>`)"

  def describe_error({:pod_mode_no_builder, %{needs: :local_build}}),
    do:
      "this server runs in a pod and has no podman, so it builds no image locally; a " <>
        "cluster run's image is composed from the release worker base and pushed to " <>
        "nodes.registry when the run is placed"

  def describe_error({:pod_mode_no_builder, %{needs: needs}}),
    do:
      "this server runs in a pod and has no image builder (no podman, skopeo or buildah in " <>
        "the server image): the #{needs} cannot be built here, only the release's " <>
        "controller and worker base images are available"

  def describe_error(other), do: inspect(other)

  # ---------------------------------------------------------------------------------------

  defp resolve(kind, opts) do
    with {:ok, version} <- version(opts),
         {:ok, repository} <- repository(kind, opts) do
      tag = Regex.replace(~r/[^A-Za-z0-9_.-]/, version, "_")
      tag_ref = repository <> ":" <> tag
      [host | rest] = String.split(repository, "/", parts: 2)

      case Registry.manifest_digest(host, Enum.join(rest, "/"), tag, registry_opts(opts)) do
        {:ok, digest} ->
          ref = repository <> "@" <> digest

          {:ok,
           %{
             ref: ref,
             tag_ref: tag_ref,
             tag: tag,
             layers: [
               %{layer: kind_layer(kind), tag: tag, tag_ref: tag_ref, digest: digest, ref: ref}
             ],
             seed: %{status: :skipped, reason: nil, excluded: []}
           }}

        {:error, :not_found} ->
          {:error, {:image_not_published, tag_ref}}

        {:error, {:unreachable, reason}} ->
          {:error, {:registry_unreachable, host, reason}}

        {:error, {:denied, status}} ->
          {:error, {:registry_denied, tag_ref, status}}

        {:error, {:http_status, status}} ->
          {:error, {:registry_status, tag_ref, status}}

        {:error, :no_digest} ->
          {:error, {:no_digest, tag_ref}}
      end
    end
  end

  defp kind_layer(:controller), do: :controller
  defp kind_layer(:worker), do: :toolchain

  defp version(opts) do
    case Keyword.get_lazy(opts, :version, &Archeto.Version.app_version/0) do
      version when is_binary(version) and version != "" -> {:ok, version}
      _ -> {:error, :no_release_version}
    end
  end

  defp registry_opts(opts), do: Keyword.take(opts, [:auth, :insecure?, :req_options])

  defp setting(key), do: :archeto |> Application.get_env(__MODULE__, []) |> Keyword.get(key)
end
