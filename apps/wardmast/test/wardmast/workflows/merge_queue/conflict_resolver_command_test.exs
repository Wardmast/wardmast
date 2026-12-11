defmodule Wardmast.Workflows.MergeQueue.ConflictResolverCommandTest do
  @moduledoc """
  A conflict pass routed to a non-Claude provider spawns that provider's own
  CLI with its adapter's argv, and never falls back to a Claude command
  (which `ClaudeSession` would build under a mislabelled provider, making the
  codex/gemini stream parser reject Claude's `system`/`assistant`/`result`
  events).
  """
  # Mutates PATH.
  use ExUnit.Case, async: false

  alias Wardmast.Tasks.Issue
  alias Wardmast.Workflows.MergeQueue.ConflictResolver

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "arbiter-conflict-cmd-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp)
    old_path = System.get_env("PATH") || ""
    System.put_env("PATH", tmp)

    on_exit(fn ->
      System.put_env("PATH", old_path)
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp}
  end

  defp stub(tmp, name) do
    path = Path.join(tmp, name)
    File.write!(path, "#!/bin/sh\nexit 0\n")
    File.chmod!(path, 0o755)
    path
  end

  defp context do
    %{
      workspace: nil,
      repo: "r",
      task: %Issue{id: "bd-cmd1", title: "t"},
      branch: "feature/x",
      target_branch: "main"
    }
  end

  defp build(provider),
    do: ConflictResolver.command_opts([owner: self()], context(), %{}, "/w", provider, [])

  test "a codex-routed pass gets the codex adapter's argv and provider", %{tmp: tmp} do
    codex = stub(tmp, "codex")

    assert {:ok, opts} = build(:codex)
    assert opts[:provider] == "codex"
    assert codex in opts[:command]
    assert "exec" in opts[:command]
    assert "--json" in opts[:command]
    refute "stream-json" in opts[:command]
  end

  test "a gemini-routed pass gets the gemini adapter's argv and provider", %{tmp: tmp} do
    agy = stub(tmp, "agy")
    stub(tmp, "gemini")

    # Bypass policy keeps the argv independent of the host's bwrap / keyring.
    prev = Application.get_env(:wardmast, :worker_security_policy)

    Application.put_env(:wardmast, :worker_security_policy, %{
      "permissions" => %{"mode" => "bypass"}
    })

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:wardmast, :worker_security_policy)
        v -> Application.put_env(:wardmast, :worker_security_policy, v)
      end
    end)

    assert {:ok, opts} = build(:gemini)
    assert opts[:provider] == "gemini"
    assert agy in opts[:command]
    refute Enum.any?(opts[:command], &(Path.basename(&1) == "claude"))
  end

  test "when the codex CLI is missing the pass errors instead of building a claude command" do
    assert {:error, {:agent_argv_failed, :codex, {:executable_not_found, "codex"}}} =
             build(:codex)
  end
end
