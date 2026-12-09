defmodule Wardmast.Test.LeakDenylist do
  @moduledoc """
  The strings that must never appear in anything Wardmast ships to every
  installation (bundled doctrine, bundled coordinator skills): installation or
  host names, personal names, persona text and host-specific paths.

  One list, shared by `Wardmast.DoctrineTest` and the bundled-skills test, so a
  string added here is policed everywhere at once.
  """

  # Lowercased; matched case-insensitively.
  @denylist [
    # installation / workspace / host names
    "mesaana",
    "admiral",
    "vstim",
    "emricare",
    "tonic",
    "oryx",
    # personal names and handles
    "ryan",
    "born",
    # persona text the operator never wants in generated docs
    "darth",
    "sith",
    # host-specific paths — shipped text must not assume a home directory
    "/home/",
    "/users/",
    "~/dev/",
    "localhost",
    "127.0.0.1"
  ]

  @doc "The lowercased denylisted needles."
  @spec all() :: [String.t()]
  def all, do: @denylist

  @doc "The denylisted needles found in `text` (case-insensitive); `[]` when clean."
  @spec hits(String.t()) :: [String.t()]
  def hits(text) when is_binary(text) do
    lowered = String.downcase(text)
    Enum.filter(@denylist, &(lowered =~ &1))
  end
end
