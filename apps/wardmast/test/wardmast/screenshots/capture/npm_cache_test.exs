defmodule Wardmast.Screenshots.Capture.NpmCacheTest do
  @moduledoc """
  The capture's offline npm cache (bd-ms5777, `deps.npm`): the lockfile it trusts (a default-branch
  commit's `<npm_dir>/package-lock.json`, never the head's), the seed that runs `npm ci` from it
  through the sandbox's network-on command, the cache keyed by the lockfile's hash, and how a boot
  gets it (read-only in `box.cache_dirs`, `node_modules` linked into the app's asset directory,
  `NODE_PATH` and `SCREENSHOT_NODE_MODULES` set).

  Runs under `CaptureHostSandbox` (no isolation, test support) with a stand-in `npm` on the seed's
  PATH: no host needs Node for this. The seed's real command is what runs, so the argv and the
  directory it ran in are the ones a real `npm` would get.
  """

  use ExUnit.Case, async: false

  alias Wardmast.Screenshots.Capture.NpmCache
  alias Wardmast.Test.CaptureHostSandbox

  @moduletag :tmp_dir

  # The cache is published read-only (a real `node_modules` has no write bit to give a boot): make
  # it removable again, or the next run cannot clear its tmp dir.
  setup %{tmp_dir: dir} do
    on_exit(fn -> System.cmd("chmod", ["-R", "u+rwX", dir]) end)
  end

  @lock1 ~s({"lockfileVersion": 3, "packages": {"": {}, "node_modules/daisyui": {"version": "5.0.0"}}}\n)
  @lock2 ~s({"lockfileVersion": 3, "packages": {"": {}, "node_modules/daisyui": {"version": "5.1.0"}}}\n)
  @package ~s({"name": "assets", "dependencies": {"daisyui": "^5"}}\n)

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir] ++ args, stderr_to_stdout: true)
    String.trim(out)
  end

  defp commit!(repo, files, message) do
    Enum.each(files, fn
      {path, :delete} ->
        File.rm!(Path.join(repo, path))

      {path, body} ->
        File.mkdir_p!(Path.dirname(Path.join(repo, path)))
        File.write!(Path.join(repo, path), body)
    end)

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", message])
    git!(repo, ["rev-parse", "HEAD"])
  end

  defp repo!(dir) do
    repo = Path.join(dir, "repo")
    forge = Path.join(dir, "forge.git")
    File.mkdir_p!(repo)
    git!(dir, ["init", "-q", "--bare", "-b", "main", forge])
    git!(dir, ["init", "-q", "-b", "main", repo])
    git!(repo, ["config", "user.email", "t@example.com"])
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["remote", "add", "origin", forge])
    repo
  end

  # main (pushed to origin): base (lock L1); the branch: head.
  defp branch!(dir, head_files, base_files \\ %{}) do
    repo = repo!(dir)

    base_files =
      Map.merge(
        %{
          "web/page.txt" => "v1",
          "assets/package.json" => @package,
          "assets/package-lock.json" => @lock1
        },
        base_files
      )

    base = commit!(repo, base_files, "base")
    git!(repo, ["push", "-q", "origin", "main"])
    git!(repo, ["checkout", "-q", "-b", "feature"])
    head = commit!(repo, Map.merge(%{"web/page.txt" => "v2"}, head_files), "head")
    {repo, base, head}
  end

  # A stand-in `npm`: records where it ran and what it was asked, and installs one package.
  defp fake_npm!(dir) do
    bin = Path.join(dir, "fake-bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "npm"), """
    #!/bin/sh
    echo "$PWD|$*|scripts=$ARB_NPM_SCRIPTS|dir=$ARB_NPM_DIR" >> "$NPM_LOG"
    test -f package-lock.json || { echo "no package-lock.json in $PWD" >&2; exit 1; }
    mkdir -p node_modules/daisyui
    cp package-lock.json node_modules/daisyui/lock-it-was-installed-from.json
    mkdir -p node_modules/.bin
    """)

    File.chmod!(Path.join(bin, "npm"), 0o755)
    bin
  end

  defp input(repo, base, head, bin, extra \\ %{}) do
    Map.merge(
      %{
        task_id: "bd-npm",
        repo_path: repo,
        base_sha: base,
        head_sha: head,
        default_branch: "main",
        sandbox: CaptureHostSandbox,
        readonly_paths: [bin],
        seed_env: [{"PATH", bin <> ":/usr/bin:/bin"}],
        npm_dir: "assets",
        npm_scripts: false,
        timeout_s: 120
      },
      extra
    )
  end

  # The probe stands in for `node` (not installed on every host): the four facts the key needs.
  @probe ["sh", "-c", "echo node=v22.1.0; echo platform=linux; echo arch=x64; echo abi=127"]

  defp opts(dir, extra \\ []) do
    log = Path.join(dir, "npm.log")

    Keyword.merge(
      [root: Path.join(dir, "npm-root"), probe_argv: @probe, seed_env: [{"NPM_LOG", log}]],
      extra
    )
  end

  defp log(dir), do: Path.join(dir, "npm.log")

  describe "plan: the lockfile is <npm_dir>/package-lock.json, default-branch only" do
    setup %{tmp_dir: dir}, do: %{bin: fake_npm!(dir)}

    test "an unchanged lockfile is trusted, with no second source", %{tmp_dir: dir, bin: bin} do
      {repo, base, head} = branch!(dir, %{})
      assert {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert cache.before == nil
    end

    test "a head that edits the lockfile is skipped (deps_changed), and nothing is installed", %{
      tmp_dir: dir,
      bin: bin
    } do
      {repo, base, head} = branch!(dir, %{"assets/package-lock.json" => @lock2})

      assert {:skip, reason} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert reason =~ "edits assets/package-lock.json"
      assert reason =~ "default branch"
      refute File.exists?(log(dir))
    end

    test "a head that deletes it is skipped", %{tmp_dir: dir, bin: bin} do
      {repo, base, head} = branch!(dir, %{"assets/package-lock.json" => :delete})
      assert {:skip, reason} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert reason =~ "deletes assets/package-lock.json"
    end

    test "a head that adds one the default branch never had is skipped", %{tmp_dir: dir, bin: bin} do
      repo = repo!(dir)
      base = commit!(repo, %{"web/page.txt" => "v1", "assets/package.json" => @package}, "base")
      git!(repo, ["push", "-q", "origin", "main"])
      git!(repo, ["checkout", "-q", "-b", "feature"])
      head = commit!(repo, %{"assets/package-lock.json" => @lock1}, "head adds a lockfile")

      assert {:skip, reason} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert reason =~ "adds a assets/package-lock.json"
    end

    test "no lockfile at either commit: nothing to cache", %{tmp_dir: dir, bin: bin} do
      repo = repo!(dir)
      base = commit!(repo, %{"web/page.txt" => "v1"}, "base")
      git!(repo, ["push", "-q", "origin", "main"])
      git!(repo, ["checkout", "-q", "-b", "feature"])
      head = commit!(repo, %{"web/page.txt" => "v2"}, "head")

      assert {:ok, nil} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      refute File.exists?(log(dir))
    end

    test "only the npm_dir's lockfile counts: another lockfile changing does not matter", %{
      tmp_dir: dir,
      bin: bin
    } do
      {repo, base, head} = branch!(dir, %{"mix.lock" => "%{lock: 2}\n"})
      assert {:ok, %{}} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
    end

    test "npm_dir \".\" is the repo root's package-lock.json", %{tmp_dir: dir, bin: bin} do
      {repo, base, head} =
        branch!(dir, %{}, %{"package.json" => @package, "package-lock.json" => @lock1})

      assert {:ok, cache} =
               NpmCache.prepare(input(repo, base, head, bin, %{npm_dir: "."}), opts(dir))

      assert File.regular?(
               Path.join(cache.node_modules, "daisyui/lock-it-was-installed-from.json")
             )
    end

    test "a path out of the tree is refused", %{tmp_dir: dir, bin: bin} do
      {repo, base, head} = branch!(dir, %{})

      assert {:error, message} =
               NpmCache.prepare(input(repo, base, head, bin, %{npm_dir: "../x"}), opts(dir))

      assert message =~ "npm_dir"
    end
  end

  describe "prepare/2: the seed" do
    test "runs `npm ci --ignore-scripts` from the lockfile, in the npm_dir of the trusted tree, with the network on",
         %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})
      assert {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))

      # Through the sandbox's network-on command, not the capture's `command/3`.
      assert_received {:fetch_command, ["sh", "-c", script], box}
      assert script =~ "npm ci --ignore-scripts"
      assert box.checkout =~ Path.join(dir, "npm-root")
      refute Map.has_key?(box, :cache_dirs)

      [line] = File.read!(log(dir)) |> String.split("\n", trim: true)
      [pwd, args, scripts, npm_dir] = String.split(line, "|")
      # The merge-base's tree (v1 checkout), in its assets directory.
      assert pwd == Path.join(box.checkout, "assets")
      assert args =~ "ci --ignore-scripts"
      assert scripts == "scripts=0"
      assert npm_dir == "dir=assets"

      # What `npm ci` made is the cache; it was installed from the lockfile the trusted tree had.
      assert File.read!(Path.join(cache.node_modules, "daisyui/lock-it-was-installed-from.json")) ==
               @lock1

      assert File.regular?(Path.join(cache.dir, ".complete"))
      assert Path.dirname(cache.dir) == Path.join(dir, "npm-root")
    end

    test "the seed never ran the head's tree: a worker's package.json is not what npm ran in",
         %{tmp_dir: dir} do
      bin = fake_npm!(dir)

      {repo, base, head} =
        branch!(dir, %{"assets/package.json" => ~s({"scripts": {"preinstall": "curl evil"}})})

      assert {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert cache
      assert {_, 0} = System.cmd("git", ["-C", repo, "cat-file", "-e", head])

      # The seed read package.json from the default branch's own commit.
      assert_received {:fetch_command, _, box}

      refute File.exists?(Path.join(box.checkout, "assets/package.json")) and
               File.read!(Path.join(box.checkout, "assets/package.json")) =~ "curl evil"
    end

    test "is keyed by the lockfile's hash and reused: a second capture does not seed", %{
      tmp_dir: dir
    } do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})

      assert {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      hash = :crypto.hash(:sha256, @lock1) |> Base.encode16(case: :lower)
      assert Path.basename(cache.dir) =~ binary_part(hash, 0, 12)

      assert {:ok, ^cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert File.read!(log(dir)) |> String.split("\n", trim: true) |> length() == 1

      # Nothing of the seed's work is left beside the cache.
      assert Enum.reject(File.ls!(Path.join(dir, "npm-root")), &(&1 == "repos")) == [
               Path.basename(cache.dir)
             ]
    end

    test "a changed lockfile (main bumped it) gets a new cache; the merge-base keeps its own", %{
      tmp_dir: dir
    } do
      bin = fake_npm!(dir)
      {repo, base, _head} = branch!(dir, %{})
      {:ok, old} = NpmCache.prepare(input(repo, base, base, bin), opts(dir))

      git!(repo, ["checkout", "-q", "main"])
      commit!(repo, %{"assets/package-lock.json" => @lock2}, "main bumps daisyui")
      git!(repo, ["push", "-q", "origin", "main"])
      git!(repo, ["checkout", "-q", "feature"])
      git!(repo, ["merge", "-q", "--no-edit", "main"])
      head = git!(repo, ["rev-parse", "HEAD"])

      # The head carries main's current lock, the merge-base the older one: two caches.
      assert {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert cache.dir != old.dir
      assert %{before: before} = cache
      assert before.dir == old.dir

      assert File.read!(Path.join(cache.node_modules, "daisyui/lock-it-was-installed-from.json")) ==
               @lock2

      assert File.read!(Path.join(before.node_modules, "daisyui/lock-it-was-installed-from.json")) ==
               @lock1

      # The first was already there: only one new seed.
      assert File.read!(log(dir)) |> String.split("\n", trim: true) |> length() == 2
    end

    test "npm_scripts: true runs the lifecycle scripts and is a cache of its own", %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})

      assert {:ok, plain} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))

      assert {:ok, scripts} =
               NpmCache.prepare(input(repo, base, head, bin, %{npm_scripts: true}), opts(dir))

      assert scripts.dir != plain.dir

      assert_received {:fetch_command, _, _}
      assert_received {:fetch_command, ["sh", "-c", script], _}
      assert script =~ "npm ci"

      lines = File.read!(log(dir)) |> String.split("\n", trim: true)
      assert List.last(lines) =~ "scripts=1"
      refute List.last(lines) =~ "--ignore-scripts"
    end

    test "a toolchain that differs is a cache of its own", %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})
      assert {:ok, a} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))

      other = ["sh", "-c", "echo node=v24.0.0; echo platform=linux; echo arch=x64; echo abi=137"]

      assert {:ok, b} =
               NpmCache.prepare(input(repo, base, head, bin), opts(dir, probe_argv: other))

      assert a.dir != b.dir
    end

    test "a failing npm leaves no cache and says why", %{tmp_dir: dir} do
      bin = fake_npm!(dir)

      File.write!(
        Path.join(bin, "npm"),
        "#!/bin/sh\necho 'E404 not found: daisyui' >&2\nexit 1\n"
      )

      {repo, base, head} = branch!(dir, %{})

      assert {:error, message} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert message =~ "npm"
      assert message =~ "E404"
      assert Enum.reject(File.ls!(Path.join(dir, "npm-root")), &(&1 == "repos")) == []
    end

    test "a seed that leaves node_modules as a link is refused", %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      File.write!(Path.join(bin, "npm"), "#!/bin/sh\nln -s /etc node_modules\n")
      {repo, base, head} = branch!(dir, %{})

      assert {:error, message} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      assert message =~ "node_modules"
    end

    test "the seed's environment is built from nothing (plus the config's own values)", %{
      tmp_dir: dir
    } do
      System.put_env("ARB_NPM_TEST_SECRET", "hunter2")
      on_exit(fn -> System.delete_env("ARB_NPM_TEST_SECRET") end)
      bin = fake_npm!(dir)
      seen = log(dir) <> ".env"

      File.write!(
        Path.join(bin, "npm"),
        "#!/bin/sh\nenv > \"$NPM_LOG.env\"\nmkdir -p node_modules\n"
      )

      {repo, base, head} = branch!(dir, %{})

      assert {:ok, _} =
               NpmCache.prepare(
                 input(repo, base, head, bin, %{
                   seed_env: [{"PATH", bin <> ":/usr/bin:/bin"}, {"FOO", "bar"}]
                 }),
                 opts(dir)
               )

      env = File.read!(seen)
      refute env =~ "hunter2"
      assert env =~ ~r/^FOO=bar$/m
      assert env =~ ~r/^ARB_NPM_DIR=assets$/m
    end
  end

  describe "what a boot gets" do
    setup %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})
      {:ok, cache} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))
      checkout = Path.join(dir, "checkout")
      File.mkdir_p!(checkout)
      %{cache: cache, checkout: checkout}
    end

    test "the cache names its node_modules in NODE_PATH and SCREENSHOT_NODE_MODULES", %{
      cache: cache
    } do
      env = Map.new(cache.env)
      assert env["NODE_PATH"] == cache.node_modules
      assert env["SCREENSHOT_NODE_MODULES"] == cache.node_modules
      assert cache.node_modules == Path.join(cache.dir, "node_modules")
      # Every name it sets is one the config refuses in `env` (Config.npm_env_names/0).
      assert Map.keys(env) -- Wardmast.Screenshots.Config.npm_env_names() == []
    end

    test "link/2 puts node_modules in the app's asset directory, pointing at the cache", %{
      cache: cache,
      checkout: checkout
    } do
      assert :ok = NpmCache.link(cache, checkout)
      link = Path.join(checkout, "assets/node_modules")
      assert {:ok, target} = File.read_link(link)
      assert target == cache.node_modules
      assert File.regular?(Path.join(link, "daisyui/lock-it-was-installed-from.json"))
      # Idempotent.
      assert :ok = NpmCache.link(cache, checkout)
    end

    test "the cache is read-only to the boot's own user: nothing writes into it through the link",
         %{cache: cache, checkout: checkout} do
      assert :ok = NpmCache.link(cache, checkout)
      {mode_dir, _} = {File.stat!(cache.node_modules).mode, nil}
      # Published without write bits anywhere in it.
      assert Bitwise.band(mode_dir, 0o222) == 0
    end

    test "an asset directory that is a link is never followed", %{
      cache: cache,
      checkout: checkout,
      tmp_dir: dir
    } do
      victim = Path.join(dir, "victim")
      File.mkdir_p!(victim)
      File.ln_s!(victim, Path.join(checkout, "assets"))

      assert {:error, message} = NpmCache.link(cache, checkout)
      assert message =~ "assets"
      assert File.ls!(victim) == []
    end

    test "a node_modules the tree already has is left alone", %{cache: cache, checkout: checkout} do
      File.mkdir_p!(Path.join(checkout, "assets/node_modules/own"))
      assert :ok = NpmCache.link(cache, checkout)
      assert File.dir?(Path.join(checkout, "assets/node_modules/own"))
      assert {:error, _} = File.read_link(Path.join(checkout, "assets/node_modules"))
    end
  end

  describe "prune" do
    test "a cache nobody used for keep_days goes after the next seed", %{tmp_dir: dir} do
      bin = fake_npm!(dir)
      {repo, base, head} = branch!(dir, %{})
      {:ok, old} = NpmCache.prepare(input(repo, base, head, bin), opts(dir))

      long_ago = System.os_time(:second) - 30 * 86_400
      File.touch!(Path.join(old.dir, ".complete"), long_ago)

      git!(repo, ["checkout", "-q", "main"])
      commit!(repo, %{"assets/package-lock.json" => @lock2}, "main bumps")
      git!(repo, ["push", "-q", "origin", "main"])
      git!(repo, ["checkout", "-q", "feature"])
      git!(repo, ["merge", "-q", "--no-edit", "main"])
      new_head = git!(repo, ["rev-parse", "HEAD"])

      assert {:ok, fresh} =
               NpmCache.prepare(input(repo, new_head, new_head, bin), opts(dir, keep_days: 14))

      refute File.exists?(old.dir)
      assert File.dir?(fresh.dir)
    end
  end
end
