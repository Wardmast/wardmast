# Database encryption at rest (SC-28)

Wardmast's data — tickets, audit trail, configuration, run and transcript
*references* — lives in one SQLite file (`DATABASE_PATH`, default
`<data home>/arbiter.sqlite3`). The Cloak vault (`docs/secrets-at-rest.md`)
encrypts individual secret *fields*; this page covers encrypting the **whole
database file**.

## The decision

| | |
|---|---|
| **Primary path** | **SQLCipher**: the database file is AES-256 encrypted page by page, keyed from a secret pointer. Opt-in; the default is plain SQLite and is unchanged. |
| **Alternative** | An encrypted volume (LUKS/dm-crypt, a cloud provider's volume encryption) under the data home. Supported as an equally valid, *inherited* control: `arb doctor` detects dm-crypt and accepts a deployer attestation. |

Why SQLCipher is primary: it protects the database wherever the file ends up
(the live path, a deploy snapshot, a copied-off backup, a stolen disk image),
the key is held outside the host's disk by a secret manager, and it does not
depend on how the deployer provisioned the volume. Its costs: exqlite ships
plain SQLite, so the NIF has to be **built against SQLCipher** (below), and the
official release artifacts are not (yet) built that way. The volume path costs
nothing to build, but protects only that one volume (not the snapshots dir or a
backup copied elsewhere) and is only as strong as the deployer's setup — which
is why it is documented as an alternative, not the primary.

## What is, and is not, covered

| Data | SQLCipher | Encrypted volume |
|---|---|---|
| The SQLite database (+ `-wal`/`-shm`) | yes | yes, if on that volume |
| Deploy snapshots (`<data home>/snapshots/`) | yes — encrypted under the same key | yes, if on that volume |
| **Transcript/output logs** (`WARDMAST_OUTPUT_LOG_ROOT`, default `~/dev/arbiter-worker-logs`) | **no** — plain files outside the database | yes, **only if on an encrypted volume** |
| **Session-JSONL archive** (`docs/session-archive.md`), worktrees, attachments | **no** | yes, only if on an encrypted volume |

So SQLCipher alone does **not** make transcripts encrypted at rest. Put the
output-log root, the session archive and the data home on an encrypted volume
(or the same one). `arb doctor` reports whether the output-log root sits on a
dm-crypt volume and names it as uncovered when it cannot tell.

## Configuring the key

```
# ~/.wardmast/wardmast.env — no key value on disk
WARDMAST_DB_KEY_REF=aws-sm:prod/arbiter#db_key      # or file:/run/credentials/…, keychain:…
```

* The key is resolved like the other boot secrets (`docs/secrets-at-rest.md`):
  `WARDMAST_DB_KEY_REF` (any pointer form) wins over an inline `WARDMAST_DB_KEY`;
  an unresolvable pointer **fails the boot** rather than falling back to plaintext.
* A **64-hex-character** key (`openssl rand -hex 32`) is used raw as the 256-bit
  key. Any other string is a passphrase run through SQLCipher's PBKDF2-HMAC-SHA512
  (256 000 iterations). Prefer the raw key.
* **Back the key up separately from the database.** Losing it makes the database
  and every snapshot unrecoverable. It is a different key from the Cloak key
  (`WARDMAST_CLOAK_KEY`); keep both.
* **Fail-safe boot.** With a key set, the server refuses to start if the NIF is
  not SQLCipher (a `PRAGMA key` against plain SQLite is a silent no-op that would
  keep writing plaintext), if the file is still plaintext, or if the key does not
  decrypt it. With no key set it refuses an encrypted-looking file. Each message
  says what to do.

## Building against SQLCipher

```
scripts/build-sqlcipher.sh --prefix _build/sqlcipher     # needs curl, tclsh, a C compiler, OpenSSL headers
. _build/sqlcipher/exqlite.env                           # EXQLITE_USE_SYSTEM / _CFLAGS / _LDFLAGS
mix deps.compile exqlite --force                         # (and then mix release, as usual)
```

The script builds SQLCipher 4.21.0 (SQLite 3.54.1 core; checksum-pinned) as a
static library with the same feature flags exqlite uses for its bundled SQLite,
and the env file points exqlite's NIF build at it (`EXQLITE_USE_SYSTEM=1`).
`config :exqlite, force_build: true` already compiles the NIF from source.

**Proof it runs the app:** `scripts/test-sqlcipher.sh --full` builds that NIF and
runs the whole `apps/wardmast` suite with `WARDMAST_DB_KEY` set, i.e. on an
encrypted database; CI runs it as the `test-sqlcipher` job. Without `--full` it
runs `test/wardmast/db_encryption_test.exs`, whose `:sqlcipher` tests (excluded
on the default build) cover encryption, migration, rekey, revert and backup on
real files.

## Migrating an existing plaintext database

Offline, with the service **stopped**, using a SQLCipher build:

(`bin/wardmast eval` needs the service's environment: `set -a; . ~/.wardmast/wardmast.env; set +a` first.)

1. Take a backup the usual way (`arb server deploy` does; or copy the database
   with the service stopped) and set `WARDMAST_DB_KEY_REF` in the env file.
2. `bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:encrypt)"`

It exports the database into `<db>.new` under the key, verifies that copy (the
key opens it; `PRAGMA integrity_check`; table count), and only then moves the
original aside as `<db>.plaintext-<utc>.bak` (with its `-wal`/`-shm`) and renames
the new file into place with mode 0600. It prints one JSON line (`ok`,
`database`, `backup`, `bytes`) and exits non-zero on failure; a failure before
the swap changes nothing.

3. Start the service; `arb doctor` → `[ ok ] database encryption at rest`.
4. **Securely delete the `.plaintext-*.bak`** (it is the whole database in
   clear) and any older plaintext snapshots in `<data home>/snapshots/` once
   you have proven the encrypted database. They are the only plaintext copies.

**Reverting** (reversible from the backup): stop the service, unset the key and
rename `<db>.plaintext-<utc>.bak` back to `<db>` — or, to keep data written
since, with the key still set, `bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:decrypt)"`,
which writes a plaintext database (original kept as `<db>.encrypted-<utc>.bak`),
then unset the key.

## Rotating the key (rekey)

1. Put the new key where the old one was: set `WARDMAST_DB_KEY_REF` to the new
   secret and `WARDMAST_DB_KEY_OLD_REF` (or `WARDMAST_DB_KEY_OLD`) to the current
   one. Stop the service.
2. `bin/wardmast eval "Wardmast.Release.DbEncrypt.main(:rekey)"`

Same shape as the migration: the old key must open the database first (a wrong
`_OLD` key changes nothing), the re-encrypted copy is verified, the previous file
is kept as `<db>.pre-rekey-<utc>.bak` (still readable with the *old* key, so
rolling back is a rename plus restoring the old key) and the new file replaces
it, mode 0600.

3. Start the service, check `arb doctor`, remove `WARDMAST_DB_KEY_OLD*`.
4. **Existing deploy snapshots stay under the key they were taken with.** Keep
   the old key until the last snapshot encrypted with it has been pruned
   (`ARB_DEPLOY_BACKUP_RETAIN`, default 5) or until you no longer need to restore
   from it; destroy the old key after that. A compromised key means rotating *and*
   deleting every snapshot and copy taken under it.

Rekeying is offline because a running server holds connections keyed with the old
key, and it is a rewrite of the file (needs free space of about the database's
size).

## Backups, snapshots and restore

`arb server deploy`'s pre-swap snapshot (`docs/self-update.md`) keeps working:
the release's `Wardmast.Release.Backup` opens the live database with the key
(the env file is forwarded to `bin/wardmast eval`, so a `_REF` pointer is
resolved there), `VACUUM INTO` writes the snapshot encrypted under the same key,
and the integrity check runs on the *snapshot* re-opened with that key. A
snapshot that still has the plain SQLite header while a key is configured is
refused and removed rather than kept. Restoring (a failed deploy, or by hand with
the service stopped: copy the snapshot over `DATABASE_PATH`) needs the key that
matches the snapshot. The env-fingerprint sidecar records only a hash prefix of
the key *pointer*, never the key.

## Doctor

`arb server doctor` → `database encryption at rest` (`GET /api/server/db_encryption`):

* `ok` — the file is SQLCipher-encrypted (shows the cipher version, page MAC, KDF
  and key source, never the key), or the volume is encrypted — dm-crypt/LUKS
  detected under `DATABASE_PATH` (looking through LVM-on-LUKS), or attested with
  `WARDMAST_DB_VOLUME_ENCRYPTED=1` for a cloud/hardware volume a host cannot
  inspect.
* `warn` — neither (the default install).
* `fail` — a key is configured but the file is not encrypted.

## FIPS (BND-7) compatibility

SQLCipher 4 uses, through OpenSSL's libcrypto EVP interface: **AES-256-CBC**
page encryption, **HMAC-SHA512** per-page authentication, and
**PBKDF2-HMAC-SHA512** (256 000 iterations) to derive keys from a passphrase
(for a raw hex key the KDF is only a 2-iteration key-separation step: use a random
256-bit key). All of these are FIPS-approved algorithms and are provided by the
OpenSSL 3 FIPS provider, so a SQLCipher built against the same OpenSSL 3.5.x as
the FIPS release (`docs/fips-release.md`) *can* run on that provider when
`OPENSSL_CONF`/`OPENSSL_MODULES` point at it (which `WARDMAST_FIPS=1` exports for
the whole process). `arb doctor` shows `fips_mode` next to the cipher in
`GET /api/server/db_encryption`.

What this does **not** claim: SQLCipher itself is not a validated module; the
claim is only that every primitive it calls is an approved one served by OpenSSL.
The `fips.so` provider only loads into a libcrypto of the same 3.5.x line, so the
NIF's libcrypto must match it. **This was not exercised under the FIPS provider
here** (the build and tests above ran against the system OpenSSL 3.5.9 in
non-FIPS mode); verify with `PRAGMA cipher_provider_version` and the doctor check
on a FIPS-mode boot before relying on it.

## The alternative: an encrypted volume

Put `WARDMAST_DATA_HOME` (database, snapshots, logs, archives) on a LUKS volume
or a cloud-encrypted disk, with the key managed by the platform. Then:

* no SQLCipher build and no `WARDMAST_DB_KEY`; the database stays plain SQLite;
* `arb doctor` reports `ok` when it sees dm-crypt under `DATABASE_PATH`, or when
  you set `WARDMAST_DB_VOLUME_ENCRYPTED=1` (an attestation: Wardmast cannot see
  a provider's volume encryption, so it is only as true as the deployer says);
* transcript logs and archives are covered *because* they are on the same volume.

Use both when the snapshots or backups are copied off the volume, or when the
volume encryption is not yours to vouch for.

## Not yet in the official release artifacts

The published tarballs/images still bundle plain SQLite. Until a SQLCipher
variant is added to the release pipeline (like the `-fips` variant) an operator
who wants the primary path builds the release themselves with the env file from
`scripts/build-sqlcipher.sh` sourced before `mix release`.
