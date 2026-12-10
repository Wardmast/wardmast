# Before/after UI screenshots: operator guide

Arbiter captures before/after screenshots of a UI change, shows them to the reviewer, and
posts them inline in the PR/MR description. The design and the rejected alternatives are in
[design/ui-screenshot-capture.md](design/ui-screenshot-capture.md); this page is what an
operator needs to turn it on and what it does and does not protect.

## How it works (as shipped)

1. A repo with a `worker.repos.<repo>.screenshots` block is "screenshot-enabled". A repo
   without one is untouched.
2. The worker declares routes in `.arbiter/screenshots.json` (gitignored, worker-local), or
   declares a `skip` with a reason.
3. **Before a reviewer is dispatched** (after the CI wait) the ReviewGate runs the capture on
   the **Arbiter host**: it `git archive`s the merge-base and the head and boots the app once
   from each (one after the other), every command inside the **capture sandbox** (below: no
   network, an allowlisted filesystem). Each boot first gets its own fresh **services**
   (a database, an object store: podman containers with no network, `screenshots.services`)
   and, with `deps.mix` / `deps.npm`, its Mix dependencies and npm `node_modules` from **offline
   caches** built from the default branch's lockfiles. It shoots every declared route with headless Chromium (sandboxed too) and
   pairs the images. A diff that does not touch `ui_paths` skips the capture.
4. Outcome routing: pairs (or a declared skip) go into the reviewer's brief; a *worker
   fault* (`manifest_missing`, `manifest_invalid`, `route_error`) is sent back to the worker
   to fix the plan; a failure the *change itself caused* parks `screenshot_capture_failed` for
   the coordinator (neither loops the worker nor dispatches a reviewer); an *infrastructure
   fault* does not park anything (see "Which failures park, which proceed" below). A host that
   cannot sandbox the capture, and a change that edits `mix.lock` while `deps.mix` is on, are
   *skips*: the reviewer is told why there are no screenshots.
5. After a successful capture (`Screenshots.Delivery`, run by the ReviewGate's screenshot step), images are hosted per forge (below) and rendered in a `## Screenshots` section of the
   PR/MR description, kept between marker comments so a worker's later `pr_body` edit does
   not drop it. Images are also stored as ticket attachments (shown on the dashboard).

What `Screenshots.Delivery` does, in order, for a capture that produced pairs:

* **Scan gate (fails closed).** Every image must carry `scan: clean` (recorded in `capture.json`
  as `"scan": "clean"`) and still hash to the `sha256` recorded then. A missing, unknown or failed
  scan result, or a file that changed afterwards, uploads and attaches **nothing** for the whole
  capture. (The DOM text scan itself is "Data safety" below.)
* **Image checks.** Magic number (`png`, `webp`, `jpg` only: no SVG, HTML or GIF), at most
  3840 x 8000 px, at most `limits.max_image_bytes` after the **metadata-dropping re-encode**: the
  container is rewritten without EXIF/XMP/IPTC/ICC/text chunks and without trailing bytes (the
  compressed pixels are carried over untouched; there is no lossy shrink ladder, so an over-limit
  image is refused, not resized). An image that fails shows `image rejected: <why>` in its cell.
* **Caps.** More than `limits.max_images` (40) images or `limits.max_capture_bytes` (24 MiB) of
  re-encoded images rejects the capture whole (never truncated): the PR gets a text-only table
  saying so, the ticket gets nothing.
* **PR/MR table**, through the forge adapter (public repos: see below), then **ticket
  attachments** (`arbiter-capture` source, one per image, once per head) with retention keeping the
  **latest 2 head sets** per ticket (older blobs are deleted, rows stay marked pruned).
* Two attention causes tell the coordinator when the PR could not get its images:
  `screenshot_public_repo_blocked` (public or unreadable repo without `hosting.public_repo_ok`) and
  `screenshot_hosting_blocked` (any other hosting failure). The ticket's attachments are still
  written. A delivery failure never fails a capture or a merge.

Every outcome is written to `capture.json` in the capture's output directory
(`$TMPDIR/arbiter-review-screenshots/<task>/<head>/`): `state` (`ok`, `skipped`, `failed`),
`skip_kind` (`no_sandbox`, `plan_skip`, `deps_changed`) with `skip`, or `failure` (`code`,
`message`, `role`, `detail`).

### How the plan reaches the host (remote and cluster workers)

The plan is gitignored and worker-local, so only a worker whose worktree *is* the host's
(local placement) writes it where the commit gate reads it. A worker placed on a cluster node
or in a pod writes it into the pod's own checkout, which the host cannot read: no checkpoint
carries an ignored file back, and the pod has no `ward` binary. The plan therefore travels as
text, through the same early check a local worker runs:

- The worker calls the `screenshots_plan_check` MCP tool with the file's contents as `plan`
  (`ward screenshots check` sends the file by itself when it can run). The tool validates the
  text against the repo's config, answers exactly as the commit gate would, and, when the plan
  is valid, **records it on the host** (`PlanCheck.submit/3`, under
  `$TMPDIR/arbiter-screenshot-plans/<task>/submitted.json`, outside every worktree). A plan
  is recorded as soon as it is valid, even if the host copy of the branch does not show the UI
  change yet (checkpoints lag a fresh commit); the gate re-checks it against the real diff. An
  invalid plan is reported, not recorded, and clears any earlier recorded plan, so the gate
  never passes on a plan you have replaced.
- At `arb done` the `screenshots plan` step reads the host worktree's
  `.arbiter/screenshots.json` first; if there is none it reads the recorded copy. The step
  runs on the host in-process (it is not a recipe command), so it needs no `ward` in the pod
  image. The gate stores the checked copy exactly as before, so the capture shoots what was
  checked.
- Later calls without `plan` check the recorded copy, so the plan written in one turn is still
  there at the next turn and at completion. After editing the plan, send it again; the newest
  valid submission wins.
- If the pod's worktree is rebuilt (a run re-placed after a pre-push nudge), the node agent
  keeps `.arbiter/screenshots.json` across the rebuild (`NodeAgent.Checkout`), like the
  git-ignored `deps/` and `_build/`.
- A UI diff with no plan on the host and none recorded is still red; the message tells the
  worker to pass `plan`. `plan_required: false` still lets a missing plan pass.

### Which failures park, which proceed

A failed capture never fails a merge. What a failure does to the review depends on whose it is
(`ScreenshotGate.classify/1`):

| failure | whose | the ReviewGate |
|---|---|---|
| `manifest_missing`, `manifest_invalid`, `route_error` | the worker's plan | sends the change back to the worker with the instruction to fix `.arbiter/screenshots.json` |
| `boot_failed` at the **head** (`role: after`) in the `setup`, `start` or `ready` phase | the change: the base booted (the pass boots it first and stops at the first failure) and the head's app did not | **parks** `screenshot_capture_failed` on the ticket (`waiting_on_you`): no reviewer is dispatched and the worker is not looped, so the coordinator can decide whether the head really is broken |
| `deps_failed`, `boot_failed` at the base (`role: before`), `boot_failed` in the `services` phase (a service that did not come up: podman, the image), `checkout_failed`, `diff_failed`, `shot_failed`, `budget_exceeded`, a crashed capture | the capture environment | **proceeds**: the failure is recorded in `capture.json` and the ticket's capture record (`state: failed`), the reviewer's brief opens with `No screenshots: capture failed: <reason>`, and one coordinator-owned soft **alert** is raised (below). Nothing is parked |
| `config_invalid` (the repo's block does not validate once merged and inherited from `preview`), `no_checkout` (the gate has no worktree, head or merge-base to read) | the capture was never attempted | **proceeds**, exactly like the row above: logged, recorded, alerted and in the reviewer's brief. Neither counts against `max_captures_per_ticket` or the capture health. Before bd-bimkot both were a silent skip |
| `no_sandbox`, `deps_changed`, a worker's declared `skip`, `max_captures_per_ticket` reached | not a fault | proceeds, with the reviewer told why there are no screenshots |

The soft attention is the system alert `screenshot_capture_failed` (`arb alert list`), one per
workspace, repo and cause (`deps_failed`, `services_failed`, `boot_failed`, ...), **not per
ticket**: the next ticket in the repo that fails the same way refreshes it (`raise_count`, the
latest ticket and message) instead of paging again. It clears itself when a capture for that repo
produces its screenshots. Before this split (bd-ur1zty) every infrastructure fault parked the
ticket, so with screenshots on, every UI ticket in a repo whose capture could not boot parked
until the coordinator intervened. The ticket itself carries the reason too: a `:system` entry
on its thread, `Round N: no UI screenshots (<code>)` (bd-bimkot).

### Finding out why a UI ticket has no screenshots

Every screenshot decision the ReviewGate makes leaves one line in the server log (bd-bimkot):

| log line (`ReviewGate: ...` unless noted) | meaning |
|---|---|
| `no UI screenshots for task=<id> repo=<repo>: no screenshots config resolves for this repo` | no `screenshots` block for the repo (or `enabled: false`): nothing to do |
| `no screenshot capture for task=<id> repo=<repo> (config_invalid \| no_checkout): <why>` | configured, but no capture could be attempted (warning) |
| `capturing UI screenshots for task=<id> repo=<repo> at <head> (base <base>, plan <path>)` | a capture started |
| `Screenshots.Capture <id>: no capture: the diff <base>..<head> touches none of ui_paths [...]` | the change missed `ui_paths`: widen the globs if it did change the UI |
| `screenshot capture for task=<id> at <head>: <outcome>` | how it ended: `captured N pair(s)`, `skipped ...`, or (warning) `failed (<code>, <side>): <message>`, including a capture task that died |
| `screenshot capture for task=<id> at <head>: already settled for this head: ...` / `reusing the set taken at ...` | no new capture: this head's outcome, or an earlier head's set, is reused |
| `ScreenshotGate <id>: the capture crashed: ...` | a crash, with its stacktrace (warning) |

A repo that has screenshots configured but shows none of these lines for a UI ticket never
reached the screenshot step (it runs just before every reviewer the ReviewGate dispatches).

## Enabling it for a repo

Set `worker.repos.<repo>.screenshots` (workspace default: `worker.screenshots`). Every key is
documented in `Wardmast.Tasks.Workspace.ConfigSchema` (`workspace_config_schema`). Minimum, for
an app that needs nothing but its own checkout:

```json
{
  "ui_paths": ["lib/my_app_web/**", "assets/**"],
  "start_cmd": "mix phx.server",
  "setup_cmd": "mix ecto.setup"
}
```

`start_cmd`, `setup_cmd` and the ready check fall back to the `preview` settings when unset:
the repo's own `worker.repos.<repo>.preview` first, then the workspace's `worker.preview`
(before bd-bimkot only the workspace's was read, so a block relying on a per-repo `preview`
did not validate and the repo was silently skipped). `base_url` must be loopback and `env` may
not carry a proxy variable or a non-loopback URL; the config is rejected otherwise.
`enabled: false` turns the feature off.

`setup_cmd` runs with **no network**, so it cannot `mix deps.get` or download asset tools on its
own: turn on the offline deps caches (`"deps": {"mix": true, "npm": true}`, below) or list a dependency
cache under `sandbox.readonly_paths`. A database or object store comes from `services`. A full
DB-backed example is at the end of this page.

**Chromium.** The shooter uses `$ARB_CHROME`, else `chromium` on `PATH`, on the host that
runs the gate. Install it there; capture fails with a browser fault otherwise.

## Per-forge setup

### GitHub

GitHub has no PR image-upload API, so images are committed to an orphan branch
(`arbiter-assets` by default, `hosting.github.branch`) through the Git Data API: one commit
per capture set, no clone, `[skip ci]` in the message. The description references them by
commit-pinned `https://<host>/<owner>/<repo>/blob/<sha>/…?raw=true` URLs (GitHub Enterprise
Server works: the host comes from the merger's base URL).

* The token Arbiter uses needs **contents: write** on the repo.
* **Branch protection.** `arbiter-assets` is machine-written and never merged. Exempt it from
  rulesets or protection that require PRs, reviews or status checks on every branch, and do
  not require signed commits there. The ref update is a plain non-forced move; if it is
  refused, hosting fails and the failure is recorded rather than posting broken images.
* Readers see the images only if they can read the repo (the URL is served with their
  session). They do not render in notification emails or link unfurls.
* That a pinned `?raw=true` URL renders in a **private** repo's PR description is the widely
  used pattern but has **not been verified** by Arbiter (design §12 R1). Check it once on a
  real private repo before relying on it.

### GitLab

Images go through the project uploads API (`POST /projects/:id/uploads`); the returned
project-relative markdown renders inline in the MR description. No branch is created and the
branch-protection note does not apply. The token needs permission to upload (Developer or
higher on the project). Arbiter does not delete GitLab uploads.

## Public repos: opt-in

Images in a public repo are world-readable and effectively permanent. Hosting **fails closed**:
if the repo is `public`, or its visibility cannot be read, nothing is posted unless
`hosting.public_repo_ok: true` is set for that repo. `private` and `internal` repos post.
Set it once, deliberately, only when your seeds are fixture data.

## The capture sandbox

The capture runs **on the Arbiter host** (not in a podman pod, not on remote nodes), with the
host's toolchain, but nothing it boots runs as the host: every setup, seed and start command,
and the browser, runs in a **bubblewrap sandbox** (bd-bhrsdv):

* **No network.** Its own network namespace, with only its own `lo`: the host's loopback (the
  coordinator on `:4848`, a database, other workers' servers) is an empty port and every other
  address has no route. A `.env` that points at a real database reaches nothing.
* **An allowlisted filesystem.** `/usr`, `/bin`, `/sbin`, `/lib*` and `/etc` read-only, a
  private `/tmp`, `/run` and `/var/tmp`, the boot's checkout and scratch writable, and nothing
  else: no home directory, no host `/tmp`, no runtime sockets. The server's own secrets and
  trees are masked even inside a listed path.
* **`sandbox.readonly_paths`** shows more of the host, read-only: a toolchain outside the
  system dirs (`~/.local/share/mise`, `~/.asdf`) or a dependency cache. Absolute or `~/` paths,
  never the home directory itself or above.
* **An environment built from nothing**: `PATH`, `HOME` (in the boot's scratch), `LANG`,
  `TMPDIR` (the scratch), `TZ`, the config's `env`, the port variable, and the deps cache's
  variables when it is on. The operator's `DATABASE_URL`, credentials and proxies are never
  inherited.
* **The browser** runs in a sandbox of its own that can reach only the app.

It needs `bwrap`, `perl` and `socat` (`perl`, `socat` and `sh` inside the system dirs). A host
without a working sandbox **skips** the capture (`skip_kind: no_sandbox`, "capture needs a
sandbox: …"); it never runs it unsandboxed.

## Services (`screenshots.services`)

A map of name -> service. For **every boot** (the merge-base boot, the head boot, and a boot
for a named seed) Wardmast starts each service as a fresh, uniquely named podman container
(`arb-cap-<role>-<token>-<name>`), waits until it is ready, runs the app's commands, and
removes the containers again. The before and after boots never share one, so each starts from
an empty database.

| key | |
|---|---|
| `image` | required. Pin a digest (`…@sha256:…`) or a tag you chose. Pulled if missing (`--pull=missing`); pre-pull it (`podman pull`) to keep the first capture fast |
| `port` | required, 1024-65535, outside `port_range`: where the service listens **inside its container**, and where the app reaches it: **`127.0.0.1:<port>` inside the sandbox** |
| `env` | literal strings for the container (no `{{placeholders}}`; fixture credentials only) |
| `command` | argv after the image (replaces its `CMD`) |
| `ready` | `{"cmd": [argv]}` (run in the container with `podman exec` until it exits 0) or `{"tcp": true}` (the port accepts a connection; the default), plus `timeout_seconds` (default 60, max 600) |
| `socket` | optional: a path under `/run/` or `/tmp/` of the sandbox where the service **also** shows as a Unix socket (e.g. `/run/postgresql/.s.PGSQL.5432`, so `PGHOST=/run/postgresql` works) |

**How the app reaches it, and nothing else.** Each container runs with `--network none` (only
its own `lo`), no published port, nothing of the host mounted, `no-new-privileges` and a short
capability list; an image's `VOLUME` is a tmpfs, so a database's data lives in RAM and goes with
the container. Wardmast reaches it through its own namespace: a `socat` that `nsenter` puts in
the container's network namespace listens on a Unix socket on the host (a fresh `0700` directory
under the socket root) and connects to `127.0.0.1:<port>` inside the container. That socket is
shown read-only inside the app's sandbox, where a relay listens on `127.0.0.1:<port>`. The app
cannot reach podman, the host's loopback, another container or the service by any other route,
and the service itself has no way out either (which matters: a Postgres superuser can run
programs in its container). The browser never sees a service.

**Failure is visible.** A service that cannot start, exits, or is not ready in time fails the
boot: `boot_failed` with the service, the reason and the tail of its `podman logs`, in
`capture.json` and in the coordinator's escalation. Nothing of the app runs then, and nothing
ever runs unsandboxed instead.

**Removal on every path.** The boot removes its containers on success, on a boot, shot or
budget failure and on a crash. If the capture task is killed, or the server shuts down,
`Wardmast.Screenshots.Capture.Services.Reaper` removes them; at boot it removes those of a server
that died hard (containers labelled `arbiter.capture-service=<server pid>` whose server is gone).

Requirements: rootless or rootful `podman`, `nsenter` (util-linux) and `socat`; `setpriv`
(util-linux, optional) makes each bridge die with the server. Each service lives in its own
network namespace, so two services cannot talk to each other.

## The offline deps cache (`screenshots.deps`)

`"deps": {"mix": true}` gives every boot its Mix dependencies with no network:

* **Trusted lockfile only.** The cache is built from a `mix.lock` the **default branch** has
  had (`merge.base` of the workspace, else `main`): the merge-base's own, when the merge-base is
  on the default branch, else the default branch tip's when it is the same file. A head that
  edits, adds or deletes `mix.lock` is **skipped** (`skip_kind: deps_changed`, with the reason):
  the head's own `mix.exs` and lockfile never run with a network. The reviewer is told why.
  The default branch's tip is read live from origin (`git ls-remote`) and fetched, with every
  object re-hashed, into a repository only the server writes (`<scratch_root>/capture-deps/repos/`):
  nothing the worker can write in its own checkout (a moved ref, a forged object) decides what
  runs. When origin cannot be read, the capture fails with `deps_failed`.
* **Built once per lockfile, toolchain and `MIX_ENV`**, under
  `<scratch_root>/capture-deps/<lock>-<toolchain>[-<mix_env>]` (the toolchain is what `elixir`
  reports inside the sandbox, so a new Elixir/OTP misses it; `-<mix_env>` is absent for `dev`).
  The seed runs in the default branch's `git archive`, in the same sandbox **with the network
  on** (trusted code only), with the server's proxy variables (never one that carries a
  credential) and the environment described under "The seed's environment" below: `mix local.hex`/`local.rebar`
  when the lock needs them, `mix deps.get`, `mix deps.compile` (which fetches precompiled NIFs,
  `elixir_make`/`rustler_precompiled`, into the cache), and `mix esbuild.install` /
  `tailwind.install` when those deps are present. It takes up to `limits.setup_seconds`, and a
  failure is `deps_failed` (an infrastructure fault) with the output. Caches unused for 14
  days are pruned. A capture cancelled mid-seed (a newer head, a restart) leaves a
  `seed-<lock>-<toolchain>-*` directory beside the cache; the next seed of that cache removes
  it.
* **Read-only in every boot**, wired through the environment (`env` may not set these while
  `deps.mix` is on):

  | variable | value |
  |---|---|
  | `MIX_DEPS_PATH` | a per-boot writable copy of the cached `deps/` |
  | `MIX_HOME`, `HEX_HOME` | the cache's Hex and rebar3 |
  | `HEX_OFFLINE` | `1` |
  | `ELIXIR_MAKE_CACHE_DIR`, `RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH` | the precompiled NIFs |
  | `MIX_ESBUILD_PATH`, `MIX_TAILWIND_PATH` | the installed binaries, when present |

  The binaries are also linked at `_build/esbuild-<target>` / `_build/tailwind-<target>` in the
  checkout, where a stock Phoenix config looks for them; a config that reads
  `MIX_ESBUILD_PATH` works too. `mix deps.get` in `setup_cmd` is harmless (it finds everything
  fetched).

  **Writable per boot, immutable cache.** The cache itself is never written by a boot, but a
  dependency may write into its own source directory while compiling (phoenix copies installer
  templates into `priv/`), which fails on a read-only mount. So each boot gets copies, made
  before its commands run (`cp -a --reflink=auto`, copy-on-write on filesystems that have it):
  the cached `deps/` is copied to `<scratch>/deps` (`MIX_DEPS_PATH` points there, not at the
  cache), and the seed's compiled `_build/<env>/` (kept in the cache as `build/`, keyed like the
  cache: lock, toolchain and `MIX_ENV`) into the checkout's `_build/<env>/`. Dependencies the
  seed compiled are therefore **not recompiled** by the boot (`mix compile` only builds the
  app); one that does compile writes into the copy. A cache made before the seed kept its build
  has no `build/`: its boots compile the deps (into the copy) until it is pruned and re-seeded.
  Mix links each compiled dep's `_build/<env>/lib/<dep>/priv` to its source `priv/` with a
  relative link that only resolves in the seed's layout, so the boot re-points those links at
  its own `<scratch>/deps/<dep>/priv`. Expect a real disk and time cost per boot (twice per
  capture): on filesystems without reflink (ext4) the copy is a full one of `deps/` and `build/`.

### The seed's environment (`deps.mix_env`, `deps.env`)

The seed compiles the project (`mix deps.compile` loads `config/config.exs` and
`config/runtime.exs`), so an app whose `runtime.exs` raises without its variables (a
`DATABASE_URL`, a `SECRET_KEY_BASE`, in every env) cannot seed from an empty environment. The
repo's screenshots config supplies them:

* `deps.mix_env` (a name like `test`; default: the `MIX_ENV` in the boot's `env`, else `dev`). The
  cache is compiled, and its precompiled NIFs fetched, under the env the boot uses, which is why
  it is part of the cache's name: a `dev` cache has no `only: :test` dependency a `MIX_ENV=test`
  boot needs. A boot that sets `MIX_ENV` only inside its `start_cmd`/`setup_cmd` must say so here;
  a `deps.mix_env` that differs from `env.MIX_ENV` is refused. The seed's compiled
  deps are kept and copied into each boot's `_build` (above).
* `deps.env` (a map of literal strings, merged over the boot's own `env` values, minus any that
  contain a `{{placeholder}}`, which only mean something in a boot). So an app whose boot `env`
  already sets `DATABASE_URL` and dummy keys needs nothing more; set `deps.env` for values only
  the seed wants.
* **No operator secrets.** The seed's environment is built from nothing: `PATH`, `HOME`, `LANG`,
  `TMPDIR`, `MIX_ENV`, the cache's own paths, the server's proxy variables (never one carrying a
  credential), and **only the values written in the screenshots config**, never the server's own
  environment. A `deps.env` key is refused, like `env`, when it is a credential Arbiter scrubs from
  worker environments, a proxy variable, a non-loopback host, or has a placeholder; and when it is
  one the seed or the cache sets itself (`PATH`, `HOME`, `LANG`, `TMPDIR`, `MIX_ENV` (use
  `deps.mix_env`), `MIX_DEPS_PATH`, `HEX_HOME`, ...). Unknown keys under `deps` are refused.

```json
"deps": {"mix": true, "mix_env": "test", "env": {"SECRET_KEY_BASE": "dummy-not-a-secret"}}
```

### Pinning the toolchain (mise / asdf projects)

The seed and the boot must run the **same Elixir and OTP**: Mix keeps rebar3 and the Hex archive
under `$MIX_HOME/elixir/<elixir>-otp-<otp>/`, so a boot on another toolchain than the seed finds
neither and tries to download rebar (which fails offline). When the boot's `env` sets `PATH`, the
seed, and the probe that keys the cache, run with that same `PATH`; the cache key then holds that
toolchain's Elixir/OTP/ERTS, so changing the pin builds a new cache. Only directories under a
system dir (`/usr`, `/bin`, `/sbin`, `/lib`, `/lib64`, `/opt`) or `sandbox.readonly_paths` are
kept (absolute, no `..`); the rest is dropped, and with nothing left the server's `PATH` is used.
`deps.env.PATH` stays refused: pin it once, in `env`.

```json
"env": {"PATH": "/home/ops/.local/share/mise/installs/elixir/1.20.4-otp-29/bin:/home/ops/.local/share/mise/installs/erlang/29.1.2/bin:/usr/local/bin:/usr/bin:/bin"},
"sandbox": {"readonly_paths": ["/home/ops/.local/share/mise/installs"]},
"deps": {"mix": true}
```

Not covered: dependencies fetched over SSH or from a private Hex organisation (the seed has no
credentials).

### npm packages (`deps.npm`)

Assets that import npm packages (daisyUI, a chart library, an editor) cannot build with no
network, so `"deps": {"npm": true}` seeds an offline `node_modules` the way the Mix cache is
seeded:

```json
"deps": {"mix": true, "npm": true, "npm_dir": "assets"}
```

* `npm_dir` (default `assets`) is the directory holding `package.json` and `package-lock.json`,
  relative to the repo root (`.` for the root). A repo with no `package-lock.json` there at
  either commit gets no cache.
* **Which lockfile.** Only one the default branch has had, exactly as for `mix.lock`: a change
  that edits, adds or deletes `<npm_dir>/package-lock.json` is **skipped** (`deps_changed`), so
  its `package.json` and lockfile never run with a network. The seed reads them from the
  default branch's commit.
* **The seed** runs outside the capture's network-less mode (network on, an environment built
  from nothing plus your `deps.env` and the server's credential-free proxy settings):
  `npm ci --ignore-scripts` from the lockfile. `npm` and `node` must be on the seed's `PATH` (pin
  it in `env.PATH` and list the install under `sandbox.readonly_paths`, as for Elixir). It takes
  up to `limits.setup_seconds`; a failure is `deps_failed` with npm's output.
* **Keyed by the lockfile.** `<scratch_root>/capture-npm/<lock>-<node>[-scripts]`: a changed
  lockfile (or another Node version/arch) gets a new cache, the same one is reused by every
  capture. When the head's lockfile is newer than the merge-base's (the branch merged main), the
  before side gets its own cache. Caches unused for 14 days are removed.
* **Lifecycle scripts are not run** (`--ignore-scripts`): the seed has a network, so it runs
  nothing the packages ship. If a package needs its `postinstall` (a native addon, a downloaded
  binary), set `"npm_scripts": true`: they run in the seed, with the same trust as `mix
  deps.compile`, and that cache is separate. Prefer pure-JavaScript packages.
* **In the boot** the cache is read-only, and the app's asset build finds it through:

  | | |
  |---|---|
  | `SCREENSHOT_NODE_MODULES` | the cached `node_modules` directory (a start script can symlink or `NODE_PATH` it) |
  | `NODE_PATH` | the same path (Node's CommonJS lookup) |
  | `<checkout>/<npm_dir>/node_modules` | already a symlink to it (use `ln -sfn` if your script links its own) |

  `env` may not set `NODE_PATH` or `SCREENSHOT_NODE_MODULES` while `deps.npm` is on. Because the
  tree is read-only, a tool that writes its cache inside `node_modules` (`.cache`, `.vite`) must
  be pointed at `$TMPDIR`. `file:` dependencies on `deps/` (`"phoenix": "file:../deps/phoenix"`)
  do not resolve in the seed.

## What a start script can rely on

A repo script (`start_cmd`, `setup_cmd`) runs inside the sandbox and can count on this, and
should not start podman, `socat` bridges or its own `bwrap` (none of them is reachable there):

* no network: only `127.0.0.1` inside the sandbox, which is not the host's;
* each service on `127.0.0.1:<port>` (its `port`), and at its `socket` path when one is set,
  ready before `setup_cmd` runs, empty for this boot;
* the app's own port in the port variable (`PORT` by default), from `port_range`;
* `HOME` and `TMPDIR` in the boot's scratch (`{{scratch}}`), the checkout as the working
  directory (`{{checkout}}`), `{{role}}` = `before` or `after`;
* with `deps.mix`: `HEX_OFFLINE=1` and `MIX_DEPS_PATH` set (a script can test for them to skip
  its own fetching), the cached esbuild/tailwind in `_build/`;
* with `deps.npm`: `SCREENSHOT_NODE_MODULES` (and `NODE_PATH`) naming a read-only `node_modules`,
  also linked at `<npm_dir>/node_modules`: no `npm ci` is needed (or possible).

### The server must stay up (readiness is checked twice)

The ready probe (`ready.path` / `expect`) must pass **twice**, about 2 s apart, before the
capture treats the app as booted; a server that answers once and then goes away keeps the wait
going until `ready.timeout_seconds`. The probe is repeated right before each side's first page
load too, and a port that is down then gets the ready timeout again to come back (it does not
spend the browser's navigation retries).

**Pitfall: a setup or seed step that binds the port.** A `start_cmd` that first runs a seed
mix task which briefly serves on `$PORT` (a task that starts the endpoint) answers the probe,
closes, and only then does the real server boot. Keep the port free until the real server
starts (run the seed with `server: false` or on another port). If the first navigation of a side still dies
with `ERR_EMPTY_RESPONSE` and the host probe finds the socket closed, the capture records
`boot_failed` ("an unstable server") rather than `shot_failed`.

## A DB-backed example

A Phoenix app on PostGIS and an S3-compatible store (SILO), with its toolchain under mise:

<!-- db-backed-example (validated by config_test.exs) -->
```json
{
  "ui_paths": ["lib/my_app_web/**", "assets/**"],
  "setup_cmd": "mix ecto.setup",
  "seed_cmd": "mix run priv/repo/screenshot_seeds.exs",
  "start_cmd": "mix phx.server",
  "env": {
    "DATABASE_URL": "ecto://postgres:postgres@127.0.0.1:5432/my_app_dev",
    "S3_ENDPOINT": "http://127.0.0.1:9000",
    "AWS_ACCESS_KEY_ID": "minioadmin",
    "AWS_SECRET_ACCESS_KEY": "minioadmin",
    "SECRET_KEY_BASE": "screenshot-only-not-a-secret-screenshot-only-not-a-secret-000000",
    "PHX_HOST": "127.0.0.1"
  },
  "services": {
    "postgres": {
      "image": "docker.io/postgis/postgis:16-3.4",
      "port": 5432,
      "env": {
        "POSTGRES_USER": "postgres",
        "POSTGRES_PASSWORD": "postgres",
        "POSTGRES_DB": "my_app_dev"
      },
      "command": ["postgres", "-c", "fsync=off", "-c", "listen_addresses=127.0.0.1"],
      "ready": {"cmd": ["pg_isready", "-h", "127.0.0.1", "-U", "postgres"], "timeout_seconds": 90},
      "socket": "/run/postgresql/.s.PGSQL.5432"
    },
    "s3": {
      "image": "docker.io/pgsty/silo",
      "port": 9000,
      "env": {"MINIO_ROOT_USER": "minioadmin", "MINIO_ROOT_PASSWORD": "minioadmin"},
      "command": ["silo", "server", "/data", "--address", "127.0.0.1:9000"],
      "ready": {"tcp": true, "timeout_seconds": 60}
    }
  },
  "deps": {"mix": true},
  "sandbox": {"readonly_paths": ["~/.local/share/mise"]},
  "limits": {"budget_seconds": 1800}
}
```

Pin the two images by digest once you have chosen them (`podman pull`, then
`podman image inspect --format '{{.Digest}}'`). The app's database is created by `setup_cmd`
inside a Postgres that exists only for that boot, so the before and after boots never see each
other's data, and nothing is left afterwards.

## Data safety: what is and is not enforced

Enforced today:

* The capture sandbox: no network (no host loopback, no external host), no host files beyond the
  system directories and the listed read-only paths, and no capture at all on a host that
  cannot sandbox it.
* Services run with no network, are reachable only through their declared endpoints inside the
  sandbox, start empty for every boot and are removed after it.
* Dependencies are fetched only from a default-branch lockfile; a change's own `mix.exs` never
  runs with a network.
* Environment built from nothing; the operator's `DATABASE_URL`, forge/provider credentials
  and proxies are not inherited.
* Config validation (loopback `base_url`, no proxy/foreign-URL `env`, service keys).
* Only Arbiter uploads, using the merger's credential; the worker never holds it. Public
  repos fail closed (above). Public paste hosts and gists are never used.

* **`login.ready_selector`** (optional, form login): a CSS selector the CDP shooter waits for on the
  sign-in page before it fills the form, bounded by `login.timeout_ms` (default 10 s). Unset, a page
  with `[data-phx-main]` (a LiveView) is awaited until `[data-phx-main].phx-connected`, because a
  LiveView form is reset when its socket connects. A failed login reports the final URL path and the
  visible flash/alert text (first line, at most 200 chars), and the `shot_failed` warning names the
  side it failed on (`at the merge-base` or `at the head`).

* **`fixture_check.marker`** (opt-in): `{path, contains}` and optionally `auth`. Before any
  shot the capture requires `marker.path` to answer `200` (no redirect away) with
  `marker.contains` in it. *How* it is checked depends on the `login`:
  * **No `login`** (or `login.kind: "none"`, or `marker.auth: false`): after every boot the capture
    makes an anonymous `GET` of `marker.path` and checks the body.
  * **With a `login`** (the default for such configs): the marker path is normally behind that login,
    where an anonymous `GET` only ever gets a redirect to sign-in, so it is checked **in the
    logged-in browser session** the shooter uses: after the form login and `login.post_login_path`,
    before the shot's own navigation, the runner opens `marker.path` and requires a final `200` on
    that path (a redirect away fails) with `marker.contains` in the page's text or DOM. Each shot
    has its own fresh browser context, so each shot (and each persona, `as`) checks the marker in
    its own session; a persona that cannot open `marker.path` therefore cannot be shot, so pick a
    path every persona can see. Set `"auth": false` to keep the anonymous probe for a public marker
    such as `/health` even when a `login` is configured.

  A mismatch aborts the capture (`fixture_marker_mismatch`, naming the path and the problem, such
  as the status it answered, never the page content), and **nothing is shot**: in the logged-in
  case the marker is checked before the shot's route is even opened. So an app that reports it is
  not on fixture data is never shot. Have the app expose e.g. `/health` saying `data: fixture` (or
  show a known fixture record on a page every persona can open) only when started on fixture data. `arb config overview` (and the MCP
  `workspace_config_overview`, `screenshots_safety`) flags a repo with no `fixture_check`.
* **The DOM text scan** (always on): every shot reports the page's visible text, its `alt` /
  `title` attributes (and, with the CDP runner, placeholders and form-field values). Secret
  shapes (private keys, AWS/GCP/GitHub/Slack/Stripe-style keys, JWTs, `Authorization:` values,
  long hex or mixed-case tokens), email addresses outside `fixture_email_domains` and your
  `deny_patterns` withhold the shot: its image is deleted and the PR row, `capture.json`, the log
  and the reviewer's brief say only `withheld by the data-safety scan: <rule>` (`secret:jwt`,
  `email-domain`, `deny-pattern:2`, ...), never the matched text. A shooter that cannot report
  the page text is not trusted either (`scan-unavailable`). Withholding is per image: a leak at
  the head does not hide a clean merge-base shot.

There is no pixel redaction (a chart of real numbers is not caught). Seed fixtures yourself
and treat every screenshot as readable by everyone who can read the repo.


Size limits (`screenshots.limits`): 20 shots, 40 images, 2 MiB per image, 24 MiB per capture,
600 s setup, 120 s seed, 30 s per shot, 1200 s total (max 3600). Ticket attachments are
capped at 100 MiB per ticket and pruned 90 days after the ticket closes (the row stays,
marked pruned). Assets-branch history keeps the blobs, so old PR images keep rendering.
