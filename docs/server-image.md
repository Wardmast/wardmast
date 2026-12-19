# The Archeto server image

`ghcr.io/<owner>/archeto-server:<version>` (also `:<tag>`, e.g. `v1.2.3`) is the
Archeto server (the primary, `ARCHETO_ROLE=primary`) as a container image, built
by the `publish-server-image` job in `.github/workflows/release.yml` from the
release tarball (the POSTGRES-flavour `linux-postgres` release, PG-9: k8s is Postgres
only, and the SQLite tarball stays the host, desktop and systemd build) and
`rel/container/Containerfile.server`. It is the image the server Helm chart (`charts/archeto`, K8S-6) runs; see its README
for the values, Secrets and pod mode it sets. The existing `wardmast-controller` and
`wardmast-worker-base` images and the release tarball are not touched by it.
Design inputs: provider CLIs in a pod (K8S-4, bd-cyigc4 §3) and the storage layout
(K8S-1, bd-1ox9yn).

## Contents

| In the image | Why |
| --- | --- |
| the release at `/opt/archeto` | `bin/archeto start` is the command |
| non-root user `archeto`, uid/gid `10001` | no root at run time |
| `tini` as the entrypoint (PID 1) | reaps children, forwards SIGTERM to the BEAM so the drain in `docs/kubernetes-probes-and-drain.md` runs |
| `git`, `openssh-client` | repo provisioning, fetches, pushes over ssh |
| `tmux` | `Archeto.Accounts.LoginRunner` runs a provider login in a hidden tmux session |
| `claude`, pinned (`CLAUDE_VERSION` build arg) | server-side claude calls and logins; fetched from the npm registry and checked against its `dist.integrity` (`rel/container/fetch-claude.sh`, the `CliFetcher` recipe) |

**Not** in the image: `codex` (its quota poll is plain HTTP) and `agy` (about
200 MB, useless without a keyring). The build fails if either is on `PATH`, and
it fails unless `claude --version` runs. `scripts/server-image-smoke.sh` asserts
the same on the built image.

Platform: `linux/amd64`. An arm64 image would be a second build path (the
release tarball is x86_64 only), so it is not published.

## Runtime configuration

Everything the process writes goes under the data home; mount the volume at
`/data` (declared as a `VOLUME`). Every default below is an environment variable
you can override; none is pinned by anything else.

| Variable | Image default | Meaning |
| --- | --- | --- |
| `ARCHETO_ROLE` | `primary` | `primary` runs the server; `agent` makes this a node agent |
| `ARCHETO_DATA_HOME` | `/data` | the data home: accounts, images, previews, crash reports |
| `HOME` | `/data/home` | `$HOME` of the process: provider CLI state (`~/.claude`), git/ssh config |
| `ARCHETO_CACHE_ROOT` | `/data/cache` | one root for the cloned repos (`<root>/repos`) and the worktrees (`<root>/worktrees`), which must share a filesystem |
| `ARCHETO_WORKTREE_ROOT` | unset | explicit worktree root; if set it wins over `ARCHETO_CACHE_ROOT` for worktrees |
| `ARCHETO_OUTPUT_LOG_ROOT` | `/data/output-logs` | worker output logs |
| `ARCHETO_PRIMARY_CHECKOUT` | `/opt/archeto` | the live code tree worker writes are refused in (the release, here) |
| `ARCHETO_SESSIONS_ROOT`, `ARCHETO_SOCKET_ROOT`, `ARCHETO_SERVER_LOG` | unset | other roots, defaulting under the data home; see `Archeto.Config.Paths` |
| `ARCHETO_BIND_ADDRESS` | `0.0.0.0` | listen address (the server's own default is loopback; probes and a Service need the pod IP) |
| `ARCHETO_PORT` | `4848` | listen port |
| `RELEASE_DISTRIBUTION` / `RELEASE_NODE` / `RELEASE_TMP` | `none` / `archeto` / `/tmp` | no Erlang distribution; `/tmp` for a read-only root filesystem (mount an `emptyDir`) |

Required at run time (no default, the node refuses to boot without them):

* `SECRET_KEY_BASE` (or `SECRET_KEY_BASE_REF`)
* `ARCHETO_CLOAK_KEY` (the 32-byte base64 key that encrypts stored secrets)

Database: Postgres, from `DATABASE_URL` (or `DATABASE_URL_REF`, or the `WARDMAST_DB_*`
parts). It is required: the release is the Postgres flavour and
refuses a mismatched source (`Archeto.DbConfig`). Run `Archeto.Release.migrate()` (an init
container or Job: `/opt/archeto/bin/archeto eval 'Archeto.Release.migrate()'`) before
the first start, as the CI smoke does.

The dashboard trusts loopback peers and has no login of its own, so binding
`0.0.0.0` means the pod network can reach it: put it behind the chart's ingress or
tailnet sidecar, and do not expose the Service publicly.

Probes: `GET /healthz` (liveness) and `GET /readyz` (readiness); see
`docs/kubernetes-probes-and-drain.md`.

```sh
# Postgres reachable from the container (here a `postgres` host on the same network).
export DATABASE_URL="postgres://user:pass@postgres:5432/archeto"
SECRET_KEY_BASE="$(openssl rand -hex 32)"
ARCHETO_CLOAK_KEY="$(openssl rand -base64 32)"
IMAGE=ghcr.io/<owner>/archeto-server:<version>

# 1. Apply the schema once (an init container or Job on Kubernetes).
docker run --rm -e DATABASE_URL -e SECRET_KEY_BASE -e ARCHETO_CLOAK_KEY \
  "$IMAGE" /opt/archeto/bin/archeto eval 'Archeto.Release.migrate()'

# 2. Start the server.
docker run -d --name archeto -p 4848:4848 -v archeto-data:/data \
  -e DATABASE_URL -e SECRET_KEY_BASE -e ARCHETO_CLOAK_KEY \
  "$IMAGE"
curl -fsS localhost:4848/readyz
```

## CI

`publish-server-image` (needs `build` and `build-postgres`; nothing needs it): assembles a context from the Postgres-flavour
`server-image-inputs` artifact and `rel/container/`, pins the Debian base by digest,
builds the image (the `RUN` check above), runs `scripts/server-image-smoke.sh`
(contents check, then a boot against a throwaway `postgres:17` container and `GET /readyz` must
return 200 within 120 s, else the job fails and nothing is pushed), then pushes
with a registry SBOM and, when signing is on (`sign` dispatch input or
`RELEASE_COSIGN=true`), signs the digest with keyless cosign like the other images.
`apps/archeto/test/archeto/server_image_test.exs` pins the Containerfile, the
script and the job's shape on every PR, and `.github/workflows/postgres-release.yml` (path-filtered to `rel/**`, the smoke script and this doc) builds and smokes the same image in a non-publishing `server-image` job, so a broken image fails the PR, not the tag.

Build locally:

```sh
mkdir ctx && cp rel/container/* ctx/ && tar -czf ctx/release.tar.gz -C _build_postgres/prod/rel archeto
docker build -f ctx/Containerfile.server -t archeto-server:dev ctx
scripts/server-image-smoke.sh archeto-server:dev docker
```

## Pod mode (`ARCHETO_POD_MODE=1`)

The chart sets one switch that makes the server a pod's process (K8S-14, bd-7n30mb;
`Archeto.PodMode` documents each row). Without it nothing below applies.

| Variable | Meaning |
| --- | --- |
| `ARCHETO_POD_MODE` | `1`/`true`/`yes`/`on` turns pod mode on |
| `ARCHETO_INSTALL_ID` / `ARCHETO_INSTALL_ID_FILE` | the install id (`[a-z0-9]{16,64}`), or a mounted Secret file holding it, so a replacement pod keeps the id its node containers are labelled with. A malformed one stops the boot |

In pod mode: `arb server deploy`, `arb self-update`, the dashboard's Update button and
`POST /api/release/deploy` refuse (the image is the release); an unset `worker.placement`
is `remote_only`; the pod's own worker cap defaults to `0` (`--over-cap` does not go over
it), so every run that is not placement-eligible is **held**, not run on the pod; the
memory root is restored from the object store (`memory/`) at boot and written through;
the server logs to stdout only (no log rotation); `<data home>/node-checkout` is swept at
boot. `arb doctor` adds `pod mode: screenshots` (does bubblewrap work in a user namespace
here; capture is refused, never run unsandboxed, if not), `pod mode: PTY sessions`
(coordinator PTY sessions are unsupported) and `pod mode: install id`.

The image has **no podman, skopeo or buildah** (the build and `scripts/server-image-smoke.sh`
assert it), so a pod-mode server builds no images: it names its release's controller, canary and
worker base images by digest, composes each run image from that worker base plus one layer of
pinned provider CLIs over the registry API and pushes it to the private `nodes.registry`, and holds
runs that would need a build (a repo's own image) or that have no `nodes.registry` to go to. How,
and what the operator sets up: [kubernetes-pod-mode-images.md](kubernetes-pod-mode-images.md)
(`pod mode: node images` in `arb doctor`).
