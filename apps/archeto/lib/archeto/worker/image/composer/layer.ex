defmodule Archeto.Worker.Image.Composer.Layer do
  @moduledoc """
  The one layer a pod-mode server composes onto the release worker base (bd-iy285l,
  `Archeto.Worker.Image.Composer`): the provider CLIs and `arb` of a materialized
  `Archeto.Worker.CliSet`, as a gzip-compressed tar, written without a builder.

  ## Reproducible

  The bytes depend on the set and nothing else: the parent directories (`opt/`,
  `opt/arbiter/`, `opt/arbiter/cli/`, mode 0755, as `COPY` creates them) and then every
  file in name order; every member is owned by uid/gid 0 with an mtime of 0 (what
  `podman build --timestamp 0` gives the CLI layers of a primary) and the mode the set's
  manifest pins, never the file's on-disk mode, owner or mtime. The tar is plain ustar
  (no pax or GNU extensions), ends with the two zero blocks and is compressed with the
  default zlib level and a gzip header with no name and mtime 0. The same set therefore
  gives the same `diff_id` (the tar's sha256) everywhere, and the same `digest` (the
  gzip's) on the same server build (the compressed stream is the image's zlib's).

  Two CLIs that ship a file of the same name end with the later one's (churn order), as
  the primary's one-`COPY`-per-CLI layers do.

  ## Only pinned bytes

  Each file is hashed while it is streamed into the tar and compared with the sha256
  and size the set pins (from the verified CLI cache). A mismatch, say a file changed
  after the set was materialized, is `{:error, {:cli_integrity_mismatch, cli, file}}`
  and the partial layer is deleted, so nothing it holds can be pushed.

  The layer is streamed to disk (1 MiB at a time) with both digests computed on the
  way, so composing a 400 MB CLI set does not hold it in memory.
  """

  alias Archeto.Worker.CliSet

  @chunk 1_048_576
  @block 512
  @dir_mode 0o755
  # The ustar size field holds 11 octal digits.
  @max_size 0o77777777777
  @cli_root String.trim_leading(CliSet.cli_dir(), "/") <> "/"
  @parents @cli_root
           |> Path.split()
           |> Enum.scan(&Path.join(&2, &1))
           |> Enum.map(&(&1 <> "/"))

  @type entry ::
          %{type: :dir, name: String.t(), mode: non_neg_integer()}
          | %{
              type: :file,
              name: String.t(),
              mode: non_neg_integer(),
              path: Path.t() | nil,
              size: non_neg_integer(),
              sha256: String.t(),
              origin: {String.t(), String.t()}
            }

  @type t :: %{
          path: Path.t(),
          digest: String.t(),
          diff_id: String.t(),
          size: non_neg_integer()
        }

  @doc """
  The members of the CLI layer for a materialized `set`: the parent directories of
  `#{CliSet.cli_dir()}`, then one file per CLI file, by name (a later CLI's file of the
  same name wins).
  """
  @spec cli_entries(CliSet.t()) :: [entry()]
  def cli_entries(%CliSet{clis: clis}) do
    files =
      for cli <- clis, f <- cli.files, reduce: %{} do
        acc ->
          Map.put(acc, f.name, %{
            type: :file,
            name: @cli_root <> f.name,
            mode: f.mode,
            path: f.path,
            size: f.size,
            sha256: f.sha256,
            origin: {cli.name, f.name}
          })
      end

    Enum.map(@parents, &%{type: :dir, name: &1, mode: @dir_mode}) ++
      Enum.sort_by(Map.values(files), & &1.name)
  end

  @doc """
  Write `entries` as a gzip-compressed tar at `out` (its directory is created):
  `{:ok, %{path, digest, diff_id, size}}`, the digests as `sha256:<hex>`. On any error
  nothing is left at `out`.
  """
  @spec write([entry()], Path.t()) :: {:ok, t()} | {:error, term()}
  def write(entries, out) do
    tmp = out <> ".tmp-#{System.unique_integer([:positive])}"

    with :ok <- unwritable(File.mkdir_p(Path.dirname(out)), Path.dirname(out)),
         {:ok, layer} <- write_to(entries, tmp),
         :ok <- unwritable(File.rename(tmp, out), out) do
      {:ok, Map.put(layer, :path, out)}
    else
      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  defp unwritable(:ok, _path), do: :ok
  defp unwritable({:error, reason}, path), do: {:error, {:layer_unwritable, path, reason}}

  defp write_to(entries, tmp) do
    case :file.open(tmp, [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with_deflate(fn z ->
            stream(entries, %{fd: fd, z: z, tar: hash(), gz: hash(), size: 0})
          end)
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, {:layer_unwritable, tmp, reason}}
    end
  end

  defp with_deflate(fun) do
    z = :zlib.open()

    try do
      :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
      fun.(z)
    after
      :zlib.close(z)
    end
  end

  defp stream(entries, state) do
    with {:ok, state} <- each(entries, state, &member/2),
         {:ok, state} <- emit(state, <<0::size(2 * @block)-unit(8)>>),
         {:ok, state} <- finish(state) do
      {:ok,
       %{
         diff_id: "sha256:" <> hex(state.tar),
         digest: "sha256:" <> hex(state.gz),
         size: state.size
       }}
    end
  end

  defp each([], state, _fun), do: {:ok, state}

  defp each([entry | rest], state, fun) do
    case fun.(entry, state) do
      {:ok, state} -> each(rest, state, fun)
      {:error, _} = error -> error
    end
  end

  defp member(%{type: :dir, name: name, mode: mode}, state) do
    with {:ok, header} <- header(name, mode, 0, ?5), do: emit(state, header)
  end

  defp member(%{type: :file, path: nil, origin: {cli, file}}, _state),
    do: {:error, {:cli_not_materialized, cli, file}}

  defp member(%{type: :file} = entry, state) do
    with {:ok, header} <- header(entry.name, entry.mode, entry.size, ?0),
         {:ok, fd} <- open_source(entry) do
      try do
        with {:ok, state} <- emit(state, header),
             {:ok, state, read, sha} <- copy(fd, entry.size + 1, state, 0, hash()),
             :ok <- pinned(entry, read, sha) do
          emit(state, padding(read))
        end
      after
        :file.close(fd)
      end
    end
  end

  defp open_source(%{path: path, origin: {cli, file}}) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, fd} -> {:ok, fd}
      {:error, _} -> {:error, {:cli_integrity_mismatch, cli, file}}
    end
  end

  # Reads at most `size + 1` bytes: one more than pinned is already a mismatch.
  defp copy(_fd, 0, state, read, sha), do: {:ok, state, read, sha}

  defp copy(fd, remaining, state, read, sha) do
    case :file.read(fd, min(@chunk, remaining)) do
      {:ok, data} ->
        with {:ok, state} <- emit(state, data) do
          n = byte_size(data)
          copy(fd, remaining - n, state, read + n, :crypto.hash_update(sha, data))
        end

      :eof ->
        {:ok, state, read, sha}

      {:error, reason} ->
        {:error, {:layer_read_failed, reason}}
    end
  end

  defp pinned(%{size: size, sha256: expected, origin: {cli, file}}, read, sha) do
    if read == size and hex(sha) == expected,
      do: :ok,
      else: {:error, {:cli_integrity_mismatch, cli, file}}
  end

  defp padding(size) do
    case rem(size, @block) do
      0 -> <<>>
      r -> :binary.copy(<<0>>, @block - r)
    end
  end

  # One tar block: the bytes go into the tar digest, their deflated form to the file and
  # the gzip digest.
  defp emit(state, data) do
    compressed = :zlib.deflate(state.z, data)
    write_compressed(%{state | tar: :crypto.hash_update(state.tar, data)}, compressed)
  end

  defp finish(state) do
    tail = :zlib.deflate(state.z, [], :finish)
    :ok = :zlib.deflateEnd(state.z)
    write_compressed(state, tail)
  end

  defp write_compressed(state, iodata) do
    case :file.write(state.fd, iodata) do
      :ok ->
        {:ok,
         %{
           state
           | gz: :crypto.hash_update(state.gz, iodata),
             size: state.size + IO.iodata_length(iodata)
         }}

      {:error, reason} ->
        {:error, {:layer_write_failed, reason}}
    end
  end

  # -- ustar --------------------------------------------------------------------

  defp header(_name, _mode, size, _type) when size > @max_size,
    do: {:error, {:tar_member_too_large, size}}

  defp header(name, mode, size, type) do
    with {:ok, prefix, base} <- split_name(name) do
      block =
        IO.iodata_to_binary([
          field(base, 100),
          octal(Bitwise.band(mode, 0o7777), 8),
          octal(0, 8),
          octal(0, 8),
          octal(size, 12),
          octal(0, 12),
          String.duplicate(" ", 8),
          <<type>>,
          field("", 100),
          "ustar\0",
          "00",
          field("", 32),
          field("", 32),
          octal(0, 8),
          octal(0, 8),
          field(prefix, 155),
          field("", 12)
        ])

      checksum = block |> :binary.bin_to_list() |> Enum.sum()
      <<head::binary-size(148), _blank::binary-size(8), tail::binary>> = block

      {:ok,
       head <> String.pad_leading(Integer.to_string(checksum, 8), 6, "0") <> <<0, ?\s>> <> tail}
    end
  end

  # A name over 100 bytes is split at a `/` into the 155-byte prefix and the name.
  defp split_name(name) when byte_size(name) <= 100, do: {:ok, "", name}

  defp split_name(name) do
    size = byte_size(name)

    name
    |> :binary.matches("/")
    |> Enum.find_value({:error, {:tar_name_too_long, name}}, fn {at, 1} ->
      rest = size - at - 1

      if at <= 155 and rest in 1..100,
        do: {:ok, binary_part(name, 0, at), binary_part(name, at + 1, rest)}
    end)
  end

  defp field(value, width), do: value <> :binary.copy(<<0>>, width - byte_size(value))

  defp octal(n, width), do: String.pad_leading(Integer.to_string(n, 8), width - 1, "0") <> <<0>>

  defp hash, do: :crypto.hash_init(:sha256)
  defp hex(ctx), do: ctx |> :crypto.hash_final() |> Base.encode16(case: :lower)
end
