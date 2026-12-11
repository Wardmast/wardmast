defmodule Wardmast.Worker.ReleaseEnvGuardTest do
  @moduledoc """
  bd-2oelme: a missed subprocess spawn only fails in release mode, which dev CI
  never exercises — so the inventory is asserted in a test instead.

  Four rules, all evaluated against the source of `apps/*/lib`:

    1. **Every spawned command is a literal drawn from the pure-tool
       allowlist.** `System.cmd/3`, `System.shell/1` and `:os.cmd/1` may only
       run a command that is spelled out as a literal string *and* appears in
       `@pure_tool_commands` (`git`, `gh`, `kill`, `diff`, …). Anything else —
       a BEAM/agent CLI (`mix`, `elixir`, `claude`, `arb`, …), a shell, or a
       command held in a variable — must go through
       `Wardmast.Worker.ReleaseEnv.cmd/3`, which is the only place an arbitrary
       command may be spawned. This is deliberately per-*occurrence*, not
       per-file, so a new bypass added to an already-classified file is caught
       too.
    2. **`Port.open/2` is allowlisted per occurrence.** A file that opens a
       port must be declared here *with its exact number of ports*, and must
       call `ReleaseEnv.port_env/1`, so a second port added to an
       already-listed file has to be classified too.
    3. **Every spawn site is classified.** A file containing any spawn
       primitive must appear in `@inventory`, so a new one can't land
       unclassified.
    4. **`:scrubbed` files really do reference `ReleaseEnv`.**

  When you add a spawn site, add its file to `@inventory` with the right
  classification — that is the whole maintenance cost.
  """
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../../../..", __DIR__)

  @release_env_source "apps/wardmast_release_env/lib/wardmast/worker/release_env.ex"

  # Commands that boot a BEAM or an agent CLI, plus the shells that may invoke
  # one. Spawning any of these outside `ReleaseEnv.cmd/3` is a bug. `arb` is on
  # the list because it is an escript — i.e. a BEAM start (see the ReleaseEnv
  # moduledoc). This list exists to give rule 1 a *specific* error message; the
  # rule itself rejects anything not in @pure_tool_commands, so a BEAM command
  # missing from this list is still caught.
  @beam_or_agent_commands ~w(
    mix elixir elixirc iex erl erlc escript arb
    claude agy codex gemini
    sh bash zsh /bin/sh /bin/bash env
  )

  # Commands that never read ROOTDIR/BINDIR/RELEASE_* and so may be spawned
  # directly. This is the allowlist rule 1 enforces: adding a command here is
  # the explicit act of classifying it as release-env-safe.
  @pure_tool_commands ~w(
    git gh glab
    cp diff kill pgrep lsof ss ps
    systemctl loginctl
    stty
    dolt kubectl
    cosign
    sysctl
  )

  # Files that may call `Port.open/2`, and how many times. A port child
  # inherits the release env, so every one of these occurrences must merge
  # `ReleaseEnv.port_env/1` into its `{:env, …}` option. The count is declared
  # (rather than just the file) because the env for a port is often assembled
  # somewhere other than the `Port.open/2` line itself — there is no textual
  # way to tie a given occurrence to the scrub, so instead adding one forces
  # this number to change, and with it a fresh look at the new call.
  @port_open_allowlist %{
    "apps/wardmast/lib/wardmast/worker/claude_session.ex" => 1,
    "apps/wardmast/lib/wardmast/agents/preflight.ex" => 1,
    # bd-a2zrh0: the Claude control-channel probe (`initialize` / `get_usage`),
    # env via `SpawnEnv.port_env/2`.
    "apps/wardmast/lib/wardmast/agents/claude/control_channel.ex" => 1,
    # bd-ld8qde (G14): the per-worker `ssh-agent` wrapper (`sh -c`), scrubbed via
    # `ReleaseEnv.port_env/1`.
    "apps/wardmast/lib/wardmast/worker/ssh_agent.ex" => 1,
    # bd-3qkbch: `arb session attach`'s full-terminal handoff to tmux. Not a
    # BEAM/agent child, but every Port.open/2 site is scrubbed regardless of
    # what it spawns (rule 2's own text).
    "apps/wardmast_cli/lib/wardmast_cli/cmd/session.ex" => 1,
    # bd-1o2zh6 (RW9): the node agent's single `podman run` spawn, scrubbed via
    # `ReleaseEnv.port_env/1`.
    "apps/wardmast/lib/wardmast/node_agent/run.ex" => 1,
    # bd-d2v4rz: the app-preview runner's single launcher Port (the repo's
    # configured startup command), env via `SpawnEnv.port_env/2`.
    "apps/wardmast/lib/wardmast/preview/runner.ex" => 1,
    # bd-1ydndq: the screenshot capture boot's one process Port (`env -i` + the
    # capture sandbox's argv: `bwrap … sh -c`, bd-bhrsdv), env via `ReleaseEnv.port_env/1`.
    "apps/wardmast/lib/wardmast/screenshots/capture/app_process.ex" => 1
  }

  # Every file under `apps/*/lib` that contains a subprocess spawn primitive,
  # and why it is (or isn't) scrubbed. Mirrors the table in the bd-2oelme PR.
  #
  #   :helper   — `ReleaseEnv` itself, the one place `System.cmd/3` is allowed
  #               to run an arbitrary command.
  #   :scrubbed — routes at least one BEAM/agent spawn through `ReleaseEnv`.
  #   :pure_tool — only spawns tools that never read ROOTDIR/BINDIR
  #               (git, gh, cp, kill, pgrep, diff, dolt, …).
  @inventory %{
    @release_env_source => :helper,
    "apps/wardmast/lib/wardmast/worker/claude_session.ex" => :scrubbed,
    "apps/wardmast/lib/wardmast/agents/preflight.ex" => :scrubbed,
    # bd-a2zrh0: Claude control-channel probe: a port (`SpawnEnv.port_env/2`) and the
    # `claude --version` floor check via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/agents/claude/control_channel.ex" => :scrubbed,
    # bd-ld8qde (G14): `ssh-agent` under an `sh` wrapper (Port, scrubbed) and `ssh-add`
    # via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/ssh_agent.ex" => :scrubbed,
    # bd-6umf7z: `systemd-run --user` launching `arb server deploy` in its own
    # transient unit (and `systemctl` to see whether one is running), via
    # `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/release/self_deploy.ex" => :scrubbed,
    # bd-6mo6be: worker-side `codex mcp list --json` check now runs through the
    # portable `Worker.Timeout` helper, which spawns via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/timeout.ex" => :scrubbed,
    # bd-7i9pxn (G18): the host agent CLI's `--version` (the harness version a run
    # records), via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/agents/harness_version.ex" => :scrubbed,
    # bd-5wfsj7: the operator's login shell (`$SHELL -l -i -c`) asked for its PATH
    # once at boot, via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/boot/login_shell_path.ex" => :scrubbed,
    # bd-8w5rn3: `git rev-parse --git-common-dir` to find the writable root.
    "apps/wardmast/lib/wardmast/agents/codex.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/worktree.ex" => :scrubbed,
    # bd-9cygoo (G16): `git config --get remote.origin.url` to pin a token to its repo.
    "apps/wardmast/lib/wardmast/worker/git_credential.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/workflows/code_review/checks.ex" => :scrubbed,
    "apps/wardmast/lib/wardmast/workflows/review_reply.ex" => :scrubbed,
    "apps/wardmast/lib/wardmast/quota/cloud_code.ex" => :scrubbed,
    # bd-b632tz: runs the `claude` CLI to refresh the quota poller's grant.
    "apps/wardmast/lib/wardmast/quota/grant_refresher.ex" => :scrubbed,
    # bd-bpt0ag: the single spawn point for coordinator sessions. It runs
    # `systemd-run` / `tmux` / `systemctl`, and the tmux server it starts goes
    # on to host an agent CLI and whatever that CLI runs — so the scrub has to
    # happen once here, at the scope boundary, and is inherited by every pane.
    "apps/wardmast/lib/wardmast/sessions/runner/host.ex" => :scrubbed,
    # bd-5gvqgc: the write-jail probe runs the configured bwrap (a path, so
    # not a literal) around `sh`; `git rev-parse` is the only other spawn.
    "apps/wardmast/lib/wardmast/worker/jail.ex" => :scrubbed,
    # bd-bwlop5: the `keychain:` secret-ref backend reads one item via the OS
    # credential CLI (`security` / `secret-tool`) through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/secret_refs/keychain.ex" => :scrubbed,
    # bd-bu4ye2: `podman run` / `podman rm` via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/container.ex" => :scrubbed,
    # bd-9r5jdt: worker-image lifecycle: `git cat-file` on the default branch and
    # `podman` / `skopeo` through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/image.ex" => :scrubbed,
    # bd-1wm14e: image-keyed deps cache: `git cat-file` / `git archive`, `tar`,
    # `cp` and `chmod`, all through `ReleaseEnv.cmd/3`. The `mix` it seeds with
    # runs inside a container (`Container.run/2`), never on the host.
    "apps/wardmast/lib/wardmast/worker/deps_cache.ex" => :scrubbed,
    # bd-4wy1w1: git only (init / config / update-ref / checkout / fetch) to
    # build, pin, sync back and reap a git-layout-B private clone. Deps seeding
    # (`mix deps.get`) goes through `Worktree.ensure_deps_fetched/1`.
    # bd-82gzu5: portable `ps` liveness/cmdline probes replacing /proc reads.
    "apps/wardmast/lib/wardmast/release/deploy_status.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/test_services.ex" => :pure_tool,
    "apps/wardmast_cli/lib/wardmast_cli/cmd/release_deploy/status.ex" => :pure_tool,
    # bd-9dzw94: `cosign verify-blob` for `ward server deploy --verify-signature`;
    # a static Go binary that never reads ROOTDIR/BINDIR nor boots a BEAM.
    "apps/wardmast_cli/lib/wardmast_cli/cmd/release_deploy/signature.ex" => :pure_tool,
    # bd-4sx1tl: in-app updater liveness probe of the desktop shell (`kill -0`,
    # `ps -o lstart=`); neither reads ROOTDIR/BINDIR nor boots a BEAM.
    "apps/wardmast_cli/lib/wardmast_cli/cmd/release_deploy/app_update/install_guard.ex" =>
      :pure_tool,
    # bd-4sx1tl: the server-side mirror of that probe (`kill -0`, `ps -o lstart=`).
    "apps/wardmast/lib/wardmast/release/install_kind.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/private_clone.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/prepush_check/touched.ex" => :pure_tool,
    # bd-9obzu9: visual-baseline refresh: git only (clone / log / diff / commit / push)
    # against the branch checkout; no BEAM or agent CLI is spawned.
    "apps/wardmast/lib/wardmast/worker/visual_baselines.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/visual_baselines/drift.ex" => :pure_tool,
    # RW11: the one place checkout sync spawns `git` (seed bundles, the quarantine
    # ingest, the node's snapshot): git only, hooks and user config disabled.
    "apps/wardmast/lib/wardmast/nodes/checkout/git.ex" => :pure_tool,
    # bd-cfktou: reads the worktree's git remotes with `git config`; nothing else.
    "apps/wardmast/lib/wardmast/worker/egress/jail_run.ex" => :pure_tool,
    # bd-46xndf: the doctor's rootless-podman readiness probes via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/podman_readiness.ex" => :scrubbed,
    # bd-c2cew2: the spawn canary builds its scratch git repo for podman (git only).
    "apps/wardmast/lib/wardmast/doctor/spawn_canary.ex" => :pure_tool,
    # bd-71t1wd: `node --version` for the capture runner probe via `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/doctor/capture_runner.ex" => :scrubbed,
    "apps/wardmast/lib/wardmast/single_instance.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/version.ex" => :pure_tool,
    # bd-svczq4: the OS-process-tree kill helpers extracted out of `worker.ex`
    # (and now shared with `Wardmast.Agents.Preflight`'s probe teardown). Spawns
    # only `kill` and `pgrep`.
    "apps/wardmast/lib/wardmast/worker/os_process.ex" => :pure_tool,
    # bd-5tg348: the operator proof's macOS checks walk a peer's ancestry and
    # read the server's own uid with `/bin/ps` (no /proc there). `ps` only.
    "apps/wardmast/lib/wardmast/mcp/operator_proof.ex" => :pure_tool,
    # bd-568ib9: a worker's process group: `ps` for its pgid and start time,
    # `kill` for the group kill. The perl launcher it builds runs through
    # `ClaudeSession.open_port/1`, scrubbed there.
    "apps/wardmast/lib/wardmast/worker/process_group.ex" => :pure_tool,
    # bd-d627b8 (MAC P3-3): the optional macOS RSS watchdog: `ps -axo pgid=,rss=` to sum a
    # worker group's memory and `sysctl -n hw.memsize` for a percentage cap. Neither reads
    # ROOTDIR/BINDIR; the group kill goes through `ProcessGroup.kill/1`.
    "apps/wardmast/lib/wardmast/worker/memory_watchdog.ex" => :pure_tool,
    # bd-6zuoo6: `systemd-run` / `systemctl` for the per-worker memory scope,
    # through `ReleaseEnv.cmd/3` (the probe runs only `printf` and `cat` in it).
    # The agent itself is still opened by `ClaudeSession.open_port/1`.
    "apps/wardmast/lib/wardmast/worker/memory_scope.ex" => :scrubbed,
    # bd-3fnqi8: `mise install` and `elixir --version` for the repo-pinned host
    # toolchain, both through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/worker/toolchain.ex" => :scrubbed,
    # bd-7p1s9l: first-run wizard repo detection — `git -C <dir> remote/symbolic-ref` only.
    "apps/wardmast/lib/wardmast/first_run.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/loop/apply/repo_doc.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/mcp/agent_config.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/mergers/gitlab.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/mergers/local_compare.ex" => :pure_tool,
    # bd-2oo8kf: git only (`merge-tree`, `merge-base`) directly; the `log | patch-id` pipe goes
    # through `ReleaseEnv.cmd/3` (`sh -c`). Proves a synced head is the reviewed head.
    "apps/wardmast/lib/wardmast/mergers/sync_proof.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/mergers/routing_check.ex" => :pure_tool,
    # bd-6dyva0: git only (fetch / rev-parse / merge-tree / commit-tree / log /
    # merge-base, and push / push --delete of the Wardmast-owned
    # `arbiter/train/*` car refs) to build, verify and retire a speculative
    # merge-train car, through one literal `System.cmd("git", …)`.
    "apps/wardmast/lib/wardmast/mergers/train_car.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/reviews/conflict_resolution.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/mergers/github/repo_resolver.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/reviews/checkout.ex" => :pure_tool,
    # bd-1lszsc: git only (rev-parse / worktree add) to build a refine
    # session's read-only grounding checkout. Same classification as
    # `reviews/checkout.ex`, which does the same thing for a PR head.
    "apps/wardmast/lib/wardmast/sessions/repo_checkout.ex" => :pure_tool,
    # bd-c18nyt: the first-run readiness panel reads `loginctl show-user` via
    # `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/sessions/readiness.ex" => :scrubbed,
    # bd-19qve3: git only (rev-parse / cat-file / grep against a commit) to
    # verify a shared memory's citations. Reads committed trees; runs no hooks.
    "apps/wardmast/lib/wardmast/sessions/memory/staleness.ex" => :pure_tool,
    # bd-2jkrqu: git only (rev-parse / fetch / push / merge-base), which never
    # reads ROOTDIR or BINDIR.
    "apps/wardmast/lib/wardmast/tasks/status_backfill.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/worker/primary_sync.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/workflows/code_review.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/workflows/code_review/consumer_trace.ex" => :pure_tool,
    "apps/wardmast/lib/wardmast/workflows/merge_queue/conflict_resolver.ex" => :pure_tool,
    "apps/wardmast/lib/mix/tasks/wardmast.import_from_dolt.ex" => :pure_tool,
    "apps/wardmast_web/lib/wardmast_web/application.ex" => :pure_tool,
    "apps/wardmast_cli/lib/wardmast_cli/version.ex" => :pure_tool,
    # bd-bh50vs: `stty -F /dev/tty -echo` around the hidden login-code prompt.
    "apps/wardmast_cli/lib/wardmast_cli/cmd/account/login.ex" => :pure_tool,
    "apps/wardmast_cli/lib/wardmast_cli/cmd/start.ex" => :scrubbed,
    # bd-3qkbch: opens a Port for tmux only (§4.7's CLI fallback) — scrubbed
    # for the same blanket rule-2 reason, not because tmux is a BEAM/agent.
    "apps/wardmast_cli/lib/wardmast_cli/cmd/session.ex" => :scrubbed,
    # bd-1o2zh6 (RW9): the node agent's run supervisor opens the one
    # `podman run` Port; every other `node_agent/**` file spawns nothing (this
    # inventory fails if one starts to).
    "apps/wardmast/lib/wardmast/node_agent/run.ex" => :scrubbed,
    # SI5: the seed layer's `chmod -R` cleanup goes through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/node_agent/seed_layer.ex" => :scrubbed,
    # bd-d2v4rz: the preview runner opens the configured startup command in a
    # Port with the `SpawnEnv.port_env/2` env, and spawns `ps` / `kill` to find
    # and signal its process group.
    "apps/wardmast/lib/wardmast/preview/runner.ex" => :scrubbed,
    # bd-d2v4rz: git only (clone / cat-file / checkout / remote remove) to build
    # the primary-side read-only preview checkout of a pushed branch head.
    "apps/wardmast/lib/wardmast/preview/checkout.ex" => :pure_tool,
    # bd-1ydndq: capture step. `git archive` directly, `tar` through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/screenshots/capture.ex" => :scrubbed,
    # bd-1ydndq: the boot process owner: one Port (`ReleaseEnv.port_env/1`, under
    # `env -i`, running the capture sandbox's argv) plus `ps` / `kill` for its
    # process group.
    "apps/wardmast/lib/wardmast/screenshots/capture/app_process.ex" => :scrubbed,
    # bd-1ydndq: headless Chromium (bd-bhrsdv: inside the capture sandbox's bwrap)
    # through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/screenshots/capture/shooter/chromium.ex" => :scrubbed,
    # bd-adrym0: early plan check: `git merge-base` / `rev-parse` only.
    "apps/wardmast/lib/wardmast/screenshots/plan_check.ex" => :pure_tool,
    # bd-bhrsdv: the capture sandbox's availability probe runs the configured bwrap
    # (a path, so not a literal) around `sh`, bounded by `timeout`, through
    # `ReleaseEnv.cmd/3`. The boot and browser argv it builds are spawned by
    # `AppProcess` (its Port) and `Shooter.Chromium`, both scrubbed.
    "apps/wardmast/lib/wardmast/screenshots/capture/sandbox/bwrap.ex" => :scrubbed,
    # bd-3glf2a: the capture's offline deps cache. `git` (`init` / `fetch` / `rev-parse` /
    # `cat-file` / `merge-base` / `archive`), `tar` and `chmod` through `ReleaseEnv.cmd/3`;
    # `ls-remote` via `Worktree.remote_head/2` (a literal `git`). The BEAMs it starts (the
    # `elixir` toolchain fingerprint, the `mix deps.get` seed) run only inside the capture
    # sandbox's argv, under `AppProcess` (its Port, scrubbed there), never on the host directly.
    "apps/wardmast/lib/wardmast/screenshots/capture/deps_cache.ex" => :scrubbed,
    # bd-ms5777: the capture's offline npm cache (`deps.npm`). `chmod` (read-only seal) through
    # `ReleaseEnv.cmd/3`. The `npm ci --ignore-scripts` seed runs only inside the capture
    # sandbox's argv under `AppProcess` (its Port, scrubbed there), never on the host directly.
    "apps/wardmast/lib/wardmast/screenshots/capture/npm_cache.ex" => :scrubbed,
    # bd-ms5777: helpers shared by the Mix and npm seeds: `git` (lockfile / tree reads) and `tar`
    # through `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/screenshots/capture/seed_kit.ex" => :scrubbed,
    # bd-3glf2a: capture services. Its one direct spawn is `ps -p` (is the server that labelled
    # an orphan container alive), as `Worker.TestServices`. `podman` / `nsenter` / `socat` /
    # `timeout` go through `Container.cmd/4` (`ReleaseEnv.cmd/3`), and the long-running
    # `nsenter … socat` bridge through `Services.Bridge` → `AppProcess` (scrubbed there).
    "apps/wardmast/lib/wardmast/screenshots/capture/services/podman.ex" => :pure_tool,
    # bd-485ts3: the login-capable CDP shooter runs the `arb-capture` Node runner through
    # `ReleaseEnv.cmd/3`.
    "apps/wardmast/lib/wardmast/screenshots/capture/shooter/cdp.ex" => :scrubbed,
    # bd-5eegxz: capture work-dir cleanup. `chmod -R u+rwX` (through `ReleaseEnv.cmd/3`) makes a
    # read-only leftover tree (a deps cache copy) removable before `File.rm_rf`.
    "apps/wardmast/lib/wardmast/screenshots/capture/workdir.ex" => :scrubbed
  }

  # Spawn primitives that run a command of their own choosing. Rule 1 inspects
  # the command each one is given.
  @raw_spawn_primitives ["System.cmd(", "System.shell(", ":os.cmd(", "MuonTrap.cmd("]

  # `ReleaseEnv.cmd(` counts for the inventory: a site that has already been
  # routed through the helper is still a spawn site, and must stay classified.
  @spawn_primitives @raw_spawn_primitives ++ ["Port.open(", "ReleaseEnv.cmd("]

  # ---- source scanning ------------------------------------------------------

  # Every `apps/*/lib/**/*.ex` file, as {repo_relative_path, code_lines} where
  # code_lines drops whole-line comments (a moduledoc or `#` note that mentions
  # `System.cmd/3` is prose, not a spawn).
  defp source_files do
    @repo_root
    |> Path.join("apps/*/lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.map(fn abs ->
      rel = Path.relative_to(abs, @repo_root)

      lines =
        abs
        |> File.read!()
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.reject(fn {line, _n} -> String.starts_with?(String.trim_leading(line), "#") end)

      {rel, lines}
    end)
  end

  defp spawn_files(files) do
    Enum.filter(files, fn {_rel, lines} ->
      Enum.any?(lines, fn {line, _n} ->
        Enum.any?(@spawn_primitives, &String.contains?(line, &1))
      end)
    end)
  end

  # Every raw-spawn occurrence in `lines`, as {line_no, primitive, command}
  # where `command` is `{:literal, "git"}` or `:dynamic`.
  #
  # The command is whatever follows the opening paren; `mix format` often puts
  # it on the next line for a multi-line call, so an empty tail continues onto
  # the following non-blank code line.
  defp raw_spawns(lines) do
    for {{line, n}, idx} <- Enum.with_index(lines),
        primitive <- @raw_spawn_primitives,
        tail <- tails(line, primitive) do
      tail =
        case String.trim(tail) do
          "" -> next_code_line(lines, idx + 1)
          other -> other
        end

      {n, primitive, command_token(primitive, tail)}
    end
  end

  # Every occurrence of `primitive` on one line, as the text following it — all
  # of them, so a second spawn tucked onto the same line can't hide behind the
  # first.
  defp tails(line, primitive) do
    case String.split(line, primitive) do
      [_] -> []
      [_ | rest] -> rest
    end
  end

  defp next_code_line(lines, idx) do
    lines
    |> Enum.drop(idx)
    |> Enum.map(fn {line, _n} -> String.trim(line) end)
    |> Enum.find("", &(&1 != ""))
  end

  # A command is only "known" if it is spelled out as a string (or charlist)
  # literal. Anything else is `:dynamic` and must go through the helper.
  # `System.shell/1` takes a whole script run by `sh -c`, so it is never OK.
  defp command_token("System.shell(", _tail), do: :shell
  defp command_token(_primitive, <<?", rest::binary>>), do: literal_until_quote(rest)
  defp command_token(_primitive, "~c\"" <> rest), do: literal_until_quote(rest)
  defp command_token(_primitive, _tail), do: :dynamic

  defp literal_until_quote(rest) do
    case String.split(rest, "\"", parts: 2) do
      [value, _] -> {:literal, value}
      _ -> :dynamic
    end
  end

  # ---- rules ----------------------------------------------------------------

  test "every directly spawned command is a literal pure tool" do
    offenders =
      for {rel, lines} <- source_files(),
          rel != @release_env_source,
          {n, primitive, command} <- raw_spawns(lines),
          reason = offence(command),
          do: "#{rel}:#{n}: #{primitive}… — #{reason}"

    assert offenders == [],
           """
           These sites spawn a command without the release-env scrub.

           Use `Wardmast.Worker.ReleaseEnv.cmd/3` instead of `System.cmd/3` — a
           child that inherits ROOTDIR/BINDIR/RELEASE_* from the systemd OTP
           release boots against the release's ERTS and dies with
           `cannot get bootfile` (bd-4hkzn3 / bd-2oelme). `ReleaseEnv.cmd/3` is
           the only call that may take a non-literal command.

           If the command really is a release-env-safe tool, add it to
           @pure_tool_commands — that is how a tool gets classified.

           #{Enum.join(offenders, "\n")}
           """
  end

  defp offence(:shell),
    do: "System.shell/1 runs the script through a shell, which may start a BEAM"

  defp offence(:dynamic),
    do: "command is not a literal, so it cannot be shown to be a pure tool"

  defp offence({:literal, cmd}) do
    base = cmd |> Path.basename() |> String.trim()

    cond do
      base in @pure_tool_commands -> nil
      cmd in @beam_or_agent_commands -> "#{cmd} starts a BEAM or an agent CLI"
      true -> "#{cmd} is not in @pure_tool_commands"
    end
  end

  test "Port.open/2 sites are allowlisted per occurrence and route their env through ReleaseEnv" do
    counts =
      for {rel, lines} <- source_files(),
          rel != @release_env_source,
          count = port_open_count(lines),
          count > 0,
          into: %{},
          do: {rel, count}

    mismatched =
      for rel <- Enum.sort(Map.keys(counts) ++ Map.keys(@port_open_allowlist)) |> Enum.uniq(),
          found = Map.get(counts, rel, 0),
          declared = Map.get(@port_open_allowlist, rel, 0),
          found != declared,
          do: "#{rel}: #{found} `Port.open/2` call(s), @port_open_allowlist declares #{declared}"

    assert mismatched == [],
           """
           The `Port.open/2` inventory is out of date. A port child inherits the
           release env, so every spawn must merge
           `Wardmast.Worker.ReleaseEnv.port_env/1` into its `{:env, …}` option.

           If you added a port: make it do that, then record the new count in
           @port_open_allowlist (the count is per-occurrence on purpose — a
           second port in an already-listed file has to be classified too). If
           you removed one, drop the count.

           #{Enum.join(mismatched, "\n")}
           """

    for {rel, _count} <- @port_open_allowlist do
      body = File.read!(Path.join(@repo_root, rel))

      # bd-7r0qrj: `SpawnEnv.port_env/2` is the allowlisting superset — it
      # routes through `ReleaseEnv.port_env/1` itself.
      assert body =~ "ReleaseEnv.port_env(" or body =~ "SpawnEnv.port_env(",
             "#{rel} opens a port but no longer calls ReleaseEnv.port_env/1 " <>
               "or SpawnEnv.port_env/2 — the release-env scrub was dropped from a spawn path."
    end
  end

  defp port_open_count(lines) do
    Enum.reduce(lines, 0, fn {line, _n}, acc -> acc + length(tails(line, "Port.open(")) end)
  end

  test "every spawn site in apps/*/lib is classified in @inventory" do
    found = source_files() |> spawn_files() |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    declared = @inventory |> Map.keys() |> MapSet.new()

    unclassified = MapSet.difference(found, declared) |> Enum.sort()

    assert unclassified == [],
           """
           New subprocess spawn site(s) with no release-env classification.
           Decide whether the command can boot a BEAM or an agent CLI; if it
           can, route it through `Wardmast.Worker.ReleaseEnv`. Then add the file
           to @inventory (and to the table in the bd-2oelme PR body).

           #{Enum.join(unclassified, "\n")}
           """

    stale = MapSet.difference(declared, found) |> Enum.sort()

    assert stale == [],
           "These @inventory entries no longer contain a spawn — drop them:\n" <>
             Enum.join(stale, "\n")
  end

  test ":scrubbed files actually reference ReleaseEnv" do
    for {rel, :scrubbed} <- @inventory do
      body = File.read!(Path.join(@repo_root, rel))

      assert body =~ "ReleaseEnv" or body =~ "SpawnEnv",
             "#{rel} is classified :scrubbed but does not reference ReleaseEnv or SpawnEnv."
    end
  end

  test "the shared helper is the only module allowed to spawn an arbitrary command" do
    helper = File.read!(Path.join(@repo_root, @release_env_source))

    assert helper =~ "def cmd(command, args, opts",
           "#{@release_env_source} no longer defines the shared cmd/3 wrapper."

    # `clean_pairs/0` is raw material; splicing it in by hand at a call site is
    # exactly the per-site copy this ticket removed.
    hand_rolled =
      for {rel, lines} <- source_files(),
          rel != @release_env_source,
          {line, n} <- lines,
          String.contains?(line, "clean_pairs("),
          do: "#{rel}:#{n}: #{String.trim(line)}"

    assert hand_rolled == [],
           """
           `ReleaseEnv.clean_pairs/0` is called outside the helper. Use
           `ReleaseEnv.cmd/3` or `ReleaseEnv.port_env/1` so there is exactly
           one implementation of the scrub.

           #{Enum.join(hand_rolled, "\n")}
           """
  end

  # bd-1o2zh6 (RW9): the node agent spawns `podman` on a remote host, so its
  # tree must stay inside the scan rather than rely on a happy wildcard.
  test "the scan covers apps/wardmast/lib/wardmast/node_agent/**" do
    scanned = for {rel, _lines} <- source_files(), do: rel

    assert "apps/wardmast/lib/wardmast/node_agent/run.ex" in scanned
    assert Enum.any?(scanned, &String.starts_with?(&1, "apps/wardmast/lib/wardmast/node_agent/"))
  end
end
