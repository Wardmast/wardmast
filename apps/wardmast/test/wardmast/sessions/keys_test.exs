defmodule Wardmast.Sessions.KeysTest do
  use ExUnit.Case, async: true

  alias Wardmast.Sessions.Keys

  test "named keys encode to the bytes a terminal sends for them" do
    assert Keys.encode("esc") == {:ok, <<0x1B>>}
    assert Keys.encode("tab") == {:ok, "\t"}
    assert Keys.encode("shift-tab") == {:ok, "\e[Z"}
    assert Keys.encode("enter") == {:ok, "\r"}
    assert Keys.encode("up") == {:ok, "\e[A"}
    assert Keys.encode("down") == {:ok, "\e[B"}
    assert Keys.encode("right") == {:ok, "\e[C"}
    assert Keys.encode("left") == {:ok, "\e[D"}
  end

  test "ctrl-<letter> is the letter's control code, case-insensitively" do
    assert Keys.encode("ctrl-c") == {:ok, <<3>>}
    assert Keys.encode("ctrl-a") == {:ok, <<1>>}
    assert Keys.encode("ctrl-z") == {:ok, <<26>>}
    assert Keys.encode("Ctrl-D") == {:ok, <<4>>}
  end

  test "ctrl combos outside a-z, and unknown names, are refused" do
    assert Keys.encode("ctrl-1") == :error
    assert Keys.encode("ctrl-") == :error
    assert Keys.encode("ctrl-ab") == :error
    assert Keys.encode("f13") == :error
    assert Keys.encode(nil) == :error
    assert Keys.encode(%{}) == :error
  end
end
