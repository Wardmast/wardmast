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
| `error.message` | string (optional) | Present **only** for exception types whose text is a fixed template built from identifiers (for example `key :worker_id not found`, `no function clause matching in Mod.fun/2`, `no match of right hand side value`), and then only after `Wardmast.Redaction` and safety verification. **Omitted** for every other exception type (including `RuntimeError`, `ArgumentError` and custom exceptions), for Rust panics raised with a formatted `String` payload, and whenever it cannot be shown safe. |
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

## Message Allowlist, Redaction & Fail-Closed Policy

1. Stack frames never render argument values: Erlang/Elixir `{mod, fun, args, loc}` tuples always collapse list `args` to integer `arity`, and strip file paths down to relative `apps/...`, `lib/...`, `deps/...`, `src/...`, or basename only. The path is cut at the **last** known source prefix (`desktop/` then `src/` in the Rust shell), so a parent folder with one of those names never leaves its own parents in the frame. Error `name`s for exit reasons and exception modules are sent only when they are plain identifiers containing no sensitive string; otherwise a generic name (`exit:error`, `Exception`) is sent.
2. **Messages are allowlisted, not blocklisted.** Elixir sends a message only for exception types with a fixed template (`MatchError`, `CaseClauseError`, `CondClauseError`, `WithClauseError`, `FunctionClauseError`, `KeyError`, `BadMapError`, `BadBooleanError`, `BadFunctionError`, `BadArityError`, `UndefinedFunctionError`). The template is built from module/function/arity/atom-key identifiers; the exception's own text and its inspected terms are never read. Every other exception type sends the error `name` and frames but **no** message. The Rust shell sends a panic message only when the payload is a static string literal (`&'static str`); a formatted `String` payload (`panic!("... {}", x)`) sends no message.
3. As a second layer, any allowlisted message still passes through `Wardmast.Redaction` (known secrets + credential shape patterns) and path/context scrubbing.
4. **Fail-closed:** if an allowlisted message still looks unsafe or ambiguous (e.g. contains filesystem paths, URLs, inspected structs/maps, multiline text, quotes, secret-assignment keys, high-entropy tokens, hostnames, usernames, repo names, or exceeds the short single-line length limit), `error.message` is **dropped** (`omitted` from `error`), never sent.

## Delivery Guarantees

- **Non-blocking & crash-safe:** sending runs asynchronously in a supervised background task (Elixir) or startup background thread (Rust shell) with bounded HTTP timeouts; failures never crash or block the app.
- **Rate-limited per install:** bounded sliding window per install prevents crash loops from flooding the aggregator.
- **Opt-out cancels in-flight sends:** withdrawing consent terminates a send that is already running and deletes its report, not only queued ones.
- **Bounded retries:** transient delivery failures retry a bounded number of times and are then dropped and deleted.
- **Rust shell panics:** when opted in and configured, a panic hook writes a sanitized report locally under `<data_home>/crash-reports/` and sends it on next start, only if still opted in.

## Configuration & Operator Deployment Steps

1. Create an AppSignal application for Arbiter.
2. Generate a **Front-end API key** in AppSignal (never use a Push API key).
3. Publish the Arbiter privacy policy ([`docs/privacy-policy.md`](privacy-policy.md), currently DRAFT: fill `[LEGAL ENTITY]`, `[CONTACT EMAIL]` and `[EFFECTIVE DATE]` and remove the DRAFT banner once approved) covering opt-in crash reporting and schema v1 before enabling in a release.
4. Supply the Front-end key via release secret / environment:
   - `WARDMAST_CRASH_REPORTING_API_KEY` (required to reveal and activate crash reporting)
   - `WARDMAST_CRASH_REPORTING_ENDPOINT` (optional; defaults to `https://appsignal-endpoint.net/errors`)
   - Plain `http://` endpoints are accepted only for loopback hosts (`localhost`, `127.0.0.0/8`, `::1`); any other host must use `https://`, otherwise the feature stays hidden and inert.
