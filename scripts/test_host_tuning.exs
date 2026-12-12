# Shared by the wardmast, wardmast_web and wardmast_cli test helpers (bd-datu4q),
# via
#
#     tuning = "../../../scripts/test_host_tuning.exs" |> Path.expand(__DIR__) |> Code.eval_file() |> elem(0)
#     tuning.normalize_tmpdir.(System.get_env(), :os.type())   # FIRST, before any System.tmp_dir!/0
#     ExUnit.start(tuning.ex_unit_opts.(System.get_env(), :os.type()) ++ ...)
#
# Evaluates to a map of two functions. Both are no-ops on a plain Linux host; they
# apply on darwin (the macOS smoke job, .github/workflows/macos.yml) and wherever
# `WARDMAST_TEST_EXCLUDE_LINUX=1` reproduces that subset.
#
#   * `normalize_tmpdir.(env, os_type)`: on macOS `$TMPDIR` is
#     `/var/folders/...`, and `/var` is a symlink to `/private/var`. `git`,
#     `getcwd(3)` and a child's `$PWD` all report the *real* path, so every test
#     that builds a fixture under `System.tmp_dir!/0` and then compares it with
#     what git or a spawned process prints fails on a `/private` prefix. Replacing
#     `$TMPDIR` with its real path makes the two spellings the same string.
#     Returns the (possibly rewritten) tmp dir.
#
#   * `ex_unit_opts.(env, os_type)`: `ExUnit.start/1` options. The default
#     `assert_receive_timeout` is 100 ms, which LiveView's `render_async/2` and
#     friends also read; a shared 3-core macOS runner misses it on the first
#     async read. 1 s is still a bound (a test that never gets its message fails
#     in 1 s), it just stops a slow runner from reading as a regression. Also
#     `max_cases: System.schedulers_online()` (half ExUnit's default; see `max_cases`
#     below) unless `ARB_TEST_MAX_CASES` / a worker session already chose one.
#
# Anonymous functions in a map rather than a module for the same reason as
# test_max_cases.exs: an umbrella-root `mix test` loads every helper into one VM.
# bd-bdlpk9: ExUnit defaults `max_cases` to 2x the schedulers, which is 6 concurrent
# async cases on a 3-core macOS runner. Three macOS smoke runs in a row failed on
# different tests that hold a hand-written wall-clock budget (a 20 ms heartbeat, a
# 2 s `assert_receive`, a 500-poll cap), each a victim of a starved scheduler rather
# than a bug. One case per scheduler keeps the suite parallel but leaves headroom.
# Skipped when `ARB_TEST_MAX_CASES` or a worker session sets it: test_max_cases.exs
# owns those, and a second `max_cases:` key would be ambiguous.
max_cases = fn env ->
  if Map.get(env, "ARB_TEST_MAX_CASES") in [nil, ""] and
       Map.get(env, "ARB_WORKER_BEAD_ID") in [nil, ""],
     do: [max_cases: System.schedulers_online()],
     else: []
end

host_tuned? = fn env, os_type ->
  Map.get(env, "WARDMAST_TEST_EXCLUDE_LINUX") in ["1", "true"] or
    match?({:unix, :darwin}, os_type)
end

%{
  normalize_tmpdir: fn env, os_type ->
    tmp = System.tmp_dir!()

    if host_tuned?.(env, os_type) do
      # `getcwd(3)` after a chdir is the physical path, symlinks resolved.
      real =
        try do
          File.cd!(tmp, fn -> File.cwd!() end)
        rescue
          File.Error -> tmp
        end

      System.put_env("TMPDIR", real)
      real
    else
      tmp
    end
  end,
  ex_unit_opts: fn env, os_type ->
    if host_tuned?.(env, os_type) do
      [assert_receive_timeout: 1_000] ++ max_cases.(env)
    else
      []
    end
  end
}
