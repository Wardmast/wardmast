defmodule Wardmast.Doctrine.OverlayTest do
  @moduledoc """
  bd-bz5tbn (HC T8) — a per-installation overlay of extra coordinator
  instructions, appended to the bundled doctrine, with an optional
  per-workspace override. The bundled part stays installation-agnostic
  (`Wardmast.DoctrineTest`'s denylist); the overlay is the customer's own text
  and is deliberately outside that test.
  """
  use Wardmast.DataCase, async: false

  alias Wardmast.Doctrine.Overlay
  alias Wardmast.Sessions.Instructions
  alias Wardmast.Sessions.Session
  alias Wardmast.Settings
  alias Wardmast.Settings.Registry
  alias Wardmast.Tasks.Workspace

  @key "coordinator.instructions"

  defp session(overrides \\ []) do
    struct!(
      %Session{
        id: "sess1234",
        cwd: "/srv/example/sessions/sess1234/workspace",
        workspace_id: nil,
        can_dispatch: false
      },
      overrides
    )
  end

  defp render(opts \\ []), do: Instructions.render(session(), opts)

  setup do
    on_exit(fn -> Settings.set_coordinator_instructions(nil) end)
    :ok
  end

  test "with no overlay set, the rendered doctrine is unchanged" do
    baseline = render(overlay: nil)
    assert render() == baseline
    refute baseline =~ "Installation instructions"
  end

  test "an installation overlay is appended after the bundled doctrine" do
    {:ok, _} = Registry.put(@key, "Always page the on-call before filing P0s.")
    out = render()

    assert out =~ "Always page the on-call before filing P0s."
    assert out =~ "Installation instructions"
    {overlay_at, _} = :binary.match(out, "Always page the on-call")
    {process_at, _} = :binary.match(out, "## Process discipline")
    assert overlay_at > process_at
  end

  test "the overlay is denylist-exempt: customer text may name anything" do
    {:ok, _} = Registry.put(@key, "Ask ryan in /home/ryan/dev about vstim.")
    assert render() =~ "/home/ryan/dev"
  end

  test "a workspace override replaces the installation overlay for that workspace" do
    {:ok, _} = Registry.put(@key, "INSTALL-LEVEL")
    ws = %Workspace{id: "ws-1", config: %{"coordinator" => %{"instructions" => "WS-LEVEL"}}}

    assert Overlay.resolve(ws) == "WS-LEVEL"
    assert Overlay.resolve(nil) == "INSTALL-LEVEL"

    out = render(overlay: Overlay.resolve(ws))
    assert out =~ "WS-LEVEL"
    refute out =~ "INSTALL-LEVEL"
  end

  test "a workspace without an override falls back to the installation overlay" do
    {:ok, _} = Registry.put(@key, "INSTALL-LEVEL")

    for config <- [%{}, nil, %{"coordinator" => %{"instructions" => "  "}}] do
      assert Overlay.resolve(%Workspace{id: "ws-2", config: config}) == "INSTALL-LEVEL"
    end
  end

  test "blank overlays resolve to nil" do
    assert Overlay.resolve(nil) == nil
    assert {:ok, nil} = Registry.put(@key, "   ")
  end

  test "a bound session picks up its workspace's override automatically" do
    ws =
      Ash.create!(Workspace, %{name: "overlay-ws", prefix: "ov"}, action: :create)
      |> Ash.Changeset.for_update(:patch_config, %{
        patch: %{"coordinator" => %{"instructions" => "FROM-WS"}}
      })
      |> Ash.update!()

    {:ok, _} = Registry.put(@key, "INSTALL-LEVEL")
    out = Instructions.render(session(workspace_id: ws.id))
    assert out =~ "FROM-WS"
    refute out =~ "INSTALL-LEVEL"
  end

  test "the setting is registered, string-typed and operator-only" do
    entry = Enum.find(Registry.schema(), &(&1.key == @key))
    assert entry.type == "text"
    assert entry.operator_only
    assert {:error, {:unauthorized, _}} = Registry.put(@key, "x", authority: :coordinator)
  end

  test "text is stored verbatim — a numeric-looking string is not unwrapped" do
    assert {:ok, "12345"} = Registry.put(@key, "12345")
    assert Settings.coordinator_instructions() == "12345"
    assert {:error, {:invalid, _}} = Registry.put(@key, 5)
    assert {:error, {:invalid, _}} = Registry.put(@key, String.duplicate("a", 20_001))
  end
end
