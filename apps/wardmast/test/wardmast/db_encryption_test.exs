defmodule Wardmast.DbEncryptionTest do
  # Not async: the key comes from process-wide env vars.
  use ExUnit.Case, async: false

  alias Exqlite.Sqlite3
  alias Wardmast.DbEncryption

  @raw_key String.duplicate("ab", 32)
  @other_key String.duplicate("cd", 32)

  @moduletag :tmp_dir

  setup do
    for name <-
          ~w(WARDMAST_DB_KEY WARDMAST_DB_KEY_REF WARDMAST_DB_KEY_OLD WARDMAST_DB_KEY_OLD_REF) do
      old = System.get_env(name)
      System.delete_env(name)

      on_exit(fn ->
        if old, do: System.put_env(name, old), else: System.delete_env(name)
      end)
    end

    :ok
  end

  describe "pragma_key/1" do
    test "a 64-hex-char key is passed to SQLCipher raw, skipping its KDF" do
      assert DbEncryption.pragma_key(@raw_key) == ~s("x'#{@raw_key}'")
    end

    test "any other secret is a passphrase, quoted so it cannot break out of the pragma" do
      assert DbEncryption.pragma_key("it's a pass") == "'it''s a pass'"
    end
  end

  describe "configured_key/0" do
    test "is nil when neither WARDMAST_DB_KEY nor WARDMAST_DB_KEY_REF is set" do
      assert DbEncryption.configured_key() == nil
    end

    test "reads the inline env var, ignoring blanks" do
      System.put_env("WARDMAST_DB_KEY", "  ")
      assert DbEncryption.configured_key() == nil

      System.put_env("WARDMAST_DB_KEY", @raw_key)
      assert DbEncryption.configured_key() == @raw_key
    end

    test "a file: pointer wins over the inline value and is trimmed", %{tmp_dir: dir} do
      path = Path.join(dir, "dbkey")
      File.write!(path, @other_key <> "\n")
      System.put_env("WARDMAST_DB_KEY", @raw_key)
      System.put_env("WARDMAST_DB_KEY_REF", "file:" <> path)

      assert DbEncryption.configured_key() == @other_key
      assert DbEncryption.key_source() == :ref
    end

    test "an unresolvable pointer raises rather than falling back to plaintext", %{tmp_dir: dir} do
      System.put_env("WARDMAST_DB_KEY_REF", "file:" <> Path.join(dir, "missing"))

      assert_raise RuntimeError, ~r/WARDMAST_DB_KEY_REF/, fn -> DbEncryption.configured_key() end
    end
  end

  describe "file_state/1" do
    test "classifies missing, empty, plaintext and encrypted-looking files", %{tmp_dir: dir} do
      assert DbEncryption.file_state(Path.join(dir, "nope")) == :missing

      empty = Path.join(dir, "empty")
      File.write!(empty, "")
      assert DbEncryption.file_state(empty) == :empty

      plain = Path.join(dir, "plain.sqlite3")
      {:ok, conn} = Sqlite3.open(plain)
      :ok = Sqlite3.execute(conn, "create table t(a)")
      Sqlite3.close(conn)
      assert DbEncryption.file_state(plain) == :plaintext

      noise = Path.join(dir, "noise")
      File.write!(noise, :crypto.strong_rand_bytes(8192))
      assert DbEncryption.file_state(noise) == :encrypted
    end
  end

  describe "prepare_config!/1 (the Repo boot guard)" do
    test "without a key it leaves the config alone and the default stays unencrypted", %{
      tmp_dir: dir
    } do
      config = [database: Path.join(dir, "fresh.sqlite3"), pool_size: 3]
      assert DbEncryption.prepare_config!(config) == config
    end

    test "without a key it refuses a database that looks encrypted", %{tmp_dir: dir} do
      path = Path.join(dir, "enc.sqlite3")
      File.write!(path, :crypto.strong_rand_bytes(8192))

      assert_raise RuntimeError, ~r/WARDMAST_DB_KEY/, fn ->
        DbEncryption.prepare_config!(database: path)
      end
    end

    @tag :sqlcipher
    test "with a key it refuses a plaintext database instead of running it unencrypted", %{
      tmp_dir: dir
    } do
      path = Path.join(dir, "plain.sqlite3")
      {:ok, conn} = Sqlite3.open(path)
      :ok = Sqlite3.execute(conn, "create table t(a)")
      Sqlite3.close(conn)
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      assert_raise RuntimeError, ~r/plaintext/, fn ->
        DbEncryption.prepare_config!(database: path)
      end
    end

    @tag :no_sqlcipher
    test "with a key but plain-SQLite NIF it refuses to boot (the key pragma would be a silent no-op)",
         %{tmp_dir: dir} do
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      assert_raise RuntimeError, ~r/SQLCipher/, fn ->
        DbEncryption.prepare_config!(database: Path.join(dir, "new.sqlite3"))
      end
    end

    @tag :sqlcipher
    test "with a key that does not decrypt the database it refuses to boot", %{tmp_dir: dir} do
      path = Path.join(dir, "enc.sqlite3")

      {:ok, _} =
        DbEncryption.encrypt(seeded_plain_db(Path.join(dir, "p.sqlite3")), path, @raw_key)

      System.put_env("WARDMAST_DB_KEY", @other_key)

      assert_raise RuntimeError, ~r/does not decrypt/, fn ->
        DbEncryption.prepare_config!(database: path)
      end

      System.put_env("WARDMAST_DB_KEY", @raw_key)
      assert DbEncryption.prepare_config!(database: path)[:key]
    end

    @tag :sqlcipher
    test "with a key and SQLCipher it sets the exqlite :key option", %{tmp_dir: dir} do
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      config = DbEncryption.prepare_config!(database: Path.join(dir, "new.sqlite3"))
      assert config[:key] == DbEncryption.pragma_key(@raw_key)
    end
  end

  describe "volume_encryption/2" do
    test "detects a dm-crypt (LUKS) device under the path's mount, through stacked devices", %{
      tmp_dir: dir
    } do
      proc = Path.join(dir, "proc")
      sys = Path.join(dir, "sys")
      File.mkdir_p!(Path.join(proc, "self"))

      File.write!(Path.join(proc, "self/mountinfo"), """
      20 1 8:1 / / rw - ext4 /dev/sda1 rw
      30 20 253:1 / /srv/wardmast rw - ext4 /dev/mapper/data rw
      """)

      # 253:1 is an LVM volume stacked on 253:0, which is the LUKS mapping.
      File.mkdir_p!(Path.join(sys, "dev/block/253:1/dm"))
      File.write!(Path.join(sys, "dev/block/253:1/dm/uuid"), "LVM-abcdef\n")
      File.mkdir_p!(Path.join(sys, "dev/block/253:1/slaves/dm-0"))
      File.write!(Path.join(sys, "dev/block/253:1/slaves/dm-0/dev"), "253:0\n")
      File.mkdir_p!(Path.join(sys, "dev/block/253:0/dm"))
      File.write!(Path.join(sys, "dev/block/253:0/dm/uuid"), "CRYPT-LUKS2-0123-data\n")

      opts = [proc_root: proc, sys_root: sys]
      assert DbEncryption.volume_encryption("/srv/wardmast/arbiter.sqlite3", opts) == :dm_crypt
      assert DbEncryption.volume_encryption("/home/x/arbiter.sqlite3", opts) == :unknown
    end

    test "is :unknown when the mount table is unreadable", %{tmp_dir: dir} do
      assert DbEncryption.volume_encryption("/x", proc_root: dir, sys_root: dir) == :unknown
    end
  end

  describe "status/1" do
    test "reports an unencrypted database honestly", %{tmp_dir: dir} do
      path = Path.join(dir, "plain.sqlite3")
      {:ok, conn} = Sqlite3.open(path)
      :ok = Sqlite3.execute(conn, "create table t(a)")
      Sqlite3.close(conn)

      status = DbEncryption.status(database: path, proc_root: dir, sys_root: dir)

      assert status.encrypted_at_rest == false
      assert status.mode == "none"
      assert status.file == "plaintext"
      assert status.key_configured == false
      assert status.volume_attested == false
      assert is_boolean(status.cipher_available)
    end

    test "WARDMAST_DB_VOLUME_ENCRYPTED=1 is reported as a deployer attestation, not as DB encryption",
         %{tmp_dir: dir} do
      System.put_env("WARDMAST_DB_VOLUME_ENCRYPTED", "1")
      on_exit(fn -> System.delete_env("WARDMAST_DB_VOLUME_ENCRYPTED") end)

      status = DbEncryption.status(database: Path.join(dir, "x"), proc_root: dir, sys_root: dir)

      assert status.volume_attested == true
      assert status.encrypted_at_rest == false
      assert status.mode == "volume"
    end
  end

  # ---- needs a NIF built against SQLCipher (scripts/test-sqlcipher.sh) -------

  describe "SQLCipher" do
    @describetag :sqlcipher

    test "reports the cipher parameters", _ctx do
      assert {:ok, "" <> _ = version} = DbEncryption.cipher_version()
      assert version =~ ~r/^\d+\.\d+/

      info = DbEncryption.cipher_info()
      assert info.provider == "openssl"
      assert info.kdf_algorithm == "PBKDF2_HMAC_SHA512"
      assert info.hmac_algorithm == "HMAC_SHA512"
      assert info.page_size == 4096
    end

    test "encrypt/3 turns a plaintext DB into one that is not readable as SQLite", %{
      tmp_dir: dir
    } do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      enc = Path.join(dir, "enc.sqlite3")

      assert {:ok, %{tables: tables}} = DbEncryption.encrypt(plain, enc, @raw_key)
      assert tables >= 1

      assert DbEncryption.file_state(enc) == :encrypted
      refute File.read!(enc) =~ "SQLite format 3"
      refute File.read!(enc) =~ "secret-ticket-title"

      assert {:error, _} = DbEncryption.verify(enc, nil)
      assert {:error, _} = DbEncryption.verify(enc, @other_key)
      assert :ok = DbEncryption.verify(enc, @raw_key)
      assert rows(enc, @raw_key, "select title from tickets") == [["secret-ticket-title"]]
      assert rows(enc, @raw_key, "pragma user_version") == [[7]]
    end

    test "encrypt/3 refuses to overwrite and leaves no partial file on failure", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      enc = Path.join(dir, "enc.sqlite3")
      File.write!(enc, "x")

      assert {:error, {:dest_exists, ^enc}} = DbEncryption.encrypt(plain, enc, @raw_key)

      assert {:error, {:source_missing, _}} =
               DbEncryption.encrypt(Path.join(dir, "nope"), Path.join(dir, "o"), @raw_key)

      refute File.exists?(Path.join(dir, "o.partial"))
    end

    test "decrypt/3 round-trips back to a plaintext DB (reversibility)", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      enc = Path.join(dir, "enc.sqlite3")
      back = Path.join(dir, "back.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, enc, @raw_key)

      assert {:ok, _} = DbEncryption.decrypt(enc, @raw_key, back)
      assert DbEncryption.file_state(back) == :plaintext
      assert rows(back, nil, "select title from tickets") == [["secret-ticket-title"]]
    end

    test "a passphrase key works as well as a raw hex key", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      enc = Path.join(dir, "enc.sqlite3")

      assert {:ok, _} = DbEncryption.encrypt(plain, enc, "correct horse's staple")
      assert :ok = DbEncryption.verify(enc, "correct horse's staple")
      assert {:error, _} = DbEncryption.verify(enc, "wrong")
    end

    test "Release.DbEncrypt.encrypt/1 migrates in place, keeping the plaintext as a backup", %{
      tmp_dir: dir
    } do
      db = seeded_plain_db(Path.join(dir, "arbiter.sqlite3"))
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      assert {:ok, %{backup: backup}} = Wardmast.Release.DbEncrypt.encrypt(database: db)

      assert DbEncryption.file_state(db) == :encrypted
      assert DbEncryption.file_state(backup) == :plaintext
      assert :ok = DbEncryption.verify(db, @raw_key)
      refute File.exists?(db <> "-wal")

      # Reversible from that backup: put it back and the plaintext DB is intact.
      File.rename!(backup, db)
      assert rows(db, nil, "select title from tickets") == [["secret-ticket-title"]]
    end

    test "Release.DbEncrypt.encrypt/1 refuses without a key and on an already-encrypted DB", %{
      tmp_dir: dir
    } do
      db = seeded_plain_db(Path.join(dir, "arbiter.sqlite3"))
      assert {:error, :no_key} = Wardmast.Release.DbEncrypt.encrypt(database: db)

      System.put_env("WARDMAST_DB_KEY", @raw_key)
      assert {:ok, _} = Wardmast.Release.DbEncrypt.encrypt(database: db)
      assert {:error, {:not_plaintext, _}} = Wardmast.Release.DbEncrypt.encrypt(database: db)
    end

    test "Release.DbEncrypt.rekey/1 re-encrypts under a new key and keeps the old DB", %{
      tmp_dir: dir
    } do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)

      System.put_env("WARDMAST_DB_KEY_OLD", @raw_key)
      System.put_env("WARDMAST_DB_KEY", @other_key)

      assert {:ok, %{backup: backup}} = Wardmast.Release.DbEncrypt.rekey(database: db)

      assert :ok = DbEncryption.verify(db, @other_key)
      assert {:error, _} = DbEncryption.verify(db, @raw_key)
      assert rows(db, @other_key, "select title from tickets") == [["secret-ticket-title"]]
      # the pre-rekey file is still readable with the OLD key: rollback is a rename
      assert :ok = DbEncryption.verify(backup, @raw_key)
    end

    test "Release.DbEncrypt.rekey/1 refuses a wrong old key and changes nothing", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)
      before = File.read!(db)

      System.put_env("WARDMAST_DB_KEY_OLD", @other_key)
      System.put_env("WARDMAST_DB_KEY", String.duplicate("ef", 32))

      assert {:error, {:wrong_old_key, _}} = Wardmast.Release.DbEncrypt.rekey(database: db)
      assert File.read!(db) == before
    end

    test "Release.DbEncrypt.decrypt/1 reverts to plaintext, keeping the encrypted DB", %{
      tmp_dir: dir
    } do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      assert {:ok, %{backup: backup}} = Wardmast.Release.DbEncrypt.decrypt(database: db)
      assert DbEncryption.file_state(db) == :plaintext
      assert DbEncryption.file_state(backup) == :encrypted
    end

    test "a real Wardmast.Repo pool boots on a fresh path encrypted, and the data is not in the file",
         %{tmp_dir: dir} do
      path = Path.join(dir, "pool.sqlite3")
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      repo_opts = [name: :db_encryption_pool, database: path, pool_size: 3, journal_mode: :wal]
      pid = start_supervised!({Wardmast.Repo, repo_opts}, id: :pool_1)

      for sql <- [
            "create table t(v text)",
            "insert into t values ('secret-pool-row')"
          ] do
        {:ok, _} = Ecto.Adapters.SQL.query(pid, sql, [])
      end

      # checkpoint so the row is in the main file, then look at the bytes
      {:ok, _} = Ecto.Adapters.SQL.query(pid, "PRAGMA wal_checkpoint(TRUNCATE)", [])
      assert DbEncryption.file_state(path) == :encrypted
      refute File.read!(path) =~ "secret-pool-row"

      stop_supervised!(:pool_1)

      # a restart with the same key reads it back
      pid = start_supervised!({Wardmast.Repo, repo_opts}, id: :pool_2)

      assert {:ok, %{rows: [["secret-pool-row"]]}} =
               Ecto.Adapters.SQL.query(pid, "select v from t", [])

      stop_supervised!(:pool_2)

      # and with no key the boot is refused rather than silently misreading
      System.delete_env("WARDMAST_DB_KEY")

      assert_raise RuntimeError, ~r/WARDMAST_DB_KEY/, fn ->
        Wardmast.Repo.init(:supervisor, repo_opts)
      end
    end

    test "status/1 reports SQLCipher mode for a live encrypted DB", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)
      System.put_env("WARDMAST_DB_KEY", @raw_key)

      status = DbEncryption.status(database: db, proc_root: dir, sys_root: dir)

      assert status.mode == "sqlcipher"
      assert status.encrypted_at_rest == true
      assert status.file == "encrypted"
      assert status.key_configured == true
      assert status.key_source == "env"
      assert status.cipher.kdf_algorithm == "PBKDF2_HMAC_SHA512"
      refute inspect(status) =~ @raw_key
    end

    test "Release.Backup.take/2 snapshots an encrypted DB into an encrypted, verified file", %{
      tmp_dir: dir
    } do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)
      System.put_env("WARDMAST_DB_KEY", @raw_key)
      dest = Path.join(dir, "snap.sqlite3")

      assert {:ok, %{path: ^dest, bytes: bytes}} = Wardmast.Release.Backup.take(db, dest)
      assert bytes > 0
      assert DbEncryption.file_state(dest) == :encrypted
      refute File.read!(dest) =~ "secret-ticket-title"
      assert rows(dest, @raw_key, "select title from tickets") == [["secret-ticket-title"]]
    end

    test "Release.Backup.take/2 fails closed with the wrong key", %{tmp_dir: dir} do
      plain = seeded_plain_db(Path.join(dir, "plain.sqlite3"))
      db = Path.join(dir, "arbiter.sqlite3")
      {:ok, _} = DbEncryption.encrypt(plain, db, @raw_key)
      System.put_env("WARDMAST_DB_KEY", @other_key)
      dest = Path.join(dir, "snap.sqlite3")

      assert {:error, _} = Wardmast.Release.Backup.take(db, dest)
      refute File.exists?(dest)
      refute File.exists?(dest <> ".partial")
    end
  end

  describe "Release.Backup with the default (no key)" do
    @describetag :no_sqlcipher

    test "still snapshots a plaintext DB", %{tmp_dir: dir} do
      db = seeded_plain_db(Path.join(dir, "arbiter.sqlite3"))
      dest = Path.join(dir, "snap.sqlite3")

      assert {:ok, _} = Wardmast.Release.Backup.take(db, dest)
      assert DbEncryption.file_state(dest) == :plaintext
    end

    test "refuses an encrypted-looking source when no key is configured", %{tmp_dir: dir} do
      db = Path.join(dir, "enc.sqlite3")
      File.write!(db, :crypto.strong_rand_bytes(8192))

      assert {:error, {:source_encrypted_no_key, ^db}} =
               Wardmast.Release.Backup.take(db, Path.join(dir, "snap.sqlite3"))
    end
  end

  # ---- helpers ---------------------------------------------------------------

  defp seeded_plain_db(path) do
    {:ok, conn} = Sqlite3.open(path)
    :ok = Sqlite3.execute(conn, "PRAGMA journal_mode=WAL")

    :ok =
      Sqlite3.execute(
        conn,
        "create table tickets(id integer primary key, title text); create index tickets_title on tickets(title); insert into tickets(title) values ('secret-ticket-title'); pragma user_version = 7"
      )

    Sqlite3.close(conn)
    path
  end

  defp rows(path, key, sql) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      if key, do: :ok = Sqlite3.execute(conn, "PRAGMA key = #{DbEncryption.pragma_key(key)}")
      {:ok, stmt} = Sqlite3.prepare(conn, sql)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      Sqlite3.release(conn, stmt)
      rows
    after
      Sqlite3.close(conn)
    end
  end
end
