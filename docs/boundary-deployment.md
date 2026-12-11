# Boundary deployment guide (for ISSOs)

Audience: the Information System Security Officer who has to decide whether
Wardmast can sit inside an authorization boundary and what to write about it in
the System Security Plan (SSP). It describes what Wardmast **does today**,
taken from the code and the per-feature docs, and marks plainly what it does
**not** do.

**Scope and non-claims**

* This is engineering documentation, not an assessment. Wardmast has no
  authorization, certification or attestation of its own, and nothing here says
  otherwise.
* This guide makes **no statement about the FedRAMP status of any third-party
  service** (model providers, forges, cloud secret stores, registries). The
  deployer must confirm each service they connect against their ISSO's
  guidance and the FedRAMP Marketplace (<https://marketplace.fedramp.gov>).
* "Mapped to a control" below means Wardmast offers a mechanism that supports
  it, not that the control is satisfied. Satisfaction is the deployer's
  assessment.
* **Not shipped, so not in this guide as a feature:** native OIDC/SAML single
  sign-on for the dashboard, and a push/stream audit export to a SIEM. Both are
  addressed under "Gaps and compensating measures".

## 1. Architecture and trust boundaries

Wardmast is a single Elixir/Phoenix service (the *coordinator*) with one
SQLite database, plus the agent processes it launches (*workers*).

| Component | What it is | Where it runs |
|---|---|---|
| Coordinator (`wardmast` release, default port 4848) | Dashboard (LiveView), `/api` and `/mcp` (bearer-token), operator socket, schedulers, quota pollers | The host you deploy to |
| Database | One SQLite file (`DATABASE_PATH`, under the data home) holding tickets, the audit trail, configuration, run and transcript *references* | Host disk |
| Output logs / session archive | Plain files (`WARDMAST_OUTPUT_LOG_ROOT`, `docs/session-archive.md`) | Host disk |
| Workers | Agent CLIs (Claude, Codex, ...) in a git worktree, optionally in a bwrap/podman sandbox with an egress proxy and allowlist (`docs/worker-security.md`) | Coordinator host, or registered remote nodes / Kubernetes (`docs/remote-workers-runbook.md`) |
| `ward` / `arb` CLI | Operator and coordinator command line | Operator workstation or the host |

Trust boundaries:

1. **Operator ↔ coordinator.** The operator socket and `arb dashboard login`
   require *operator proof*; coordinator and worker tiers get narrower bearer
   tokens (`docs/design/tier-proof-boundaries.md`). Loopback is not treated as
   an identity (`docs/remote-access.md`, "Dashboard login").
2. **Coordinator ↔ worker.** Workers get short-lived scoped tokens
   (`Wardmast.MCP`, default 4 h) and run under a configurable permission and
   sandbox policy (`docs/worker-security.md`).
3. **Coordinator ↔ configured endpoints.** Every outbound call goes to an
   endpoint the deployer configured (model gateway, forge, tracker, secret
   store, mirrors) or, when boundary mode is off, to the public defaults. The
   next section lists them.
4. **Host ↔ everything else.** Disk encryption of transcripts and archives,
   network segmentation, OS hardening and log retention are inherited from the
   host.

The prompts and code a worker sends to its model provider leave the boundary
**from the worker**, to whatever endpoint that provider account is configured
for (section 4.6). Boundary mode governs Wardmast's own egress; it does not
inspect agent traffic. Use the worker egress allowlist
(`docs/worker-security.md`) to constrain it.

## 2. Data-flow diagram

```mermaid
flowchart LR
  subgraph Boundary["Authorization boundary (deployer's host / enclave)"]
    Op["Operator browser / arb CLI"]
    subgraph Host["Coordinator host"]
      Coord["Wardmast coordinator<br/>dashboard, /api, /mcp"]
      DB[("SQLite DB<br/>(SQLCipher optional)")]
      Logs[("Output logs,<br/>session archive")]
      Worker["Workers<br/>(sandbox + egress proxy)"]
    end
    Proxy["Identity-aware reverse proxy / VPN<br/>(deployer-provided)"]
  end

  subgraph Configured["Endpoints the deployer configures (inside or outside the boundary)"]
    Model["Model endpoint per account<br/>custom base URL / Bedrock / Vertex"]
    Forge["Forge: GitHub Enterprise Server /<br/>self-managed GitLab (internal CA)"]
    Tracker["Issue tracker"]
    Secrets["Secret store<br/>(file:, env:, aws-sm:, aws-ssm:, keychain:)"]
    Mirror["Internal mirrors:<br/>registry prefix, npm, GitHub API / update feed"]
  end

  Public["Public defaults<br/>(api.anthropic.com, ghcr.io, registry.npmjs.org,<br/>api.github.com, ...)"]

  Op -->|HTTPS / token login| Proxy --> Coord
  Coord <--> DB
  Coord --> Logs
  Coord -->|spawn| Worker
  Worker -->|prompts, code, transcripts| Model
  Worker -->|git over HTTPS, PRs| Forge
  Coord -->|issues, CI status| Tracker
  Coord -->|resolve references| Secrets
  Coord -->|image / CLI / update fetches| Mirror
  Coord -. "blocked when boundary_mode is on" .-> Public
```

What leaves the host, and where it goes:

| Flow | Destination | Controlled by | Under boundary mode |
|---|---|---|---|
| Model traffic (prompts, code, transcripts) | The account's endpoint: public Anthropic API by default, or `custom_base_url`, `bedrock` or `vertex` | Per provider account `endpoint_config` (section 4.6) | Not gated: this is a configured endpoint. The worker egress allowlist follows the account's host |
| Forge API and git | GitHub / GitLab host you configure; internal CA via `WARDMAST_FORGE_CA_BUNDLE` | Workspace forge config, section 4.9 | Not gated; doctor probes each configured self-hosted forge with the configured CA |
| Issue tracker | Tracker you configure | Workspace tracker config | Not gated |
| Secret store lookups | `aws-sm:` / `aws-ssm:` endpoints, or local `file:` / `env:` / `keychain:` | `docs/secrets-at-rest.md` | Not gated |
| Update check | GitHub API or `WARDMAST_UPDATE_FEED` | `WARDMAST_UPDATE_CHECK`, `WARDMAST_GITHUB_API`, `WARDMAST_UPDATE_FEED` | Off unless an internal (non-public) mirror is set |
| Crash reporting (AppSignal) | Opt-in vendor service | `docs/crash-reporting-schema.md` | Forced off |
| Dashboard fonts | None: fonts are served locally from `/fonts/*` | n/a | n/a |
| Container image pulls (controller, sidecar, chart, base layers) | Public registries by default | `boundary.registry_prefix` / `WARDMAST_INTERNAL_REGISTRY` | Public registries refused; only the internal prefix allowed |
| Agent CLI downloads (npm, GitHub releases, Google Cloud Storage) | Public by default | `WARDMAST_NPM_REGISTRY`, `WARDMAST_GITHUB_API` | Refused unless a mirror is set; pre-cached CLIs keep working |
| Provider usage / quota polling | Provider usage endpoints | The account's endpoint | Public endpoints skipped unless the account has a non-public one |
| Tailscale `curl \| bash` node join | Public installer | Routes `GET /nodes/join`, `GET /join`, `POST /nodes/pair` | Refused |

The authoritative list of what boundary mode switches off is the moduledoc of
`apps/wardmast/lib/wardmast/boundary_mode.ex`; `arb doctor` runs a boundary
check, and `GET /api/server/boundary_mode` returns the live state.

## 3. Configuration checklist

Set variables in the service environment file (`~/.wardmast/wardmast.env`) and
prefer `*_REF` pointers over inline secrets (`docs/secrets-at-rest.md`). After
configuring, run `arb server doctor` and keep its output as evidence.

### 3.1 Boundary mode (egress)

- [ ] `WARDMAST_BOUNDARY_MODE=true` (or the `boundary_mode` installation
  setting). Accepts `true`/`1`/`false`/`0`; anything else fails the boot.
- [ ] `WARDMAST_INTERNAL_REGISTRY=<host[:port][/path]>` (or setting
  `boundary.registry_prefix`) pointing at your mirror of the controller,
  sidecar, chart and base images.
- [ ] If you want update checks: `WARDMAST_UPDATE_FEED` or `WARDMAST_GITHUB_API`
  set to an internal mirror. Otherwise leave unset (the check stays off).
- [ ] `WARDMAST_NPM_REGISTRY` set to an internal npm mirror, or pre-bake the
  agent CLIs into the worker image.
- [ ] Confirm with `GET /api/server/boundary_mode` / `arb doctor` (the
  `boundary mode` check) that it reports enabled with no problems listed.

### 3.2 Identity, sessions and lockout (IA, AC, SC-10)

Source: `apps/wardmast_web/lib/wardmast_web/auth_policy.ex`. All are seconds
unless stated; all default to today's behavior (no idle timeout, 7-day session,
no lockout, no banner).

- [ ] `WARDMAST_SESSION_IDLE_TIMEOUT`: reject a dashboard session after this
  long without a request.
- [ ] `WARDMAST_SESSION_MAX_AGE`: absolute dashboard session lifetime
  (default 604800).
- [ ] `WARDMAST_AUTH_LOCKOUT_MAX_ATTEMPTS`, `WARDMAST_AUTH_LOCKOUT_WINDOW`
  (default 300), `WARDMAST_AUTH_LOCKOUT_DURATION` (default 900): failed-login
  lockout for the dashboard and API tokens, keyed by source address. A lockout
  emits a `Logger.warning` and a `[:wardmast_web, :auth, :lockout]` telemetry
  event (`WardmastWeb.AuthLockout`).
- [ ] `WARDMAST_LOGIN_BANNER`: system-use notice shown before sign-in
  (AC-8).
- [ ] `WARDMAST_TOKEN_DEFAULT_TTL`: default API/MCP token lifetime (seconds);
  worker tokens are short-lived (`worker_max_age`, `Wardmast.MCP`).
- [ ] Dashboard access mode: keep the default one-time token login. Leave
  `WARDMAST_DASHBOARD_TRUST_LOOPBACK` unset (off). Use
  `WARDMAST_DASHBOARD_TAILSCALE_LOGINS` only if Tailscale is within your
  boundary. `arb server doctor` reports the active mode.

**OIDC / SSO.** Wardmast does not ship an OIDC or SAML login for the
dashboard. The dashboard's identity seam is `WardmastWeb.DashboardAuth`
(`config :wardmast_web, :dashboard_auth, MyModule`); an implementation can be
supplied by the deployer (`docs/remote-access.md`, "Replacing it"), or an
identity-aware reverse proxy can sit in front. (The `Wardmast.Grok.Oidc` module
is an outbound token refresh for one model provider, not a login.)

### 3.3 FIPS build

Source: `docs/fips-release.md`, `apps/wardmast_release_env/lib/wardmast/fips.ex`.

- [ ] Deploy the `wardmast-<tag>-fips` tarball or the `-fips` controller
  image, not the standard release.
- [ ] `WARDMAST_FIPS=1`. The boot fails if `:crypto.info_fips()` is not
  `enabled`.
- [ ] `arb server doctor` shows `[ ok ] FIPS cryptography`
  (`GET /api/server/fips`).
- [ ] Confirm the validated module certificate, binary hash and host OS
  coverage yourself; the doc names the expected module but certificate
  confirmation is the deployer's job.
- [ ] Optional `WARDMAST_BRIDGE_TLS12_ONLY=true` restricts the pod-channel
  listeners to TLS 1.2.

### 3.4 Encryption at rest

Source: `docs/database-encryption.md`, `docs/secrets-at-rest.md`.

- [ ] Secret fields: `WARDMAST_CLOAK_KEY_REF` (preferred) or
  `WARDMAST_CLOAK_KEY`; rotation per `docs/cloak-key-rotation.md`
  (`WARDMAST_CLOAK_KEY_OLD_REF`, `WARDMAST_CLOAK_KEY_GENERATION`).
- [ ] Whole database: `WARDMAST_DB_KEY_REF` (preferred) or `WARDMAST_DB_KEY`
  with a **SQLCipher build** of the NIF. The official release artifacts are
  **not** built that way yet; you build it with `scripts/build-sqlcipher.sh`.
  Rekey with `WARDMAST_DB_KEY_OLD[_REF]`.
- [ ] Or, as an inherited control, put the data home on a dm-crypt / cloud
  encrypted volume; set `WARDMAST_DB_VOLUME_ENCRYPTED=1` only if the volume
  encryption is one doctor cannot see and you vouch for it.
- [ ] Transcript logs (`WARDMAST_OUTPUT_LOG_ROOT`) and the session archive are
  **not** covered by SQLCipher. Put them on an encrypted volume.
- [ ] SQLCipher under the FIPS provider has **not** been exercised
  (`docs/database-encryption.md`, "FIPS (BND-7) compatibility"). Verify before
  relying on it.
- [ ] `arb server doctor` shows `database encryption at rest`
  (`GET /api/server/db_encryption`).

### 3.5 SBOM and signature verification

Source: `docs/release-process.md`, `scripts/generate-sbom.exs`.

- [ ] Each release ships a CycloneDX 1.5 SBOM
  (`arbiter-<tag>-sbom.cdx.json`) and, when the project's release signing is
  enabled, cosign keyless bundles (`<asset>.sigstore.json`) plus SLSA
  provenance. Without the bundle the verification step below refuses.
- [ ] Verify downloads with `cosign verify-blob` and `sha256sum -c` (commands
  in `docs/release-process.md`), or run
  `ward server deploy --verify-signature`, which refuses the deploy on any
  failure.
- [ ] Import the SBOM into your own component inventory (SBOM review is the
  deployer's, covering CM-8 / SR-4).

### 3.6 Forge CA and self-hosted forges

Source: `apps/wardmast/lib/wardmast/forge/trust.ex`,
`apps/wardmast/lib/wardmast/doctor/forge_reach.ex`.

- [ ] `WARDMAST_FORGE_CA_BUNDLE=<path to PEM>` for GitHub Enterprise Server or
  self-managed GitLab with an internal CA. It is additive to the system store
  and is propagated to workers (`SSL_CERT_FILE`, `GIT_SSL_CAINFO`,
  `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `NODE_EXTRA_CA_CERTS`).
- [ ] Configure the self-hosted forge `base_url` / `host` explicitly in the
  workspace tracker and merger configs. `arb server doctor`
  (`GET /api/server/forge_reach`) probes each configured self-hosted host with
  the configured CA bundle and reports whether the bundle is present and the
  host reachable. Public hosts are skipped by that probe, so review your
  configs rather than assuming a mis-set URL is caught.

### 3.7 Model endpoint per account

Source: `apps/wardmast/lib/wardmast/accounts/endpoint.ex`.

- [ ] For each Claude provider account set `endpoint_config` with a `kind` of
  `custom_base_url` (with `base_url`), `bedrock` (with `region`) or `vertex`
  (with `region`, optional `project_id`). Keys: `kind`, `base_url`, `region`,
  `project_id`, `model_map`, `credential_ref`, `credential_env_var`.
- [ ] `credential_ref` must be a secret pointer, never a literal.
- [ ] The worker egress allowlist and the quota poller follow the configured
  endpoint instead of `api.anthropic.com:443`.
- [ ] Whether the chosen gateway or cloud region is authorized for your data
  is the deployer's determination (see the scope note above).

### 3.8 Audit and logging

- [ ] Task state changes are recorded with an actor label
  (`operator:<identity>`, `coordinator`, `worker:<id>`, ...) via AshPaperTrail
  and shown in the dashboard at `/audit` (`WardmastWeb.AuditLogLive`).
- [ ] Worker egress decisions (allow/deny, host, port, run id) are written as
  `Wardmast.Worker.Egress.Event` rows before traffic is forwarded
  (`Wardmast.Worker.Egress.Audit`).
- [ ] Lockouts are logged and emitted as telemetry (above).
- [ ] No SIEM exporter ships. Forward the service's journald / stdout stream
  with your host log shipper, and attach a handler to the telemetry event if
  you need lockouts as structured events. Database-resident audit rows are
  not streamed anywhere.

### 3.9 Host and network (deployer only)

- [ ] TLS in front of the dashboard (Wardmast listens on loopback by default).
- [ ] Segment the host; permit egress only to the endpoints in section 2.
- [ ] Back the keys up separately from the database.

## 4. Control-support matrix (NIST SP 800-53 Rev 5, High baseline families)

Columns: **Wardmast provides** (a mechanism in the code), **Inherited from
host / environment** (the control lives outside Wardmast), **Deployer must
configure or supply**. A blank cell means not applicable.

| Family | Wardmast provides | Inherited | Deployer must configure / supply |
|---|---|---|---|
| **AC** Access Control | Operator-proof tiering for operator vs. coordinator vs. worker tokens; no address-based dashboard bypass; worker permission modes and sandbox (`docs/worker-security.md`); login banner (AC-8, `WARDMAST_LOGIN_BANNER`) | OS accounts and file permissions on the data home | Network access policy to the dashboard; remote-access method; per-account permission policy; account management procedures (no built-in user directory or roles beyond the token tiers) |
| **AT** Awareness and Training | | | All of it |
| **AU** Audit and Accountability | Actor-attributed task audit trail (`/audit`); egress allow/deny events; lockout log and telemetry | Host log storage, clocks, protection of log files | Log forwarding and retention; SIEM integration (none shipped); review procedures |
| **CA** Assessment, Authorization, Monitoring | `arb server doctor` checks (boundary, FIPS, DB encryption, forge reach, dashboard auth) usable as continuous-monitoring evidence | | Assessment, authorization, POA&M |
| **CM** Configuration Management | Release SBOM (CycloneDX); signed release assets and `--verify-signature`; pinned toolchain versions; settings registry | OS baseline and patching | Baseline configuration, change control, component inventory |
| **CP** Contingency Planning | Pre-deploy snapshot and restore (`docs/self-update.md`); encrypted snapshots under SQLCipher | Storage, backup media, alternate site | Backup of keys separately from data; recovery objectives; testing |
| **IA** Identification and Authentication | One-time token login (operator proof); optional Tailscale identity allowlist; failed-login lockout; token TTLs; secrets resolved from references, not stored in config | | MFA and federated identity (no OIDC/SAML shipped: supply a `DashboardAuth` implementation or an identity-aware proxy); credential policy |
| **IR** Incident Response | Lockout audit; crash reporting is opt-in and forced off in boundary mode | | Incident response plan, reporting, forensics |
| **MA** Maintenance | `ward server deploy` with snapshot and optional signature verification | Physical and OS maintenance | Maintenance procedures |
| **MP** Media Protection | Database encryption (SQLCipher); sanitization guidance for the plaintext backup after migration | Volume encryption, media handling and disposal | Encrypt transcript logs and archives (not covered by SQLCipher); media sanitization |
| **PE** Physical and Environmental | | All of it | |
| **PL** Planning | This guide | | SSP, rules of behavior |
| **PM** Program Management | | | All of it |
| **PS** Personnel Security | | | All of it |
| **PT** PII Processing | Data stays on the host; project has no access (`docs/privacy-policy.md`) | | Privacy assessment; what transcripts and tickets contain |
| **RA** Risk Assessment | SBOM for vulnerability scanning input | | Scanning, risk assessment |
| **SA** System and Services Acquisition | SBOM; signed provenance (SLSA); pinned dependencies | | Supply-chain review; confirm each connected service with your ISSO and marketplace.fedramp.gov |
| **SC** System and Communications Protection | FIPS-capable build (`WARDMAST_FIPS=1`) with restricted TLS suites; TLS-restricted pod channel; boundary mode (egress deny of non-configured endpoints, SC-7); session timeouts (SC-10); encryption at rest for secret fields (Cloak AES-256-GCM) and, with a SQLCipher build, the database (SC-28); forge CA trust | Network boundary devices, kernel, TLS termination of the dashboard, validated-module certificate and host coverage | Terminating TLS; FIPS validation evidence; key management and rotation; network segmentation |
| **SI** System and Information Integrity | Redaction of resolved secrets from logs; signed release verification; fail-fast boot when FIPS or encryption is misconfigured | OS patching, malware protection | Flaw remediation, monitoring, alerting |
| **SR** Supply Chain Risk Management | SBOM, signatures, provenance, boundary mode restricting public pulls and downloads | | Mirror content, vetting of upstream |

Control families Wardmast has no mechanism for (AT, PE, PM, PS) are listed so
the SSP can say "inherited or fully deployer-owned", not left silent.

## 5. Gaps and compensating measures

| Gap | Today | Compensating measure |
|---|---|---|
| No native OIDC / SAML dashboard login | Token login, optional Tailscale allowlist | Identity-aware reverse proxy, or a custom `WardmastWeb.DashboardAuth` |
| No SIEM export | Logs and telemetry on the host; audit rows in the database | Host log shipper; telemetry handler; periodic export of the database audit data |
| SQLCipher not in official artifacts | Plain SQLite by default | Build with `scripts/build-sqlcipher.sh`, or encrypted volume |
| SQLCipher under FIPS provider untested | Algorithms are approved ones, not exercised | Verify on a FIPS-mode boot before relying on it |
| Transcripts outside the database | Plain files | Encrypted volume |
| Release signatures opt-in per release | Bundles may be absent | `--verify-signature` refuses unsigned releases; verify checksums |
| Model traffic is not inspected | Goes to the configured endpoint | Egress allowlist; gateway you operate |

## 6. Settings referenced in this guide

Every environment variable, setting and config key above exists in the code;
`apps/wardmast/test/wardmast/boundary_deployment_doc_test.exs` fails if one of
them stops being referenced there. The PR description lists each with its
source file.
