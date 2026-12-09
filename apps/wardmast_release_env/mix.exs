defmodule WardmastReleaseEnv.MixProject do
  use Mix.Project

  # The one place `Wardmast.Worker.ReleaseEnv` lives (bd-2oelme).
  #
  # It is its own umbrella app rather than a module inside `:wardmast` because
  # both `:wardmast` (the server) and `:wardmast_cli` (the `arb` escript) must
  # apply the same release-env scrub before spawning `mix`/`elixir`/`claude`,
  # and `:wardmast_cli` cannot depend on `:wardmast` at runtime — it only pulls it
  # in `only: :test` (see apps/wardmast_cli/mix.exs) because the escript would
  # otherwise have to bundle the whole server tree.
  #
  # Deliberately dependency-free: it uses nothing but `System.get_env/0,1`, so
  # adding it to the escript costs one beam file.

  def project do
    [
      app: :wardmast_release_env,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: dialyzer()
    ]
  end

  # Share the umbrella-root PLT — see the root mix.exs `dialyzer/0`.
  defp dialyzer do
    [
      plt_core_path: "../../priv/plts",
      plt_local_path: "../../priv/plts",
      plt_add_apps: [:mix, :eex, :ex_unit],
      ignore_warnings: "../../.dialyzer_ignore.exs",
      list_unused_filters: true,
      flags: [:error_handling, :unknown]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :ssl]]
  end

  defp deps do
    [
      # Static analysis only. No runtime deps, by design (see the note above
      # `project/0`). Mirrors the sibling apps so `mix audit`'s per-app
      # `credo` / `sobelow` / `dialyzer` passes resolve here too.
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false}
    ]
  end
end
