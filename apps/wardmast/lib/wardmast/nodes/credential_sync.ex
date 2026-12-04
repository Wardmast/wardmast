defmodule Wardmast.Nodes.CredentialSync do
  @moduledoc """
  The primary's half of a remote run's credential carry-back (SI9,
  `docs/design/remote-workers.md` §21.3.3).
  """

  alias Wardmast.Agents.Codex.ConfigDir, as: CodexConfigDir

  @doc """
  The operator's real login a run of `provider` carries a copy of: Codex's
  `<source home>/auth.json` (`Wardmast.Agents.Codex.ConfigDir.source_home/0`, one per
  install). `nil` for a provider whose login a run never rotates.
  """
  @spec source(String.t()) :: Path.t() | nil
  def source("codex"), do: Path.join(CodexConfigDir.source_home(), "auth.json")
  def source(_provider), do: nil
end
