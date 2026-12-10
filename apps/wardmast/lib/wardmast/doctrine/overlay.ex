defmodule Wardmast.Doctrine.Overlay do
  @moduledoc """
  The per-installation coordinator instructions overlay (bd-bz5tbn, HC T8).

  The bundled doctrine (`Wardmast.Doctrine`) ships to every installation and
  is guarded by the denylist test in `Wardmast.DoctrineTest`. An installation
  that wants its own standing instructions for its coordinator sessions sets
  them here instead of editing the bundled text:

    * installation level — the `coordinator.instructions` setting
      (`arb settings set`, `installation_config_set`);
    * per-workspace override — `config["coordinator"]["instructions"]` on the
      workspace (`arb config set`, `workspace_config_set`), which *replaces*
      the installation text for that workspace.

  The overlay is the customer's own text. It is appended to the rendered
  doctrine and is deliberately outside the bundled-doctrine denylist. It does
  not change the coordinator's role: that stays a pure router.
  """

  alias Wardmast.Settings
  alias Wardmast.Tasks.Workspace
  alias Wardmast.Tasks.Workspaces

  @doc """
  The overlay in force: the workspace's override if it has a non-blank one,
  else the installation's, else `nil`. Accepts a workspace, a workspace id
  (an unknown id falls back to the installation text) or `nil`.
  """
  @spec resolve(Workspace.t() | String.t() | nil) :: String.t() | nil
  def resolve(%Workspace{config: config}) do
    present(get_in(config || %{}, ["coordinator", "instructions"])) || installation()
  end

  def resolve(id) when is_binary(id) do
    case Workspaces.fetch(id) do
      {:ok, %Workspace{} = ws} -> resolve(ws)
      _ -> installation()
    end
  rescue
    _ -> installation()
  end

  def resolve(nil), do: installation()

  @doc "Append `overlay` to rendered doctrine `text`; `nil` leaves it untouched."
  @spec append(String.t(), String.t() | nil) :: String.t()
  def append(text, nil), do: text

  def append(text, overlay) when is_binary(overlay) do
    text <>
      "\n## Installation instructions\n\n" <>
      "The operator of this installation added the following to the bundled " <>
      "doctrine above. Follow it in addition to the doctrine; it does not " <>
      "change your role.\n\n" <> String.trim(overlay) <> "\n"
  end

  defp installation, do: present(Settings.coordinator_instructions())

  defp present(text) when is_binary(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  defp present(_), do: nil
end
