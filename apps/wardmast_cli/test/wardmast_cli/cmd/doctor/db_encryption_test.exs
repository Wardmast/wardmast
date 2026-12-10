defmodule WardmastCli.Cmd.Doctor.DbEncryptionTest do
  use ExUnit.Case, async: true

  alias WardmastCli.Cmd.Doctor.DbEncryption

  @db "/home/op/.wardmast/arbiter.sqlite3"

  test "SQLCipher-encrypted database file is ok and names the cipher, not the key" do
    result =
      DbEncryption.result(%{
        "mode" => "sqlcipher",
        "encrypted_at_rest" => true,
        "database" => @db,
        "cipher_version" => "4.21.0 community",
        "key_source" => "ref",
        "cipher" => %{"hmac_algorithm" => "HMAC_SHA512", "kdf_algorithm" => "PBKDF2_HMAC_SHA512"},
        "output_log_root" => "/home/op/dev/logs",
        "output_log_volume" => "unknown",
        "fips_mode" => "not_enabled"
      })

    assert result.status == :ok
    assert result.detail =~ "SQLCipher 4.21.0 community"
    assert result.detail =~ "HMAC_SHA512"
    assert result.detail =~ "key from ref"
    # transcripts/output logs are outside the database file: say so
    assert result.detail =~ "/home/op/dev/logs"
    assert result.detail =~ "SQLCipher does not cover"
  end

  test "an encrypted volume is ok, detected or attested" do
    detected =
      DbEncryption.result(%{
        "mode" => "volume",
        "volume" => "dm_crypt",
        "database" => @db,
        "output_log_volume" => "dm_crypt"
      })

    assert detected.status == :ok
    assert detected.detail =~ "dm-crypt/LUKS detected"
    assert detected.detail =~ "encrypted (dm-crypt) volume too"

    attested =
      DbEncryption.result(%{
        "mode" => "volume",
        "volume" => "unknown",
        "volume_attested" => true,
        "database" => @db
      })

    assert attested.status == :ok
    assert attested.detail =~ "attested by the deployer"
  end

  test "the default (plain SQLite, no volume evidence) is a warning with the fix named" do
    result =
      DbEncryption.result(%{"mode" => "none", "key_configured" => false, "database" => @db})

    assert result.status == :warn
    assert result.detail =~ "plain SQLite"
    assert result.hint =~ "WARDMAST_DB_KEY_REF"
    assert result.hint =~ "WARDMAST_DB_VOLUME_ENCRYPTED"
    refute result.blocks_readiness
  end

  test "a configured key over a file that is not encrypted fails" do
    result =
      DbEncryption.result(%{
        "mode" => "none",
        "key_configured" => true,
        "file" => "plaintext",
        "cipher_available" => false,
        "database" => @db
      })

    assert result.status == :fail
    assert result.hint =~ "DbEncrypt"
  end

  test "an answer it cannot read is a warning, never ok" do
    assert DbEncryption.result(%{"weird" => true}).status == :warn
  end
end
