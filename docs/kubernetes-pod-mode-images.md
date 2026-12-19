# Pod mode: where a cluster node's images come from

A server running in a pod (`charts/archeto`, `ARCHETO_POD_MODE=1`, [server-image.md](server-image.md))
has **no image builder**: the `archeto-server` image carries no podman, skopeo or buildah, runs as
uid 10001 and adds no setuid binary. The classic primary builds and pushes its images with podman
(`Archeto.Worker.Image.Publisher`). In a pod that failed with `podman exited 127: podman: not found`
at the first step, the node's network canary then had no image
(`readiness: not proven: the canary could not complete ({:no_image, :not_published})`) and
dispatch was `held: no node has capacity` (bd-yprynn, found by the K8S-15 drill).

A pod-mode server therefore gets a node its images in two ways, neither of which runs a builder:

| Image | Where it comes from | Where the node pulls it |
| --- | --- | --- |
| controller (also the canary) | the release's own, named by digest | the release registry (GHCR) |
| worker base | the release's own, named by digest | the release registry (GHCR) |
| **run image** (the base plus the provider CLIs) | **composed by the server** over the registry API (bd-iy285l) | the private `nodes.registry` |

## The release images: named by digest, not built

A pod-mode server **is** a release, and release CI (`publish-oci`) already published that release's
images to GHCR. So in pod mode the server builds nothing. At boot (and on demand) it asks the
registry for the digest of

| Image | Repository (default) | Tag | Used for |
| --- | --- | --- | --- |
| controller | `ghcr.io/archeto/archeto-controller` | the server version, e.g. `0.6.72` | the node controller, upgrades, and the **canary** (it only needs `sh`) |
| worker base | `ghcr.io/archeto/archeto-worker-base` | the server version (release CI adds this tag next to the content-hash one) | the shared base every run image is built (on a primary) or composed (in a pod) on |

with a plain `HEAD /v2/<name>/manifests/<tag>` over HTTPS (`Registry.manifest_digest/4`: an anonymous
bearer token where the registry wants one, as GHCR does). The answer is a digest-pinned reference
(`ghcr.io/archeto/archeto-controller@sha256:...`) in the shape the publisher returns for a build, so
`GET /nodes/cluster` hands the controller its `canary_image` and the pod builder pins everything by
digest as before. No binary is involved: `Archeto.Worker.Image.PodImages`.

Why this one of the three options in bd-yprynn:

* **(a) skopeo in the server image** copies by digest, but then the pod would hold registry write
  credentials and copy the images into a second registry, for images that are already public and
  (optionally) signed at their source. It also adds a binary to a hardened image for a copy a
  node can do itself by pulling.
* **(c) rootless buildah in the pod** needs `newuidmap`/`newgidmap` (setuid) or user namespaces, which
  clashes with the restricted PodSecurity profile the chart ships under.
* **(b)** needs no new binary, no write credential and no storage, keeps the image non-root with no
  added setuid binary, and uses artifacts whose provenance (cosign, the release's own build) is
  already established.

Boundary mode rewrites both default repositories to the internal mirror
(`Archeto.BoundaryMode.resolve_managed_image/1`); to point elsewhere set
`config :archeto, Archeto.Worker.Image.PodImages, controller_repository: "...", worker_repository: "..."`
and mirror the same tags there.

## The run image: composed without a builder (bd-iy285l)

A run image is the worker base **plus the provider CLIs** (`claude`, `codex`, `agy` when cached) and
the archeto CLI `arb`. On a primary those are `COPY` layers of a `podman build`
(`Publisher.Pipeline`). They add files and labels and nothing else, so a pod-mode server writes the
same image itself, over the registry HTTP API alone (`Archeto.Worker.Image.Composer`, called by
`Publisher.ensure_ready/2` when a cluster run is placed):

1. **The base, by digest.** The release worker base the boot task resolved
   (`ghcr.io/archeto/archeto-worker-base@sha256:...`) is read anonymously: its manifest by that
   digest (a manifest list or OCI index is resolved to the entry for the CLI set's platform,
   `linux/amd64` for `linux-x64`, `linux/arm64` for `linux-arm64`; attestation entries never
   match), then its config, each checked against its digest. The config's `os/architecture` must
   be the CLI set's platform (`{:platform_mismatch, ...}` otherwise), since a binary built for
   another architecture would only fail at run time. A config the composer cannot carry through
   (an `Env` that is not a list of strings, `Labels` that are not an object, ...) is refused,
   typed (`{:base_unreadable, ref, {:bad_config, digest, field}}`), before anything is built.
2. **One CLI layer.** The files are the ones the primary's CLI layers `COPY`: the pinned set from
   the server's verified CLI cache (`Archeto.Worker.CliSet`, `CliFetcher`). `claude` and `codex`
   are pinned by version and checked against the npm registry's `sha512` integrity, `agy` against
   its pinned SHA-512, and `arb` is the release's own escript, checked against the release's
   `arb.sha256`. The set is re-verified against the cache when it is materialized, and every file
   is hashed again against its pin while it is written into the layer: a mismatch fails the compose
   with a typed error (`{:cli_unavailable, {:cli_cache_corrupt, cli, _}}`,
   `{:cli_integrity_mismatch, cli, file}`) **before anything is sent to the registry**. The layer
   is `Composer.Layer`'s reproducible tar.gz: the parent directories `opt/`, `opt/arbiter/` and
   `opt/arbiter/cli/` (0755) then the files in name order, owned by 0:0, mtime 0, the modes the pins
   record, plain ustar, gzip with no name and mtime 0. The same set gives the same `diff_id` and
   digest, wherever it was materialized.
3. **Config and manifest.** The config is the base's, field for field, with what the generated
   path adds: `Env` is the base's (`PATH` with `/opt/arbiter/cli` first, `ARB_CHROME`, ...) plus
   `MIX_HOME=/opt/toolchain/mix`, which the generated toolchain layer sets (and the pod spec sets
   for every worker anyway). The base sets no `User`, `WorkingDir` or `Entrypoint` (the pod spec
   runs a worker as uid 10001 under `tini`, in its checkout) and keeps Debian's `Cmd`; the composed
   config leaves them as they are, as the generated path does. A test (`Composer.OciTest`) applies
   the real generated Containerfiles (`Image.plan/3`'s toolchain layer, then the CLI layers) to the
   same base config and compares the two configs field by field. On top: the CLI set's labels (`arbiter.cli-set`,
   `arbiter.cli-providers`, `arbiter.cli.<name>.version|integrity|sha256|source`),
   `arbiter.base-image` (the base by digest), the layer's `diff_id`, one history entry, and
   `created` at the epoch. One base label is dropped: `org.opencontainers.image.source` (see "Why
   the run image is never public"). The manifest keeps the base's flavour (Docker schema 2 or OCI): the
   base's layer descriptors verbatim, then the CLI layer. Both are written with sorted keys and no
   whitespace, so the same base and CLI set always give the **same manifest digest**.
4. **The push.** To `<nodes.registry>/<repo-slug>/worker` (the repository a primary's run image
   goes to, KH11; a repo or workspace registry, KH12, takes the place of `nodes.registry` the same
   way), tag `<base12>-cli<set8>`. Each base layer the repository does not have yet is copied from
   the release registry, one at a time through the server's scratch directory, checked against its
   digest on the way down (the registry checks it again on the way up); then the CLI layer, the
   config and the manifest. A blob the repository already has is not sent again, so a CLI update
   uploads one layer, one config and one manifest. The run takes the image **by digest**
   (`<nodes.registry>/<repo-slug>/worker@sha256:...`).

The publisher caches the result under its usual key (the plan, which in pod mode is named by the
release version, and the CLI set's content hash), so the next run of that repo starts at once, and
a new release or a CLI update composes again. A failure is never sticky: the run is held and the
next placement tries again.

### Credentials

The `nodes.registry` login travels the way a podman push's does: `Registry.with_authfile/3` writes
it to a 0600 auth file in a 0700 directory under the scratch root, removed when the compose
returns. `Archeto.Worker.Image.RegistryClient` reads it from that file and sends it **only** to the
registry it belongs to: to that registry's token realm (over TLS, unless the registry is marked
`insecure`) or, for a registry with Basic auth, with its own API calls. Nothing is on argv (no
process is started at all) or in an environment variable, and it is never logged.

* Only the registry's own origin (scheme, host and port) gets an `Authorization` header. A redirect
  target never does, such as the blob CDN GHCR answers a blob read with.
* An upload URL the registry names on another origin (another host, or plain http behind a TLS
  proxy) is refused before a byte of the layer is sent there.
* A token realm that is not an http(s) URL is never requested.
* `nodes.registry` is plain http only by its own `insecure` setting. The release registry's never
  carries over to it.
* The release registry is read anonymously. If the base lives on the same host as
  `nodes.registry`, the auth file's login for that host is used, as docker's own auth file would;
  it is the same service.
* A registry error is reported with its codes and messages. The whole text is scrubbed of the
  bearer token and the login before it is cut short, in each form a body may carry them (as sent,
  JSON-escaped, form-encoded), and passed through `Registry.redact/2` before it is stored or
  shown. Error bodies are read far enough for the longest secret to be whole, and a token answer
  is read up to 64 KB, never whole.
* A compose the publisher stops at its timeout is killed before it can remove its auth file and
  work directory. The next compose removes the `registry-auth-*` and `compose-*` directories in
  its scratch that are a day old.

### Why the run image is never public

The run image carries the proprietary `claude` binary, so it may only live where a stranger cannot
read it back (`Archeto.Worker.Image.Registry`, design remote-workers.md §20.10). That is why release
CI does not publish it: its GHCR packages are public. The composed image goes only to
`nodes.registry`, never back to the release registry. Before composing, the publisher asks the
target repository whether an anonymous client can read it (`Registry.anonymous_read/3`: an
unauthenticated tag list, following a bearer challenge with an anonymous token as GHCR and GitLab
need). A repository that answers is refused with `{:public_registry, repository}` and nothing is
pushed, unless the registry sets `public_ok` (`nodes.registry_public_ok`, for a registry you know to
be private behind something the probe cannot see).

"Answers" includes **a 404**. A registry that tells an anonymous client the repository does not
exist yet would list it to anyone once it is pushed. Examples are an open `registry:2`, k3d's own
registry, and a public Harbor project. So such a registry is refused on the first push too, not
only after the image is already readable. GHCR answers an anonymous token request for a private or
missing package with 403, which stays private. A registry set to hide what a client may not read
behind a 404 looks public here; give it `public_ok` only if you know it is private.

The run image also leaves out the base's `org.opencontainers.image.source` label. The release
names its public repository there (`https://github.com/Archeto/archeto`). GHCR links a package with
that label to the repository it names and lets it take that repository's visibility, so a run
image pushed under the same owner could turn public on its first push. No probe made beforehand
can see that. A run image built by a primary (`FROM` the base) still inherits the label, so on a
primary keep `nodes.registry` out of that owner's GHCR namespace.

### What the composed image does not have

* **No per-repo toolchain.** On a primary a generated run image also gets a toolchain layer: the
  Erlang/Elixir (and Node) versions of the repo's `.tool-versions`, with Hex and rebar in
  `MIX_HOME`. The composed image is the release base plus the CLIs, so a run in it has the base's
  tools (git, build-essential, chromium, `arb` with its own Erlang off `PATH`), the agent CLIs and
  `arb`, but no `mix` and no `node` of the repo's pinned version. A repo whose work needs its
  language toolchain needs a server with a builder (a primary outside the cluster, which builds
  the toolchain layer with podman) until a toolchain layer can be composed too: a server in a pod
  composes its own run image and does not take one a primary pushed.
* **No warm deps seed.** `deps`/`_build` start cold (the seed layer is skipped, and says so).
* **No `agy --version` smoke run.** The primary runs the copied `agy` once at build time; a pod
  cannot run anything in the image, so the base's platform must match the CLI set's instead.

The design decision (bd-iy285l) chose this composer over (A) mounting the CLIs into each pod at
start, a network install per run that is slow and goes against the self-sufficient images ruling,
and (B) a separate podman-capable builder host, which defeats the point of moving the server into
the cluster.

## What a pod still cannot do

* **A repo's own image** (`image.source: containerfile`, a committed `.arbiter/Containerfile` that
  `auto` would take, or `prebuilt`, whose CLI overlay is a build) is refused with
  `{:pod_mode_no_builder, %{repo_custom?: true}}` **at planning** (`Image.plan/3`), before
  `skopeo inspect` or a base-pin lookup could run, so the error is never `podman exited 127`: the
  message says the repo's own image cannot be built or overlaid in a pod. Use
  `image.source: generated` (the composed image), a primary with a builder, or
  `worker.placement: local_only`.
* **Without `nodes.registry`** (and no repo or workspace registry) the composed image has nowhere to
  go: `Publisher.ensure_ready/2` answers `{:error, {:pod_mode_no_builder, %{needs: :registry}}}`
  and the card is **held** with the reason `nodes.registry is not set`. `worker.placement:
  remote_only` (the pod-mode default) keeps it off the pod.
* Resolving a base-image pin (`Pins.resolve_remote/2`) is refused (`needs: :base_pin`), and so is a
  local podman build such as `arb image build` (`needs: :local_build`, a 409 that says so).

## What the operator sets up

1. `nodes.registry` is set and **private**, with a login that can push
   (`arb settings set nodes.registry <host/path>` and its username and password). A node pulls under
   that prefix (the controller refuses to boot without it), and the server pushes the run images it
   composes there. k3d's registry (`k3d registry create`) has no auth, so the probe finds it public.
   Either put it behind htpasswd, or, since only the cluster can reach it, set
   `nodes.registry_public_ok`.
2. The node's `registries` (chart value `registries[]`, KH13) includes the release prefix, because the
   pod builder only admits digest-pinned images under a configured prefix, next to the
   `nodes.registry` prefix with its pull secret:

   ```yaml
   registries:
     - prefix: ghcr.io/archeto/   # public images: no pullSecret
   ```
3. The server pod can reach the release registry (egress on 443 to `ghcr.io`, and to the CDN host its
   blob reads redirect to, `pkg-containers.githubusercontent.com`, where egress is allow-listed by
   name; or to your mirror) and `nodes.registry`, **directly**: the server's HTTP client does not
   use an `HTTPS_PROXY`. The first compose for a release base copies every base layer into
   `nodes.registry` (about 560 MB for the current base) through the server's scratch directory.
   Later composes on the same base send one layer, one config and one manifest.
4. The server's CLI cache holds the pinned CLIs the layer is made of. The CLI fetcher
   (`Archeto.Worker.CliFetcher.Scheduler`) fills it shortly after boot and checks for new versions
   daily, so the pod needs egress to where the pins are fetched from (the npm registry for `claude`
   and `codex`, the release downloads for `agy` and `arb`). Where the scheduler is off,
   `mix archeto.fetch_clis` (a release: `Archeto.Release.fetch_clis/0`) fills it by hand. Until it
   is filled a compose fails with `{:cli_unavailable, {:cli_not_cached, "claude"}}`, and the run is
   held and tried again at its next placement.

`arb doctor` shows a `pod mode: node images` row: the controller (and canary) and the worker base by
digest when resolved, otherwise which one is missing and why (a development build has no release
images: `{:image_not_published, "ghcr.io/archeto/archeto-controller:<version>"}`; an unreachable
registry is `{:registry_unreachable, host, reason}`), and the **run image**: the last one composed,
the last compose error, or, with no `nodes.registry`, `not composed` with the
`{:pod_mode_no_builder, %{needs: :registry}}` hold (the row fails). Each image's error is shown
separately: a failure on the controller is not hidden when the worker base resolves later.
