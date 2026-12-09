defmodule WardmastCli.Cmd.ReleaseDeploy.AppUpdate.KeysTest do
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.ReleaseDeploy.AppUpdate.Keys

  test "the pinned file parses key k1 as a raw 32-byte Ed25519 public key" do
    # No process-dictionary override: this reads the compiled-in priv file.
    Process.delete(:arb_update_keys)

    assert [{"k1", key}] = Keys.pinned()
    assert byte_size(key) == 32
    assert Base.encode64(key) == "o0/hDem46Ed9fxV2D2v05gavAvYthxc9/USWXZNaJL8="
    assert {:ok, ^key} = Keys.fetch("k1")
    assert :error = Keys.fetch("k2")
  end
end
