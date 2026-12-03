# Crash Reporting Schema & Privacy Contract

**Schema version:** `1`  
**Status:** Opt-in, off by default  
**Transport:** AppSignal Public Error API (`POST https://appsignal-endpoint.net/errors?api_key=...`, Front-end key only) behind `Wardmast.CrashReporting.Transport`  
**Task:** bd-8j363w (PKG 17)

## Overview

Arbiter's crash reporting is strictly **opt-in and off by default**:

- With no API key configured (`WARDMAST_CRASH_REPORTING_API_KEY` / `:api_key` unset), the feature is **hidden and inert**. No UI controls appear, nothing is queued, and no network call or DNS lookup is ever made.
- Even when a key is configured, reporting remains **off** until the operator explicitly opts in on `/settings`. Until opt-in, nothing is sent, queued for sending, or resolved over the network.
- Opting out stops sending immediately and deletes all unsent reports (both server crash reports and pending desktop-shell panic files).
- Crash reports only: no usage analytics, session metrics, or telemetry events are sent.

## Machine-Readable Schema (v1)

Tests in both Elixir and Rust parse the JSON block below and fail if the fields emitted by crash reports differ from this specification.

<!-- schema:v1:begin -->
```json
{
  "version": "1",
  "endpoint_default": "https://appsignal-endpoint.net/errors",
  "max_body_bytes": 512000,
  "top_level": {
    "required": ["timestamp", "namespace", "revision", "error", "tags"],
    "optional": []
  },
  "error": {
    "required": ["name", "backtrace"],
    "optional": ["message"]
  },
  "tags": {
    "required": ["schema_version", "install_id", "app_version", "os", "arch", "component"],
    "optional": []
  },
  "namespaces": ["server", "desktop-shell"],
  "components": ["elixir-server", "rust-shell"]
}
```
<!-- schema:v1:end -->

## Allowlisted Fields

Reports are built exclusively from this allowlist:

| Path | Type | Description |
| --- | --- | --- |
| `timestamp` | integer | Unix epoch seconds when the crash occurred. |
| `namespace` | string | `"server"` (Elixir) or `"desktop-shell"` (Rust). |
| `revision` | string | Application version and build SHA (when available). |
| `error.name` | string | Error kind (exception module name, sanitized OTP exit reason, or `"RustPanic"`). |
| `error.message` | string (optional) | Scrubbed error message after `Wardmast.Redaction` and safety verification. **Omitted** if empty or if it cannot be shown safe. |
| `error.backtrace` | array of strings | Sanitized stack frames (`module.function/arity (relative_path:line)` or `symbol at relative_path:line`), with user home paths, worktree/repo paths, and function arguments removed. |
| `tags.schema_version` | string | Always `"1"` for this schema version. |
| `tags.install_id` | string | Random per-install UUID v4 that the operator can reset at any time on `/settings`. |
| `tags.app_version` | string | Arbiter version string (e.g. `"0.2.18"`). |
| `tags.os` | string | Host OS family (e.g. `"linux"`, `"macos"`, `"windows"`). |
| `tags.arch` | string | Host CPU architecture (e.g. `"x86_64"`, `"aarch64"`). |
| `tags.component` | string | `"elixir-server"` or `"rust-shell"`. |

## Fields Never Sent

Reports **never** include:

- Transcripts or terminal output
- Prompts or system instructions
- Source code snippets or evaluated arguments
- Repository names, workspace names, or local filesystem / home paths
- Ticket IDs, titles, descriptions, or comments
- Usernames, hostnames, IP addresses, or machine identifiers
- Environment variables or configuration values
- Secrets, tokens, API keys, or credentials
- Request `params`, `environment`, `breadcrumbs`, or `session_data`

## Redaction & Fail-Closed Message Policy

1. Stack frames never render argument values: Erlang/Elixir `{mod, fun, args, loc}` tuples always collapse list `args` to integer `arity`, and strip file paths down to relative `apps/...`, `lib/...`, `deps/...`, `src/...`, or basename only.
2. Error messages pass through `Wardmast.Redaction` (known secrets + credential shape patterns) and path/context scrubbing.
3. **Fail-closed:** if a message still looks unsafe or ambiguous (e.g. contains filesystem paths, URLs, inspected structs/maps, multiline text, quotes, secret-assignment keys, high-entropy tokens, hostnames, usernames, repo names, or exceeds the short single-line length limit), `error.message` is **dropped** (`omitted` from `error`), never sent.

## Delivery Guarantees

- **Non-blocking & crash-safe:** sending runs asynchronously in a supervised background task (Elixir) or startup background thread (Rust shell) with bounded HTTP timeouts; failures never crash or block the app.
- **Rate-limited per install:** bounded sliding window per install prevents crash loops from flooding the aggregator.
- **Bounded retries:** transient delivery failures retry a bounded number of times and are then dropped and deleted.
- **Rust shell panics:** when opted in and configured, a panic hook writes a sanitized report locally under `<data_home>/crash-reports/` and sends it on next start, only if still opted in.

## Configuration & Operator Deployment Steps

1. Create an AppSignal application for Arbiter.
2. Generate a **Front-end API key** in AppSignal (never use a Push API key).
3. Publish the Arbiter privacy policy covering opt-in crash reporting and schema v1 before enabling in a release.
4. Supply the Front-end key via release secret / environment:
   - `WARDMAST_CRASH_REPORTING_API_KEY` (required to reveal and activate crash reporting)
   - `WARDMAST_CRASH_REPORTING_ENDPOINT` (optional; defaults to `https://appsignal-endpoint.net/errors`)
