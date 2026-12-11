defmodule Wardmast.Worker.PassPlacementAutoTest do
  @moduledoc """
  A pass (conflict pass, fix pass, fix round) is placed the way an implement run is:
  under `sandbox.backend: auto` placement picks the backend, so a codex conflict pass
  whose checkout is a private clone lands on a node with a free slot instead of
  staying local as `:not_podman`.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Worker.PassPlacement

  setup do
    prev = Application.get_env(:wardmast, :worker_security_policy)

    Application.put_env(:wardmast, :worker_security_policy, %{
      "sandbox" => %{"backend" => "auto"}
    })

    {:ok, 3} = Wardmast.Nodes.set_local_max_workers(3, nil)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:wardmast, :worker_security_policy)
        v -> Application.put_env(:wardmast, :worker_security_policy, v)
      end

      PassPlacement.release("bd-pp-auto")
      Wardmast.Settings.set_nodes_local_max_workers(nil)
    end)

    :ok
  end

  defp node_row do
    %{
      id: "node-mesaana",
      name: "mesaana",
      state: :online,
      health: :ready,
      labels: [],
      workspace_ids: [],
      caps: %{"image" => "registry", "credential_sync" => ["codex"]},
      live: 0,
      max: 2
    }
  end

  defp attrs(clone_path) do
    %{
      task_id: "bd-pp-auto",
      kind: :conflict_pass,
      provider: "codex",
      # What `GitLayout.for_checkout/4` resolves to for a pass on the primary.
      layout: :linked_worktree,
      workspace: %{
        id: "ws-pp-auto",
        config: %{"worker" => %{"placement" => "prefer_remote"}}
      },
      workspace_id: "ws-pp-auto",
      clone_path: clone_path,
      repo: "r"
    }
  end

  test "a codex conflict pass under backend auto is placed on a node with a free slot" do
    assert {:ok, {:node, %{name: "mesaana"}}} =
             PassPlacement.place(attrs(nil),
               placement_opts: [nodes: [node_row()], remote_available?: true]
             )
  end
end
