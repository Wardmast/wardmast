defmodule Wardmast.DbEncryption do
  @moduledoc """
  Full-database encryption at rest for the SQLite database (BND-8, SC-28).

  The primary control is **SQLCipher**: when `WARDMAST_DB_KEY` (or a pointer in
  `WARDMAST_DB_KEY_REF`, resolved like the other boot secrets, see
  `Wardmast.SecretRefs.External`) is set, every connection `PRAGMA key`s the
  database before touching it, so the whole file (tickets, audit, config,
  transcript references) is AES-256 encrypted, page by page. The key is never
  stored beside the database. The default, with no key, is plain SQLite and
  is unchanged. `docs/database-encryption.md` is the operator guide (build,
  migration, rekey, backups, FIPS, the encrypted-volume alternative).

  exqlite ships plain SQLite; a `PRAGMA key` against it is a **silent no-op**
  that would leave the data in clear. So a configured key is only honoured
  after `cipher_version/0` proves the loaded NIF is SQLCipher; otherwise the
  boot is refused (`prepare_config!/1`).

  ## Key format

  A 64-character hex string is passed to SQLCipher as a raw 256-bit key
  (`x'…'`, no KDF; generate with `openssl rand -hex 32`). Anything else is a
  passphrase, stretched by SQLCipher's PBKDF2-HMAC-SHA512.

  ## Offline operations

  `export/4`, `encrypt/3`, `decrypt/3` and `verify/2` work on files and are used
  by `Wardmast.Release.DbEncrypt` (migrate a plaintext database, rekey, revert).
  """

  alias Exqlite.Sqlite3
  alias Wardmast.SecretRefs.External

  @key_env "WARDMAST_DB_KEY"
  @sqlite_magic "SQLite format 3\0"

  @type key :: String.t() | nil
  @type file_state :: :missing | :empty | :plaintext | :encrypted

  # ---- key ------------------------------------------------------------------

  @doc """
  The configured database key, or `nil` when the database is not configured for
  encryption. A `WARDMAST_DB_KEY_REF` pointer wins over the inline value and a
  pointer that cannot be resolved raises (never a silent fall-back to plaintext).
  """
  @spec configured_key() :: String.t() | nil
  def configured_key, do: key_from(@key_env)

  @doc "The previous key during a rekey (`WARDMAST_DB_KEY_OLD[_REF]`)."
  @spec old_key() :: String.t() | nil
  def old_key, do: key_from(@key_env <> "_OLD")

  @doc "Where the key comes from: `:ref`, `:env` or `nil` (no key). Never the value."
  @spec key_source() :: :ref | :env | nil
  def key_source do
    cond do
      present?(System.get_env(@key_env <> "_REF")) -> :ref
      present?(System.get_env(@key_env)) -> :env
      true -> nil
    end
  end

  defp key_from(name) do
    case External.env_or_ref!(name) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      nil ->
        nil
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  The text after `PRAGMA key = ` for `key`: a raw `x'…'` blob for 64 hex
  characters, otherwise a single-quoted, escaped passphrase.
  """
  @spec pragma_key(String.t()) :: String.t()
  def pragma_key(key) when is_binary(key) do
    if Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, key) do
      ~s("x'#{key}'")
    else
      "'" <> String.replace(key, "'", "''") <> "'"
    end
  end

  # ---- repo boot ------------------------------------------------------------

  @doc """
  Called from `Wardmast.Repo.init/2`: add the `:key` exqlite option when a key
  is configured, and refuse to boot on any mismatch between the key and the
  file on disk (plaintext file + key, encrypted file + no key, key + a NIF that
  is not SQLCipher). With no key and a plaintext or absent file the config is
  returned untouched.
  """
  @spec prepare_config!(keyword()) :: keyword()
  def prepare_config!(config) do
    path = Keyword.get(config, :database, "")
    state = if usable_path?(path), do: file_state(path), else: :missing

    case configured_key() do
      nil ->
        check_no_key!(path, state)
        config

      key ->
        check_key!(path, state, key)
        Keyword.put(config, :key, pragma_key(key))
    end
  end

  defp check_no_key!(path, :encrypted) do
    raise """
    Wardmast.Repo: refusing to boot — #{path} is not a plaintext SQLite database \
    (it looks encrypted) but no database key is configured.

    Set WARDMAST_DB_KEY (or WARDMAST_DB_KEY_REF) to the key it was encrypted with.
    docs/database-encryption.md
    """
  end

  defp check_no_key!(_path, _state), do: :ok

  defp check_key!(path, state, key) do
    unless cipher_available?() do
      raise """
      Wardmast.Repo: refusing to boot — WARDMAST_DB_KEY is set but this build's SQLite \
      is not SQLCipher, so the key would be silently ignored and the data stored in clear.

      Use a release built against SQLCipher (scripts/build-sqlcipher.sh), or unset \
      WARDMAST_DB_KEY. docs/database-encryption.md
      """
    end

    check_key_matches_file!(path, state, key)
  end

  defp check_key_matches_file!(path, :plaintext, _key) do
    raise """
    Wardmast.Repo: refusing to boot — WARDMAST_DB_KEY is set but #{path} is a plaintext \
    SQLite database. Encrypt it first with the service stopped:

        bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:encrypt)"

    docs/database-encryption.md
    """
  end

  defp check_key_matches_file!(path, :encrypted, key) do
    case verify(path, key) do
      :ok ->
        :ok

      {:error, reason} ->
        raise """
        Wardmast.Repo: refusing to boot — WARDMAST_DB_KEY does not decrypt #{path} \
        (#{inspect(reason)}). Check the key (or its _REF pointer); after a rekey, the new key \
        is the one to configure. docs/database-encryption.md
        """
    end
  end

  defp check_key_matches_file!(_path, _state, _key), do: :ok

  defp usable_path?(path), do: is_binary(path) and path not in ["", ":memory:"]

  @doc "Classify the file at `path` by its header (no key needed)."
  @spec file_state(String.t()) :: file_state()
  def file_state(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, byte_size(@sqlite_magic)) do
            @sqlite_magic -> :plaintext
            data when is_binary(data) and byte_size(data) > 0 -> :encrypted
            _ -> :empty
          end
        after
          File.close(io)
        end

      {:error, _} ->
        :missing
    end
  end

  # ---- cipher ---------------------------------------------------------------

  @doc """
  `{:ok, version}` when the loaded SQLite is SQLCipher (`PRAGMA cipher_version`
  answers), `:unavailable` for plain SQLite.
  """
  @spec cipher_version() :: {:ok, String.t()} | :unavailable
  def cipher_version do
    with_conn(":memory:", fn conn ->
      case query(conn, "PRAGMA cipher_version") do
        {:ok, [[version | _]]} when is_binary(version) and version != "" -> {:ok, version}
        _ -> :unavailable
      end
    end)
  rescue
    _ -> :unavailable
  end

  @spec cipher_available?() :: boolean()
  def cipher_available?, do: match?({:ok, _}, cipher_version())

  @doc """
  The cipher parameters SQLCipher is running with: provider (the crypto library
  it calls), KDF, page MAC and page size. Empty without SQLCipher.
  """
  @spec cipher_info() :: map()
  def cipher_info do
    if cipher_available?() do
      with_conn(":memory:", fn conn ->
        # the codec context only exists once a key is set; this one is throwaway
        :ok = Sqlite3.execute(conn, "PRAGMA key = 'probe'")

        %{
          provider: pragma(conn, "cipher_provider"),
          provider_version: pragma(conn, "cipher_provider_version"),
          kdf_algorithm: pragma(conn, "cipher_kdf_algorithm"),
          kdf_iterations: pragma(conn, "kdf_iter") |> to_int(),
          hmac_algorithm: pragma(conn, "cipher_hmac_algorithm"),
          page_size: pragma(conn, "cipher_page_size") |> to_int()
        }
      end)
    else
      %{}
    end
  end

  defp pragma(conn, name) do
    case query(conn, "PRAGMA #{name}") do
      {:ok, [[value | _]]} -> value
      _ -> nil
    end
  end

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp to_int(_), do: nil

  # ---- offline file operations ---------------------------------------------

  @doc """
  Copy the database at `src` (opened with `src_key`, `nil` = plaintext) into a
  new file `dest` encrypted with `dest_key` (`nil` = plaintext), using
  SQLCipher's `sqlcipher_export`. Writes `dest <> ".partial"`, verifies it
  (integrity check and table count) and only then renames it to `dest`. Fails
  closed: `dest` is never overwritten and no partial file is left on an error.
  """
  @spec export(String.t(), key(), String.t(), key()) ::
          {:ok, %{path: String.t(), tables: non_neg_integer(), bytes: non_neg_integer()}}
          | {:error, term()}
  def export(src, src_key, dest, dest_key) do
    partial = dest <> ".partial"

    result =
      with :ok <- check_source(src),
           :ok <- check_dest(dest),
           :ok <- File.mkdir_p(Path.dirname(dest)),
           _ <- File.rm(partial),
           {:ok, tables} <- do_export(src, src_key, partial, dest_key),
           :ok <- verify(partial, dest_key),
           :ok <- File.rename(partial, dest) do
        {:ok, %{path: dest, tables: tables, bytes: File.stat!(dest).size}}
      end

    case result do
      {:ok, _} -> result
      {:error, _} -> cleanup_partial(partial, result)
    end
  end

  defp cleanup_partial(partial, result) do
    _ = File.rm(partial)
    _ = File.rm(partial <> "-wal")
    _ = File.rm(partial <> "-shm")
    result
  end

  @doc "Encrypt the plaintext database `src` into `dest` under `key`."
  @spec encrypt(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def encrypt(src, dest, key), do: export(src, nil, dest, key)

  @doc "Decrypt `src` (under `key`) into the plaintext database `dest`."
  @spec decrypt(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def decrypt(src, key, dest), do: export(src, key, dest, nil)

  @doc """
  Open `path` with `key` (`nil` = plaintext) and run `PRAGMA integrity_check`.
  `:ok` only when the key is right and the check returns a lone `ok`.
  """
  @spec verify(String.t(), key()) :: :ok | {:error, term()}
  def verify(path, key) do
    with {:ok, conn} <- open(path, :readwrite, key) do
      try do
        with {:ok, _} <- query(conn, "SELECT count(*) FROM sqlite_master"),
             {:ok, rows} <- query(conn, "PRAGMA integrity_check") do
          case rows do
            [["ok"]] -> :ok
            other -> {:error, {:integrity_check, other |> List.flatten() |> Enum.take(5)}}
          end
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  @doc """
  Open the database at `path` for a raw connection, applying `key` first when
  given. Returns `{:ok, conn}`; the caller closes it.
  """
  @spec open(String.t(), :readonly | :readwrite | [atom()], key()) ::
          {:ok, term()} | {:error, term()}
  def open(path, mode, key) do
    case Sqlite3.open(path, mode: mode) do
      {:ok, conn} ->
        case apply_key(conn, key) do
          :ok ->
            {:ok, conn}

          {:error, _} = error ->
            Sqlite3.close(conn)
            error
        end

      {:error, reason} ->
        {:error, {:open, reason}}
    end
  end

  @doc "`PRAGMA key` on `conn` (a no-op for `nil`)."
  @spec apply_key(term(), key()) :: :ok | {:error, term()}
  def apply_key(_conn, nil), do: :ok

  def apply_key(conn, key), do: Sqlite3.execute(conn, "PRAGMA key = #{pragma_key(key)}")

  @doc "Run `sql` and return `{:ok, rows}` (a prepared statement, fully fetched)."
  @spec query(term(), String.t()) :: {:ok, [list()]} | {:error, term()}
  def query(conn, sql) do
    with {:ok, stmt} <- Sqlite3.prepare(conn, sql) do
      try do
        Sqlite3.fetch_all(conn, stmt)
      after
        Sqlite3.release(conn, stmt)
      end
    end
  end

  defp with_conn(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      Sqlite3.close(conn)
    end
  end

  defp check_source(src) do
    if File.regular?(src), do: :ok, else: {:error, {:source_missing, src}}
  end

  defp check_dest(dest) do
    if File.exists?(dest), do: {:error, {:dest_exists, dest}}, else: :ok
  end

  # Open `src` with `src_key`, attach `partial` under `dest_key` and let
  # `sqlcipher_export` copy schema + data. `user_version` is not exported, so it
  # is carried over by hand.
  defp do_export(src, src_key, partial, dest_key) do
    # `:create` too: ATTACH inherits the open flags and has to create `partial`.
    with {:ok, conn} <- open(src, [:readwrite, :create], src_key) do
      try do
        with {:ok, _} <- query(conn, "SELECT count(*) FROM sqlite_master"),
             {:ok, [[user_version]]} <- query(conn, "PRAGMA user_version"),
             {:ok, [[tables]]} <-
               query(conn, "SELECT count(*) FROM sqlite_master WHERE type = 'table'"),
             # fold the WAL in so the export sees every committed page
             _ <- query(conn, "PRAGMA wal_checkpoint(TRUNCATE)"),
             :ok <- attach(conn, partial, dest_key),
             {:ok, _} <- query(conn, "SELECT sqlcipher_export('exported')"),
             :ok <- Sqlite3.execute(conn, "PRAGMA exported.user_version = #{user_version}"),
             :ok <- Sqlite3.execute(conn, "DETACH DATABASE exported") do
          {:ok, tables}
        else
          {:error, reason} -> {:error, {:wrong_key_or_unreadable, reason}}
          other -> {:error, {:export, other}}
        end
      after
        Sqlite3.close(conn)
      end
    end
  end

  defp attach(conn, path, key) do
    quoted = "'" <> String.replace(path, "'", "''") <> "'"
    key_sql = if key, do: pragma_key(key), else: "''"
    Sqlite3.execute(conn, "ATTACH DATABASE #{quoted} AS exported KEY #{key_sql}")
  end

  # ---- status (doctor) -------------------------------------------------------

  @doc """
  What `arb doctor` reports for SC-28. Never contains the key.

    * `mode` — `"sqlcipher"` (database file encrypted by the app), `"volume"`
      (deployer attests, or `/sys` proves, the volume is encrypted; the database
      file itself is plain), or `"none"`.
    * `encrypted_at_rest` — true only for `"sqlcipher"`: the file header is not
      plaintext SQLite and a key is configured with SQLCipher loaded.
    * `volume` — `"dm_crypt"` when the database's volume sits on a dm-crypt/LUKS
      device, else `"unknown"` (cloud volume encryption cannot be seen from the
      host; `WARDMAST_DB_VOLUME_ENCRYPTED=1` attests it).
  """
  @spec status(keyword()) :: map()
  def status(opts \\ []) do
    path = Keyword.get_lazy(opts, :database, &database_path/0)
    state = if usable_path?(path), do: file_state(path), else: :missing
    key_source = safe_key_source()
    cipher = cipher_version()
    volume = volume_encryption(path, opts)
    attested = attested?()
    log_root = Keyword.get_lazy(opts, :output_log_root, &output_log_root/0)

    sqlcipher? = key_source != nil and match?({:ok, _}, cipher) and state == :encrypted

    mode =
      cond do
        sqlcipher? -> "sqlcipher"
        attested or volume == :dm_crypt -> "volume"
        true -> "none"
      end

    %{
      mode: mode,
      encrypted_at_rest: sqlcipher?,
      database: path,
      file: Atom.to_string(state),
      key_configured: key_source != nil,
      key_source: key_source && Atom.to_string(key_source),
      cipher_available: match?({:ok, _}, cipher),
      cipher_version: with({:ok, v} <- cipher, do: v),
      cipher: cipher_info(),
      fips_mode: fips_mode(),
      volume: Atom.to_string(volume),
      volume_attested: attested,
      output_log_root: log_root,
      output_log_volume: log_root |> volume_encryption(opts) |> Atom.to_string()
    }
  end

  defp safe_key_source, do: key_source()

  defp attested? do
    System.get_env("WARDMAST_DB_VOLUME_ENCRYPTED") in ["1", "true", "TRUE", "yes"]
  end

  defp fips_mode do
    if Code.ensure_loaded?(Wardmast.Fips) and Wardmast.Fips.enabled?(),
      do: "enabled",
      else: "not_enabled"
  end

  @doc "The configured SQLite path (`DATABASE_PATH`), or `\"\"`."
  @spec database_path() :: String.t()
  def database_path do
    case Application.get_env(:wardmast, Wardmast.Repo, [])[:database] do
      path when is_binary(path) -> path
      _ -> ""
    end
  end

  defp output_log_root do
    Path.expand(Wardmast.Config.Paths.output_log_root())
  rescue
    _ -> ""
  end

  # ---- volume encryption (best effort, Linux) --------------------------------

  @doc """
  `:dm_crypt` when the filesystem holding `path` is on a device-mapper target
  whose UUID starts with `CRYPT-` (LUKS, plain dm-crypt), looking through
  stacked devices (LVM on LUKS). `:unknown` otherwise — including on macOS,
  inside most containers, and for cloud volume encryption, which a host cannot
  observe. Options `:proc_root` and `:sys_root` exist for tests.
  """
  @spec volume_encryption(String.t(), keyword()) :: :dm_crypt | :unknown
  def volume_encryption(path, opts \\ []) do
    proc = Keyword.get(opts, :proc_root, "/proc")
    sys = Keyword.get(opts, :sys_root, "/sys")

    with true <- usable_path?(path),
         {:ok, text} <- File.read(Path.join(proc, "self/mountinfo")),
         {:ok, devno} <- mount_device(text, Path.expand(path)),
         true <- crypt_device?(sys, devno, 0) do
      :dm_crypt
    else
      _ -> :unknown
    end
  end

  # The device of the longest mount point that is a prefix of `path`.
  defp mount_device(mountinfo, path) do
    mountinfo
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case String.split(line, " ") do
        [_id, _parent, devno, _root, mount | _] -> [{unescape_mount(mount), devno}]
        _ -> []
      end
    end)
    |> Enum.filter(fn {mount, _} -> under?(path, mount) end)
    |> Enum.max_by(fn {mount, _} -> String.length(mount) end, fn -> nil end)
    |> case do
      {_, devno} -> {:ok, devno}
      nil -> :error
    end
  end

  defp under?(_path, "/"), do: true
  defp under?(path, mount), do: path == mount or String.starts_with?(path, mount <> "/")

  defp unescape_mount(mount), do: String.replace(mount, "\\040", " ")

  defp crypt_device?(_sys, _devno, depth) when depth > 6, do: false

  defp crypt_device?(sys, devno, depth) do
    dev = Path.join([sys, "dev/block", devno])

    case File.read(Path.join(dev, "dm/uuid")) do
      {:ok, "CRYPT-" <> _} -> true
      _ -> Enum.any?(slave_devnos(dev), &crypt_device?(sys, &1, depth + 1))
    end
  end

  # "major:minor" of each device stacked under `dev` (LVM on LUKS, md on LUKS, …).
  defp slave_devnos(dev) do
    case File.ls(Path.join(dev, "slaves")) do
      {:ok, slaves} ->
        for slave <- slaves,
            {:ok, devno} <- [File.read(Path.join([dev, "slaves", slave, "dev"]))],
            do: String.trim(devno)

      _ ->
        []
    end
  end
end
