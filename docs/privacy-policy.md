> **DRAFT: not approved, not in force.** For operator review. Replace `[LEGAL ENTITY]`, `[CONTACT EMAIL]` and `[EFFECTIVE DATE]` and delete this banner before publishing.

# Wardmast Privacy Policy

**Effective date:** [EFFECTIVE DATE]

## Who we are

Wardmast (also called Arbiter) is self-hosted software. You run it on your own machines. The controller for the limited data described in this policy is **[LEGAL ENTITY]** ("we", "the project"). Contact: **[CONTACT EMAIL]**.

The short version: **the project receives nothing from your install unless you opt in to crash reporting.** Apart from the GitHub version check (section 2), the dashboard fonts (section 3) and the public package and image sources listed in section 4, your install contacts only services you configure. None of these requests carry data about you or your work.

## 1. Opt-in crash reporting (the only data the project receives)

- **Off by default.** With no API key configured the feature is hidden and sends nothing, queues nothing and makes no DNS lookup. Even with a key, it stays off until you turn it on in **Settings → Crash reporting**.
- **Opt out any time** on the same screen. Sending stops immediately, an in-flight send is cancelled, and unsent reports (including pending desktop-shell panic files) are deleted.
- **Crash reports only.** No usage analytics, session metrics or telemetry events.
- **Processor:** reports go to AppSignal (`https://appsignal-endpoint.net/errors`, or an endpoint the operator of the install configures), which stores them on our behalf. AppSignal retains reports according to its own retention settings for the project's plan: [RETENTION PERIOD, confirm in the AppSignal account before publishing]. We use them only to fix crashes.

**What is sent (schema v1, `docs/crash-reporting-schema.md`):**

| Field | Content |
| --- | --- |
| `timestamp` | Unix time of the crash |
| `namespace` | `server` or `desktop-shell` |
| `revision` | App version, plus build SHA when known |
| `error.name` | Exception module name or sanitized exit reason (generic `Exception`, `exit:error` or `ErlangError` if it is not a plain identifier), or `RustPanic` |
| `error.message` | Only for a fixed list of built-in exception types whose text is a template built from identifiers (for example `key :worker_id not found`), and only if it still passes secret redaction and a safety check. Otherwise omitted. Rust panics send a message only for a static string literal. |
| `error.backtrace` | Stack frames as `module.function/arity (relative_path:line)`; argument values removed, paths cut to `apps/`, `lib/`, `test/`, `deps/`, `src/` or the file name; at most 50 frames |
| `tags.schema_version` | `1` |
| `tags.install_id` | Random UUID generated for your install; you can reset it on the Settings screen |
| `tags.app_version`, `tags.os`, `tags.arch`, `tags.component` | Version, OS family, CPU architecture, `elixir-server` or `rust-shell` |

AppSignal, as the receiving service, also sees the network address the request comes from. We do not use it and do not add it to the report.

**What is never sent:** transcripts or terminal output; prompts; source code or argument values; repository, workspace, file-system or home paths; ticket text; usernames, hostnames, machine identifiers; environment variables or configuration; secrets, tokens or credentials; request params, environment, breadcrumbs or session data. Messages are allowlisted, not blocklisted, and if one looks unsafe it is dropped rather than sent (`Wardmast.CrashReporting.Sanitizer`, which also runs `Wardmast.Redaction`).

Reports are rate-limited, retried a bounded number of times, and dropped if delivery fails.

## 2. Update checks

On a production install the server asks GitHub for the latest release (`GET <github api>/repos/<release repo>/releases/latest`, plus the release's migration manifest) about every 6 hours, and the CLI (`arb version`, `arb self-update`, `arb server deploy`) and node agents (`arb` upgrade) fetch release files from the same place. These are ordinary requests that GitHub sees as coming from your IP address; they carry no install ID, no account data and no project data. If you set `GITHUB_TOKEN`, it is sent to GitHub to authenticate the request. Disable the server check with `WARDMAST_UPDATE_CHECK=0` (for air-gapped installs).

## 3. Fonts in the web dashboard

The dashboard stylesheet loads the Geist fonts from Google Fonts, so your **browser** requests them from `fonts.googleapis.com` / `fonts.gstatic.com` when you open the dashboard. Google sees your IP address and browser details. Nothing goes to the project. (We intend to self-host these fonts; this section will then be removed.)

## 4. Data your install sends to services you configure

Wardmast acts on your behalf with accounts you set up. **This traffic goes from your install straight to your own accounts at those services. The project never receives it**, and it is governed by those services' own privacy policies. It includes:

- **AI providers:** agent CLIs you run (Claude, Codex, Grok and similar) send prompts, code and transcripts to their providers; Wardmast also calls the providers' usage and token-refresh endpoints with your own credentials (Anthropic usage, ChatGPT usage and OpenAI token refresh, Grok OIDC refresh).
- **Forges and trackers:** GitHub, GitLab, Jira, Linear and Shortcut (issues, pull/merge requests, CI status, comments, uploaded screenshots, and git credential/token exchange).
- **Package and image sources:** public sources the project hardcodes, which receive ordinary download requests (your IP address, no account or project data): the npm registry and GitHub releases for agent CLIs; Google Cloud Storage (`storage.googleapis.com`) for the Antigravity CLI tarballs; Docker Hub (`docker.io/library/erlang`, `elixir`, `node` and `debian`) as base images for worker images; and the Debian mirrors `deb.debian.org` and `snapshot.debian.org` for packages installed into those images. Also a container registry you configure when publishing worker images.
- **Secret stores:** AWS Secrets Manager / SSM (and the AWS credential endpoints) if you use `aws-sm:` / `aws-ssm:` references.
- **Your other machines:** remote worker nodes and Kubernetes clusters you register, including over Tailscale if you choose that reach. Tailscale and Kubernetes traffic is between your own devices and clusters.
- **Your own app:** local preview and screenshot capture contact the app under test at the address you configure.

## 5. What stays on your machine

Your database, tickets, transcripts, credentials and settings live on your infrastructure. The project has no access to them.

## 6. Children

Wardmast is a developer tool and is not directed at children under 16. We do not knowingly collect data from children.

## 7. Your rights and contact

The crash-report data is keyed by a random install ID and holds no name or email, so we usually cannot tie it to a person. If you want a report deleted, send **[CONTACT EMAIL]** your install ID (shown on the Settings screen) and we will ask AppSignal to delete it. Reset the install ID on the Settings screen to break the link to earlier reports.

## 8. Changes

We will update this page when the flows above change and change the effective date. Material changes, such as sending new fields, require a new schema version and a fresh opt-in.
