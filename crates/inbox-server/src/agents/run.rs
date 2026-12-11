//! Running what a hook or an action names: a command on this Mac, a POST to a loopback URL, or a
//! prompt to an OpenCode session on this Mac. Shared by hooks (mail coming in) and actions (a press
//! in the app). Each run carries a key that is the same every time the same thing is tried again,
//! so a retry never acts twice where the other end can tell (an Idempotency-Key header; OpenCode's
//! prompt id), and is never tried again where it can't (a command that started).

use std::process::Stdio;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use inbox_engine::opencode::{allowed, local};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWriteExt as _};

/// The longest a command may run.
const MINUTE: Duration = Duration::from_secs(60);
/// How long a command's output is read after the command itself ended: something it started and
/// left running may hold the pipes open, and what it wrote before it went is still there.
const DRAIN: Duration = Duration::from_secs(1);
/// How long a POST or an OpenCode call may take.
const WAIT: Duration = Duration::from_secs(30);
/// The most of a command's stdout or stderr that is kept; more is read and dropped, so a command
/// that says a lot never waits on a full pipe.
const OUTPUT: usize = 64 * 1024;

/// What to run, as the files write it: {"command":[…]}, {"url":"…"} or {"opencode":{…}}.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Target {
    /// A program and its arguments; the first is an absolute path.
    Command(Vec<String>),
    /// An http URL on this Mac (127.0.0.1 or [::1]).
    Url(String),
    /// A session of the OpenCode running on this Mac: its id, or "new" for a new one each time.
    Opencode(OpenCodeTarget),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenCodeTarget {
    pub session: String,
    /// Words put before the message, as the person's instruction to the session.
    #[serde(default)]
    pub prompt: Option<String>,
}

/// How one run went.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// It ran: one line saying how (a command's exit, the URL's status, the session it went to).
    Done(String),
    /// It ran and didn't do it, or may have: never tried again by itself.
    Failed(String),
    /// It provably never reached the other end (nothing listening, the program couldn't start,
    /// OpenCode not running): safe to try again later.
    NotDelivered(String),
}

/// How one run went, with what a hook's log keeps of it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    pub outcome: Outcome,
    /// A command's exit code; None for one that never started, was stopped, or isn't a command.
    pub exit_code: Option<i32>,
    /// What a URL answered with.
    pub status: Option<u16>,
    pub duration_ms: u64,
    /// The start of what a command wrote (stdout, then stderr), for debugging a hook.
    pub output: String,
}

/// What one run is held to.
#[derive(Clone, Copy, Debug)]
pub struct Limits<'a> {
    /// The longest a command, a POST or an OpenCode call may take.
    pub time: Duration,
    /// URLs off this Mac the person allowed in hooks.json's allow_urls: a URL may be one of
    /// these, or under one that ends with "/".
    pub allow_urls: &'a [String],
}

/// The most of a command's output a report keeps.
const KEPT: usize = 2000;

/// Whether a target can run as written: Err is one sentence saying what's wrong.
pub fn check(target: &Target) -> Result<(), String> {
    check_within(target, &[])
}

/// Whether `url` is one the person allowed: the same scheme, host and port as an allowed URL, and
/// its path the same or under it.
fn url_allowed(url: &reqwest::Url, allow_urls: &[String]) -> bool {
    allow_urls.iter().filter_map(|allowed| reqwest::Url::parse(allowed).ok()).any(|allowed| {
        allow_ok(&allowed)
            && allowed.scheme() == url.scheme()
            && allowed.host_str() == url.host_str()
            && allowed.port_or_known_default() == url.port_or_known_default()
            && (url.path() == allowed.path() || (allowed.path().ends_with('/') && url.path().starts_with(allowed.path())))
    })
}

/// Whether an allow_urls entry is one that can be allowed: https anywhere, or http to this Mac or
/// the tailnet; no user or password in it.
fn allow_ok(url: &reqwest::Url) -> bool {
    url.username().is_empty() && url.password().is_none() && allowed(url.as_str())
}

/// Whether every allow_urls entry can be allowed: Err names the first that can't.
pub fn check_allow_urls(allow_urls: &[String]) -> Result<(), String> {
    for entry in allow_urls {
        let fits = entry.chars().count() <= 2000 && reqwest::Url::parse(entry).is_ok_and(|url| allow_ok(&url));
        if !fits {
            return Err(format!("allow_urls: {entry:?} isn't an https URL (or http on this Mac or the tailnet)."));
        }
    }
    Ok(())
}

/// `check`, with the URLs off this Mac the person allowed.
pub fn check_within(target: &Target, allow_urls: &[String]) -> Result<(), String> {
    match target {
        Target::Command(parts) => {
            let Some(program) = parts.first() else {
                return Err("A command needs its program's full path first.".to_owned());
            };
            if parts.len() > 64 {
                return Err("A command has at most 64 parts.".to_owned());
            }
            if parts.iter().any(|part| part.chars().count() > 4096) {
                return Err("A command's parts are at most 4096 characters.".to_owned());
            }
            if !std::path::Path::new(program).is_absolute() {
                return Err("A command needs its program's full path first.".to_owned());
            }
            Ok(())
        }
        Target::Url(url) => {
            let parsed = reqwest::Url::parse(url);
            let loopback = url.chars().count() <= 2000
                && parsed.is_ok_and(|parsed| {
                    parsed.scheme() == "http"
                        && parsed.username().is_empty()
                        && parsed.password().is_none()
                        && matches!(parsed.host_str(), Some("127.0.0.1" | "[::1]"))
                });
            let listed = url.chars().count() <= 2000 && reqwest::Url::parse(url).is_ok_and(|parsed| url_allowed(&parsed, allow_urls));
            if !loopback && !listed {
                return Err("A URL must be http on this Mac (127.0.0.1), or one the person listed in hooks.json's allow_urls.".to_owned());
            }
            Ok(())
        }
        Target::Opencode(target) => {
            if !session_ok(&target.session) {
                return Err("An OpenCode session is its id (ses_…) or \"new\".".to_owned());
            }
            if target.prompt.as_ref().is_some_and(|prompt| prompt.chars().count() > 4000) {
                return Err("An OpenCode prompt is at most 4000 characters.".to_owned());
            }
            Ok(())
        }
    }
}

/// Whether a session is one to send to: its id, or "new".
fn session_ok(session: &str) -> bool {
    session == "new"
        || (session.len() >= 4
            && session.len() <= 128
            && session.starts_with("ses")
            && session.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')))
}

/// Runs `target` once. `payload` is the JSON a command reads on stdin and a URL gets as its body;
/// `text` is what an OpenCode session is told; `key` names this one attempt's work, the same on a
/// retry.
pub async fn run(target: &Target, payload: &Value, text: &str, key: &str) -> Outcome {
    run_within(target, payload, text, key, Limits { time: MINUTE, allow_urls: &[] }).await.outcome
}

/// `run`, held to `limits`, answering what a hook's log keeps: the exit code, how long it took
/// and the start of what it wrote.
pub async fn run_within(target: &Target, payload: &Value, text: &str, key: &str, limits: Limits<'_>) -> Report {
    let began = std::time::Instant::now();
    let mut report = Report { outcome: Outcome::Failed(String::new()), exit_code: None, status: None, duration_ms: 0, output: String::new() };
    if let Err(problem) = check_within(target, limits.allow_urls) {
        report.outcome = Outcome::Failed(problem);
        return report;
    }
    match target {
        Target::Command(parts) => {
            let ran = command(parts, payload, key, limits.time).await;
            report.outcome = ran.outcome;
            report.exit_code = ran.exit_code;
            report.output = ran.output;
        }
        Target::Url(link) => {
            let (outcome, status) = url(link, payload, key, limits.time).await;
            report.outcome = outcome;
            report.status = status;
        }
        Target::Opencode(session) => {
            report.outcome = match tokio::time::timeout(limits.time.max(WAIT), opencode(session, text, key)).await {
                Ok(outcome) => outcome,
                Err(_) => Outcome::Failed("OpenCode didn't answer in time.".to_owned()),
            };
        }
    }
    report.duration_ms = u64::try_from(began.elapsed().as_millis()).unwrap_or(u64::MAX);
    report
}

/// A command's run: how it went, its exit code and the start of its output.
struct Ran {
    outcome: Outcome,
    exit_code: Option<i32>,
    output: String,
}

/// How long a limit is, in words: "15 seconds", "a minute".
fn span(limit: Duration) -> String {
    match limit.as_secs() {
        60 => "a minute".to_owned(),
        seconds => format!("{seconds} seconds"),
    }
}

/// Runs a program as written: the payload and a newline on stdin, then its exit and its first line
/// of output.
async fn command(parts: &[String], payload: &Value, key: &str, limit: Duration) -> Ran {
    let ran = |outcome: Outcome, exit_code: Option<i32>, output: String| Ran { outcome, exit_code, output };
    let mut program = tokio::process::Command::new(&parts[0]);
    program
        .args(&parts[1..])
        .env("INBOX_RUN_KEY", key)
        .env("CRYPT_HOOK_EVENT", payload.get("event").and_then(Value::as_str).unwrap_or_default())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(home) = std::env::var_os("HOME") {
        program.current_dir(home);
    }
    let mut child = match program.spawn() {
        Ok(child) => child,
        Err(e) => return ran(Outcome::NotDelivered(format!("It couldn't start: {:?}.", e.kind())), None, String::new()),
    };
    let (stdin, stdout, stderr) = (child.stdin.take(), child.stdout.take(), child.stderr.take());
    let bytes = serde_json::to_vec(payload).unwrap_or_default();
    // Written, then closed: a program that reads to the end of its input must see the end.
    let feed = async move {
        if let Some(mut stdin) = stdin {
            let _written = stdin.write_all(&bytes).await;
            let _newline = stdin.write_all(b"\n").await;
            drop(stdin);
        }
    };
    let out = Arc::new(Mutex::new(Vec::new()));
    let err = Arc::new(Mutex::new(Vec::new()));
    // Read the output while the command runs, so one that says a lot never waits on a full pipe.
    let mut reading = {
        let (out, err) = (Arc::clone(&out), Arc::clone(&err));
        tokio::spawn(async move {
            tokio::join!(feed, capture(stdout, out), capture(stderr, err));
        })
    };
    // The command's own exit ends the run: something it started and left running may hold its
    // pipes open for ever, so they are read for a moment after it goes, then let go, not killed.
    let status = match tokio::time::timeout(limit, child.wait()).await {
        Ok(status) => {
            if tokio::time::timeout(DRAIN, &mut reading).await.is_err() {
                reading.abort();
                let _stopped = reading.await;
            }
            status.ok()
        }
        Err(_) => {
            let _killed = child.kill().await;
            reading.abort();
            return ran(Outcome::Failed(format!("It didn't finish within {}.", span(limit))), None, String::new());
        }
    };
    let out = out.lock().unwrap_or_else(|e| e.into_inner());
    let err = err.lock().unwrap_or_else(|e| e.into_inner());
    let out = String::from_utf8_lossy(&out);
    let err = String::from_utf8_lossy(&err);
    // What the log keeps: the start of stdout, then of stderr.
    let mut output: String = out.trim().chars().take(KEPT).collect();
    if !err.trim().is_empty() && output.chars().count() < KEPT {
        if !output.is_empty() {
            output.push('\n');
        }
        let room = KEPT.saturating_sub(output.chars().count());
        output.extend(err.trim().chars().take(room));
    }
    let code = status.and_then(|status| status.code());
    let outcome = match code {
        Some(0) => Outcome::Done(first_line(&out, 200).map_or_else(|| "Ran.".to_owned(), |said| format!("Ran: {said}"))),
        Some(code) => Outcome::Failed(first_line(&err, 200).map_or_else(|| format!("It exited with {code}."), |said| format!("It exited with {code}. {said}"))),
        None => Outcome::Failed("It was stopped.".to_owned()),
    };
    ran(outcome, code, output)
}

/// Reads a pipe into `out`, up to the cap; the rest is read and dropped.
async fn capture<R: AsyncRead + Unpin>(pipe: Option<R>, out: Arc<Mutex<Vec<u8>>>) {
    let Some(mut pipe) = pipe else { return };
    let mut buf = [0u8; 8192];
    loop {
        match pipe.read(&mut buf).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let mut out = out.lock().unwrap_or_else(|e| e.into_inner());
                let room = OUTPUT.saturating_sub(out.len());
                out.extend_from_slice(&buf[..n.min(room)]);
            }
        }
    }
}

/// The first line of `text` that has anything in it, trimmed, at most `most` characters.
fn first_line(text: &str, most: usize) -> Option<String> {
    text.lines().map(str::trim).find(|line| !line.is_empty()).map(|line| line.chars().take(most).collect())
}

/// POSTs the payload to a URL on this Mac, with the attempt's key in both headers a service can
/// read it in.
async fn url(url: &str, payload: &Value, key: &str, limit: Duration) -> (Outcome, Option<u16>) {
    // An allowed URL off this Mac goes over https with the system's roots; this Mac's own over the
    // loopback client.
    let client = if url.starts_with("https://") { https() } else { http() };
    let Some(http) = client else {
        return (Outcome::NotDelivered("The request failed.".to_owned()), None);
    };
    let bytes = serde_json::to_vec(payload).unwrap_or_default();
    let answer = http
        .post(url)
        .timeout(limit)
        .header("X-Crypt-Event", payload.get("event").and_then(Value::as_str).unwrap_or_default())
        // A hash of the key: the same on a retry, and a header value whatever a hook is called.
        .header("Idempotency-Key", derived(key, "url"))
        .header("X-Inbox-Run", derived(key, "url"))
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(bytes)
        .send()
        .await;
    match answer {
        Ok(answer) if answer.status().is_success() => (Outcome::Done(format!("Answered {}.", answer.status().as_u16())), Some(answer.status().as_u16())),
        Ok(answer) => (Outcome::Failed(format!("It answered {}.", answer.status().as_u16())), Some(answer.status().as_u16())),
        Err(e) if e.is_connect() => (Outcome::NotDelivered(format!("Nothing answered at {url}.")), None),
        Err(e) if e.is_timeout() => (Outcome::Failed("It didn't answer in time.".to_owned()), None),
        Err(_) => (Outcome::Failed("The request failed.".to_owned()), None),
    }
}

/// The client an allowed https URL is posted with: the system's roots, no proxy, no redirects (one
/// would carry the event where the person didn't allow it).
fn https() -> Option<&'static reqwest::Client> {
    static HTTPS: OnceLock<Option<reqwest::Client>> = OnceLock::new();
    HTTPS
        .get_or_init(|| {
            use rustls_platform_verifier::BuilderVerifierExt as _;
            let builder = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider())).with_safe_default_protocol_versions().ok()?;
            let tls = builder.with_platform_verifier().ok()?.with_no_client_auth();
            reqwest::Client::builder()
                .use_preconfigured_tls(tls)
                .no_proxy()
                .https_only(true)
                .redirect(reqwest::redirect::Policy::none())
                .timeout(WAIT)
                .user_agent("Crypt")
                .build()
                .ok()
        })
        .as_ref()
}

/// Sends the prompt to an OpenCode session on this Mac, making one first when asked to: the same
/// key names the same session and the same prompt, so a retry adds nothing.
async fn opencode(target: &OpenCodeTarget, text: &str, key: &str) -> Outcome {
    // Read again on every run: a restarted OpenCode has a new address and password.
    let Some((base, password)) = local() else {
        return Outcome::NotDelivered("OpenCode isn't running on this Mac.".to_owned());
    };
    let Some(http) = http() else {
        return Outcome::NotDelivered("OpenCode didn't answer.".to_owned());
    };
    let session = if target.session == "new" {
        let mut body = serde_json::json!({
            "id": format!("ses_{}", derived(key, "session")),
            "title": first_line(text, 80).unwrap_or_default(),
        });
        if let Some(model) = inbox_engine::opencode::chat_model() {
            body["model"] = model;
        }
        let created = match call(http, &base, &password, "/api/session", &body, None).await {
            Ok(created) => created,
            Err(outcome) => return outcome,
        };
        let bytes = match created.bytes().await {
            Ok(bytes) => bytes,
            Err(_) => return Outcome::NotDelivered("OpenCode didn't answer.".to_owned()),
        };
        let unread = || Outcome::Failed("OpenCode gave an answer that couldn't be read.".to_owned());
        let Ok(created) = serde_json::from_slice::<Created>(&bytes) else { return unread() };
        if created.data.id.is_empty() {
            return unread();
        }
        created.data.id
    } else {
        target.session.clone()
    };
    let body = serde_json::json!({
        "id": format!("msg_{}", derived(key, "prompt")),
        "text": text,
        "delivery": "queue",
        "resume": true,
    });
    match call(http, &base, &password, &format!("/api/session/{session}/prompt"), &body, Some(&session)).await {
        Ok(_) => Outcome::Done(format!("Sent to the OpenCode session {session}.")),
        Err(outcome) => outcome,
    }
}

/// The answer to making a session: its id.
#[derive(Deserialize)]
struct Created {
    data: Opened,
}

#[cfg(test)]
#[tokio::test]
#[ignore = "creates and removes a synthetic session on the local Shuvcode service"]
async fn live_crypt_handoff() {
    let key = format!("smoke-{:?}", std::time::SystemTime::now());
    let target = OpenCodeTarget { session: "new".into(), prompt: None };
    let text = "Synthetic Crypt check. Do not use tools. Reply with exactly CRYPT_HANDOFF_OK.";
    let result = opencode(&target, text, &key).await;
    assert!(matches!(result, Outcome::Done(_)), "{result:?}");
    let (base, password) = local().unwrap();
    let session = format!("ses_{}", derived(&key, "session"));
    let api = |req: reqwest::RequestBuilder| req.basic_auth("opencode", Some(password.as_str()));
    let client = http().unwrap();
    let url = format!("{base}/api/session/{session}");
    let wait = api(client.post(format!("{base}/api/experimental/session/{session}/wait"))).send().await;
    let rows = api(client.get(format!("{url}/message?order=desc&limit=20"))).send().await;
    api(client.delete(&url)).send().await.unwrap().error_for_status().unwrap();
    wait.unwrap().error_for_status().unwrap();
    let messages: Value = serde_json::from_slice(&rows.unwrap().bytes().await.unwrap()).unwrap();
    assert!(messages["data"].as_array().unwrap().iter().any(|row| row["type"] == "assistant"
        && row["content"].as_array().unwrap().iter().any(|part| part["text"] == "CRYPT_HANDOFF_OK")));
}

#[derive(Deserialize)]
struct Opened {
    id: String,
}

/// One call to OpenCode's API, with the client's password: the statuses this file tells apart, and
/// only an answer to read comes back.
async fn call(http: &reqwest::Client, base: &str, password: &str, path: &str, body: &Value, session: Option<&str>) -> Result<reqwest::Response, Outcome> {
    let bytes = serde_json::to_vec(body).unwrap_or_default();
    let answer = http
        .post(format!("{base}{path}"))
        .basic_auth("opencode", Some(password))
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(bytes)
        .send()
        .await;
    let answer = match answer {
        Ok(answer) => answer,
        Err(e) if e.is_timeout() => return Err(Outcome::NotDelivered("OpenCode had a problem (no answer).".to_owned())),
        Err(_) => return Err(Outcome::NotDelivered("OpenCode didn't answer.".to_owned())),
    };
    let status = answer.status().as_u16();
    if status == 404
        && let Some(session) = session
    {
        return Err(Outcome::Failed(format!("OpenCode has no session {session}.")));
    }
    match status {
        200..=299 => Ok(answer),
        500..=599 => Err(Outcome::NotDelivered(format!("OpenCode had a problem ({status})."))),
        _ => Err(Outcome::Failed(format!("OpenCode refused it ({status})."))),
    }
}

/// The id an attempt names its work by: "inbox_" and the first 26 hex characters of SHA-256 over
/// the work and the key, so the same key names the same work after a restart.
fn derived(key: &str, what: &str) -> String {
    use std::fmt::Write as _;
    let digest = ring::digest::digest(&ring::digest::SHA256, format!("{what}:{key}").as_bytes());
    let mut id = String::with_capacity(32);
    id.push_str("inbox_");
    for byte in &digest.as_ref()[..13] {
        let _ignored = write!(id, "{byte:02x}");
    }
    id
}

/// The one client URL and OpenCode calls go through: this Mac only, no proxy, no redirects (one
/// would carry the key and the password where they weren't meant to go), and a deadline.
fn http() -> Option<&'static reqwest::Client> {
    static HTTP: OnceLock<Option<reqwest::Client>> = OnceLock::new();
    HTTP.get_or_init(|| {
        reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(WAIT)
            .user_agent("Inbox")
            .build()
            .ok()
    })
    .as_ref()
}
