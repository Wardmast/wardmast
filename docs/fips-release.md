# FIPS-Capable Release Build (`wardmast-<ver>-fips`)

Wardmast ships an optional FIPS-capable Linux x86_64 release variant (`wardmast-<tag>-fips.tar.gz` and `ghcr.io/<owner>/wardmast-controller:<ver>-fips`) whose BEAM `:crypto` NIF links OpenSSL 3 statically (`--disable-dynamic-ssl-lib`, `no-shared`) and bundles the OpenSSL 3 FIPS provider (`fips.so`) so FIPS mode can be enabled at boot with `WARDMAST_FIPS=1`.

The standard non-FIPS release (`arbiter-<tag>-linux.tar.gz` and `wardmast-controller:<ver>`) is unchanged.

## Expected Validated Module and Deployer Responsibility

- **Expected module**: OpenSSL 3.5.9 FIPS Provider (`openssl/ossl-modules/fips.so`, built from upstream `openssl-3.5.9.tar.gz` via `scripts/build-release-otp.sh --fips`).
- **Expected CMVP validation**: OpenSSL FIPS Provider 3.5.9 corresponds to NIST CMVP FIPS 140-3 Certificate #5586.
- **Deployer responsibility**: Confirming the active CMVP certificate, validating that the module binary hash/HMAC (`openssl/fipsmodule.cnf`), host OS/architecture coverage, and runtime operational environment satisfy your compliance boundary is the **deployer's** responsibility.

## Building

1. Build OTP 29 with OpenSSL 3.5.9 FIPS support:

       bash scripts/build-release-otp.sh --fips --prefix /opt/otp-fips

2. Assemble the release with `WARDMAST_FIPS_BUILD=1`:

       WARDMAST_FIPS_BUILD=1 WARDMAST_FIPS_OPENSSL_DIR=/opt/otp-fips/openssl MIX_ENV=prod mix release wardmast

This bundles:
- `openssl/ossl-modules/fips.so` (the OpenSSL 3 FIPS provider module, ELF `NEEDED` glibc-only)
- `openssl/openssl.cnf` (portable self-contained config with `fipsmodule.cnf` `[fips_sect]` inlined)
- `openssl/fipsmodule.cnf` (the `fipsinstall` output for auditing)

## Booting in FIPS Mode

Set `WARDMAST_FIPS=1` (or `true`) in the service environment:

```sh
export WARDMAST_FIPS=1
```

At boot:
1. `rel/env.sh.eex` (and `bin/ward`) detects `WARDMAST_FIPS=1`, exports `OPENSSL_CONF=$RELEASE_ROOT/openssl/openssl.cnf` and `OPENSSL_MODULES=$RELEASE_ROOT/openssl/ossl-modules`, and adds `-crypto fips_mode true` to `ELIXIR_ERL_OPTIONS` before the BEAM starts. If the release does not bundle the FIPS provider, `env.sh` exits immediately with a clear error.
2. `config/runtime.exs` and `Wardmast.Application.start/2` call `Wardmast.Fips.enforce_from_env!/0`, which verifies `:crypto.info_fips() == :enabled` and `fips_provider_available == true`, failing fast with a clear error if FIPS is unavailable (for example, `:not_supported` on a non-FIPS OTP build).

## Doctor Verification

`arb server doctor` (`GET /api/server/fips`, `Wardmast.Fips.status/0`) reports:
- `[ ok ] FIPS cryptography` when `crypto:info_fips() == enabled`, including the OpenSSL FIPS provider version (`fips_provider_buildinfo`) and linked OpenSSL version.
- `[fail]` if `WARDMAST_FIPS=1` was requested while FIPS mode is not enabled.
- `[n/a ]` when running a standard non-FIPS build or a FIPS-capable build without `WARDMAST_FIPS=1`.

## TLS Restrictions Under FIPS Mode

When `Wardmast.Fips.enabled?/0` is true:
- **Phoenix Endpoint (`WardmastWeb.Endpoint`)** `:https` (if configured), **Pod Channel listeners** (`Wardmast.NodeAgent.PodChannel.Tls` on `:9443` and `:9444`), **outbound `Req` / `Finch` HTTP** (`Wardmast.Fips.ReqPlugin`, `WardmastWeb.Finch`), and **Node Agent WebSocket** (`Wardmast.NodeAgent.WsClient`) restrict TLS to:
  - Protocols: TLS 1.3 and TLS 1.2 (or TLS 1.2-only when `WARDMAST_BRIDGE_TLS12_ONLY=true`)
  - Ciphers: AES-256-GCM and AES-128-GCM with ECDHE/DHE-RSA (`TLS_AES_256_GCM_SHA384`, `TLS_AES_128_GCM_SHA256`, `ECDHE-{ECDSA,RSA}-AES{256,128}-GCM-SHA{384,256}`, `DHE-RSA-AES{256,128}-GCM-SHA{384,256}`) — `chacha20_poly1305`, `dhe_dss`, static `ecdh_*`, CBC, 3DES, and RC4 are excluded
  - Curves / Groups: NIST P-384, P-256, P-521 (`:secp384r1`, `:secp256r1`, `:secp521r1`) — `x25519`, `x448`, and `brainpool*` are excluded
  - Signature algorithms: NIST ECDSA, RSA-PSS, RSA-PKCS1 with SHA-256/384/512

## Cryptographic Primitive Audit

- **At-rest encryption (`Wardmast.Vault` / `Cloak` / `AshCloak`)**: Uses `Cloak.Ciphers.AES.GCM` (`:aes_256_gcm`, 32-byte keys from `WARDMAST_CLOAK_KEY` / `WARDMAST_CLOAK_KEY_REF`, 12-byte random IV via `:crypto.strong_rand_bytes/1`). `Wardmast.Vault.init/1` enforces AES-256-GCM with 32-byte key and 12-byte IV when FIPS mode is active.
- **Session / MCP tokens (`Plug.Crypto`, `Wardmast.MCP`)**: Uses HMAC-SHA256 (`Plug.Crypto.MessageVerifier`) and PBKDF2-HMAC-SHA256 (`Plug.Crypto.KeyGenerator`). `encryption_salt` (which uses ChaCha20-Poly1305 in `Plug.Crypto.MessageEncryptor`) is not used.
- **X.509 Pod Channel certs (`Wardmast.NodeAgent.PodChannel.Cert`)**: Uses ECDSA P-256 (`:secp256r1`) with SHA-256 signatures and RFC 7093 Method 1 truncated SHA-256 (`binary_part(:crypto.hash(:sha256, pub), 0, 20)`) for SubjectKeyIdentifier / AuthorityKeyIdentifier (replacing SHA-1).
- **Artifact / integrity verification**: `Wardmast.Worker.CliFetcher.Integrity` accepts SHA-256/384/512 only (explicitly rejects SHA-1); release/binary verification uses SHA-256 and Ed25519 (`WardmastCli.Cmd.ReleaseDeploy.AppUpdate`).
- **GitHub App JWT (`Wardmast.Worker.GitCredential`)**: RS256 (`:public_key.sign(..., :sha256, key)`).
- **Non-security hashes / fingerprints / IDs**: All direct `:crypto.hash/2` calls across `apps/` use `:sha256` (content hashes, cache keys, UI labels, secret fingerprints, token digests); all random tokens/nonces/IDs use `:crypto.strong_rand_bytes/1`. Note: Bandit's WebSocket handshake (`Bandit.WebSocket.Handshake`) uses SHA-1 as mandated by RFC 6455 `Sec-WebSocket-Accept`, which is non-security protocol framing permitted by OpenSSL 3's FIPS provider.
