//! Opt-in crash reporting for the Rust desktop shell (PKG 17, bd-8j363w).
//!
//! Off by default and inert unless an API key is configured
//! (`WARDMAST_CRASH_REPORTING_API_KEY`). When opted in (`<data_home>/crash-reporting.json`),
//! a panic hook writes a sanitized, allowlist-only JSON report locally under
//! `<data_home>/crash-reports/` and sends it asynchronously on next startup.
//!
//! Opting out (or seeing `enabled: false` on next start) stops sending
//! immediately and deletes all unsent reports.

use crate::http;
use serde_json::{Map, Value};
use std::backtrace::Backtrace;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::panic::PanicHookInfo;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const SCHEMA_VERSION: &str = "1";
pub const DEFAULT_ENDPOINT: &str = "https://appsignal-endpoint.net/errors";
pub const STATE_FILE: &str = "crash-reporting.json";
pub const REPORTS_DIR: &str = "crash-reports";
pub const RATELIMIT_FILE: &str = "crash-reporting-ratelimit.json";

const MAX_MESSAGE_BYTES: usize = 160;
const MAX_FRAMES: usize = 50;
const MAX_BODY_BYTES: usize = 500 * 1024;
const DEFAULT_RATE_LIMIT_MAX: usize = 10;
const DEFAULT_RATE_LIMIT_WINDOW_SECS: u64 = 300;
const DEFAULT_MAX_RETRIES: usize = 3;

static REPORT_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrashConfig {
    pub endpoint: String,
    pub api_key: Option<String>,
    pub max_retries: usize,
    pub retry_backoff_ms: Vec<u64>,
    pub rate_limit_max: usize,
    pub rate_limit_window_secs: u64,
}

impl CrashConfig {
    pub fn from_env() -> Self {
        Self::from_lookup(&|name| std::env::var(name).ok())
    }

    pub fn from_lookup(var: &dyn Fn(&str) -> Option<String>) -> Self {
        let endpoint = var("WARDMAST_CRASH_REPORTING_ENDPOINT")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                option_env!("WARDMAST_CRASH_REPORTING_ENDPOINT")
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| DEFAULT_ENDPOINT.to_string());

        let api_key = var("WARDMAST_CRASH_REPORTING_API_KEY")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| {
                option_env!("WARDMAST_CRASH_REPORTING_API_KEY")
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            });

        Self {
            endpoint,
            api_key,
            max_retries: DEFAULT_MAX_RETRIES,
            retry_backoff_ms: vec![500, 1500, 3000],
            rate_limit_max: DEFAULT_RATE_LIMIT_MAX,
            rate_limit_window_secs: DEFAULT_RATE_LIMIT_WINDOW_SECS,
        }
    }

    pub fn is_configured(&self) -> bool {
        self.api_key.as_ref().is_some_and(|k| !k.is_empty()) && is_valid_endpoint(&self.endpoint)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OptInState {
    pub enabled: bool,
    pub install_id: Option<String>,
}

impl OptInState {
    pub fn read(data_home: &Path) -> Self {
        let path = data_home.join(STATE_FILE);
        let Ok(raw) = fs::read_to_string(path) else {
            return Self {
                enabled: false,
                install_id: None,
            };
        };
        let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) else {
            return Self {
                enabled: false,
                install_id: None,
            };
        };
        let enabled = map.get("enabled").and_then(Value::as_bool).unwrap_or(false);
        let install_id = map
            .get("install_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        Self {
            enabled,
            install_id,
        }
    }
}

pub trait CrashTransport: Send + Sync {
    fn send(
        &self,
        endpoint: &str,
        api_key: &str,
        report_path: &Path,
        body: &str,
    ) -> Result<u16, String>;
}

pub struct DefaultTransport;

impl CrashTransport for DefaultTransport {
    fn send(
        &self,
        endpoint: &str,
        api_key: &str,
        report_path: &Path,
        body: &str,
    ) -> Result<u16, String> {
        let full_url = build_endpoint_url(endpoint, api_key)?;
        if let Some((host, port, path)) = parse_http_url(&full_url) {
            let resp = http::post_json(&host, port, &path, body, Duration::from_secs(5))
                .map_err(|e| format!("http post failed: {e}"))?;
            return Ok(resp.status);
        }
        if full_url.starts_with("https://") {
            return post_via_curl(&full_url, report_path);
        }
        Err("unsupported endpoint scheme".to_string())
    }
}

fn post_via_curl(full_url: &str, report_path: &Path) -> Result<u16, String> {
    if full_url.contains(['\r', '\n', '"', '\\']) {
        return Err("invalid characters in endpoint url".to_string());
    }
    let data_arg = format!("@{}", report_path.display());
    let mut child = Command::new("curl")
        .args([
            "--silent",
            "--show-error",
            "--max-time",
            "10",
            "--write-out",
            "\n%{http_code}",
            "--header",
            "Content-Type: application/json",
            "--data-binary",
            &data_arg,
            "--config",
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("failed to spawn curl: {e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        // Pass URL (including api_key) on stdin so it never appears in argv.
        let cfg = format!("url = \"{full_url}\"\n");
        let _ = stdin.write_all(cfg.as_bytes());
    }

    let output = child
        .wait_with_output()
        .map_err(|e| format!("curl failed: {e}"))?;
    if !output.status.success() {
        return Err(format!("curl exited with {}", output.status));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let code_str = stdout.lines().last().unwrap_or("").trim();
    code_str
        .parse::<u16>()
        .map_err(|_| "unparseable curl http status".to_string())
}

/// `https://` for any host; plain `http://` only for a loopback host.
fn is_valid_endpoint(endpoint: &str) -> bool {
    let (rest, https) = if let Some(rest) = endpoint.strip_prefix("https://") {
        (rest, true)
    } else if let Some(rest) = endpoint.strip_prefix("http://") {
        (rest, false)
    } else {
        return false;
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    https || is_loopback_host(host_of(authority))
}

fn host_of(authority: &str) -> &str {
    if let Some(v6) = authority.strip_prefix('[') {
        return v6.split(']').next().unwrap_or("");
    }
    authority.split(':').next().unwrap_or("")
}

fn is_loopback_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    match host.parse::<std::net::IpAddr>() {
        Ok(ip) => ip.is_loopback(),
        Err(_) => false,
    }
}

fn build_endpoint_url(endpoint: &str, api_key: &str) -> Result<String, String> {
    if !is_valid_endpoint(endpoint) || api_key.is_empty() {
        return Err("invalid crash reporting config".to_string());
    }
    let sep = if endpoint.contains('?') { '&' } else { '?' };
    Ok(format!("{endpoint}{sep}api_key={}", url_encode(api_key)))
}

fn url_encode(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn parse_http_url(url: &str) -> Option<(String, u16, String)> {
    let rest = url.strip_prefix("http://")?;
    let (authority, path) = match rest.find('/') {
        Some(ix) => (&rest[..ix], &rest[ix..]),
        None => (rest, "/"),
    };
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h.to_string(), p.parse::<u16>().ok()?),
        None => (authority.to_string(), 80),
    };
    Some((host, port, path.to_string()))
}

// ---- Sanitization & Allowlisted Payload ------------------------------------

#[derive(Debug, Clone)]
pub struct PanicContext<'a> {
    /// Only ever a static string literal panic payload (see
    /// `extract_panic_payload`). `'static` makes it impossible to pass a
    /// formatted `String`, whose content can carry runtime data.
    pub message: Option<&'static str>,
    pub location_file: Option<&'a str>,
    pub location_line: Option<u32>,
    pub backtrace_text: Option<&'a str>,
    pub app_version: &'a str,
    pub install_id: &'a str,
    pub timestamp: u64,
    pub extra_secrets: &'a [&'a str],
    pub sensitive_strings: &'a [&'a str],
}

pub fn build_panic_payload(ctx: &PanicContext<'_>) -> Value {
    let backtrace = sanitize_backtrace(
        ctx.location_file,
        ctx.location_line,
        ctx.backtrace_text,
        ctx.sensitive_strings,
    );

    let mut error = Map::new();
    error.insert("name".into(), Value::String("RustPanic".into()));
    error.insert(
        "backtrace".into(),
        Value::Array(backtrace.into_iter().map(Value::String).collect()),
    );
    if let Some(msg) = ctx
        .message
        .and_then(|m| sanitize_message(m, ctx.extra_secrets, ctx.sensitive_strings))
    {
        error.insert("message".into(), Value::String(msg));
    }

    let mut tags = Map::new();
    tags.insert(
        "schema_version".into(),
        Value::String(SCHEMA_VERSION.into()),
    );
    tags.insert("install_id".into(), Value::String(ctx.install_id.into()));
    tags.insert("app_version".into(), Value::String(ctx.app_version.into()));
    tags.insert("os".into(), Value::String(std::env::consts::OS.into()));
    tags.insert("arch".into(), Value::String(std::env::consts::ARCH.into()));
    tags.insert("component".into(), Value::String("rust-shell".into()));

    let mut root = Map::new();
    root.insert("timestamp".into(), Value::Number(ctx.timestamp.into()));
    root.insert("namespace".into(), Value::String("desktop-shell".into()));
    root.insert("revision".into(), Value::String(ctx.app_version.into()));
    root.insert("error".into(), Value::Object(error));
    root.insert("tags".into(), Value::Object(tags));

    enforce_max_body(Value::Object(root), MAX_BODY_BYTES)
}

fn body_fits(payload: &Value, max_bytes: usize) -> bool {
    serde_json::to_vec(payload)
        .map(|b| b.len() <= max_bytes)
        .unwrap_or(false)
}

fn enforce_max_body(mut payload: Value, max_bytes: usize) -> Value {
    if body_fits(&payload, max_bytes) {
        return payload;
    }
    if let Some(Value::Array(bt)) = payload
        .get_mut("error")
        .and_then(Value::as_object_mut)
        .and_then(|err| err.get_mut("backtrace"))
    {
        bt.truncate(10);
    }
    if body_fits(&payload, max_bytes) {
        return payload;
    }
    if let Some(err) = payload.get_mut("error").and_then(Value::as_object_mut) {
        err.remove("message");
    }
    payload
}

pub fn sanitize_message(
    raw: &str,
    extra_secrets: &[&str],
    extra_sensitive: &[&str],
) -> Option<String> {
    let sensitive = collect_sensitive_strings(extra_sensitive);
    if contains_any(raw, &sensitive) {
        return None;
    }

    let secrets = collect_secrets(extra_secrets);
    let redacted = redact_message(raw, &secrets);

    if is_safe_message(&redacted, &secrets, &sensitive) {
        Some(redacted)
    } else {
        None
    }
}

fn collect_secrets(extra: &[&str]) -> Vec<String> {
    let mut secrets: Vec<String> = extra
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    for (k, v) in std::env::vars() {
        let ku = k.to_ascii_uppercase();
        if (ku.contains("KEY")
            || ku.contains("TOKEN")
            || ku.contains("SECRET")
            || ku.contains("PASSWORD")
            || ku.contains("PASSWD")
            || ku.contains("AUTH"))
            && !v.trim().is_empty()
        {
            secrets.push(v);
        }
    }
    secrets.sort_by_key(|s| std::cmp::Reverse(s.len()));
    secrets.dedup();
    secrets
}

fn collect_sensitive_strings(extra: &[&str]) -> Vec<String> {
    let mut list: Vec<String> = extra
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| s.len() >= 3)
        .collect();
    for key in [
        "HOME",
        "USER",
        "USERNAME",
        "LOGNAME",
        "WARDMAST_DATA_HOME",
        "ARB_DATA_HOME",
    ] {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if trimmed.len() >= 3 {
                list.push(trimmed.to_string());
            }
        }
    }
    list.sort();
    list.dedup();
    list
}

fn redact_message(raw: &str, secrets: &[String]) -> String {
    let mut out = raw.to_string();
    for s in secrets {
        if !s.is_empty() {
            out = out.replace(s, "[REDACTED]");
        }
    }
    for prefix in [
        "sk-ant-", "sk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "AKIA", "xoxb-", "xoxp-",
        "xoxa-", "xoxr-", "xoxs-",
    ] {
        out = redact_token_prefix(&out, prefix);
    }
    out = redact_after_keyword(&out, "Bearer ");
    for kw in ["api_key=", "token=", "secret=", "password=", "passwd="] {
        out = redact_kv(&out, kw);
    }
    out
}

fn redact_token_prefix(input: &str, prefix: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(ix) = rest.find(prefix) {
        out.push_str(&rest[..ix]);
        let after = &rest[ix + prefix.len()..];
        let tok_len = after
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
            .count();
        if tok_len >= 10 {
            out.push_str("[REDACTED]");
            rest = &after[tok_len..];
        } else {
            out.push_str(prefix);
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

fn redact_after_keyword(input: &str, keyword: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(ix) = rest.find(keyword) {
        out.push_str(&rest[..ix]);
        let after = &rest[ix + keyword.len()..];
        let tok_len = after
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'='))
            .count();
        if tok_len >= 20 {
            out.push_str("[REDACTED]");
            rest = &after[tok_len..];
        } else {
            out.push_str(keyword);
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

fn redact_kv(input: &str, kv_prefix: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(ix) = rest.find(kv_prefix) {
        out.push_str(&rest[..ix]);
        let after = &rest[ix + kv_prefix.len()..];
        let val_len = after
            .bytes()
            .take_while(|b| !b.is_ascii_whitespace() && !matches!(b, b'&' | b'"' | b'\''))
            .count();
        out.push_str("[REDACTED]");
        rest = &after[val_len..];
    }
    out.push_str(rest);
    out
}

fn contains_any(text: &str, needles: &[String]) -> bool {
    needles
        .iter()
        .any(|n| n.len() >= 3 && text.contains(n.as_str()))
}

fn is_safe_message(msg: &str, secrets: &[String], sensitive: &[String]) -> bool {
    let trimmed = msg.trim();
    let without_redacted = msg.replace("[REDACTED]", "");
    if trimmed.is_empty()
        || without_redacted.trim().is_empty()
        || msg.len() > MAX_MESSAGE_BYTES
        || msg.bytes().any(|b| b < 0x20 || b == 0x7f)
        || contains_any(msg, secrets)
        || contains_any(msg, sensitive)
    {
        return false;
    }

    let lower = msg.to_ascii_lowercase();
    for forbidden in [
        "/users/",
        "/home/",
        "/root/",
        "/var/",
        "/tmp/",
        "/opt/",
        "/etc/",
        "/private/",
        "~/",
        ":\\",
        "http://",
        "https://",
        "postgres://",
        "sqlite://",
        "ssh://",
        "git@",
        "%{",
        "#pid<",
        "prompt:",
        "prompt=",
        "transcript:",
        "transcript=",
        "ticket:",
        "ticket=",
        "user_request",
        "system_message",
        "`",
    ] {
        if lower.contains(forbidden) {
            return false;
        }
    }

    if has_multi_segment_path(msg)
        || has_ticket_id(&lower)
        || has_long_quote(msg)
        || has_opaque_token(msg)
    {
        return false;
    }
    true
}

fn has_multi_segment_path(msg: &str) -> bool {
    for word in msg.split_whitespace() {
        let cleaned = word.trim_matches(|c: char| matches!(c, '"' | '\'' | '(' | ')' | ':' | ','));
        if cleaned == "[REDACTED]" {
            continue;
        }
        let slash_count = cleaned.matches('/').count();
        if slash_count >= 2 || (cleaned.starts_with('/') && cleaned.len() > 2) {
            return true;
        }
        if slash_count == 1 {
            let mut parts = cleaned.splitn(2, '/');
            let left = parts.next().unwrap_or("");
            let right = parts.next().unwrap_or("");
            if left.len() >= 2
                && right.len() >= 2
                && left
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
                && right
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
            {
                return true;
            }
        }
    }
    false
}

fn has_ticket_id(lower: &str) -> bool {
    for token in lower.split(|c: char| !c.is_ascii_alphanumeric() && c != '-') {
        if let Some(rest) = token.strip_prefix("bd-") {
            if rest.len() >= 4 && rest.chars().all(|c| c.is_ascii_alphanumeric()) {
                return true;
            }
        }
    }
    false
}

fn has_long_quote(msg: &str) -> bool {
    for q in ['"', '\''] {
        let mut iter = msg.split(q);
        let _ = iter.next();
        while let Some(inside) = iter.next() {
            if iter.next().is_some() && inside.len() >= 16 {
                return true;
            }
        }
    }
    false
}

fn has_opaque_token(msg: &str) -> bool {
    let mut run = 0usize;
    for b in msg.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'_' | b'-') {
            run += 1;
            if run >= 24 {
                return true;
            }
        } else {
            run = 0;
        }
    }
    false
}

pub fn sanitize_frame_path(path: &str, sensitive: &[String]) -> Option<String> {
    let normalized = path.replace('\\', "/");
    // Cut at the LAST segment-aligned prefix so a parent folder named
    // `desktop` or `src` never leaves its own parents in the frame.
    let last_prefix = |name: &str| -> Option<usize> {
        let needle = format!("{name}/");
        normalized
            .rmatch_indices(&needle)
            .map(|(ix, _)| ix)
            .find(|&ix| ix == 0 || normalized.as_bytes()[ix - 1] == b'/')
    };
    let rel = if let Some(ix) = last_prefix("desktop") {
        normalized[ix..].to_string()
    } else if let Some(ix) = last_prefix("src") {
        normalized[ix..].to_string()
    } else {
        Path::new(&normalized)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_string()
    };

    if rel.is_empty()
        || rel == "."
        || rel == ".."
        || contains_any(&rel, sensitive)
        || rel.contains('~')
        || rel.contains("/Users/")
        || rel.contains("/home/")
    {
        None
    } else {
        Some(rel)
    }
}

fn sanitize_backtrace(
    location_file: Option<&str>,
    location_line: Option<u32>,
    backtrace_text: Option<&str>,
    extra_sensitive: &[&str],
) -> Vec<String> {
    let sensitive = collect_sensitive_strings(extra_sensitive);
    let mut frames = Vec::new();

    if let Some(file) = location_file {
        if let Some(safe_file) = sanitize_frame_path(file, &sensitive) {
            let entry = match location_line {
                Some(line) if line > 0 => format!("panic at {safe_file}:{line}"),
                _ => format!("panic at {safe_file}"),
            };
            frames.push(entry);
        }
    }

    if let Some(bt) = backtrace_text {
        let mut current_sym: Option<String> = None;
        for line in bt.lines() {
            if frames.len() >= MAX_FRAMES {
                break;
            }
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("at ") {
                let (file_part, line_part) = split_file_line(rest);
                if let Some(safe_file) = sanitize_frame_path(file_part, &sensitive) {
                    let sym = current_sym.take().unwrap_or_else(|| "frame".to_string());
                    let formatted = match line_part {
                        Some(ln) => format!("{sym} ({safe_file}:{ln})"),
                        None => format!("{sym} ({safe_file})"),
                    };
                    if !frames.contains(&formatted) {
                        frames.push(formatted);
                    }
                } else {
                    current_sym = None;
                }
            } else if let Some((_, sym_raw)) = trimmed.split_once(": ") {
                let sym = sym_raw.trim();
                if !sym.is_empty() && !contains_any(sym, &sensitive) && sym.len() <= 140 {
                    current_sym = Some(sym.to_string());
                } else {
                    current_sym = None;
                }
            }
        }
    }

    frames
}

fn split_file_line(loc: &str) -> (&str, Option<u32>) {
    // Handles `path/file.rs:42:9` or `path/file.rs:42`
    let parts: Vec<&str> = loc.rsplitn(3, ':').collect();
    match parts.as_slice() {
        [col, line, file]
            if col.chars().all(|c| c.is_ascii_digit())
                && line.chars().all(|c| c.is_ascii_digit()) =>
        {
            (*file, line.parse::<u32>().ok())
        }
        [line, file] if line.chars().all(|c| c.is_ascii_digit()) => {
            (*file, line.parse::<u32>().ok())
        }
        _ => (loc, None),
    }
}

// ---- Panic Hook & Local Queueing -------------------------------------------

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Message allowlist: a panic message is used only when the payload is a
/// `&'static str` literal. A formatted `String` payload (`panic!("{x}")`,
/// `expect(..)`, `unwrap()` on an `Err`) can carry runtime data such as ticket
/// or prompt text, so it yields no message; the kind and frames are still sent.
fn extract_panic_payload(info: &PanicHookInfo<'_>) -> Option<&'static str> {
    info.payload().downcast_ref::<&'static str>().copied()
}

/// Record a panic report to `<data_home>/crash-reports/shell-panic-*.json` ONLY
/// if `config` has an API key and `crash-reporting.json` has `enabled == true`.
pub fn record_panic(
    data_home: &Path,
    config: &CrashConfig,
    app_version: &str,
    info: &PanicHookInfo<'_>,
) {
    if !config.is_configured() {
        return;
    }
    let state = OptInState::read(data_home);
    if !state.enabled {
        return;
    }
    let install_id = state.install_id.unwrap_or_else(|| "unassigned".to_string());
    let bt = Backtrace::force_capture().to_string();
    let loc = info.location();
    let payload = build_panic_payload(&PanicContext {
        message: extract_panic_payload(info),
        location_file: loc.map(|l| l.file()),
        location_line: loc.map(|l| l.line()),
        backtrace_text: Some(&bt),
        app_version,
        install_id: &install_id,
        timestamp: now_unix_secs(),
        extra_secrets: &[],
        sensitive_strings: &[],
    });

    let _ = write_report_file(data_home, &payload);
}

fn write_report_file(data_home: &Path, payload: &Value) -> std::io::Result<PathBuf> {
    let dir = data_home.join(REPORTS_DIR);
    fs::create_dir_all(&dir)?;
    let seq = REPORT_SEQ.fetch_add(1, Ordering::Relaxed);
    let ts = now_unix_secs();
    let pid = std::process::id();
    let tmp = dir.join(format!("shell-panic-{ts}-{pid}-{seq}.tmp"));
    let final_path = dir.join(format!("shell-panic-{ts}-{pid}-{seq}.json"));

    let json = serde_json::to_string(payload)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    let mut f = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&tmp)?;
    f.write_all(json.as_bytes())?;
    drop(f);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, &final_path)?;
    Ok(final_path)
}

/// Install the shell's panic hook (preserving any existing hook).
/// Safe to call early in `main()`; never panics or performs network I/O.
pub fn install_panic_hook(data_home: Option<PathBuf>, app_version: Option<String>) {
    let prev = std::panic::take_hook();
    let version = app_version.unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
    std::panic::set_hook(Box::new(move |info| {
        if let Some(ref dir) = data_home {
            let cfg = CrashConfig::from_env();
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                record_panic(dir, &cfg, &version, info);
            }));
        }
        prev(info);
    }));
}

// ---- Startup Flush, Opt-Out Deletion, Rate Limiting & Bounded Retries ------

pub fn delete_unsent_reports(data_home: &Path) {
    let dir = data_home.join(REPORTS_DIR);
    let Ok(entries) = fs::read_dir(&dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) == Some("json") {
            let _ = fs::remove_file(path);
        }
    }
}

/// Flush pending `shell-panic-*.json` reports on startup.
/// - If no API key is configured: completely inert (zero network calls).
/// - If not opted in (`enabled != true`): deletes all unsent reports and makes zero network calls.
/// - If opted in and configured: sends with per-install rate limiting and bounded retries,
///   then removes files.
pub fn flush_pending_with(data_home: &Path, config: &CrashConfig, transport: &dyn CrashTransport) {
    if !config.is_configured() {
        return;
    }

    let state = OptInState::read(data_home);
    if !state.enabled {
        delete_unsent_reports(data_home);
        return;
    }

    let dir = data_home.join(REPORTS_DIR);
    let Ok(entries) = fs::read_dir(&dir) else {
        return;
    };
    let mut files: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("shell-panic-") && n.ends_with(".json"))
        })
        .collect();
    files.sort();

    let Some(ref api_key) = config.api_key else {
        return;
    };

    for path in files {
        // Re-check opt-in before each report so opting out stops immediately.
        if !OptInState::read(data_home).enabled {
            delete_unsent_reports(data_home);
            return;
        }
        let Ok(body) = fs::read_to_string(&path) else {
            let _ = fs::remove_file(&path);
            continue;
        };
        if !check_and_record_rate_limit(data_home, config) {
            let _ = fs::remove_file(&path);
            continue;
        }

        send_with_retries(
            data_home,
            transport,
            &config.endpoint,
            api_key,
            &path,
            &body,
            config,
        );
        let _ = fs::remove_file(&path);
    }
}

fn send_with_retries(
    data_home: &Path,
    transport: &dyn CrashTransport,
    endpoint: &str,
    api_key: &str,
    path: &Path,
    body: &str,
    config: &CrashConfig,
) {
    for attempt in 0..=config.max_retries {
        // Opting out stops a retry loop at once, not only between reports.
        if !OptInState::read(data_home).enabled {
            return;
        }
        match transport.send(endpoint, api_key, path, body) {
            Ok(status) if (200..300).contains(&status) => return,
            Ok(status) if (400..500).contains(&status) && status != 429 => return,
            Ok(_) | Err(_) => {
                if attempt < config.max_retries {
                    let delay = config
                        .retry_backoff_ms
                        .get(attempt)
                        .copied()
                        .or_else(|| config.retry_backoff_ms.last().copied())
                        .unwrap_or(500);
                    if delay > 0 {
                        thread::sleep(Duration::from_millis(delay));
                    }
                }
            }
        }
    }
}

fn check_and_record_rate_limit(data_home: &Path, config: &CrashConfig) -> bool {
    let rl_path = data_home.join(RATELIMIT_FILE);
    let now = now_unix_secs();
    let cutoff = now.saturating_sub(config.rate_limit_window_secs);

    let mut timestamps: Vec<u64> = fs::read_to_string(&rl_path)
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<u64>>(&s).ok())
        .unwrap_or_default()
        .into_iter()
        .filter(|&t| t > cutoff)
        .collect();

    if timestamps.len() >= config.rate_limit_max {
        return false;
    }

    timestamps.push(now);
    if let Ok(json) = serde_json::to_string(&timestamps) {
        let _ = fs::write(&rl_path, json);
    }
    true
}

/// Non-blocking startup flush in a detached background thread.
pub fn flush_pending_async(data_home: PathBuf) {
    let config = CrashConfig::from_env();
    if !config.is_configured() {
        return;
    }
    let _ = thread::Builder::new()
        .name("crash-report-flush".into())
        .spawn(move || {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                flush_pending_with(&data_home, &config, &DefaultTransport);
            }));
        });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::io::Read;
    use std::net::TcpListener;
    use std::sync::atomic::AtomicUsize;
    use std::sync::{Arc, Mutex};

    // The panic hook is process-global: hook tests must not interleave.
    static HOOK_LOCK: Mutex<()> = Mutex::new(());

    const SCHEMA_DOC: &str = include_str!("../../../docs/crash-reporting-schema.md");

    fn temp_home(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "arb-shell-cr-{label}-{}-{}",
            std::process::id(),
            REPORT_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_state(data_home: &Path, enabled: bool, install_id: Option<&str>) {
        let json = serde_json::json!({
            "enabled": enabled,
            "install_id": install_id,
        });
        fs::write(data_home.join(STATE_FILE), json.to_string()).unwrap();
    }

    fn stub_http_server(
        responses: Vec<&'static str>,
    ) -> (
        u16,
        Arc<Mutex<Vec<(String, String)>>>,
        thread::JoinHandle<()>,
    ) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let captured = Arc::new(Mutex::new(Vec::new()));
        let captured_clone = Arc::clone(&captured);

        let handle = thread::spawn(move || {
            for raw_resp in responses {
                let Ok((mut stream, _)) = listener.accept() else {
                    break;
                };
                let mut buf = [0u8; 8192];
                let n = stream.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]).into_owned();
                let (head, body) = req.split_once("\r\n\r\n").unwrap_or((&req, ""));
                let req_line = head.lines().next().unwrap_or("").to_string();
                captured_clone
                    .lock()
                    .unwrap()
                    .push((req_line, body.to_string()));
                let _ = stream.write_all(raw_resp.as_bytes());
            }
        });
        (port, captured, handle)
    }

    #[test]
    fn matches_published_schema_v1() {
        let start = SCHEMA_DOC.find("<!-- schema:v1:begin -->").unwrap();
        let end = SCHEMA_DOC.find("<!-- schema:v1:end -->").unwrap();
        let block = &SCHEMA_DOC[start..end];
        let json_start = block.find('{').unwrap();
        let json_end = block.rfind('}').unwrap();
        let spec: Value = serde_json::from_str(&block[json_start..=json_end]).unwrap();

        assert_eq!(spec["version"].as_str(), Some(SCHEMA_VERSION));

        let payload = build_panic_payload(&PanicContext {
            message: Some("unexpected panic"),
            location_file: Some("/home/alice/dev/arbiter/desktop/shell-core/src/shell.rs"),
            location_line: Some(42),
            backtrace_text: None,
            app_version: "0.2.18",
            install_id: "install-123",
            timestamp: 1_700_000_000,
            extra_secrets: &[],
            sensitive_strings: &[],
        });

        let top_keys: Vec<String> = payload.as_object().unwrap().keys().cloned().collect();
        for req in spec["top_level"]["required"].as_array().unwrap() {
            assert!(top_keys.contains(&req.as_str().unwrap().to_string()));
        }
        let err_obj = payload["error"].as_object().unwrap();
        for req in spec["error"]["required"].as_array().unwrap() {
            assert!(err_obj.contains_key(req.as_str().unwrap()));
        }
        let tag_obj = payload["tags"].as_object().unwrap();
        for req in spec["tags"]["required"].as_array().unwrap() {
            assert!(tag_obj.contains_key(req.as_str().unwrap()));
        }
        assert_eq!(payload["namespace"].as_str(), Some("desktop-shell"));
        assert_eq!(payload["tags"]["component"].as_str(), Some("rust-shell"));
    }

    #[test]
    fn config_is_inert_without_api_key() {
        let map: HashMap<&str, &str> = HashMap::new();
        let cfg = CrashConfig::from_lookup(&|k| map.get(k).map(|s| s.to_string()));
        assert!(!cfg.is_configured());
        assert_eq!(cfg.endpoint, DEFAULT_ENDPOINT);
    }

    #[test]
    fn off_by_default_sends_nothing_and_deletes_unsent_reports() {
        let dir = temp_home("off-default");
        let report_path = write_report_file(
            &dir,
            &serde_json::json!({"error": {"name": "RustPanic", "backtrace": []}}),
        )
        .unwrap();
        assert!(report_path.exists());

        let calls = Arc::new(AtomicUsize::new(0));
        struct CountingTransport(Arc<AtomicUsize>);
        impl CrashTransport for CountingTransport {
            fn send(&self, _: &str, _: &str, _: &Path, _: &str) -> Result<u16, String> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(200)
            }
        }

        let cfg = CrashConfig {
            endpoint: "http://127.0.0.1:1/errors".into(),
            api_key: Some("fe-key".into()),
            max_retries: 1,
            retry_backoff_ms: vec![0],
            rate_limit_max: 10,
            rate_limit_window_secs: 300,
        };

        flush_pending_with(&dir, &cfg, &CountingTransport(Arc::clone(&calls)));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert!(!report_path.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn redacts_tokens_and_drops_unsafe_paths_repo_ticket_and_prompt() {
        let token = "ghp_1234567890abcdefghijklmnopqrstuvwxyz";
        let repo_name = "acme/secret-repo";
        let ticket_text = "Fix VIP payroll export";
        let prompt = "You are an autonomous worker";

        // A `'static` literal is the only message type the payload accepts; the
        // blocklist is a second layer that still drops this one.
        let msg: &'static str = concat!(
            "panic in acme/secret-repo at /home/alice/dev/secret-repo: ",
            "token=ghp_1234567890abcdefghijklmnopqrstuvwxyz ",
            "ticket=Fix VIP payroll export prompt=You are an autonomous worker"
        );
        let bt = concat!(
            "   0: arbiter_shell_core::shell::start\n",
            "             at /home/alice/dev/secret-repo/desktop/shell-core/src/shell.rs:99:5\n",
        );

        let payload = build_panic_payload(&PanicContext {
            message: Some(msg),
            location_file: Some("/home/alice/dev/secret-repo/desktop/shell-core/src/shell.rs"),
            location_line: Some(99),
            backtrace_text: Some(bt),
            app_version: "0.2.18",
            install_id: "inst-1",
            timestamp: 1_700_000_000,
            extra_secrets: &[token],
            sensitive_strings: &[repo_name, ticket_text, prompt],
        });

        let encoded = serde_json::to_string(&payload).unwrap();
        assert!(!encoded.contains(token));
        assert!(!encoded.contains("/home/alice"));
        assert!(!encoded.contains("secret-repo"));
        assert!(!encoded.contains(ticket_text));
        assert!(!encoded.contains(prompt));
        assert!(payload["error"].get("message").is_none());
        let frames = payload["error"]["backtrace"].as_array().unwrap();
        assert!(frames.iter().any(|f| f
            .as_str()
            .unwrap()
            .contains("desktop/shell-core/src/shell.rs:99")));

        // Safe token-redacted message is retained with [REDACTED]
        let safe_msg = sanitize_message(
            "auth failed: ghp_1234567890abcdefghijklmnopqrstuvwxyz",
            &[],
            &[],
        );
        assert_eq!(safe_msg.as_deref(), Some("auth failed: [REDACTED]"));
    }

    #[test]
    fn panic_hook_records_report_when_opted_in_and_ignores_when_opted_out() {
        let _guard = HOOK_LOCK.lock().unwrap_or_else(|e| e.into_inner());

        let dir_on = temp_home("hook-on");
        write_state(&dir_on, true, Some("inst-hook"));
        let dir_off = temp_home("hook-off");

        let cfg = CrashConfig {
            endpoint: "http://127.0.0.1:1/errors".into(),
            api_key: Some("fe-key".into()),
            max_retries: 1,
            retry_backoff_ms: vec![0],
            rate_limit_max: 10,
            rate_limit_window_secs: 300,
        };

        let dir_on_clone = dir_on.clone();
        let dir_off_clone = dir_off.clone();
        let cfg_clone = cfg.clone();

        let prev = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            record_panic(&dir_on_clone, &cfg_clone, "0.2.18", info);
            record_panic(&dir_off_clone, &cfg_clone, "0.2.18", info);
        }));

        let res = thread::spawn(|| {
            panic!("hook test panic ghp_1234567890abcdefghijklmnopqrstuvwxyz");
        })
        .join();
        std::panic::set_hook(prev);
        assert!(res.is_err());

        let on_files: Vec<_> = fs::read_dir(dir_on.join(REPORTS_DIR))
            .unwrap()
            .flatten()
            .collect();
        assert_eq!(on_files.len(), 1);
        let written = fs::read_to_string(on_files[0].path()).unwrap();
        assert!(!written.contains("ghp_1234567890"));
        assert!(written.contains("RustPanic"));
        assert!(written.contains("inst-hook"));

        assert!(!dir_off.join(REPORTS_DIR).exists());

        let _ = fs::remove_dir_all(&dir_on);
        let _ = fs::remove_dir_all(&dir_off);
    }

    #[test]
    fn formatted_panic_message_is_never_recorded_but_static_literal_is() {
        let _guard = HOOK_LOCK.lock().unwrap_or_else(|e| e.into_inner());

        let dir = temp_home("hook-msg-allowlist");
        write_state(&dir, true, Some("inst-allow"));
        let cfg = CrashConfig {
            endpoint: "http://127.0.0.1:1/errors".into(),
            api_key: Some("fe-key".into()),
            max_retries: 1,
            retry_backoff_ms: vec![0],
            rate_limit_max: 10,
            rate_limit_window_secs: 300,
        };

        let dir_clone = dir.clone();
        let prev = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            record_panic(&dir_clone, &cfg, "0.2.18", info);
        }));

        // Runtime value so the format string cannot be folded into a literal.
        let free_text = std::env::var("ARB_TEST_NEVER_SET_CRASH_TEXT")
            .unwrap_or_else(|_| "Fix payroll for Acme Corp".to_string());
        let formatted = thread::spawn(move || {
            panic!("cannot dispatch {free_text}");
        })
        .join();
        let literal = thread::spawn(|| {
            panic!("shell state invariant violated");
        })
        .join();
        std::panic::set_hook(prev);
        assert!(formatted.is_err() && literal.is_err());

        let mut bodies: Vec<String> = fs::read_dir(dir.join(REPORTS_DIR))
            .unwrap()
            .flatten()
            .map(|e| fs::read_to_string(e.path()).unwrap())
            .collect();
        assert_eq!(bodies.len(), 2);
        bodies.sort();

        for b in &bodies {
            assert!(!b.contains("payroll"), "free text leaked: {b}");
            assert!(!b.contains("Acme"), "free text leaked: {b}");
            assert!(!b.contains("cannot dispatch"), "free text leaked: {b}");
        }
        let with_message: Vec<_> = bodies
            .iter()
            .filter(|b| b.contains("shell state invariant violated"))
            .collect();
        assert_eq!(with_message.len(), 1, "static literal message is sent");
        let parsed: Value = serde_json::from_str(with_message[0]).unwrap();
        assert_eq!(parsed["error"]["message"], "shell state invariant violated");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn plain_http_endpoints_are_accepted_only_for_loopback() {
        for ok in [
            "https://appsignal-endpoint.net/errors",
            "https://collector.example.org/errors",
            "http://127.0.0.1:4000/errors",
            "http://localhost:4000/errors",
            "http://[::1]:4000/errors",
            "http://127.5.4.3/errors",
        ] {
            assert!(is_valid_endpoint(ok), "{ok} should be valid");
        }
        for bad in [
            "http://appsignal-endpoint.net/errors",
            "http://collector.example.org/errors",
            "http://10.0.0.5/errors",
            "http://127.0.0.1.evil.example/errors",
            "http://localhost.evil.example/errors",
            "http://user@127.0.0.1/errors",
            "ftp://appsignal-endpoint.net/errors",
            "https:///errors",
        ] {
            assert!(!is_valid_endpoint(bad), "{bad} should be invalid");
        }
    }

    #[test]
    fn opting_out_mid_retry_stops_further_sends() {
        struct OptOutOnFirstSend {
            data_home: PathBuf,
            calls: std::sync::atomic::AtomicUsize,
        }
        impl CrashTransport for OptOutOnFirstSend {
            fn send(&self, _: &str, _: &str, _: &Path, _: &str) -> Result<u16, String> {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                write_state(&self.data_home, false, Some("inst-x"));
                Err("transient".into())
            }
        }

        let dir = temp_home("optout-mid-retry");
        write_state(&dir, true, Some("inst-x"));
        fs::create_dir_all(dir.join(REPORTS_DIR)).unwrap();
        fs::write(dir.join(REPORTS_DIR).join("shell-panic-1.json"), "{}").unwrap();

        let cfg = CrashConfig {
            endpoint: "http://127.0.0.1:1/errors".into(),
            api_key: Some("fe-key".into()),
            max_retries: 3,
            retry_backoff_ms: vec![0],
            rate_limit_max: 10,
            rate_limit_window_secs: 300,
        };
        let transport = OptOutOnFirstSend {
            data_home: dir.clone(),
            calls: std::sync::atomic::AtomicUsize::new(0),
        };
        flush_pending_with(&dir, &cfg, &transport);

        assert_eq!(transport.calls.load(std::sync::atomic::Ordering::SeqCst), 1);
        let _ = fs::remove_dir_all(&dir);
    }


    #[test]
    fn frame_path_cuts_at_last_source_prefix() {
        let p = |s: &str| sanitize_frame_path(s, &[]);
        assert_eq!(
            p("/Users/a/desktop/secret-repo/desktop/shell-core/src/x.rs").as_deref(),
            Some("desktop/shell-core/src/x.rs")
        );
        assert_eq!(
            p("/Users/a/src/secret-repo/src/lib.rs").as_deref(),
            Some("src/lib.rs")
        );
        assert_eq!(p("/Users/a/mydesktop/x/y.rs").as_deref(), Some("y.rs"));
    }

    #[test]
    fn sends_persisted_panic_on_next_start_when_opted_in() {
        let dir = temp_home("send-next-start");
        write_state(&dir, true, Some("inst-abc"));

        let payload = build_panic_payload(&PanicContext {
            message: Some("thread panicked cleanly"),
            location_file: Some("/Users/dev/work/desktop/shell-core/src/main.rs"),
            location_line: Some(12),
            backtrace_text: None,
            app_version: "0.2.18",
            install_id: "inst-abc",
            timestamp: 1_700_000_000,
            extra_secrets: &[],
            sensitive_strings: &[],
        });
        let report_path = write_report_file(&dir, &payload).unwrap();
        assert!(report_path.exists());

        let (port, captured, handle) =
            stub_http_server(vec!["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"]);

        let cfg = CrashConfig {
            endpoint: format!("http://127.0.0.1:{port}/errors"),
            api_key: Some("fe-key".into()),
            max_retries: 2,
            retry_backoff_ms: vec![0, 0],
            rate_limit_max: 10,
            rate_limit_window_secs: 300,
        };

        flush_pending_with(&dir, &cfg, &DefaultTransport);
        handle.join().unwrap();

        let reqs = captured.lock().unwrap();
        assert_eq!(reqs.len(), 1);
        assert!(reqs[0].0.starts_with("POST /errors?api_key=fe-key "));
        let body: Value = serde_json::from_str(&reqs[0].1).unwrap();
        assert_eq!(body["tags"]["install_id"].as_str(), Some("inst-abc"));
        assert!(!report_path.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rate_limits_and_drops_after_bounded_retries() {
        let dir = temp_home("rate-and-retry");
        write_state(&dir, true, Some("inst-rl"));

        let attempts = Arc::new(AtomicUsize::new(0));
        struct FailTransport(Arc<AtomicUsize>);
        impl CrashTransport for FailTransport {
            fn send(&self, _: &str, _: &str, _: &Path, _: &str) -> Result<u16, String> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Ok(503)
            }
        }

        for i in 0..4 {
            let payload = build_panic_payload(&PanicContext {
                message: Some("err"),
                location_file: None,
                location_line: None,
                backtrace_text: None,
                app_version: "0.2.18",
                install_id: "inst-rl",
                timestamp: 1_700_000_000 + i,
                extra_secrets: &[],
                sensitive_strings: &[],
            });
            write_report_file(&dir, &payload).unwrap();
        }

        let cfg = CrashConfig {
            endpoint: "http://127.0.0.1:1/errors".into(),
            api_key: Some("fe-key".into()),
            max_retries: 2,
            retry_backoff_ms: vec![0, 0],
            rate_limit_max: 2,
            rate_limit_window_secs: 300,
        };

        flush_pending_with(&dir, &cfg, &FailTransport(Arc::clone(&attempts)));
        // 2 reports permitted by rate limit * (1 initial + 2 retries) = 6 attempts;
        // excess 2 dropped.
        assert_eq!(attempts.load(Ordering::SeqCst), 6);
        // All pending report files removed
        let remaining: Vec<_> = fs::read_dir(dir.join(REPORTS_DIR))
            .unwrap()
            .flatten()
            .collect();
        assert!(remaining.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }
}
