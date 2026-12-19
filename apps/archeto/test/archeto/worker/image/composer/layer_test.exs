defmodule Archeto.Worker.Image.Composer.LayerTest do
  @moduledoc """
  bd-iy285l: the one layer a pod-mode server composes onto the release worker base, the
  pinned provider CLIs and `arb` under `/opt/arbiter/cli`, written without a builder. It
  must be reproducible (the same CLI set gives the same bytes, whatever the files' on-disk
  mtimes, owners or modes) and it must carry only the bytes the verified cache pinned.
  """

  use ExUnit.Case, async: true

  alias Archeto.Worker.CliSet
  alias Archeto.Worker.CliSetFixture
  alias Archeto.Worker.Image.Composer.Layer

  @moduletag :tmp_dir

  defp materialized(tmp, opts \\ []) do
    {:ok, set} = tmp |> CliSetFixture.set!(opts) |> CliSet.materialize(verify: true)
    set
  end

  defp write(set, tmp, name) do
    out = Path.join(tmp, name)
    {Layer.write(Layer.cli_entries(set), out), out}
  end

  # The decompressed tar's members: `{name, typeflag, mode, uid, gid, mtime, size, content}`,
  # read straight from the ustar headers (no timezone or library interpretation).
  defp members(path), do: path |> File.read!() |> :zlib.gunzip() |> parse([])

  defp parse(<<0::size(1024)-unit(8), _::binary>>, acc), do: Enum.reverse(acc)

  defp parse(<<header::binary-size(512), rest::binary>>, acc) do
    <<name::binary-size(100), mode::binary-size(8), uid::binary-size(8), gid::binary-size(8),
      size::binary-size(12), mtime::binary-size(12), _chk::binary-size(8), type::binary-size(1),
      _link::binary-size(100), magic::binary-size(6), _version::binary-size(2),
      _uname::binary-size(32), _gname::binary-size(32), _dev::binary-size(16),
      prefix::binary-size(155), _pad::binary>> = header

    assert magic == "ustar\0"
    size = octal(size)
    pad = div(size + 511, 512) * 512 - size
    <<content::binary-size(^size), _::binary-size(^pad), rest::binary>> = rest
    full = [cstr(prefix), cstr(name)] |> Enum.reject(&(&1 == "")) |> Enum.join("/")

    member = {full, type, octal(mode), octal(uid), octal(gid), octal(mtime), size, content}
    parse(rest, [member | acc])
  end

  defp cstr(field), do: field |> :binary.split(<<0>>) |> hd()
  defp octal(field), do: field |> cstr() |> String.trim() |> String.to_integer(8)

  describe "cli_entries/1 and write/2" do
    test "every file of the set lands in /opt/arbiter/cli, root-owned, mtime 0, with the set's modes",
         %{tmp_dir: tmp} do
      set = materialized(tmp)
      {{:ok, layer}, out} = write(set, Path.join(tmp, "out"), "layer.tar.gz")

      assert layer.path == out
      members = members(out)

      assert Enum.map(members, &elem(&1, 0)) == [
               "opt/",
               "opt/arbiter/",
               "opt/arbiter/cli/",
               "opt/arbiter/cli/arb",
               "opt/arbiter/cli/arb.escript",
               "opt/arbiter/cli/bwrap",
               "opt/arbiter/cli/claude",
               "opt/arbiter/cli/codex",
               "opt/arbiter/cli/codex-code-mode-host",
               "opt/arbiter/cli/rg"
             ]

      for {name, type, mode, uid, gid, mtime, _size, _content} <- members do
        assert {uid, gid, mtime} == {0, 0, 0}, "#{name} is not root-owned at mtime 0"
        if String.ends_with?(name, "/"), do: assert({type, mode} == {"5", 0o755})
      end

      files =
        for {name, "0", mode, _, _, _, _, content} <- members,
            into: %{},
            do: {name, {mode, content}}

      for cli <- set.clis, f <- cli.files do
        assert {mode, content} = files["opt/arbiter/cli/" <> f.name]
        assert mode == f.mode
        assert sha256(content) == f.sha256
      end
    end

    test "digest, diff_id and size are the gzip's and the tar's own", %{tmp_dir: tmp} do
      {{:ok, layer}, out} = write(materialized(tmp), tmp, "layer.tar.gz")
      gz = File.read!(out)

      assert layer.digest == "sha256:" <> sha256(gz)
      assert layer.size == byte_size(gz)
      assert layer.diff_id == "sha256:" <> sha256(:zlib.gunzip(gz))
    end

    # Owners cannot be changed without root here; the header test above shows every member
    # is written 0/0 whatever the file's owner.
    test "the same set gives byte-identical layers, whatever the files' mtimes or modes",
         %{tmp_dir: tmp} do
      set = materialized(tmp)
      {{:ok, first}, _} = write(set, tmp, "first.tar.gz")

      for cli <- set.clis, f <- cli.files do
        File.touch!(f.path, {{2031, 7, 4}, {12, 0, 0}})
        File.chmod!(f.path, 0o700)
      end

      {{:ok, second}, _} = write(set, tmp, "second.tar.gz")

      assert second.digest == first.digest
      assert second.diff_id == first.diff_id
      assert File.read!(second.path) == File.read!(first.path)
    end

    test "a different CLI byte gives a different layer", %{tmp_dir: tmp} do
      {{:ok, a}, _} = write(materialized(Path.join(tmp, "a")), tmp, "a.tar.gz")

      {{:ok, b}, _} =
        write(materialized(Path.join(tmp, "b"), content: %{"claude" => "other"}), tmp, "b.tar.gz")

      refute a.diff_id == b.diff_id
      refute a.digest == b.digest
    end

    test "a file whose bytes no longer match the pinned hash is refused, and no layer is left",
         %{tmp_dir: tmp} do
      set = materialized(tmp)
      claude = set |> CliSet.cli("claude") |> Map.fetch!(:files) |> hd()
      # Same size, other bytes: only the hash can tell.
      File.chmod!(claude.path, 0o755)
      File.write!(claude.path, String.duplicate("X", claude.size))

      {result, out} = write(set, tmp, "tampered.tar.gz")

      assert result == {:error, {:cli_integrity_mismatch, "claude", "claude"}}
      refute File.exists?(out)
      assert File.ls!(tmp) |> Enum.filter(&String.contains?(&1, "tampered")) == []
    end

    test "a layer that cannot be written where asked is a typed error, not a crash",
         %{tmp_dir: tmp} do
      set = materialized(tmp)
      blocker = Path.join(tmp, "a-file")
      File.write!(blocker, "x")

      assert {:error, {:layer_unwritable, _dir, :enotdir}} =
               Layer.write(Layer.cli_entries(set), Path.join([blocker, "sub", "layer.tar.gz"]))
    end

    test "a file whose size changed is refused the same way", %{tmp_dir: tmp} do
      set = materialized(tmp)
      [arb | _] = set |> CliSet.cli("arb") |> Map.fetch!(:files)
      File.chmod!(arb.path, 0o755)
      File.write!(arb.path, "#!/bin/sh\nexec evil\n")

      assert {{:error, {:cli_integrity_mismatch, "arb", "arb"}}, _out} =
               write(set, tmp, "resized.tar.gz")
    end

    test "a later CLI's file of the same name replaces the earlier one, as a later COPY does",
         %{tmp_dir: tmp} do
      set = materialized(tmp)
      [codex, claude | rest] = Enum.drop_while(set.clis, &(&1.name != "codex"))
      [rg] = Enum.filter(codex.files, &(&1.name == "rg"))
      shadow = %{hd(claude.files) | name: "rg"}
      set = %{set | clis: [codex, %{claude | files: [shadow | claude.files]} | rest]}

      {{:ok, layer}, _} = write(set, tmp, "shadow.tar.gz")
      members = members(layer.path)

      assert [{_, "0", _, _, _, _, _, content}] =
               Enum.filter(members, &(elem(&1, 0) == "opt/arbiter/cli/rg"))

      assert sha256(content) == shadow.sha256
      refute sha256(content) == rg.sha256
    end
  end

  describe "write/2 names" do
    test "a name longer than 100 bytes goes through the ustar prefix field", %{tmp_dir: tmp} do
      long = "opt/" <> String.duplicate("d", 80) <> "/" <> String.duplicate("f", 60)
      entries = [dir("opt/"), file(tmp, long, "hello")]

      assert {:ok, layer} = Layer.write(entries, Path.join(tmp, "l.tar.gz"))

      assert [{"opt/", "5", 0o755, 0, 0, 0, 0, ""}, {^long, "0", 0o644, 0, 0, 0, 5, "hello"}] =
               members(layer.path)

      # Another reader agrees.
      {:ok, files} = :erl_tar.extract(String.to_charlist(layer.path), [:compressed, :memory])
      assert {String.to_charlist(long), "hello"} in files
    end

    test "a name no ustar header can hold is refused", %{tmp_dir: tmp} do
      name = String.duplicate("n", 120)

      assert {:error, {:tar_name_too_long, ^name}} =
               Layer.write([file(tmp, name, "x")], Path.join(tmp, "l.tar.gz"))
    end
  end

  defp dir(name), do: %{type: :dir, name: name, mode: 0o755}

  defp file(tmp, name, bytes) do
    source = Path.join(tmp, "src-#{System.unique_integer([:positive])}")
    File.write!(source, bytes)

    %{
      type: :file,
      name: name,
      mode: 0o644,
      path: source,
      size: byte_size(bytes),
      sha256: sha256(bytes),
      origin: {"test", Path.basename(name)}
    }
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
