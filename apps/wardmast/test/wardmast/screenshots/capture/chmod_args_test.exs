defmodule Wardmast.Screenshots.Capture.ChmodArgsTest do
  use ExUnit.Case, async: true

  # BSD chmod (macOS) reads a `--` after the mode as a file name and fails; every path passed
  # to chmod here is absolute, so the separator is unnecessary.
  @files ~w(deps_cache.ex npm_cache.ex workdir.ex seed_kit.ex)

  for file <- @files do
    test "#{file}: no chmod call passes `--` after the mode" do
      src =
        File.read!(
          Path.join([__DIR__, "../../../../lib/wardmast/screenshots/capture", unquote(file)])
        )

      chmods = Regex.scan(~r/cmd\("chmod",\s*\[[^\]]*\]/, src)
      assert chmods != []
      for [call] <- chmods, do: refute(call =~ ~s("--"), "chmod call passes --: #{call}")
    end
  end
end
