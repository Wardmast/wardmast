defmodule Wardmast.ReleaseRustPinTest do
  @moduledoc """
  The release workflow builds mdex_native from source, so its single
  workflow-level `RUST_VERSION` must satisfy the NIF crate's `rust-version`
  (v0.6.54 failed: pin 1.91.0 vs required 1.95).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @workflow Path.join(@root, ".github/workflows/release.yml")
  @cargo Path.join(@root, "deps/mdex_native/native/mdex_native_nif/Cargo.toml")

  defp version_tuple(str) do
    str |> String.split(".") |> Enum.map(&String.to_integer/1) |> Enum.take(3) |> pad()
  end

  defp pad(l), do: l ++ List.duplicate(0, 3 - length(l))

  @doc false
  def check(pin, required) do
    Enum.filter(required, fn {_name, v} -> version_tuple(pin) < version_tuple(v) end)
  end

  defp required_versions do
    cargo =
      case Regex.run(~r/^rust-version\s*=\s*"([\d.]+)"/m, File.read!(@cargo)) do
        [_, v] -> [{"mdex_native_nif", v}]
        _ -> flunk("no rust-version in #{@cargo}")
      end

    cargo
  end

  test "workflow pins RUST_VERSION once, at workflow level" do
    {:ok, wf} = YamlElixir.read_from_string(File.read!(@workflow))
    assert is_binary(wf["env"]["RUST_VERSION"])

    literals = Regex.scan(~r/RUST_VERSION[:=]\s*"?\d/, File.read!(@workflow))
    assert length(literals) == 1
  end

  test "pinned RUST_VERSION satisfies mdex_native_nif rust-version" do
    {:ok, wf} = YamlElixir.read_from_string(File.read!(@workflow))
    assert check(wf["env"]["RUST_VERSION"], required_versions()) == []
  end

  test "guard fails on a deliberately lowered pin" do
    assert [{"mdex_native_nif", _}] = check("1.91.0", required_versions())
  end
end
