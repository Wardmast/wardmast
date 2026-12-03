defmodule Wardmast.Test.NoBareAliveStopTest do
  @moduledoc """
  Guard: `if Process.alive?(pid), do: GenServer.stop(pid)` (and the `&&`
  form) is a check-then-act race against a process that may stop itself, and
  fails the test from its `on_exit` with `** (EXIT) no process`. Use
  `Wardmast.Test.ProcessCleanup.stop/3` (`WardmastWeb.Test.ProcessCleanup` in
  wardmast_web) instead.
  """
  use ExUnit.Case, async: true

  @apps_dir Path.expand("../../../..", __DIR__)

  test "no test does a bare Process.alive? + GenServer.stop on the same pid" do
    offenders =
      @apps_dir
      |> Path.join("*/test/**/*.{ex,exs}")
      |> Path.wildcard()
      |> Enum.reject(
        &String.ends_with?(&1, ["no_bare_alive_stop_test.exs", "process_cleanup.ex"])
      )
      |> Enum.flat_map(&offending_lines/1)

    assert offenders == [],
           "bare alive?+GenServer.stop (race with a self-stopping process); use ProcessCleanup.stop/3:\n" <>
             Enum.join(offenders, "\n")
  end

  defp offending_lines(path) do
    lines =
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&String.match?(&1, ~r/^\s*#/))
      |> Enum.with_index(1)

    # Look at each alive? line together with the next 3 lines.
    for {line, n} <- lines,
        String.contains?(line, "Process.alive?("),
        window = lines |> Enum.slice(n - 1, 4) |> Enum.map_join("\n", &elem(&1, 0)),
        Regex.match?(
          ~r/Process\.alive\?\([\w.]+\)\s*(?:,\s*do:|&&)\s*(?:GenServer|Worker)\.stop\(/,
          window
        ) and
          not String.contains?(window, "catch") do
      "#{Path.relative_to(path, @apps_dir)}:#{n}"
    end
  end
end
