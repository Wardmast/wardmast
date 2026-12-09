defmodule Wardmast.Release.DbEncrypt do
  @moduledoc """
  Offline migration, rekey and revert of the SQLite database's encryption at
  rest (BND-8). **Run only with the service stopped**: each operation rewrites
  the database file, and a running server holds connections keyed with the old
  key.

  Every operation is the same shape, so it is crash-safe and reversible:

    1. export the database (opened with its current key) into `<db>.new` under
       the target key, verify that copy (key opens it, integrity check passes);
    2. only then move the original aside as `<db>.<label>-<utc>.bak` (with its
       `-wal`/`-shm`) and rename the verified copy into place, mode 0600.

  A failure before step 2 changes nothing. After step 2 the original is still
  there under the `.bak` name: rolling back is renaming it back. The `.bak` of
  `encrypt/1` is the **plaintext** database: delete it (securely) once the
  encrypted one has been proven, and never leave it on the same volume longer
  than that.

  Keys: `WARDMAST_DB_KEY` (or `_REF`) is the *target* key — the new key for
  `encrypt/1` and `rekey/1`, the current key for `decrypt/1`;
  `WARDMAST_DB_KEY_OLD` (or `_REF`) is the current key for `rekey/1`.

  From the release:

      bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:encrypt)"   # plaintext -> encrypted
      bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:rekey)"     # old key  -> new key
      bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:decrypt)"   # encrypted -> plaintext

  each printing one JSON line and exiting non-zero on failure.
  """

  alias Wardmast.DbEncryption

  @type result ::
          {:ok, %{database: String.t(), backup: String.t(), bytes: non_neg_integer()}}
          | {:error, term()}

  @doc "Encrypt the plaintext database under `WARDMAST_DB_KEY`."
  @spec encrypt(keyword()) :: result()
  def encrypt(opts \\ []) do
    db = db_path(opts)

    with :ok <- require_cipher(),
         {:ok, key} <- require_key(DbEncryption.configured_key(), :no_key),
         :ok <- require_state(db, :plaintext),
         do: swap(db, nil, key, "plaintext")
  end

  @doc "Re-encrypt from `WARDMAST_DB_KEY_OLD` to `WARDMAST_DB_KEY`."
  @spec rekey(keyword()) :: result()
  def rekey(opts \\ []) do
    db = db_path(opts)

    with :ok <- require_cipher(),
         {:ok, new} <- require_key(DbEncryption.configured_key(), :no_key),
         {:ok, old} <- require_key(DbEncryption.old_key(), :no_old_key),
         :ok <- require_state(db, :encrypted),
         :ok <- verify_old(db, old),
         do: swap(db, old, new, "pre-rekey")
  end

  @doc "Revert to a plaintext database, reading it with `WARDMAST_DB_KEY`."
  @spec decrypt(keyword()) :: result()
  def decrypt(opts \\ []) do
    db = db_path(opts)

    with :ok <- require_cipher(),
         {:ok, key} <- require_key(DbEncryption.configured_key(), :no_key),
         :ok <- require_state(db, :encrypted),
         :ok <- verify_old(db, key),
         do: swap(db, key, nil, "encrypted")
  end

  @doc "The `bin/wardmast eval` entrypoint: run `op`, print one JSON line, halt."
  @spec main(:encrypt | :rekey | :decrypt) :: no_return()
  def main(op) when op in [:encrypt, :rekey, :decrypt] do
    case apply(__MODULE__, op, []) do
      {:ok, info} ->
        IO.puts(Jason.encode!(Map.put(info, :ok, true)))
        System.halt(0)

      {:error, reason} ->
        IO.puts(Jason.encode!(%{ok: false, error: inspect(reason)}))
        System.halt(1)
    end
  end

  # ---- internals -------------------------------------------------------------

  defp db_path(opts), do: Keyword.get_lazy(opts, :database, &DbEncryption.database_path/0)

  defp require_cipher do
    if DbEncryption.cipher_available?(), do: :ok, else: {:error, :sqlcipher_unavailable}
  end

  defp require_key(nil, error), do: {:error, error}
  defp require_key(key, _error), do: {:ok, key}

  defp require_state(db, wanted) do
    case DbEncryption.file_state(db) do
      ^wanted -> :ok
      state when wanted == :plaintext -> {:error, {:not_plaintext, state}}
      state -> {:error, {:not_encrypted, state}}
    end
  end

  defp verify_old(db, key) do
    case DbEncryption.verify(db, key) do
      :ok -> :ok
      {:error, reason} -> {:error, {:wrong_old_key, reason}}
    end
  end

  defp swap(db, from_key, to_key, label) do
    fresh = db <> ".new"
    backup = "#{db}.#{label}-#{stamp()}.bak"

    with :ok <- check_absent(fresh),
         {:ok, %{bytes: bytes}} <- DbEncryption.export(db, from_key, fresh, to_key),
         :ok <- File.chmod(fresh, 0o600),
         :ok <- File.rename(db, backup) do
      for suffix <- ["-wal", "-shm"], File.exists?(db <> suffix) do
        File.rename(db <> suffix, backup <> suffix)
      end

      case File.rename(fresh, db) do
        :ok ->
          {:ok, %{database: db, backup: backup, bytes: bytes}}

        {:error, reason} ->
          # put the original back: never leave the service without a database
          _ = File.rename(backup, db)
          {:error, {:swap, reason}}
      end
    end
  end

  defp check_absent(path) do
    if File.exists?(path), do: {:error, {:dest_exists, path}}, else: :ok
  end

  defp stamp, do: Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
end
