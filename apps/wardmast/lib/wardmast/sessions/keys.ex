defmodule Wardmast.Sessions.Keys do
  @moduledoc """
  Named keys a soft keyboard cannot type (HC T14, bd-b4c58l).

  A phone or tablet keyboard has no Esc, no Ctrl and often no Tab — the three
  keys a TUI agent is driven with. The dock's compact layout therefore renders a
  key bar whose buttons send a key *name* over the session channel's `key`
  event, and this module turns the name into the bytes a terminal sends for it.
  Doing the mapping on the server keeps one table (and one test) instead of one
  per client, and means a button can never type anything outside it.

  Names: `esc`, `tab`, `shift-tab`, `enter`, `up`, `down`, `left`, `right`, and
  `ctrl-<a-z>`. Anything else is refused.
  """

  @named %{
    "esc" => <<0x1B>>,
    "tab" => "\t",
    "shift-tab" => "\e[Z",
    "enter" => "\r",
    "up" => "\e[A",
    "down" => "\e[B",
    "right" => "\e[C",
    "left" => "\e[D"
  }

  @doc "The bytes for key `name`, or `:error` for a name outside the table."
  @spec encode(term()) :: {:ok, binary()} | :error
  def encode(name) when is_binary(name) do
    name = String.downcase(name)

    case name do
      "ctrl-" <> <<letter>> when letter in ?a..?z -> {:ok, <<letter - ?a + 1>>}
      _ -> Map.fetch(@named, name)
    end
  end

  def encode(_name), do: :error
end
