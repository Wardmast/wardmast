defmodule Wardmast.Release.Backup do
  @moduledoc """
  Online, integrity-checked backup of the SQLite database, for
  `arb server deploy`'s pre-swap snapshot.

  With `WARDMAST_DB_KEY` (or `_REF`) set the database is SQLCipher-encrypted (BND-8,
  `Wardmast.DbEncryption`): the source is opened with the key, `VACUUM INTO`
  writes the snapshot encrypted under the *same* key, and the integrity check
  re-opens the snapshot with that key, so a snapshot that passes is both intact
  and unreadable without the key. A snapshot whose header is plain SQLite while
  a key is configured is refused, never kept.

  The copy is made with `VACUUM INTO`, which reads the database through a
  normal SQLite connection and so yields a consistent snapshot of a live,
  WAL-mode database (uncheckpointed WAL frames included) while the server keeps
  serving — never a file copy of the `.sqlite3`/`-wal`/`-shm` trio, which can be
  torn. The snapshot is written to `<dest>.partial`, `PRAGMA integrity_check`
  runs on *that file*, and only a clean result is renamed to `dest`: a backup
  that exists under its final name has passed its check.

  Invoked from the CLI through the release's own binary, because the arb
  escript carries no SQLite NIF:

      WARDMAST_BACKUP_SRC=… WARDMAST_BACKUP_DEST=… bin/wardmast eval Wardmast.Release.Backup.eval_from_env

  which prints one JSON line and exits non-zero on failure.
  """

  alias Exqlite.Sqlite3
  alias Wardmast.DbEncryption

  @type result :: {:ok, %{path: String.t(), bytes: non_neg_integer()}} | {:error, term()}

  @doc """
  Back `src` up to `dest`. Fails closed: no `dest` is left behind on any error.

  `key` defaults to `Wardmast.DbEncryption.configured_key/0`; `nil` means a
  plaintext database.
  """
  @spec take(String.t(), String.t(), String.t() | nil | :configured) :: result()
  def take(src, dest, key \\ :configured) do
    key = if key == :configured, do: DbEncryption.configured_key(), else: key
    partial = dest <> ".partial"

    with :ok <- check_source(src, key),
         :ok <- check_dest(dest),
         :ok <- File.mkdir_p(Path.dirname(dest)),
         _ <- File.rm(partial),
         :ok <- vacuum_into(src, partial, key),
         :ok <- check_encrypted(partial, key),
         :ok <- integrity_check(partial, key),
         :ok <- File.rename(partial, dest) do
      {:ok, %{path: dest, bytes: File.stat!(dest).size}}
    else
      {:error, _} = error ->
        _ = File.rm(partial)
        error
    end
  end

  @doc "Run `PRAGMA integrity_check` on the database file at `path`; `:ok` only on a lone `ok`."
  @spec integrity_check(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def integrity_check(path, key \\ nil) do
    with {:ok, conn} <- open(path, :readonly, key) do
      try do
        case query_rows(conn, "PRAGMA integrity_check") do
          {:ok, [["ok"]]} -> :ok
          {:ok, rows} -> {:error, {:integrity_check, rows |> List.flatten() |> Enum.take(5)}}
          {:error, _} = error -> error
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  @doc """
  The `bin/wardmast eval` entrypoint: reads `WARDMAST_BACKUP_SRC` / `WARDMAST_BACKUP_DEST`,
  prints one JSON line, and halts non-zero on failure.
  """
  @spec eval_from_env() :: no_return()
  def eval_from_env do
    src = Wardmast.Env.get("WARDMAST_BACKUP_SRC")
    dest = Wardmast.Env.get("WARDMAST_BACKUP_DEST")

    result =
      if is_binary(src) and src != "" and is_binary(dest) and dest != "",
        do: take(src, dest),
        else: {:error, :missing_env}

    case result do
      {:ok, %{path: path, bytes: bytes}} ->
        IO.puts(Jason.encode!(%{ok: true, path: path, bytes: bytes}))
        System.halt(0)

      {:error, reason} ->
        IO.puts(Jason.encode!(%{ok: false, error: inspect(reason)}))
        System.halt(1)
    end
  end

  # ---- internals -------------------------------------------------------------

  defp check_source(src, key) do
    cond do
      not File.regular?(src) ->
        {:error, {:source_missing, src}}

      key == nil and DbEncryption.file_state(src) == :encrypted ->
        {:error, {:source_encrypted_no_key, src}}

      key != nil and DbEncryption.file_state(src) == :plaintext ->
        {:error, {:source_not_encrypted, src}}

      true ->
        :ok
    end
  end

  # With a key the snapshot must not carry the plain SQLite header.
  defp check_encrypted(_partial, nil), do: :ok

  defp check_encrypted(partial, _key) do
    if DbEncryption.file_state(partial) == :encrypted,
      do: :ok,
      else: {:error, {:backup_not_encrypted, partial}}
  end

  defp check_dest(dest) do
    if File.exists?(dest), do: {:error, {:dest_exists, dest}}, else: :ok
  end

  defp vacuum_into(src, partial, key) do
    with {:ok, conn} <- open(src, :readwrite, key) do
      try do
        Sqlite3.execute(conn, "VACUUM INTO '#{String.replace(partial, "'", "''")}'")
      after
        Sqlite3.close(conn)
      end
    end
  end

  # `:readwrite` rather than `:readonly` for the source: a WAL database opened
  # read-only cannot create its `-shm` if the server is down, and VACUUM INTO
  # needs a normal connection. The connection only ever reads.
  defp open(path, mode, key), do: DbEncryption.open(path, mode, key)

  defp query_rows(conn, sql) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql) do
      try do
        Sqlite3.fetch_all(conn, stmt)
      after
        Sqlite3.release(conn, stmt)
      end
    end
  end
end
