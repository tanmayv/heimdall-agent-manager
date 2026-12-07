//! REQ-DET-3: rule-driven provider fault (auth / quota / rate-limit) detection
//! over rendered PTY screens.
//!
//! The rules arrive in the `SpawnRequest.detect` blob as `fault_rules` (the
//! bridge merges the provider's own `Provider_Descriptor.fault_rules.pty_rules`
//! with the generic `DEFAULT_PTY_FAULT_RULES`, provider first). Matching mirrors
//! the Odin `match_pty_fault` (src/contracts/provider_fault.odin) exactly:
//!
//!   * a pattern is a plain substring, never a regex;
//!   * text and pattern are normalized: ANSI escapes removed, ASCII lowercased,
//!     U+2018/U+2019 folded to `'`, whitespace runs collapsed to one space;
//!   * a pattern also matches the text with line breaks removed (a word the
//!     terminal wrapped mid-line);
//!   * rules are tried in order and the first match wins;
//!   * a rule applies when its phase is the observed phase or `both`.
//!
//! A fault never carries screen text: `reason_code` is the rule's static
//! `[a-z0-9_]` token and `retry_after_ms` a number.
//!
//! Three entry points use it:
//!   * startup: [`crate::detect::Detector`] classifies a blocked startup screen;
//!   * runtime: [`RuntimeFaultMatcher`] watches the screen tail after startup,
//!     debounced and latched once per run so agent chat text cannot trip it;
//!   * exit: [`classify_exit`] reads the final screen tail of a child that
//!     exited non-zero.

use serde_json::Value;

/// Mirrors `contracts.Provider_Fault_Kind` (wire names identical).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FaultKind {
    AuthRequired,
    QuotaExhausted,
    RateLimited,
    ModelUnavailable,
    Transient,
    Fatal,
}

impl FaultKind {
    pub fn name(self) -> &'static str {
        match self {
            FaultKind::AuthRequired => "auth_required",
            FaultKind::QuotaExhausted => "quota_exhausted",
            FaultKind::RateLimited => "rate_limited",
            FaultKind::ModelUnavailable => "model_unavailable",
            FaultKind::Transient => "transient",
            FaultKind::Fatal => "fatal",
        }
    }

    pub fn parse(name: &str) -> Option<FaultKind> {
        Some(match name {
            "auth_required" => FaultKind::AuthRequired,
            "quota_exhausted" => FaultKind::QuotaExhausted,
            "rate_limited" => FaultKind::RateLimited,
            "model_unavailable" => FaultKind::ModelUnavailable,
            "transient" => FaultKind::Transient,
            "fatal" => FaultKind::Fatal,
            _ => return None,
        })
    }

    /// Fixed, operator-safe text for a fault of this kind (never screen text).
    pub fn safe_diagnostic(self) -> &'static str {
        match self {
            FaultKind::AuthRequired => "Provider login required",
            FaultKind::QuotaExhausted => "Provider usage quota exhausted",
            FaultKind::RateLimited => "Provider rate limit reached",
            FaultKind::ModelUnavailable => "Selected model is unavailable",
            FaultKind::Transient => "Provider temporarily unavailable",
            FaultKind::Fatal => "Provider failed",
        }
    }
}

/// Mirrors `contracts.Provider_Fault_Scope`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FaultScope {
    Entry,
    Profile,
    Provider,
}

impl FaultScope {
    pub fn name(self) -> &'static str {
        match self {
            FaultScope::Entry => "entry",
            FaultScope::Profile => "profile",
            FaultScope::Provider => "provider",
        }
    }

    /// Unknown names read as `Entry`, the narrowest scope, so a bad rule can
    /// never widen a failover (same as the Odin parser).
    pub fn parse(name: &str) -> FaultScope {
        match name {
            "profile" => FaultScope::Profile,
            "provider" => FaultScope::Provider,
            _ => FaultScope::Entry,
        }
    }
}

/// Mirrors `contracts.Provider_Fault_Phase`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FaultPhase {
    Startup,
    Runtime,
    Both,
}

impl FaultPhase {
    pub fn name(self) -> &'static str {
        match self {
            FaultPhase::Startup => "startup",
            FaultPhase::Runtime => "runtime",
            FaultPhase::Both => "both",
        }
    }

    pub fn parse(name: &str) -> Option<FaultPhase> {
        Some(match name {
            "startup" => FaultPhase::Startup,
            "runtime" => FaultPhase::Runtime,
            "both" => FaultPhase::Both,
            _ => return None,
        })
    }
}

/// One PTY rule. `patterns` are stored normalized.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PtyFaultRule {
    pub kind: FaultKind,
    pub scope: FaultScope,
    pub phase: FaultPhase,
    pub reason_code: String,
    pub default_cooldown_ms: i64,
    pub patterns: Vec<String>,
}

impl PtyFaultRule {
    fn applies(&self, phase: FaultPhase) -> bool {
        phase == FaultPhase::Both || self.phase == FaultPhase::Both || self.phase == phase
    }
}

/// A classified fault. Carries no provider text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProviderFault {
    pub kind: FaultKind,
    pub scope: FaultScope,
    /// Where it was observed: `Startup` or `Runtime`.
    pub phase: FaultPhase,
    pub reason_code: String,
    pub retry_after_ms: i64,
}

pub const SECOND_MS: i64 = 1000;
pub const MINUTE_MS: i64 = 60 * SECOND_MS;
pub const HOUR_MS: i64 = 60 * MINUTE_MS;
pub const DAY_MS: i64 = 24 * HOUR_MS;
/// Cap for a parsed retry hint (`PROVIDER_FAULT_MAX_RETRY_MS`).
pub const MAX_RETRY_MS: i64 = 7 * DAY_MS;

/// Upper bounds on what the parser accepts, so a malformed or hostile blob
/// cannot make every capture tick expensive.
const MAX_RULES: usize = 64;
const MAX_PATTERNS_PER_RULE: usize = 32;
const MAX_PATTERN_LEN: usize = 256;

/// `provider_fault_reason_code_valid`: a short `[a-z0-9_]` token, safe to log
/// and to send as `Wire_Error.cause`.
pub fn reason_code_valid(code: &str) -> bool {
    !code.is_empty()
        && code.len() <= 64
        && code.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
}

/// Parse the `fault_rules` member of a detect blob. Invalid rules (unknown
/// kind or phase, bad reason code, negative cooldown, no usable pattern) are
/// skipped one by one; a missing or malformed member yields no rules, so an
/// older bridge's blob keeps working unchanged.
pub fn parse_fault_rules(blob: &str) -> Vec<PtyFaultRule> {
    if !blob.contains("\"fault_rules\"") {
        return Vec::new();
    }
    let Ok(root) = serde_json::from_str::<Value>(blob) else { return Vec::new() };
    let Some(items) = root.get("fault_rules").and_then(Value::as_array) else { return Vec::new() };
    let mut out = Vec::new();
    for item in items.iter().take(MAX_RULES) {
        if let Some(rule) = parse_rule(item) {
            out.push(rule);
        }
    }
    out
}

fn parse_rule(v: &Value) -> Option<PtyFaultRule> {
    let kind = FaultKind::parse(v.get("kind")?.as_str()?)?;
    let phase = FaultPhase::parse(v.get("phase").and_then(Value::as_str).unwrap_or("startup"))?;
    let scope = FaultScope::parse(v.get("scope").and_then(Value::as_str).unwrap_or("entry"));
    let reason_code = v.get("reason_code")?.as_str()?.to_string();
    if !reason_code_valid(&reason_code) {
        return None;
    }
    let default_cooldown_ms = v.get("default_cooldown_ms").and_then(Value::as_i64).unwrap_or(0);
    if default_cooldown_ms < 0 {
        return None;
    }
    let patterns: Vec<String> = v
        .get("patterns")?
        .as_array()?
        .iter()
        .take(MAX_PATTERNS_PER_RULE)
        .filter_map(Value::as_str)
        .filter(|p| p.len() <= MAX_PATTERN_LEN)
        .map(|p| normalize(p, false))
        .filter(|p| !p.is_empty())
        .collect();
    if patterns.is_empty() {
        return None;
    }
    Some(PtyFaultRule {
        kind,
        scope,
        phase,
        reason_code,
        default_cooldown_ms: default_cooldown_ms.min(MAX_RETRY_MS),
        patterns,
    })
}

/// `match_pty_fault`: classify `screen` observed in `phase` (`Startup` or
/// `Runtime`). The first rule (in order) with a matching pattern wins.
///
/// At startup the whole screen belongs to the CLI, so a pattern may sit
/// anywhere (plain substring, as in the Odin matcher). At runtime the screen
/// also holds the agent's own replies, which may quote these exact strings, so
/// a pattern must start a CLI-owned line: see [`anchored_lines`].
pub fn match_pty_fault(rules: &[PtyFaultRule], screen: &str, phase: FaultPhase) -> Option<ProviderFault> {
    match_screen(rules, screen, phase, usize::MAX)
}

/// [`match_pty_fault`] restricted to the last `tail_lines` non-blank lines of
/// `screen`. At runtime line ownership is still decided over the whole screen,
/// so an agent reply whose marker line sits just above the tail keeps its
/// continuation lines out of the match.
fn match_screen(rules: &[PtyFaultRule], screen: &str, phase: FaultPhase, tail_lines: usize) -> Option<ProviderFault> {
    if rules.is_empty() || screen.trim().is_empty() {
        return None;
    }
    let observed = |rule: &PtyFaultRule| if phase == FaultPhase::Both { rule.phase } else { phase };
    let fault = |rule: &PtyFaultRule, retry: Option<i64>| ProviderFault {
        kind: rule.kind,
        scope: rule.scope,
        phase: observed(rule),
        reason_code: rule.reason_code.clone(),
        retry_after_ms: retry.unwrap_or(rule.default_cooldown_ms),
    };
    if phase == FaultPhase::Runtime {
        let anchored = anchored_lines(screen, tail_lines);
        for rule in rules.iter().filter(|r| r.applies(phase)) {
            // The retry hint is read from the anchored line (and its wrap)
            // only, never from agent text elsewhere on the screen.
            let hit = anchored.iter().find(|line| rule.patterns.iter().any(|p| line.starts_with(p.as_str())));
            if let Some(line) = hit {
                return Some(fault(rule, retry_after_from_text(line)));
            }
        }
        return None;
    }
    let tail = screen_tail(screen, tail_lines);
    let text = normalize(&tail, false);
    let joined = normalize(&tail, true);
    let rule = rules
        .iter()
        .filter(|r| r.applies(phase))
        .find(|r| r.patterns.iter().any(|p| text.contains(p.as_str()) || joined.contains(p.as_str())))?;
    Some(fault(rule, retry_after_from_text(&text)))
}

/// Leading glyphs CLIs draw before their own status/error lines: claude's
/// tool-result elbow `⎿`, codex's error square `■`, box-drawing borders and
/// common warning marks. Stripped before the start-of-line anchor.
///
/// Deliberately NOT chrome: markdown list bullets (`-`, `*`, `+`) and the
/// echoed prompt markers (`>`, `›`, `❯`). Those start agent replies rendered
/// as lists and user/Heimdall messages in the prompt history, so a line
/// starting with them never anchors.
fn is_cli_chrome(c: char) -> bool {
    matches!(c, '⎿' | '■' | '▪' | '│' | '┃' | '║' | '!' | '✗' | '✘' | '×' | '⚠')
        || ('\u{2500}'..='\u{257f}').contains(&c) // box drawing
        || c.is_whitespace()
}

/// Lines that start an agent's own output (claude `●`/`⏺`, codex `•`).
/// Never a CLI fault line, whatever they quote.
fn is_agent_output_marker(c: char) -> bool {
    matches!(c, '●' | '⏺' | '•')
}

/// Who drew a screen line, as far as the runtime anchor is concerned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LineOwner {
    Blank,
    /// Part of an agent-output block: never anchors.
    Agent,
    /// May be the CLI's own status/error line: an anchor candidate.
    Cli,
}

/// Classify every line of `screen` (blank lines included, in order).
///
/// An agent-output block runs from a `●`/`⏺`/`•` line through the indented
/// and blank lines after it (a fenced code block, a wrapped paragraph, a
/// list), and ends at the first line that starts with CLI chrome (`⎿`, `■`,
/// box drawing, ...) or is not indented. Indented lines at the very top of the
/// screen, before any such boundary, are treated the same way: their marker
/// line has scrolled off and their owner is unknown.
fn line_owners(lines: &[&str]) -> Vec<LineOwner> {
    let mut in_block = true;
    lines
        .iter()
        .map(|raw| {
            let clean = crate::detect::strip_ansi(raw);
            let body = clean.trim_start();
            if body.is_empty() {
                return LineOwner::Blank;
            }
            if body.starts_with(is_agent_output_marker) {
                in_block = true;
                return LineOwner::Agent;
            }
            let indented = body.len() < clean.len();
            let chrome = body.starts_with(|c: char| is_cli_chrome(c) && !c.is_whitespace());
            if chrome || !indented {
                in_block = false;
            }
            if in_block {
                LineOwner::Agent
            } else {
                LineOwner::Cli
            }
        })
        .collect()
}

/// Runtime anchor candidates from the last `tail_lines` non-blank lines of
/// `screen`: for each CLI-owned line (see [`line_owners`]; ownership is decided
/// over the whole screen), the normalized line after its leading chrome glyphs
/// and an optional short `<label> error:` / `warning:` prefix (pi prints
/// `Codex error: The usage limit has been reached`). The line alone comes
/// first, then joined with the next non-blank line (with and without a space),
/// so a pattern the terminal wrapped still matches, but only from the start of
/// a CLI-owned line.
pub fn anchored_lines(screen: &str, tail_lines: usize) -> Vec<String> {
    let all: Vec<&str> = screen.lines().map(str::trim_end).collect();
    let owners = line_owners(&all);
    let lines: Vec<(&str, LineOwner)> =
        all.iter().copied().zip(owners).filter(|(_, owner)| *owner != LineOwner::Blank).collect();
    let start = lines.len().saturating_sub(tail_lines);
    let mut out = Vec::new();
    for (i, (raw, owner)) in lines.iter().enumerate().skip(start) {
        if *owner != LineOwner::Cli {
            continue;
        }
        let clean = crate::detect::strip_ansi(raw);
        let body = clean.trim_start_matches(is_cli_chrome);
        if body.is_empty() {
            continue;
        }
        let line = strip_error_label(&normalize(body, false)).to_string();
        let next = lines.get(i + 1).map(|(next, _)| normalize(&crate::detect::strip_ansi(next), false));
        out.push(line.clone());
        if let Some(next) = next {
            out.push(format!("{line} {next}"));
            out.push(format!("{line}{next}"));
        }
    }
    out
}

/// Drop a leading `error:` / `warning:` label of at most 24 bytes, optionally
/// preceded by a short tool name (`codex error: `). Any other label (`claude
/// printed: ...`) stays, so the anchor does not match after it.
fn strip_error_label(line: &str) -> &str {
    let Some(colon) = line.find(':') else { return line };
    if colon > 24 {
        return line;
    }
    let label = &line[..colon];
    let word_ok = label.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b' ' || c == b'_' || c == b'-');
    if word_ok && (label.ends_with("error") || label.ends_with("warning")) {
        line[colon + 1..].trim_start()
    } else {
        line
    }
}

/// The last `max_lines` non-blank lines of `screen`, in order. Runtime and
/// exit matching only look here: the CLI's own status, error and footer lines
/// sit at the bottom, while quoted agent output scrolls up and out of it.
pub fn screen_tail(screen: &str, max_lines: usize) -> String {
    let lines: Vec<&str> = screen.lines().filter(|l| !l.trim().is_empty()).collect();
    let start = lines.len().saturating_sub(max_lines);
    lines[start..].join("\n")
}

/// `provider_fault_normalize`: strip ANSI escapes, lowercase ASCII, fold
/// U+2018/U+2019 to `'`, collapse whitespace runs to one space and trim.
/// With `join_lines`, line breaks are removed instead of becoming a space.
pub fn normalize(text: &str, join_lines: bool) -> String {
    let clean = crate::detect::strip_ansi(text);
    let mut out = String::with_capacity(clean.len());
    let mut pending_space = false;
    for c in clean.chars() {
        if join_lines && (c == '\n' || c == '\r') {
            continue;
        }
        if matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c') {
            pending_space = !out.is_empty();
            continue;
        }
        let c = match c {
            '\u{2018}' | '\u{2019}' => '\'',
            c => c.to_ascii_lowercase(),
        };
        if pending_space {
            out.push(' ');
            pending_space = false;
        }
        out.push(c);
    }
    out
}

/// `provider_fault_retry_after_from_text`: a relative retry hint in normalized
/// text ("retry after 30s", "try again in 5 minutes", "resets in 2h"). Absolute
/// times ("resets 10:30pm") are not parsed. A bare number means seconds.
pub fn retry_after_from_text(normalized: &str) -> Option<i64> {
    const KEYS: [&str; 8] = [
        "retry after", "retry-after:", "retry-after", "retry in", "try again in", "resets in", "reset in", "wait",
    ];
    for key in KEYS {
        let mut rest = normalized;
        while let Some(at) = rest.find(key) {
            rest = &rest[at + key.len()..];
            if let Some(v) = parse_duration_prefix(rest) {
                return Some(v.min(MAX_RETRY_MS));
            }
        }
    }
    None
}

fn parse_duration_prefix(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() && b[i] == b' ' {
        i += 1;
    }
    let start = i;
    let mut n: i64 = 0;
    while i < b.len() && b[i].is_ascii_digit() && i - start < 9 {
        n = n * 10 + i64::from(b[i] - b'0');
        i += 1;
    }
    if i == start || n <= 0 {
        return None;
    }
    if i < b.len() && b[i].is_ascii_digit() {
        return None; // more than 9 digits
    }
    while i < b.len() && b[i] == b' ' {
        i += 1;
    }
    let u = i;
    while i < b.len() && b[i].is_ascii_lowercase() {
        i += 1;
    }
    Some(match &s[u..i] {
        "ms" | "msec" | "millisecond" | "milliseconds" => n,
        "" | "s" | "sec" | "secs" | "second" | "seconds" => n * SECOND_MS,
        "m" | "min" | "mins" | "minute" | "minutes" => n * MINUTE_MS,
        "h" | "hr" | "hrs" | "hour" | "hours" => n * HOUR_MS,
        "d" | "day" | "days" => n * DAY_MS,
        _ => return None,
    })
}

// ---- runtime ------------------------------------------------------------

/// Non-blank bottom lines the runtime matcher reads. Claude's TUI puts the
/// limit line just above its 3-line input box and 1-2 footer lines.
pub const RUNTIME_TAIL_LINES: usize = 8;
/// Consecutive captures that must show the same fault before it is reported.
pub const RUNTIME_DEBOUNCE_CAPTURES: u32 = 2;

/// Post-startup fault watcher, fed the same throttled captures that drive the
/// ScreenChanged activity signal (no polling loop of its own).
///
/// False-positive guards, since agents on this repo routinely print these very
/// strings while working:
///   * only `runtime`/`both` rules apply (the generic defaults are startup-only);
///   * only the screen tail ([`RUNTIME_TAIL_LINES`]) is read, and a pattern
///     must start a CLI-owned line there ([`anchored_lines`]): every line of an
///     agent-output block (marker line, indented code block or wrapped
///     paragraph after it) is skipped and text quoted mid-line never counts;
///   * the same rule must match on [`RUNTIME_DEBOUNCE_CAPTURES`] consecutive
///     captures (text streaming past the tail never reports);
///   * it latches after the first report: at most one fault per run.
#[derive(Clone, Debug)]
pub struct RuntimeFaultMatcher {
    rules: Vec<PtyFaultRule>,
    candidate: Option<ProviderFault>,
    seen: u32,
    latched: bool,
}

impl RuntimeFaultMatcher {
    pub fn new(rules: &[PtyFaultRule]) -> RuntimeFaultMatcher {
        let rules = rules.iter().filter(|r| r.applies(FaultPhase::Runtime)).cloned().collect();
        RuntimeFaultMatcher { rules, candidate: None, seen: 0, latched: false }
    }

    /// Whether this matcher can ever report (has rules and has not latched).
    pub fn is_active(&self) -> bool {
        !self.latched && !self.rules.is_empty()
    }

    /// Whether a match is waiting for its confirming capture.
    pub fn is_pending(&self) -> bool {
        self.candidate.is_some()
    }

    /// Stop reporting for the rest of this run (a fault was already reported
    /// another way, e.g. at startup).
    pub fn latch(&mut self) {
        self.latched = true;
        self.candidate = None;
    }

    /// Feed one capture. Returns a fault once it is confirmed; never again
    /// afterwards.
    pub fn observe(&mut self, screen: &str) -> Option<ProviderFault> {
        if !self.is_active() {
            return None;
        }
        let Some(fault) = match_screen(&self.rules, screen, FaultPhase::Runtime, RUNTIME_TAIL_LINES) else {
            self.candidate = None;
            self.seen = 0;
            return None;
        };
        let same = self
            .candidate
            .as_ref()
            .is_some_and(|c| c.kind == fault.kind && c.reason_code == fault.reason_code);
        if same {
            self.seen += 1;
        } else {
            self.candidate = Some(fault);
            self.seen = 1;
        }
        if self.seen < RUNTIME_DEBOUNCE_CAPTURES {
            return None;
        }
        self.latched = true;
        self.candidate.take()
    }
}

// ---- exit ---------------------------------------------------------------

/// Non-blank bottom lines read from the final screen of an exited child.
pub const EXIT_TAIL_LINES: usize = 12;
/// An exit this soon after spawn is classified with startup rules (the generic
/// defaults included); a later one only with runtime/both rules.
pub const EARLY_EXIT_WINDOW_MS: i64 = 30 * SECOND_MS;

/// Classify a non-zero exit from the child's final screen. The exit itself is
/// the stability signal, so no debounce applies. `elapsed_ms` is the time since
/// spawn; `probe_window_ms` the startup probe window (an exit inside either
/// window counts as early).
pub fn classify_exit(
    rules: &[PtyFaultRule],
    code: i32,
    final_screen: &str,
    elapsed_ms: i64,
    probe_window_ms: i64,
) -> Option<ProviderFault> {
    if code == 0 || rules.is_empty() {
        return None;
    }
    let phase = if elapsed_ms <= EARLY_EXIT_WINDOW_MS.max(probe_window_ms) {
        FaultPhase::Startup
    } else {
        FaultPhase::Runtime
    };
    match_screen(rules, final_screen, phase, EXIT_TAIL_LINES)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// The rule set the bridge sends for claude: its provider rules, then the
    /// generic defaults (as serialized by bridge_pty_fault_rules_write_json).
    pub(crate) const CLAUDE_RULES_JSON: &str = r#"{"enabled":true,"fault_rules":[
        {"kind":"auth_required","scope":"profile","phase":"both","reason_code":"claude_auth_required","default_cooldown_ms":0,
         "patterns":["Select login method:","Not logged in. Run claude auth login to authenticate.","Please run /login"]},
        {"kind":"quota_exhausted","scope":"profile","phase":"both","reason_code":"claude_usage_limit","default_cooldown_ms":900000,
         "patterns":["You've hit your weekly limit","You've hit your session limit","You've hit your usage limit","You've hit your limit","Usage limit reached","Credit balance is too low"]},
        {"kind":"auth_required","scope":"profile","phase":"startup","reason_code":"auth_required","default_cooldown_ms":0,
         "patterns":["not logged in","please log in","unauthorized","no api key found"]},
        {"kind":"quota_exhausted","scope":"profile","phase":"startup","reason_code":"quota_exhausted","default_cooldown_ms":900000,
         "patterns":["quota exceeded","usage limit","out of credits"]},
        {"kind":"rate_limited","scope":"entry","phase":"startup","reason_code":"rate_limited","default_cooldown_ms":60000,
         "patterns":["rate limit","too many requests"]}
    ]}"#;

    pub(crate) fn claude_rules() -> Vec<PtyFaultRule> {
        parse_fault_rules(CLAUDE_RULES_JSON)
    }

    #[test]
    fn parses_rules_in_order_and_normalizes_patterns() {
        let rules = claude_rules();
        assert_eq!(rules.len(), 5);
        assert_eq!(rules[0].reason_code, "claude_auth_required");
        assert_eq!(rules[1].kind, FaultKind::QuotaExhausted);
        assert_eq!(rules[1].phase, FaultPhase::Both);
        assert_eq!(rules[1].scope, FaultScope::Profile);
        assert_eq!(rules[1].default_cooldown_ms, 15 * MINUTE_MS);
        assert_eq!(rules[1].patterns[0], "you've hit your weekly limit");
        assert_eq!(rules[4].scope, FaultScope::Entry);
    }

    #[test]
    fn parse_skips_invalid_rules_and_tolerates_absence() {
        assert!(parse_fault_rules("").is_empty());
        assert!(parse_fault_rules(r#"{"enabled":true,"blocked_patterns":["x"]}"#).is_empty());
        assert!(parse_fault_rules(r#"{"fault_rules": not json"#).is_empty());
        let blob = r#"{"fault_rules":[
            {"kind":"bogus","phase":"both","reason_code":"a","patterns":["x"]},
            {"kind":"auth_required","phase":"both","reason_code":"Bad Code","patterns":["x"]},
            {"kind":"auth_required","phase":"sometimes","reason_code":"a","patterns":["x"]},
            {"kind":"auth_required","phase":"both","reason_code":"a","patterns":["  "]},
            {"kind":"auth_required","phase":"both","reason_code":"a","default_cooldown_ms":-1,"patterns":["x"]},
            {"kind":"auth_required","scope":"galaxy","phase":"both","reason_code":"ok_rule","patterns":["x"]}
        ]}"#;
        let rules = parse_fault_rules(blob);
        assert_eq!(rules.len(), 1);
        assert_eq!(rules[0].reason_code, "ok_rule");
        assert_eq!(rules[0].scope, FaultScope::Entry, "unknown scope must narrow to entry");
    }

    #[test]
    fn normalize_matches_odin_semantics() {
        assert_eq!(normalize("\x1b[1mYou\u{2019}ve  HIT\n your\tlimit\x1b[0m ", false), "you've hit your limit");
        assert_eq!(normalize("usage li\nmit", true), "usage limit");
        assert_eq!(normalize("   ", false), "");
    }

    #[test]
    fn codex_curly_apostrophe_matches() {
        let rules = parse_fault_rules(
            r#"{"fault_rules":[{"kind":"quota_exhausted","scope":"profile","phase":"both","reason_code":"codex_usage_limit","default_cooldown_ms":900000,"patterns":["You've hit your usage limit"]}]}"#,
        );
        let screen = "■ You\u{2019}ve hit your usage limit. Visit https://chatgpt.com/codex/settings/usage or try again at Dec 10th, 2026 1:27 PM.";
        let f = match_pty_fault(&rules, screen, FaultPhase::Runtime).expect("codex quota");
        assert_eq!(f.reason_code, "codex_usage_limit");
        assert_eq!(f.retry_after_ms, 15 * MINUTE_MS, "absolute reset time falls back to the rule cooldown");
    }

    #[test]
    fn retry_hint_overrides_cooldown() {
        let rules = claude_rules();
        let f = match_pty_fault(&rules, "Error: rate limit reached, retry after 30s", FaultPhase::Startup).unwrap();
        assert_eq!(f.kind, FaultKind::RateLimited);
        assert_eq!(f.retry_after_ms, 30 * SECOND_MS);
        assert_eq!(retry_after_from_text("try again in 5 minutes"), Some(5 * MINUTE_MS));
        assert_eq!(retry_after_from_text("resets in 2h"), Some(2 * HOUR_MS));
        assert_eq!(retry_after_from_text("resets in 9999 days"), Some(MAX_RETRY_MS));
        assert_eq!(retry_after_from_text("resets 10:30pm"), None);
    }

    #[test]
    fn provider_rule_wins_over_generic_and_phase_filters() {
        let rules = claude_rules();
        let f = match_pty_fault(&rules, "You've hit your weekly limit · resets 10:30pm", FaultPhase::Startup).unwrap();
        assert_eq!(f.reason_code, "claude_usage_limit");
        assert_eq!(f.phase, FaultPhase::Startup);
        // Generic startup-only text never matches at runtime.
        assert!(match_pty_fault(&rules, "429 too many requests", FaultPhase::Runtime).is_none());
        assert!(match_pty_fault(&rules, "429 too many requests", FaultPhase::Startup).is_some());
    }

    #[test]
    fn screen_tail_keeps_last_non_blank_lines() {
        assert_eq!(screen_tail("a\n\nb\n  \nc\nd\n\n", 3), "b\nc\nd");
        assert_eq!(screen_tail("a", 5), "a");
    }

    // ---- runtime ----

    /// A claude TUI screen: transcript, then the CLI's own limit line, input
    /// box and footer at the bottom.
    fn claude_quota_screen(transcript: &str) -> String {
        format!(
            "{transcript}\n\n  ⎿  You've hit your weekly limit · resets 10:30pm (Asia/Kolkata)\n\n\
             ╭──────────────────────────────╮\n│ >                            │\n╰──────────────────────────────╯\n\
               ? for shortcuts\n"
        )
    }

    #[test]
    fn runtime_quota_reports_after_two_stable_captures_then_latches() {
        let mut m = RuntimeFaultMatcher::new(&claude_rules());
        assert!(m.is_active());
        let screen = claude_quota_screen("● Working on the task\n  Edited src/main.rs");
        assert!(m.observe(&screen).is_none(), "first sighting only arms the debounce");
        assert!(m.is_pending());
        let f = m.observe(&screen).expect("confirmed on the second capture");
        assert_eq!(f.kind, FaultKind::QuotaExhausted);
        assert_eq!(f.scope, FaultScope::Profile);
        assert_eq!(f.phase, FaultPhase::Runtime);
        assert_eq!(f.reason_code, "claude_usage_limit");
        assert_eq!(f.retry_after_ms, 15 * MINUTE_MS);
        // Latched: never reports again in this run.
        assert!(!m.is_active());
        assert!(m.observe(&screen).is_none());
        assert!(m.observe(&screen).is_none());
    }

    #[test]
    fn runtime_single_flash_does_not_report() {
        let mut m = RuntimeFaultMatcher::new(&claude_rules());
        let hit = claude_quota_screen("● thinking");
        let clear = "● thinking\n\n╭───╮\n│ > │\n╰───╯\n  ? for shortcuts";
        assert!(m.observe(&hit).is_none());
        assert!(m.observe(clear).is_none(), "the match vanished: debounce resets");
        assert!(!m.is_pending());
        assert!(m.observe(&hit).is_none(), "a new sighting starts over");
        assert!(m.is_active());
    }

    #[test]
    fn runtime_ignores_quoted_text_above_the_tail() {
        // An agent quoting the exact limit string in its transcript (it then
        // scrolls above the tail) must never trip the matcher.
        let mut m = RuntimeFaultMatcher::new(&claude_rules());
        let mut screen = String::from("● The probe saw: \"You've hit your weekly limit · resets 10:30pm\"\n");
        for i in 0..12 {
            screen.push_str(&format!("  line {i} of the agent's answer\n"));
        }
        screen.push_str("╭───╮\n│ > │\n╰───╯\n  ? for shortcuts\n");
        for _ in 0..5 {
            assert!(m.observe(&screen).is_none());
        }
        assert!(m.is_active());
    }

    #[test]
    fn runtime_ignores_a_quoted_limit_in_the_last_reply() {
        // Review finding 1: an idle agent whose last reply (inside the tail,
        // stable across captures) quotes the CLI's limit line.
        let mut m = RuntimeFaultMatcher::new(&claude_rules());
        let screen = "● Probe done. Claude printed: You've hit your weekly limit · resets 10:30pm\n\n\
                      ╭───╮\n│ > │\n╰───╯\n  ? for shortcuts\n";
        for _ in 0..5 {
            assert!(m.observe(screen).is_none());
        }
        // A wrapped agent paragraph continuing on an indented line that quotes
        // mid-sentence does not count either.
        let wrapped = "● The CLI said that\n  the user had seen \"Please run /login\" earlier\n╭───╮\n│ > │\n╰───╯";
        for _ in 0..3 {
            assert!(m.observe(wrapped).is_none());
        }
        // Review round 2: a reply rendered as a list, and a user message echoed
        // in the prompt history, both starting with a provider string.
        let list = "● Probe results:\n  - You've hit your weekly limit · resets 10:30pm (claude)\n  \
                    - The usage limit has been reached (pi)\n  * Usage limit reached · resets 5pm\n\n\
                    ╭───╮\n│ > │\n╰───╯\n  ? for shortcuts\n";
        let prompt = "> You've hit your weekly limit again, please switch\n\n● Sure.\n\n╭───╮\n│ > │\n╰───╯\n";
        let codex_prompt = "› You've hit your usage limit, what now?\n\n• Switching.\n";
        let claude_prompt = "❯ Usage limit reached · resets 5pm, so stop\n";
        for screen in [list, prompt, codex_prompt, claude_prompt] {
            let mut fresh = RuntimeFaultMatcher::new(&claude_rules());
            for _ in 0..4 {
                assert!(fresh.observe(screen).is_none(), "must not report: {screen}");
            }
        }
        assert!(m.is_active());
    }

    #[test]
    fn runtime_ignores_every_line_of_an_agent_output_block() {
        // Review round 3: the indented lines that continue an agent reply are
        // agent output too, not only the line carrying the marker.
        let code_block = "● The probe printed:\n\n  You've hit your weekly limit · resets 10:30pm (Asia/Kolkata)\n\n\
                          ╭───╮\n│ > │\n╰───╯\n  ? for shortcuts\n";
        let wrapped = "● I checked the secondary profile and the CLI answered with\n  Usage limit reached, so I stopped there.\n\n\
                       ╭───╮\n│ > │\n╰───╯\n";
        // codex renders its replies with `•` and the same 2-space indent.
        let codex = "• Ran the probe; it printed\n\n  You've hit your usage limit. Try again later.\n\n› \n";
        // The marker line scrolled above the 8-line tail, its block did not.
        let mut long_reply = String::from("● Here is the full output:\n\n");
        for i in 0..6 {
            long_reply.push_str(&format!("  step {i} ok\n"));
        }
        long_reply.push_str("  You've hit your weekly limit · resets 10:30pm\n  Usage limit reached\n\n╭───╮\n│ > │\n╰───╯\n");
        // The marker line scrolled off the screen entirely: indented lines at
        // the top have no known owner and never anchor.
        let orphan = "  You've hit your weekly limit · resets 10:30pm\n  more of the reply\n\n╭───╮\n│ > │\n╰───╯\n";
        for screen in [code_block, wrapped, codex, long_reply.as_str(), orphan] {
            let mut m = RuntimeFaultMatcher::new(&claude_rules());
            for _ in 0..4 {
                assert!(m.observe(screen).is_none(), "must not report: {screen}");
            }
            assert!(m.is_active());
        }
        // The block ends at CLI chrome or a non-indented line: the CLI's own
        // lines right after an agent reply still report.
        let after_tool = "● Bash(claude -p hi)\n  ⎿  You've hit your weekly limit · resets 10:30pm\n\n╭───╮\n│ > │\n╰───╯\n";
        let after_reply = "● Working on it\n  still working\nUsage limit reached · resets 5pm\n";
        let footer = "● Done.\n  All good.\n\n╭───╮\n│ > │\n╰───╯\n  Usage limit reached · resets 5pm\n";
        let codex_error = "• Working\n  on it\n\n■ You\u{2019}ve hit your usage limit. Try again later.\n";
        for screen in [after_tool, after_reply, footer, codex_error] {
            let rules = if screen.starts_with('•') {
                parse_fault_rules(
                    r#"{"fault_rules":[{"kind":"quota_exhausted","scope":"profile","phase":"both","reason_code":"codex_usage_limit","patterns":["You've hit your usage limit"]}]}"#,
                )
            } else {
                claude_rules()
            };
            let mut m = RuntimeFaultMatcher::new(&rules);
            assert!(m.observe(screen).is_none());
            let f = m.observe(screen).unwrap_or_else(|| panic!("must report: {screen}"));
            assert_eq!(f.kind, FaultKind::QuotaExhausted);
        }
    }

    #[test]
    fn runtime_retry_hint_comes_only_from_the_anchored_line() {
        let rules = claude_rules();
        // Agent text elsewhere on the screen mentions a retry delay.
        let screen = "● I will retry in 5s if it fails.\n  ⎿  You've hit your weekly limit · resets 10:30pm\n\n╭───╮\n│ > │\n╰───╯\n";
        let f = match_pty_fault(&rules, screen, FaultPhase::Runtime).unwrap();
        assert_eq!(f.retry_after_ms, 15 * MINUTE_MS, "agent text must not set the retry hint");
        // A hint on the CLI line itself, or on its wrapped continuation, counts.
        let own = "  ⎿  Usage limit reached · resets in 2h\n";
        assert_eq!(match_pty_fault(&rules, own, FaultPhase::Runtime).unwrap().retry_after_ms, 2 * HOUR_MS);
        let wrap = "  ⎿  You've hit your weekly\n  limit · resets in 3h\n";
        assert_eq!(match_pty_fault(&rules, wrap, FaultPhase::Runtime).unwrap().retry_after_ms, 3 * HOUR_MS);
    }

    #[test]
    fn runtime_anchor_accepts_cli_lines_with_chrome_labels_and_wraps() {
        let rules = parse_fault_rules(
            r#"{"fault_rules":[
            {"kind":"quota_exhausted","scope":"profile","phase":"both","reason_code":"pi_usage_limit","patterns":["The usage limit has been reached"]},
            {"kind":"quota_exhausted","scope":"profile","phase":"both","reason_code":"claude_usage_limit","patterns":["You've hit your weekly limit","Usage limit reached"]}]}"#,
        );
        let rt = |s: &str| match_pty_fault(&rules, s, FaultPhase::Runtime).map(|f| f.reason_code);
        assert_eq!(rt("Codex error: The usage limit has been reached"), Some("pi_usage_limit".into()));
        assert_eq!(rt("  ⎿  You've hit your weekly limit · resets 5pm"), Some("claude_usage_limit".into()));
        assert_eq!(rt("Usage limit reached · resets 5pm · /upgrade"), Some("claude_usage_limit".into()));
        assert_eq!(rt("  ⎿  You've hit your weekly\n  limit · resets 5pm"), Some("claude_usage_limit".into()), "wrapped CLI line");
        assert_eq!(rt("● Claude printed: You've hit your weekly limit"), None);
        assert_eq!(rt("  it said You've hit your weekly limit"), None, "mid-line quote");
        assert_eq!(rt("note: The usage limit has been reached"), None, "only error/warning labels are stripped");
        // Startup keeps plain substring matching (the screen is the CLI's).
        assert!(match_pty_fault(&rules, "it said You've hit your weekly limit", FaultPhase::Startup).is_some());
    }

    #[test]
    fn runtime_ignores_generic_startup_only_text() {
        // "rate limit" / "unauthorized" in the agent's own output at the bottom
        // of the screen: only startup-phase generic rules know these words.
        let mut m = RuntimeFaultMatcher::new(&claude_rules());
        let screen = "● Added a rate limit and an unauthorized handler; not logged in users get 401\n╭───╮\n│ > │\n╰───╯";
        for _ in 0..5 {
            assert!(m.observe(screen).is_none());
        }
    }

    #[test]
    fn runtime_without_runtime_rules_is_inactive() {
        let only_startup = parse_fault_rules(
            r#"{"fault_rules":[{"kind":"auth_required","phase":"startup","reason_code":"auth_required","patterns":["not logged in"]}]}"#,
        );
        let mut m = RuntimeFaultMatcher::new(&only_startup);
        assert!(!m.is_active());
        assert!(m.observe("not logged in").is_none());
        let mut latched = RuntimeFaultMatcher::new(&claude_rules());
        latched.latch();
        assert!(latched.observe(&claude_quota_screen("x")).is_none());
        assert!(latched.observe(&claude_quota_screen("x")).is_none());
    }

    // ---- exit ----

    #[test]
    fn early_exit_quota_is_classified_from_the_final_tail() {
        let rules = claude_rules();
        let screen = "$ claude -p hi\nYou've hit your weekly limit · resets 10:30pm (Asia/Kolkata)\n";
        let f = classify_exit(&rules, 1, screen, 2_000, 15_000).expect("early quota exit");
        assert_eq!(f.kind, FaultKind::QuotaExhausted);
        assert_eq!(f.phase, FaultPhase::Startup);
        assert_eq!(f.reason_code, "claude_usage_limit");
    }

    #[test]
    fn early_exit_generic_auth_uses_startup_defaults() {
        let rules = claude_rules();
        let f = classify_exit(&rules, 1, "Error: No API key found for anthropic.\n", 1_000, 15_000).unwrap();
        assert_eq!(f.kind, FaultKind::AuthRequired);
        assert_eq!(f.reason_code, "auth_required");
    }

    #[test]
    fn exit_zero_or_unmatched_or_late_generic_is_unclassified() {
        let rules = claude_rules();
        assert!(classify_exit(&rules, 0, "You've hit your weekly limit", 1_000, 15_000).is_none());
        assert!(classify_exit(&rules, 1, "panic: index out of range", 1_000, 15_000).is_none());
        assert!(classify_exit(&[], 1, "You've hit your weekly limit", 1_000, 15_000).is_none());
        // A late crash only uses runtime/both rules: generic words do not count.
        assert!(classify_exit(&rules, 1, "error: rate limit", 10 * MINUTE_MS, 15_000).is_none());
        // A late exit uses the runtime anchor: a quoted line does not count...
        assert!(classify_exit(&rules, 1, "● It said: Usage limit reached", 10 * MINUTE_MS, 15_000).is_none());
        // ...but the provider's own both-phase rule on a CLI line still does.
        let late = classify_exit(&rules, 1, "Usage limit reached · resets 5pm", 10 * MINUTE_MS, 15_000).unwrap();
        assert_eq!(late.phase, FaultPhase::Runtime);
    }
}
