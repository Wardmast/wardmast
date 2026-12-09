defmodule WardmastCli.Cmd.Doctor.DbEncryption do
  @moduledoc """
  `arb server doctor`'s "database encryption at rest" check (BND-8, SC-28): is
  the SQLite database — tickets, audit, config, transcript references, not just
  the Cloak-encrypted secret fields — encrypted at rest?

  The server answers `GET /api/server/db_encryption` (`Wardmast.DbEncryption.status/0`);
  this turns that into a result:

    * `ok` — the database file itself is SQLCipher-encrypted (`mode: "sqlcipher"`),
      or the volume under it is encrypted: detected (dm-crypt/LUKS) or attested by
      the deployer (`WARDMAST_DB_VOLUME_ENCRYPTED=1`).
    * `warn` — neither: plain SQLite on a volume nothing says is encrypted. The
      default install, so a warning rather than a failure.
    * `fail` — a key is configured but the file is not encrypted (the server
      refuses to boot in that state, so seeing it means something is inconsistent).

  Transcript/output logs and session archives are plain files outside the
  database; SQLCipher does not cover them, only an encrypted volume does. The
  detail names them whenever their volume is not known to be encrypted.
  """

  alias WardmastCli.Cmd.Doctor.Checks.Result
  alias WardmastCli.Version

  @name "database encryption at rest"
  @doc_path "docs/database-encryption.md"

  @spec result(map()) :: Result.t()
  def result(%{"mode" => "sqlcipher"} = body) do
    cipher = body["cipher"] || %{}

    %Result{
      name: @name,
      status: :ok,
      detail:
        "database file is SQLCipher #{body["cipher_version"] || ""}-encrypted " <>
          "(page MAC #{cipher["hmac_algorithm"] || "?"}, KDF #{cipher["kdf_algorithm"] || "?"}; " <>
          "key from #{body["key_source"] || "?"}); #{logs_note(body)}",
      meta: %{mode: "sqlcipher", fips_mode: body["fips_mode"]}
    }
  end

  def result(%{"mode" => "volume"} = body) do
    how =
      if body["volume"] == "dm_crypt",
        do: "dm-crypt/LUKS detected under #{body["database"]}",
        else: "attested by the deployer (WARDMAST_DB_VOLUME_ENCRYPTED=1)"

    %Result{
      name: @name,
      status: :ok,
      detail:
        "database file is plain SQLite; its volume is encrypted (#{how}). " <>
          "Inherited control: the deployer owns the volume key. #{logs_note(body)}",
      meta: %{mode: "volume"}
    }
  end

  def result(%{"key_configured" => true} = body) do
    %Result{
      name: @name,
      status: :fail,
      detail:
        "a database key is configured but #{body["database"]} is not an encrypted database " <>
          "(file: #{body["file"]}, SQLCipher loaded: #{body["cipher_available"]})",
      hint:
        "Encrypt it offline with `bin/wardmast eval \"Wardmast.Release.DbEncrypt.main(:encrypt)\"`, " <>
          "or unset WARDMAST_DB_KEY. See #{Version.doc_url(@doc_path)}.",
      blocks_readiness: false
    }
  end

  def result(%{"mode" => "none"} = body) do
    %Result{
      name: @name,
      status: :warn,
      detail:
        "the database (#{body["database"]}) is plain SQLite and nothing says its volume is " <>
          "encrypted: tickets, audit and config are readable from the file or a copy of it",
      hint:
        "Run a SQLCipher build with WARDMAST_DB_KEY_REF set (docs: #{Version.doc_url(@doc_path)}), " <>
          "or put the data home on an encrypted volume and set WARDMAST_DB_VOLUME_ENCRYPTED=1.",
      blocks_readiness: false
    }
  end

  def result(other) do
    %Result{
      name: @name,
      status: :warn,
      detail:
        "could not check: the server answered in a shape this CLI does not read: #{inspect(other)}",
      hint: "Re-run `ward server doctor`; if it persists, check `ward server version`.",
      blocks_readiness: false
    }
  end

  defp logs_note(%{"output_log_volume" => "dm_crypt"}),
    do: "output logs are on an encrypted (dm-crypt) volume too."

  defp logs_note(%{"output_log_root" => root}) when is_binary(root) and root != "",
    do:
      "Transcript/output logs under #{root} are plain files that SQLCipher does not cover; " <>
        "keep them on an encrypted volume."

  defp logs_note(_), do: ""
end
