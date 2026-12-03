defmodule Wardmast.CrashReporting.Payload do
  @moduledoc """
  Builds allowlist-only AppSignal Public Error API payloads conforming to
  `docs/crash-reporting-schema.md` (v1).
  """

  alias Wardmast.CrashReporting.Sanitizer
  alias Wardmast.CrashReporting.Schema

  @doc """
  Build a sanitized, schema-v1 payload map from a crash event.

  Accepted crash keys:
    * `:reason` — exception struct or exit reason
    * `:stacktrace` — Erlang/Elixir stacktrace list
    * `:timestamp` — Unix epoch seconds (defaults to current time)
  """
  @spec build(map(), keyword()) :: map()
  def build(crash, opts \\ []) when is_map(crash) do
    app_version = Keyword.get_lazy(opts, :app_version, &Wardmast.Version.app_version/0)
    git_sha = Keyword.get_lazy(opts, :git_sha, &Wardmast.Version.git_sha/0)
    install_id = Keyword.get(opts, :install_id) || "unassigned"
    timestamp = Map.get(crash, :timestamp) || System.os_time(:second)
    reason = Map.get(crash, :reason)
    stacktrace = Map.get(crash, :stacktrace, [])

    revision =
      if is_binary(git_sha) and git_sha not in ["", "unknown"] do
        "#{app_version}+#{git_sha}"
      else
        app_version
      end

    {os, arch} = platform()

    %{
      "timestamp" => timestamp,
      "namespace" => "server",
      "revision" => revision,
      "error" => Sanitizer.sanitize_error(reason, stacktrace, opts),
      "tags" => %{
        "schema_version" => Schema.version(),
        "install_id" => install_id,
        "app_version" => app_version,
        "os" => os,
        "arch" => arch,
        "component" => "elixir-server"
      }
    }
  end

  @doc """
  Build a real example payload using the live sanitization and schema pipeline,
  for display on the opt-in screen.
  """
  @spec example(keyword()) :: map()
  def example(opts \\ []) do
    install_id =
      Keyword.get(opts, :install_id) ||
        Wardmast.Settings.crash_reporting_install_id() ||
        "00000000-0000-4000-8000-000000000000"

    sample_crash = %{
      reason: %RuntimeError{message: "upstream request timed out (token [REDACTED])"},
      stacktrace: [
        {Wardmast.ExampleWorker, :handle_call, 3,
         [file: ~c"apps/wardmast/lib/wardmast/example_worker.ex", line: 42]}
      ],
      timestamp: System.os_time(:second)
    }

    build(sample_crash, Keyword.put(opts, :install_id, install_id))
  end

  defp platform do
    os =
      case :os.type() do
        {:unix, :darwin} -> "macos"
        {:unix, name} -> Atom.to_string(name)
        {:win32, _} -> "windows"
        {family, _} -> Atom.to_string(family)
      end

    arch =
      :erlang.system_info(:system_architecture)
      |> List.to_string()
      |> String.split("-")
      |> List.first()
      |> normalize_arch()

    {os, arch}
  end

  defp normalize_arch("amd64"), do: "x86_64"
  defp normalize_arch("arm64"), do: "aarch64"
  defp normalize_arch(other) when is_binary(other) and other != "", do: other
  defp normalize_arch(_), do: "unknown"
end
