defmodule Wardmast.Screenshots.Capture.NpmCache do
  @moduledoc """
  The capture's offline npm cache (bd-ms5777, `screenshots.deps.npm`; design
  `docs/design/ui-screenshot-capture.md` §2, "Offline deps").

  A capture boot runs in a sandbox with no network, so a repo whose assets import npm packages
  (daisyUI, a chart library, an editor) cannot `npm ci` there and its asset build fails for want
  of `node_modules`. This module installs them **beforehand, from a trusted lockfile only, with the
  network on and outside the capture's own sandbox mode**, into a directory every boot then sees
  read-only. It is the npm twin of `Capture.DepsCache` and follows its rules.

  ## Which lockfile is trusted

  The same rule as the Mix cache (`DepsCache.plan/5`, called with `lockfile:
  "<npm_dir>/package-lock.json"`): only a lockfile the **default branch** has had. The head's must
  be byte-for-byte the merge-base's (when that is on the default branch) or the default branch's
  current tip's. A head that edits, adds or deletes it is `{:skip, reason}` (`deps_changed`) and
  nothing is installed for it. The seed runs in a `git archive` of the **default branch's** commit,
  so the `package.json` and the lockfile `npm ci` reads are the default branch's, never the
  worker's. The before side boots the merge-base's tree: when its lockfile is not the head's it
  gets a cache of its own, seeded from its own lockfile (`:before`), so a head that carries a newer
  lockfile than the merge-base seeds two caches.

  ## The cache (`prepare/2`)

  Under `<scratch root>/capture-npm/<lock hash>-<toolchain>[-scripts]`: the first 12 hex digits of
  the lockfile's SHA-256 and of a fingerprint of the Node the boot will use (`node` inside the
  capture sandbox: version, platform, architecture and ABI, since optional dependencies are
  chosen per platform and a native addon is bound to the ABI), plus `-scripts` when the lifecycle
  scripts ran. A new lockfile is a new cache; the same one is reused across captures and across
  repos. A miss seeds it, once per key (`:global.trans/4`):

    1. `git archive` of the source commit (no `.git`);
    2. `seed_script/0` in it, through the sandbox's `fetch_command/2` (the filesystem allowlist of
       a boot, **network on**, an environment built from nothing plus the server's proxy variables
       and the values the repo's screenshots config wrote): `npm ci --ignore-scripts --no-audit
       --no-fund` in `<npm_dir>`, or `npm ci` when `deps.npm_scripts` is on;
    3. `<npm_dir>/node_modules` is moved whole into a staging directory (only when it and every
       directory above it are real directories, never through a link the seed planted), made
       read-only, stamped `.complete` and published by an atomic rename. A failed seed leaves
       nothing; a killed one's work is swept by the next seed of that key, and anything left longer
       than `keep_days` goes with the prune.

  ## Decisions (recorded in the design doc)

    * **Lifecycle scripts: off by default.** `npm ci --ignore-scripts` fetches and unpacks packages
      from the lockfile and runs nothing from them. A package whose `postinstall` is needed (a
      native addon, a binary download) is `deps.npm_scripts: true`, which runs them in the seed
      (network on, same trust as `mix deps.compile`: a default-branch lockfile) and keys its own
      cache.
    * **Size and eviction**, in line with the Mix cache: one directory per lockfile+toolchain,
      kept while used. A hit marks the cache used; completed caches unused for `keep_days`
      (default 14) are removed after the next seed, so the disk holds the lockfiles in use and
      nothing grows without bound. There is no size cap: a `node_modules` is shared by every
      capture of that lockfile, not copied per capture.

  ## What a boot gets

  The cache directory read-only (`box.cache_dirs`), `NODE_PATH` and `SCREENSHOT_NODE_MODULES` naming its
  `node_modules` (which `env` may not set while `deps.npm` is on, `Config.npm_env_names/0`), and
  `<checkout>/<npm_dir>/node_modules` linked to it (`link/2`) where an asset build looks for it.
  The cache is never written by a boot, so a tool that keeps a cache inside `node_modules` (a
  `.cache` or `.vite` directory) must be pointed elsewhere (`env`, a `$TMPDIR` path).

  ## Options

  `:root`, `:seed_script`, `:seed_env` (`[{name, value}]` added to the seed's environment) and
  `:probe_argv` (the toolchain probe, default `node -e ...`); tests. `:keep_days` (default 14).
  """

  alias Wardmast.Config.Paths
  alias Wardmast.Screenshots.Capture.DepsCache
  alias Wardmast.Screenshots.Capture.SeedKit
  alias Wardmast.Worker.ReleaseEnv

  import SeedKit,
    only: [
      digest: 1,
      export: 4,
      force_rm_rf: 1,
      git: 2,
      proxy_env: 0,
      sandboxed: 5,
      tail: 1,
      token: 0
    ]

  require Logger

  @complete ".complete"
  @lockfile "package-lock.json"
  @probe_timeout_ms 60_000
  @keep_days 14
  # What the seed sets itself: a config value for one of these is dropped, not applied.
  @host_env ~w(PATH HOME LANG TMPDIR ARB_NPM_DIR ARB_NPM_SCRIPTS NODE_PATH SCREENSHOT_NODE_MODULES) ++
              SeedKit.proxy_env_names()

  @seed_script """
  set -e
  cd "$ARB_NPM_DIR"
  if [ "$ARB_NPM_SCRIPTS" = 1 ]; then
    npm ci --no-audit --no-fund
  else
    npm ci --ignore-scripts --no-audit --no-fund
  fi
  """

  @probe_code """
  console.log("node=" + process.version);
  console.log("platform=" + process.platform);
  console.log("arch=" + process.arch);
  console.log("abi=" + process.versions.modules);
  """

  @type cache :: %{
          dir: String.t(),
          node_modules: String.t(),
          npm_dir: String.t(),
          env: [{String.t(), String.t()}],
          before: map() | nil
        }

  @doc "What the seed runs in the source tree's `<npm_dir>` (for the docs and tests)."
  @spec seed_script() :: String.t()
  def seed_script, do: @seed_script

  @doc """
  The cache for a capture: `{:ok, cache}`, `{:ok, nil}` (no `package-lock.json` at either commit),
  `{:skip, reason}` (`deps_changed`) or `{:error, message}`. `input` is the one
  `DepsCache.prepare/2` takes plus `:npm_dir` (default `"assets"`) and `:npm_scripts` (default
  `false`).
  """
  @spec prepare(map(), keyword()) ::
          {:ok, cache() | nil} | {:skip, String.t()} | {:error, String.t()}
  def prepare(input, opts \\ []) do
    npm_dir = Map.get(input, :npm_dir) || "assets"

    with :ok <- safe_relative(npm_dir),
         :ok <- can_fetch(input.sandbox),
         {:ok, %{} = source} <-
           DepsCache.plan(
             input.repo_path,
             input.base_sha,
             input.head_sha,
             input.default_branch,
             Keyword.put(opts, :lockfile, lockfile(npm_dir))
           ),
         root = root(opts),
         :ok <- mkdir(root),
         {:ok, cache} <- seed_cache(input, npm_dir, source, root, opts),
         {:ok, before_cache} <- seed_base(input, npm_dir, source.base, root, opts) do
      {:ok, Map.put(cache, :before, before_cache)}
    else
      {:ok, :none} -> {:ok, nil}
      other -> other
    end
  end

  defp lockfile("."), do: @lockfile
  defp lockfile(npm_dir), do: npm_dir <> "/" <> @lockfile

  # The config validates it; this is what stands between a bad value and a path out of the tree.
  defp safe_relative(dir) do
    parts = if is_binary(dir), do: Path.split(dir), else: [".."]

    if is_binary(dir) and Path.type(dir) == :relative and ".." not in parts and
         not String.contains?(dir, <<0>>),
       do: :ok,
       else: {:error, "deps.npm_dir #{inspect(dir)} is not a relative directory inside the repo"}
  end

  defp seed_base(_input, _npm_dir, nil, _root, _opts), do: {:ok, nil}

  defp seed_base(input, npm_dir, base, root, opts),
    do: seed_cache(input, npm_dir, base, root, opts)

  defp seed_cache(input, npm_dir, source, root, opts) do
    scripts? = Map.get(input, :npm_scripts) == true

    with {:ok, toolchain} <- fingerprint(input, source, root, opts) do
      key =
        binary_part(source.lock_hash, 0, 12) <>
          "-" <> toolchain <> if(scripts?, do: "-scripts", else: "")

      dir = Path.join(root, key)

      with :ok <- ensure(dir, input, npm_dir, scripts?, source, opts) do
        {:ok, cache(dir, npm_dir)}
      end
    end
  end

  defp can_fetch(sandbox) do
    Code.ensure_loaded(sandbox)

    if function_exported?(sandbox, :fetch_command, 2),
      do: :ok,
      else:
        {:error,
         "the capture sandbox #{inspect(sandbox)} cannot fetch dependencies (no fetch_command/2)"}
  end

  defp root(opts),
    do: Keyword.get_lazy(opts, :root, fn -> Path.join(Paths.scratch_root(), "capture-npm") end)

  defp mkdir(dir) do
    case File.mkdir_p(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create #{dir}: #{:file.format_error(reason)}"}
    end
  end

  # The Node the boots will run: `node` inside the sandbox, from a directory holding only the
  # source's `.tool-versions` (what an asdf or mise shim would read in the checkout).
  defp fingerprint(input, source, root, opts) do
    probe = Path.join(root, "probe-" <> token())
    home = Path.join(probe, ".home")

    try do
      File.mkdir_p!(home)

      case git(source.repo, ["cat-file", "blob", source.source <> ":.tool-versions"]) do
        {versions, 0} -> File.write!(Path.join(probe, ".tool-versions"), versions)
        _ -> :ok
      end

      box = %{checkout: probe, scratch: probe, readonly_paths: readonly_paths(input)}
      env = [{"PATH", toolchain_path(input)}, {"HOME", home}, {"LANG", "C.UTF-8"}]
      argv = Keyword.get(opts, :probe_argv, ["node", "-e", @probe_code])

      case sandboxed(&input.sandbox.command(&1, &2, nil), argv, box, env, @probe_timeout_ms) do
        {:ok, out} ->
          lines =
            out |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/\A(node|platform|arch|abi)=/))

          if length(lines) == 4,
            do: {:ok, binary_part(digest(Enum.join(lines, "\n")), 0, 12)},
            else: {:error, fingerprint_error(out)}

        {:error, detail} ->
          {:error, fingerprint_error(detail)}
      end
    after
      File.rm_rf(probe)
    end
  end

  defp fingerprint_error(detail) do
    "could not run node in the capture sandbox to key the npm cache: #{tail(detail)} (a " <>
      "toolchain outside the system directories must be listed in screenshots.sandbox." <>
      "readonly_paths and on screenshots.env.PATH)"
  end

  defp readonly_paths(input), do: Map.get(input, :readonly_paths, [])

  defp toolchain_path(input) do
    {path, _dropped} =
      DepsCache.toolchain_path(readonly_paths(input), Map.get(input, :seed_env, []))

    path
  end

  # ── seeding ─────────────────────────────────────────────────────────────

  defp ensure(dir, input, npm_dir, scripts?, source, opts) do
    if complete?(dir) do
      touch(dir)
    else
      :global.trans(
        {{__MODULE__, dir}, self()},
        fn -> seed_once(dir, input, npm_dir, scripts?, source, opts) end,
        [node()]
      )
    end
  end

  defp complete?(dir), do: File.regular?(Path.join(dir, @complete))

  # A hit marks the cache used, which keeps it from the prune.
  defp touch(dir) do
    _ = File.touch(Path.join(dir, @complete))
    :ok
  end

  defp seed_once(dir, input, npm_dir, scripts?, source, opts) do
    if complete?(dir), do: touch(dir), else: seed(dir, input, npm_dir, scripts?, source, opts)
  end

  defp seed(dir, input, npm_dir, scripts?, source, opts) do
    # Named for its cache, so the next seed of that cache can tell its leftovers.
    work = Path.join(Path.dirname(dir), seed_prefix(dir) <> token())
    src = Path.join(work, "src")
    scratch = Path.join(work, "scratch")
    staging = Path.join(work, "staging")

    try do
      Enum.each(
        [src, Path.join(scratch, "home"), Path.join(scratch, "tmp"), staging],
        &File.mkdir_p!/1
      )

      with :ok <- export(source.repo, source.source, work, src),
           :ok <- run_seed(input, npm_dir, scripts?, src, scratch, opts),
           :ok <- adopt(src, npm_dir, staging),
           :ok <- publish(staging, dir, source) do
        Logger.info("Capture.NpmCache: seeded #{dir} from #{String.slice(source.source, 0, 12)}")
        prune(Path.dirname(dir), dir, Keyword.get(opts, :keep_days, @keep_days))
        :ok
      end
    after
      force_rm_rf(work)
      clear_leftovers(dir)
    end
  end

  defp seed_prefix(dir), do: "seed-" <> Path.basename(dir) <> "-"

  # A seed's `after` does not run when its capture is killed, so its work stays. This runs under
  # `dir`'s lock, which a killed seed released when it died: every other `seed-<key>-*` is one of
  # those.
  defp clear_leftovers(dir) do
    root = Path.dirname(dir)
    prefix = seed_prefix(dir)

    case File.ls(root) do
      {:ok, entries} ->
        for entry <- entries,
            String.starts_with?(entry, prefix),
            do: force_rm_rf(Path.join(root, entry))

        :ok

      {:error, _} ->
        :ok
    end
  end

  defp run_seed(input, npm_dir, scripts?, src, scratch, opts) do
    script = Keyword.get(opts, :seed_script, @seed_script)
    box = %{checkout: src, scratch: scratch, readonly_paths: readonly_paths(input)}

    env =
      [
        {"PATH", toolchain_path(input)},
        {"HOME", Path.join(scratch, "home")},
        {"LANG", "C.UTF-8"},
        {"TMPDIR", Path.join(scratch, "tmp")},
        {"ARB_NPM_DIR", npm_dir},
        {"ARB_NPM_SCRIPTS", if(scripts?, do: "1", else: "0")}
      ] ++ proxy_env() ++ config_env(input) ++ Keyword.get(opts, :seed_env, [])

    timeout = Map.get(input, :timeout_s, 600) * 1000

    case sandboxed(&input.sandbox.fetch_command(&1, &2), ["sh", "-c", script], box, env, timeout) do
      {:ok, _} ->
        :ok

      {:error, detail} ->
        {:error, "installing the npm packages for the capture failed: #{tail(detail)}"}
    end
  end

  # The values the repo's screenshots config wrote for the seed (`input.seed_env`), and only those:
  # the seed's environment is otherwise built from nothing, so no operator secret reaches it. The
  # host's own names (paths, the proxy) are not the config's to repoint.
  defp config_env(input) do
    for {name, value} <- Map.get(input, :seed_env, []),
        is_binary(name) and is_binary(value),
        name not in @host_env,
        do: {name, value}
  end

  # What the seed leaves is untrusted to the host (a package's install script can write anything
  # into the tree): only a real `node_modules` directory under real directories is moved, and the
  # host never writes into it or follows a link the seed planted.
  defp adopt(src, npm_dir, staging) do
    target = Path.join(staging, "node_modules")

    with :ok <- real_dirs(src, npm_dir),
         from = Path.join([src, npm_dir, "node_modules"]),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(from),
         :ok <- File.rename(from, target) do
      readonly(target)
    else
      {:ok, %File.Stat{type: type}} ->
        {:error,
         "the npm seed left node_modules as a #{type}, not a directory; nothing was published"}

      {:error, :enoent} ->
        # A lockfile with no packages installs nothing: the cache is an empty node_modules.
        File.mkdir_p(target)

      {:error, {:unsafe, why}} ->
        {:error, "the npm seed's tree is not safe to take node_modules from: #{why}"}

      {:error, reason} ->
        {:error, "could not keep the npm seed's node_modules: #{:file.format_error(reason)}"}
    end
  end

  # Every directory from `base` down to `rel` is a real directory (never a link).
  defp real_dirs(base, rel) do
    rel
    |> Path.split()
    |> Enum.reject(&(&1 == "."))
    |> Enum.reduce_while({:ok, base}, fn part, {:ok, dir} ->
      next = Path.join(dir, part)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, next}}
        {:ok, %File.Stat{type: type}} -> {:halt, {:error, {:unsafe, "#{part} is a #{type}"}}}
        {:error, :enoent} -> {:halt, {:error, :enoent}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      other -> other
    end
  end

  # No write bit anywhere in it: the boots only read it (they see it read-only as well).
  defp readonly(path) do
    case ReleaseEnv.cmd("chmod", ["-R", "a-w", path], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, _} -> {:error, "could not make the npm cache read-only: #{tail(output)}"}
    end
  end

  # The stamp goes into the host's staging dir, then the atomic rename: the final name only ever
  # appears complete.
  defp publish(staging, dir, source) do
    File.write!(
      Path.join(staging, @complete),
      "lock=#{source.lock_hash}\nsource=#{source.source}\n"
    )

    case File.rename(staging, dir) do
      :ok ->
        :ok

      {:error, reason} ->
        if complete?(dir),
          do: :ok,
          else: {:error, "could not publish the npm cache #{dir}: #{:file.format_error(reason)}"}
    end
  rescue
    e in File.Error -> {:error, "could not publish the npm cache: #{Exception.message(e)}"}
  end

  # Completed caches nobody used for `days` (another lockfile, an old Node), and work a killed run
  # left that long ago. Never `keep`.
  defp prune(root, keep, days) do
    cutoff = System.os_time(:second) - days * 86_400

    for entry <- File.ls!(root),
        path = Path.join(root, entry),
        path != keep,
        prunable?(entry, path, cutoff) do
      force_rm_rf(path)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp prunable?(entry, path, cutoff) do
    cond do
      Regex.match?(~r/\A[0-9a-f]{12}-[0-9a-f]{12}(-scripts)?\z/, entry) ->
        stale?(Path.join(path, @complete), cutoff)

      String.starts_with?(entry, ["seed-", "probe-"]) ->
        stale?(path, cutoff)

      true ->
        false
    end
  end

  defp stale?(stamp, cutoff) do
    case File.stat(stamp, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime < cutoff
      _ -> false
    end
  end

  defp cache(dir, npm_dir) do
    node_modules = Path.join(dir, "node_modules")

    %{
      dir: dir,
      node_modules: node_modules,
      npm_dir: npm_dir,
      env: [{"NODE_PATH", node_modules}, {"SCREENSHOT_NODE_MODULES", node_modules}]
    }
  end

  # ── the boot's view ─────────────────────────────────────────────────────

  @doc """
  Links `<checkout>/<npm_dir>/node_modules` to the cache's, where an asset build looks for it. The
  link resolves inside the sandbox, which shows the cache at its own path (`box.cache_dirs`).

  The checkout is the worker's tree: a directory on the way that is a link is never followed (and
  never written through), and a `node_modules` the tree already has is left alone.
  """
  @spec link(
          %{required(:node_modules) => String.t(), required(:npm_dir) => String.t()},
          String.t()
        ) ::
          :ok | {:error, String.t()}
  def link(%{node_modules: target, npm_dir: npm_dir}, checkout) do
    with :ok <- safe_relative(npm_dir),
         {:ok, dir} <- ensure_dirs(checkout, npm_dir) do
      link = Path.join(dir, "node_modules")

      case File.lstat(link) do
        {:ok, _} ->
          :ok

        {:error, :enoent} ->
          case File.ln_s(target, link) do
            :ok -> :ok
            {:error, reason} -> {:error, link_error(npm_dir, :file.format_error(reason))}
          end

        {:error, reason} ->
          {:error, link_error(npm_dir, :file.format_error(reason))}
      end
    end
  end

  defp ensure_dirs(checkout, rel) do
    rel
    |> Path.split()
    |> Enum.reject(&(&1 == "."))
    |> Enum.reduce_while({:ok, checkout}, fn part, {:ok, dir} ->
      next = Path.join(dir, part)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} ->
          {:cont, {:ok, next}}

        {:ok, %File.Stat{type: type}} ->
          {:halt, {:error, link_error(part, "#{next} is a #{type}, not a directory")}}

        {:error, :enoent} ->
          case File.mkdir(next) do
            :ok -> {:cont, {:ok, next}}
            {:error, reason} -> {:halt, {:error, link_error(part, :file.format_error(reason))}}
          end

        {:error, reason} ->
          {:halt, {:error, link_error(part, :file.format_error(reason))}}
      end
    end)
  end

  defp link_error(where, why),
    do: "could not link the npm cache's node_modules into #{where}: #{why}"
end
