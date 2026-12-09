defmodule Wardmast.Umbrella.MixProject do
  use Mix.Project

  @version (case System.get_env("RELEASE_VERSION") do
              v when is_binary(v) and byte_size(v) > 0 ->
                v |> String.trim() |> String.trim_leading("v")

              _ ->
                case System.cmd("git", ["describe", "--tags", "--abbrev=0"],
                       stderr_to_stdout: true
                     ) do
                  {tag, 0} -> tag |> String.trim() |> String.trim_leading("v")
                  _ -> "0.0.0"
                end
            end)

  def project do
    [
      apps_path: "apps",
      version: @version,
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      listeners: [Phoenix.CodeReloader],
      releases: releases(),
      dialyzer: dialyzer(),
      hex: hex()
    ]
  end

  # Dated 2026-12-09: advisories acknowledged as not affecting Wardmast where no
  # upstream fixed release exists yet. Remove each entry once a patched release
  # lands or the dependency is replaced.
  defp hex do
    [
      ignore_advisories: [
        # cloak 1.1.4 (latest release; no patched version available as of 2026-12-09):
        # EEF-CVE-2026-95105 (HIGH) — Cloak.Ciphers.AES.CTR and
        # Cloak.Ciphers.Deprecated.AES.CTR lack ciphertext authentication.
        # Wardmast.Vault configures Cloak.Ciphers.AES.GCM exclusively and never
        # registers an AES.CTR cipher.
        "EEF-CVE-2026-95105"
      ]
    ]
  end

  # ONE PLT for the whole umbrella.
  #
  # dialyxir defaults `plt_core_path`/`plt_local_path` to the *current*
  # project's build directory. In an umbrella that means `mix dialyzer` run
  # from apps/wardmast, apps/wardmast_web and apps/wardmast_cli would each build
  # and maintain a separate copy of the same multi-minute PLT — three PLTs
  # covering an almost identical dependency tree, none of them reused. Pinning
  # both paths to a single umbrella-root directory (each child app points at
  # `../../priv/plts`) makes the first build pay the cost once and every
  # subsequent run — from the root or from any child app — reuse it.
  #
  # The canonical invocation is `mix dialyzer` from the umbrella root:
  # dialyxir walks every child app's ebin, so one run covers all three.
  # Running it from inside a child app works and reuses the same PLT
  # (dialyxir even refuses to build one there — "In an Umbrella child, not
  # checking PLT..."), but it only analyses that app, so the other apps'
  # entries in .dialyzer_ignore.exs match nothing and `list_unused_filters`
  # reports them as unnecessary skips. That is an artifact of the narrower
  # scope, not a stale baseline — `mix audit` and CI both run from the root.
  def dialyzer do
    [
      plt_core_path: "priv/plts",
      plt_local_path: "priv/plts",
      # :mix and :eex are build/runtime-optional apps that lib/mix/tasks and
      # wardmast_cli's escript templates reference; without them dialyzer
      # reports unknown_function for every Mix.* and EEx.* call.
      plt_add_apps: [:mix, :eex, :ex_unit],
      ignore_warnings: ".dialyzer_ignore.exs",
      # Fail the run if an ignore entry stops matching, so stale suppressions
      # get deleted instead of silently masking a future warning.
      list_unused_filters: true,
      flags: [:error_handling, :unknown]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  defp releases do
    [
      wardmast: [
        applications: [wardmast: :permanent, wardmast_web: :permanent],
        include_executables_for: [:unix],
        version: @version,
        steps: [
          :assemble,
          &restrict_cookie/1,
          &ship_no_dot_erlang_boot/1,
          &vendor_capture_runner/1,
          &bundle_fips_provider/1
        ]
      ]
    ]
  end

  # bd-51m9ba: Mix writes releases/COOKIE world-readable. The release never
  # uses it (rel/env.sh.eex exports a per-install cookie from
  # <data-home>/release.cookie instead, because this file ships inside the
  # published tarball), but it is still an Erlang cookie, so it leaves the
  # build owner-only. env.sh re-tightens it on every start too.
  defp restrict_cookie(release) do
    File.chmod!(Path.join(release.path, "releases/COOKIE"), 0o600)
    release
  end

  # bd-71t1wd: the host capture runner (priv/capture/runner.mjs) needs `playwright-core`, which
  # only worker images baked in. Install the lockfile-pinned copy (pure JS, no browser download)
  # into the release's own priv/capture so a fresh install can capture without a manual `npm ci`.
  # ARB_SKIP_CAPTURE_VENDOR=1 skips it (no npm on the build box); the doctor then reports it.
  defp vendor_capture_runner(release) do
    if System.get_env("ARB_SKIP_CAPTURE_VENDOR") == "1" do
      release
    else
      dir = Path.join([release.path, "lib", "wardmast-#{release.version}", "priv", "capture"])

      npm =
        System.find_executable("npm") ||
          Mix.raise(
            "npm not found: needed to vendor playwright-core into priv/capture (install node >= 22, " <>
              "or set ARB_SKIP_CAPTURE_VENDOR=1 to ship without it, which breaks host capture)"
          )

      case System.cmd(
             npm,
             [
               "ci",
               "--omit=dev",
               "--ignore-scripts",
               "--no-bin-links",
               "--no-audit",
               "--no-fund"
             ],
             cd: dir,
             stderr_to_stdout: true
           ) do
        {_, 0} -> release
        {out, code} -> Mix.raise("vendoring playwright-core failed (npm ci exit #{code}): #{out}")
      end
    end
  end

  # bd-d5mg29: an escript boots `no_dot_erlang` from <release>/bin, which a
  # bare release does not ship, so `ward` died on any box without a system
  # Erlang. start_clean.boot is that boot script (it needs the RELEASE_LIB
  # boot var, which the bin/ward launcher sets).
  defp ship_no_dot_erlang_boot(release) do
    File.cp!(
      Path.join([release.path, "releases", release.version, "start_clean.boot"]),
      Path.join([release.path, "bin", "no_dot_erlang.boot"])
    )

    release
  end

  # BND-7: when WARDMAST_FIPS_BUILD=1, bundle the OpenSSL 3 FIPS provider
  # (`fips.so`) and its flattened config (`openssl.cnf` + `fipsmodule.cnf`)
  # from the build OTP's OpenSSL prefix so the release tarball is relocatable.
  # Standard (non-FIPS) releases leave WARDMAST_FIPS_BUILD unset and stay
  # completely unchanged.
  defp bundle_fips_provider(release) do
    if System.get_env("WARDMAST_FIPS_BUILD") == "1" do
      ssl_root =
        System.get_env("WARDMAST_FIPS_OPENSSL_DIR") ||
          Path.expand("../../openssl", :code.root_dir())

      fips_so_src = Path.join([ssl_root, "lib", "ossl-modules", "fips.so"])
      openssl_cnf_src = Path.join([ssl_root, "ssl", "openssl-fips.cnf"])
      fipsmodule_cnf_src = Path.join([ssl_root, "ssl", "fipsmodule.cnf"])

      for path <- [fips_so_src, openssl_cnf_src, fipsmodule_cnf_src] do
        unless File.regular?(path) do
          Mix.raise(
            "WARDMAST_FIPS_BUILD=1 requires #{path}, built by `scripts/build-release-otp.sh --fips`"
          )
        end
      end

      out_dir = Path.join(release.path, "openssl")
      modules_dir = Path.join(out_dir, "ossl-modules")
      File.mkdir_p!(modules_dir)

      fips_so_dst = Path.join(modules_dir, "fips.so")
      openssl_cnf_dst = Path.join(out_dir, "openssl.cnf")
      fipsmodule_cnf_dst = Path.join(out_dir, "fipsmodule.cnf")

      File.cp!(fips_so_src, fips_so_dst)
      File.chmod!(fips_so_dst, 0o755)
      File.cp!(openssl_cnf_src, openssl_cnf_dst)
      File.chmod!(openssl_cnf_dst, 0o644)
      File.cp!(fipsmodule_cnf_src, fipsmodule_cnf_dst)
      File.chmod!(fipsmodule_cnf_dst, 0o644)
    end

    release
  end

  # Dependencies can be Hex packages:
  #
  #   {:mydep, "~> 0.3.0"}
  #
  # Or git/path repositories:
  #
  #   {:mydep, git: "https://github.com/elixir-lang/mydep.git", tag: "0.1.0"}
  #
  # Type "mix help deps" for more examples and options.
  #
  # Dependencies listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp deps do
    [
      # Required to run "mix format" on ~H/.heex files from the umbrella root
      {:phoenix_live_view, ">= 0.0.0"},

      # Static analysis / security scanning — see `mix audit` below and
      # .github/workflows/ci.yml. Declared here (as well as in each child app)
      # so `mix credo`, `mix dialyzer` and `mix sobelow` resolve when run from
      # the umbrella root, which is the only place the umbrella-wide dialyzer
      # PLT config lives.
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  #
  # Aliases listed here are available only for this project
  # and cannot be accessed from applications inside the apps/ folder.
  defp aliases do
    [
      # run `mix setup` in all child apps
      setup: ["cmd mix setup"],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"],
      # bd-2oelme: `:wardmast`'s "test" alias runs `ecto.create`/`ecto.migrate`
      # against the shared, pool_size: 1 sandboxed `Wardmast.Repo` (see
      # config/test.exs). `Ecto.Migrator.with_repo/3` hangs forever on its
      # connection checkout — shed only after ~45s per DBConnection's
      # queue_target/queue_interval — if ANY other umbrella child app has
      # already recursed through `Mix.Project.in_project/4` in this same VM
      # first (reproduced with `:wardmast_release_env`, whose test suite
      # doesn't touch Ecto at all — the mere prior recursion is enough).
      # `:wardmast` used to always run first because it sorted first
      # alphabetically with no in-umbrella deps forcing otherwise; adding
      # `:wardmast_release_env` (which `:wardmast` now depends on) changed the
      # topological recursion order and put something ahead of it for the
      # first time. Pin `:wardmast` to run first explicitly rather than rely
      # on incidental ordering again.
      test: [
        "do --app wardmast test",
        "do --app wardmast_cli --app wardmast_release_env --app wardmast_web test"
      ],
      # Static analysis + security scan. Mirrors the `mix audit` alias the
      # sibling codebases (app, my-app) run. Ordered cheapest-first so a
      # formatting slip fails in seconds rather than after dialyzer's PLT work.
      # `format --check-formatted` (not `format`) deliberately: audit reports,
      # it never rewrites. `hex.audit` runs first — before `format` loads the
      # `Phoenix.LiveView.HTMLFormatter` plugin (which compiles/loads deps and
      # prunes archive paths, hiding `hex.audit` unless `:hex` is in
      # `:extra_applications`).
      audit: [
        "hex.audit",
        "deps.unlock --check-unused",
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        # Sobelow refuses to scan an umbrella root ("each application should
        # be scanned separately"), so it runs once per app against that app's
        # own .sobelow-conf. `cmd` shells out rather than invoking the Mix
        # task once per app, because Mix runs a given task once per session and
        # every invocation after the first would silently no-op.
        "cmd mix sobelow --config",
        "dialyzer"
      ]
    ]
  end
end
