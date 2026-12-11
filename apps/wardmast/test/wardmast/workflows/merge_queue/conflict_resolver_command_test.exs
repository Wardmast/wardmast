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

defmodule Wardmast.Workflows.MergeQueue.ConflictResolverContainerSessionTest do
  @moduledoc """
  The ticket's failure: a codex/agy conflict pass on a podman (or `auto` ->
  podman) workspace got no container policy (`pass_policy` only knew claude)
  and so an unwrapped argv, which `Sandbox.module(:podman)` refuses. These assert
  the opts that reach `ClaudeSession.start/1` for a real workspace.
  """
  use ExUnit.Case, async: true

  alias Wardmast.Agents.SecurityPolicy
  alias Wardmast.Tasks.{Issue, Workspace}
  alias Wardmast.Worker.ContainerSpawn
  alias Wardmast.Workflows.MergeQueue.ConflictResolver

  defp workspace(sandbox),
    do: %Workspace{config: %{"agent" => %{"security" => %{"sandbox" => sandbox}}}}

  defp context(ws) do
    %{
      workspace: ws,
      repo: "trib/repo",
      task: %Issue{id: "bd-cmd2", title: "t"},
      branch: "feature/no-such-checkout-#{System.unique_integer([:positive])}",
      target_branch: "main"
    }
  end

  defp session_opts(ws, provider, node \\ nil) do
    ConflictResolver.session_opts(self(), "/w", context(ws), %{}, provider, node, [])
  end

  for {label, sandbox} <- [
        podman: %{"backend" => "podman"},
        auto: %{"backend" => "auto", "local_backend" => "podman"}
      ],
      {provider, cli} <- [codex: "/opt/arbiter/cli/codex", gemini: "/opt/arbiter/cli/agy"] do
    test "#{provider} pass on #{label} gets a podman :security, sandbox_wrap and the container CLI" do
      assert {:ok, opts} =
               session_opts(workspace(unquote(Macro.escape(sandbox))), unquote(provider))

      assert %SecurityPolicy{} = policy = Keyword.fetch!(opts, :security)
      assert ContainerSpawn.podman?(policy)
      assert opts[:provider] == Atom.to_string(unquote(provider))
      assert unquote(cli) in opts[:command]
      refute Enum.any?(opts[:command], &(Path.basename(&1) == "claude"))
    end
  end

  test "a node-placed codex pass carries :node and the podman :security" do
    node = %{id: "n1", name: "mesaana"}

    assert {:ok, opts} =
             session_opts(workspace(%{"backend" => "podman"}), :codex, node)

    assert opts[:node] == node
    assert opts[:base_branch] == "main"
    assert ContainerSpawn.podman?(Keyword.fetch!(opts, :security))
    assert "/opt/arbiter/cli/codex" in opts[:command]
  end
end
