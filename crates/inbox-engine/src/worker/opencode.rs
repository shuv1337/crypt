//! Settings › OpenCode: sorting new mail with a model on an OpenCode server (P7). Off until the
//! person presses Connect; what is read is only new mail (never the backlog, Spam, Trash, Sent
//! or drafts), and what comes back can only move a message between Important and Other
//! (inbox_store::verdict). Server away, no answer or an answer of an unknown shape: today's rules
//! stand, quietly.
use super::*;
use crate::opencode::{allowed, local};
use inbox_api::{OpenCode, OpenCodeModel, OpenCodeProblem};
use inbox_store::verdict::{Letter, Link, Verdict};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use zeroize::Zeroizing;

/// A call's deadline: the server is this Mac's or the tailnet's, and a decision takes 130-170 ms.
const TIMEOUT: Duration = Duration::from_secs(5);
/// The largest answer read (a model list is a few KiB; a decision, less).
const LIMIT: usize = 1024 * 1024;
/// Calls in flight at once, at most.
const AT_ONCE: usize = 4;
/// Messages asked per turn.
const BATCH: usize = 8;
/// How long new mail may hold its first list for an answer.
pub(super) const ON_ARRIVAL: Duration = Duration::from_millis(400);
/// How often to look for new mail to read, while connected.
const POLL: Duration = Duration::from_secs(15);
/// A server that can't be reached or answers with a fault: try again after this, doubling to the
/// cap. The free tier's own wait is the server's (Retry-After), not this.
const BACKOFF_FROM: Duration = Duration::from_secs(4);
const BACKOFF_MAX: Duration = Duration::from_secs(60);
/// The model the person gets first: Jev 1.13 Free ("default Jev 1.13 Free").
const DEFAULT_MODEL: &str = "jev-1.13-free";
/// The OpenCode server's own provider id for its models.
const PROVIDER: &str = "opencode";
/// The credential handle a typed server's password is kept under (one per profile; the local
/// server's password is OpenCode's registration's and is never kept).
const KEY: &str = "0f5a1c9e-3c47-4a8e-9d2b-6e1f7a4c5b90";

/// The two questions, as the server's decisions API takes them.
#[derive(serde::Serialize)]
struct ModelRef<'a> {
    id: &'a str,
    #[serde(rename = "providerID")]
    provider: &'a str,
}
#[derive(serde::Serialize)]
struct Input<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    text: &'a str,
}
#[derive(serde::Serialize)]
struct Predicate {
    #[serde(rename = "type")]
    kind: &'static str,
    name: &'static str,
    instructions: &'static str,
}
#[derive(serde::Serialize)]
struct Choice {
    value: &'static str,
    description: &'static str,
}
#[derive(serde::Serialize)]
struct KindQuestion {
    #[serde(rename = "type")]
    kind: &'static str,
    name: &'static str,
    instructions: &'static str,
    choices: &'static [Choice],
}
#[derive(serde::Serialize)]
struct Ask<'a> {
    model: ModelRef<'a>,
    input: [Input<'a>; 1],
    questions: (Predicate, KindQuestion),
}
const IMPORTANT: Predicate = Predicate {
    kind: "predicate",
    name: "important",
    instructions: "This message needs the person's own attention today.",
};
const CHOICES: [Choice; 5] = [
    Choice {
        value: "person",
        description: "Someone wrote to the person themselves.",
    },
    Choice {
        value: "action",
        description: "Someone expects the person to do or answer something.",
    },
    Choice {
        value: "update",
        description: "A notice, receipt or status from a service the person uses.",
    },
    Choice {
        value: "marketing",
        description: "A promotion, newsletter or offer sent to many people.",
    },
    Choice {
        value: "pitch",
        description: "Someone selling something the person did not ask about.",
    },
];
const KIND: KindQuestion = KindQuestion {
    kind: "choice",
    name: "kind",
    instructions: "What kind of message this is, from the person's point of view.",
    choices: &CHOICES,
};
#[derive(serde::Deserialize)]
struct Reply {
    data: Data,
}
#[derive(serde::Deserialize)]
struct Data {
    #[serde(default)]
    answers: Vec<AnswerRow>,
}
#[derive(serde::Deserialize)]
struct AnswerRow {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    probability: Option<f64>,
    #[serde(default)]
    choice: Option<String>,
    #[serde(default)]
    confidence: Option<f64>,
}
#[derive(serde::Deserialize)]
struct Models {
    data: Vec<RawModel>,
}
#[derive(serde::Deserialize)]
struct RawModel {
    id: String,
    #[serde(
        rename = "providerID",
        alias = "providerId",
        alias = "provider",
        default = "provider"
    )]
    provider: String,
    #[serde(default)]
    name: Option<String>,
    enabled: Option<bool>,
    #[serde(rename = "type")]
    kind: Option<String>,
}
fn provider() -> String {
    PROVIDER.to_owned()
}

/// One connection, as long as the server answers with it.
#[derive(Clone)]
pub(super) struct Client {
    pub(super) http: reqwest::Client,
    pub(super) base: String,
    pub(super) password: Zeroizing<String>,
}
/// Why a call gave no answer.
enum Refused {
    /// This server isn't there (or isn't speaking HTTP to us): back off, rules stand.
    Away,
    /// It refused the password this connection was made with.
    Password,
    /// It answered, and the answer isn't one to read: no answer for this message.
    NoAnswer,
    /// The free tier is spent until this UTC ms.
    Until(i64),
}
/// A connection attempt's outcome.
pub(super) enum Failed {
    /// This Mac's OpenCode isn't running: its registration can't be read, or nothing answers.
    Absent,
    Password,
    Address,
}

pub(super) struct Open {
    /// As kept: on or not, the address, the model and those offered, the free tier's end, and
    /// when it began.
    pub(super) link: Link,
    pub(super) client: Option<Client>,
    /// This Mac's registration can't be read: OpenCode isn't running here.
    absent: bool,
    /// Why the last connect was refused.
    problem: Option<OpenCodeProblem>,
    pub(super) retry_at: Instant,
    backoff: Duration,
    /// Messages asked in this run that got no answer: never asked twice.
    asked: BTreeSet<(String, String)>,
    /// Bumped on every connect and disconnect: an answer that comes after one is dropped.
    pub(super) generation: Arc<AtomicU64>,
    /// Read now rather than at the next poll (just connected, or a batch filled).
    immediate: bool,
}
impl Open {
    /// Mail that arrived before this UTC ms is never read.
    pub(super) fn since(&self) -> Option<i64> {
        self.link.on.then_some(self.link.at_ms).flatten()
    }
}
impl Open {
    pub(super) fn load(store: &Store) -> Self {
        let link = store.opencode().unwrap_or_default();
        Self {
            // Connected last run: new mail waits for nothing at this start.
            immediate: link.on,
            link,
            client: None,
            absent: false,
            problem: None,
            retry_at: Instant::now(),
            backoff: BACKOFF_FROM,
            asked: BTreeSet::new(),
            generation: Arc::new(AtomicU64::new(0)),
        }
    }
    fn models(&self) -> Vec<OpenCodeModel> {
        self.link.models.lines().filter_map(parse_model).collect()
    }
    pub(super) fn model(&self) -> Option<OpenCodeModel> {
        self.link.model.as_deref().and_then(parse_model)
    }
    fn back_off(&mut self) {
        self.retry_at = Instant::now() + self.backoff;
        self.backoff = (self.backoff * 2).min(BACKOFF_MAX);
    }
    fn answered(&mut self) {
        self.backoff = BACKOFF_FROM;
    }
}

/// "provider<TAB>id<TAB>name" as the store keeps a model.
fn model_line(m: &OpenCodeModel) -> String {
    format!("{}\t{}\t{}", m.provider, m.id, m.name)
}
fn parse_model(line: &str) -> Option<OpenCodeModel> {
    let mut f = line.split('\t');
    let provider = f.next().filter(|v| !v.is_empty())?.to_owned();
    let id = f.next().filter(|v| !v.is_empty())?.to_owned();
    let name = f.next().unwrap_or(&id).to_owned();
    Some(OpenCodeModel { provider, id, name })
}

pub(super) fn http() -> Option<reqwest::Client> {
    reqwest::Client::builder()
        .timeout(TIMEOUT)
        // A redirect would carry the password somewhere else.
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .ok()
}

/// An answer's body, read up to the cap; a longer one is no answer.
pub(super) async fn body(mut r: reqwest::Response) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    while let Some(chunk) = r.chunk().await.ok()? {
        if out.len() + chunk.len() > LIMIT {
            return None;
        }
        out.extend_from_slice(&chunk);
    }
    Some(out)
}

/// The models the server offers for a decision, in its order.
async fn models(c: &Client) -> std::result::Result<Vec<OpenCodeModel>, Failed> {
    let r = c
        .http
        .get(format!("{}/api/model?types=decision", c.base))
        .basic_auth("opencode", Some(c.password.as_str()))
        .send()
        .await
        .map_err(|_| Failed::Absent)?;
    let status = r.status();
    let body = body(r).await;
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return Err(Failed::Password);
    }
    let Some(body) = body.filter(|_| status.is_success()) else {
        return Err(Failed::Address);
    };
    let Ok(list) = serde_json::from_slice::<Models>(&body) else {
        return Err(Failed::Address);
    };
    let models: Vec<OpenCodeModel> = list
        .data
        .into_iter()
        .filter(|m| {
            !m.id.is_empty()
                && !m.provider.is_empty()
                && m.enabled != Some(false)
                && m.kind.as_deref().is_none_or(|kind| kind == "decision")
        })
        .map(|m| OpenCodeModel {
            provider: m.provider,
            name: m.name.unwrap_or_else(|| m.id.clone()),
            id: m.id,
        })
        .collect();
    // A V2 server can accept handoffs and draft with its chat model even without a classifier.
    Ok(models)
}

/// Read one message, in one call.
async fn read(
    c: &Client,
    model: &OpenCodeModel,
    letter: &Letter,
) -> std::result::Result<Verdict, Refused> {
    let text = input(letter);
    let ask = Ask {
        model: ModelRef {
            id: &model.id,
            provider: &model.provider,
        },
        input: [Input {
            kind: "text",
            text: &text,
        }],
        questions: (IMPORTANT, KIND),
    };
    let bytes = serde_json::to_vec(&ask).map_err(|_| Refused::NoAnswer)?;
    let r = c
        .http
        .post(format!("{}/api/experimental/generate/decisions", c.base))
        .basic_auth("opencode", Some(c.password.as_str()))
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(bytes)
        .send()
        .await
        .map_err(|_| Refused::Away)?;
    let status = r.status();
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(Refused::Until(submission::now() + retry_after(&r)));
    }
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return Err(Refused::Password);
    }
    let Some(body) = body(r).await else {
        return Err(Refused::NoAnswer);
    };
    if !status.is_success() {
        return Err(Refused::Away);
    }
    let Some((important, kind, confidence)) = answers(&body) else {
        return Err(Refused::NoAnswer);
    };
    Ok(Verdict {
        important,
        kind,
        confidence,
        model: format!("{}/{}", model.provider, model.id),
        at_ms: submission::now(),
    })
}

/// The server's Retry-After (seconds, or an HTTP date), in milliseconds; an hour when it says
/// nothing this can read.
pub(super) fn retry_after(r: &reqwest::Response) -> i64 {
    let Some(v) = r
        .headers()
        .get(reqwest::header::RETRY_AFTER)
        .and_then(|v| v.to_str().ok())
    else {
        return 60 * 60 * 1000;
    };
    if let Ok(s) = v.trim().parse::<i64>() {
        return s.max(0) * 1000;
    }
    match jiff::fmt::rfc2822::parse(v.trim()) {
        Ok(at) => (at.timestamp().as_millisecond() - submission::now()).max(1000),
        Err(_) => 60 * 60 * 1000,
    }
}

/// The two answers, or None for a shape this doesn't know (which means no answer, never an
/// error on screen).
fn answers(body: &[u8]) -> Option<(f64, String, f64)> {
    let reply: Reply = serde_json::from_slice(body).ok()?;
    let (mut important, mut kind) = (None, None);
    for a in reply.data.answers {
        match a.kind.as_str() {
            "predicate" => important = a.probability,
            "choice" => {
                if let (Some(choice), Some(confidence)) = (a.choice, a.confidence) {
                    kind = Some((choice, confidence));
                }
            }
            _ => {}
        }
    }
    let (important, (kind, confidence)) = (important?, kind?);
    // One of the five it was asked to choose from, or no answer: nothing else is kept or shown.
    if !(0.0..=1.0).contains(&important)
        || !(0.0..=1.0).contains(&confidence)
        || !CHOICES.iter().any(|c| c.value == kind)
    {
        return None;
    }
    Some((important, kind, confidence))
}

/// What one message sends: who it is from, whether it was addressed to the person, its subject,
/// whether it offers an unsubscribe, and the start of its text, with every link's query string
/// cut (no other recipient, attachment or tracking parameter goes).
fn input(l: &Letter) -> String {
    let mut s = String::new();
    let (name, address) = (l.from_name.trim(), l.from_address.trim());
    match (name.is_empty(), address.is_empty()) {
        (false, false) => s.push_str(&format!("From: {name} <{address}>\n")),
        (false, true) => s.push_str(&format!("From: {name}\n")),
        (true, false) => s.push_str(&format!("From: {address}\n")),
        (true, true) => {}
    }
    s.push_str(&format!("Subject: {}\n", l.subject.trim()));
    s.push_str(if l.direct {
        "Direct: yes\n"
    } else {
        "Direct: no\n"
    });
    s.push_str(if l.unsubscribe {
        "Unsubscribe: yes\n"
    } else {
        "Unsubscribe: no\n"
    });
    s.push('\n');
    s.push_str(&without_queries(&l.text));
    s
}

/// Every http(s) link with its query cut: the model reads where a link goes, never what the
/// tracking parameters say about the person.
fn without_queries(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = ["https://", "http://"]
        .iter()
        .filter_map(|s| rest.find(s))
        .min()
    {
        out.push_str(&rest[..at]);
        let tail = &rest[at..];
        let end = tail
            .find(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '\'' | ')'))
            .unwrap_or(tail.len());
        let url = &tail[..end];
        out.push_str(url.split('?').next().unwrap_or(url));
        rest = &tail[end..];
    }
    out.push_str(rest);
    out
}

/// A password a typed server is kept under, in the credential store (a file beside a test
/// profile).
fn keep_password(dir: &Path, host: &str, password: &str, fixture: bool) {
    if let Err(e) = secrets::open(dir, KEY, host, fixture, false).and_then(|s| s.replace(password))
    {
        crate::log::note("OpenCode password not kept", secrets::reason(&*e));
    }
}
fn read_password(dir: &Path, host: &str, fixture: bool) -> Option<Zeroizing<String>> {
    secrets::open(dir, KEY, host, fixture, false)
        .and_then(|s| s.get())
        .ok()
}
fn forget_password(dir: &Path, host: &str, fixture: bool) {
    if let Err(e) = secrets::open(dir, KEY, host, fixture, false).and_then(|s| s.remove()) {
        crate::log::note("OpenCode password not forgotten", secrets::reason(&*e));
    }
}

impl Worker {
    /// How OpenCode stands here, for Settings.
    pub(super) fn open_status(&self) -> OpenCode {
        OpenCode {
            on: self.open.link.on,
            model: self.open.model(),
            models: self.open.models(),
            address: self.open.link.address.clone(),
            // This Mac's own server: its registration is what says it is running.
            absent: self.open.link.address.is_none() && local().is_none(),
            problem: self.open.problem,
            resumes_at_ms: self.open.link.until_ms.filter(|t| *t > submission::now()),
        }
    }
    /// Connect, and answer with how it stands. This Mac's own server (no address) has its
    /// registration read again in the job; a typed one its address and password.
    pub(super) fn open_connect(
        &mut self,
        id: u64,
        address: Option<String>,
        password: Option<Zeroizing<String>>,
    ) {
        let address = address.map(|a| a.trim().to_owned());
        if let Some(a) = &address
            && !allowed(a)
        {
            self.open.problem = Some(OpenCodeProblem::Address);
            let status = self.open_status();
            self.reply(id, Ok(Answer::OpenCode(status)));
            return;
        }
        let generation = self.open.generation.fetch_add(1, Ordering::SeqCst) + 1;
        let optional = password.filter(|p| !p.is_empty());
        let typed = address.is_some();
        self.jobs.spawn(async move {
            let result = async {
                let (base, password) = match (&address, optional) {
                    (Some(a), Some(p)) => (a.trim_end_matches('/').to_owned(), p),
                    (Some(_), None) => return Err(Failed::Password),
                    (None, _) => local().ok_or(Failed::Absent)?,
                };
                let client = Client {
                    http: http().ok_or(Failed::Absent)?,
                    base,
                    password,
                };
                let models = models(&client).await?;
                Ok((client, models))
            }
            .await;
            Done::OpenCodeConnected {
                id,
                generation,
                typed,
                result,
            }
        });
    }
    pub(super) fn open_connected(
        &mut self,
        id: u64,
        generation: u64,
        typed: bool,
        result: std::result::Result<(Client, Vec<OpenCodeModel>), Failed>,
    ) {
        if generation != self.open.generation.load(Ordering::SeqCst) {
            // Connected or disconnected since: nothing of this attempt.
            return;
        }
        match result {
            Ok((client, models)) => {
                self.open.problem = None;
                self.open.absent = false;
                let offered = models.iter().map(model_line).collect::<Vec<_>>().join("\n");
                // The model in use, when it is still offered; else the default; else the first.
                let kept = self
                    .open
                    .link
                    .model
                    .as_deref()
                    .and_then(parse_model)
                    .filter(|m| {
                        models
                            .iter()
                            .any(|o| o.provider == m.provider && o.id == m.id)
                    });
                let model = kept
                    .or_else(|| {
                        models
                            .iter()
                            .find(|m| m.id == DEFAULT_MODEL && m.provider == PROVIDER)
                            .cloned()
                    })
                    .or_else(|| models.first().cloned());
                self.open.link = Link {
                    on: true,
                    address: if typed {
                        Some(client.base.clone())
                    } else {
                        None
                    },
                    model: model.as_ref().map(model_line),
                    models: offered,
                    until_ms: self.open.link.until_ms.filter(|t| *t > submission::now()),
                    at_ms: Some(submission::now()),
                };
                if let Err(e) = self.store.save_opencode(&self.open.link) {
                    crate::log::note("OpenCode's connection not kept", e);
                }
                if typed {
                    let host = reqwest::Url::parse(&client.base)
                        .ok()
                        .and_then(|u| u.host_str().map(str::to_owned))
                        .unwrap_or_default();
                    keep_password(&self.dir, &host, &client.password, self.fixture);
                }
                self.open.retry_at = Instant::now();
                self.open.backoff = BACKOFF_FROM;
                self.open.client = Some(client);
                self.open.immediate = true;
            }
            Err(Failed::Absent) => {
                // Nothing answered: this Mac's OpenCode isn't running, or that address isn't one.
                self.open.absent = !typed;
                self.open.problem = typed.then_some(OpenCodeProblem::Address);
                self.open.link.on = false;
                self.open.client = None;
                let _kept = self.store.save_opencode(&self.open.link);
            }
            Err(Failed::Password) => {
                self.open.problem = Some(OpenCodeProblem::Password);
                self.open.link.on = false;
                self.open.client = None;
                let _kept = self.store.save_opencode(&self.open.link);
            }
            Err(Failed::Address) => {
                self.open.problem = Some(OpenCodeProblem::Address);
                self.open.link.on = false;
                self.open.client = None;
                let _kept = self.store.save_opencode(&self.open.link);
            }
        }
        let status = self.open_status();
        self.reply(id, Ok(Answer::OpenCode(status)));
    }
    /// Stop at once: no call is made from now on, and every verdict kept here goes, so today's
    /// rules are back the next time the list is read.
    pub(super) fn open_disconnect(&mut self) -> Result<Answer> {
        self.open.generation.fetch_add(1, Ordering::SeqCst);
        self.open.client = None;
        if let Some(address) = self.open.link.address.clone() {
            let host = reqwest::Url::parse(&address)
                .ok()
                .and_then(|u| u.host_str().map(str::to_owned))
                .unwrap_or_default();
            forget_password(&self.dir, &host, self.fixture);
        }
        self.open.link = Link::default();
        self.open.problem = None;
        self.store.save_opencode(&self.open.link)?;
        self.store.forget_verdicts()?;
        self.changed(vec![], vec![], false, true, false, false)?;
        Ok(Answer::OpenCode(self.open_status()))
    }
    /// The model new mail is sorted with (one the server offered).
    pub(super) fn open_model(&mut self, provider: &str, id: &str) -> Result<Answer> {
        if !self.open.link.on {
            return Err(Fault::Stale);
        }
        let Some(model) = self
            .open
            .models()
            .into_iter()
            .find(|m| m.provider == provider && m.id == id)
        else {
            return Err(Fault::Invalid);
        };
        self.open.link.model = Some(model_line(&model));
        self.store.save_opencode(&self.open.link)?;
        Ok(Answer::OpenCode(self.open_status()))
    }
    /// When to look again: at the free tier's end, after a backoff, or at the next poll.
    pub(super) fn open_due(&self) -> Option<Instant> {
        if !self.open.link.on {
            return None;
        }
        let now = submission::now();
        if let Some(until) = self.open.link.until_ms.filter(|t| *t > now) {
            return Some(Instant::now() + Duration::from_millis((until - now) as u64));
        }
        if self.open.immediate {
            return Some(Instant::now());
        }
        Some(self.open.retry_at.max(Instant::now() + POLL))
    }
    /// Whether a message's text is being read ahead for this account now (the only fetch it
    /// could be classified from).
    pub(super) fn reading_ahead(&self, a: &str) -> bool {
        self.hydrating.keys().any(|(k, _)| k.account == a)
            || self.thread_bodies.keys().any(|k| k.account == a)
    }

    /// Read new mail still to read, newest first, four at a time at most. `arrival`: the page just
    /// brought it and its list waits up to `budget` for an answer, so what comes in time is filed
    /// before it first shows; anything read later is held and never moves a row on screen.
    pub(super) async fn open_turn(&mut self, budget: Option<Duration>, arrival: bool) {
        if !self.open.link.on || !self.auto || self.path == NetworkPath::Offline {
            return;
        }
        let now = submission::now();
        self.open.immediate = false;
        if self.open.link.until_ms.is_some_and(|t| t > now) || Instant::now() < self.open.retry_at {
            return;
        }
        if self.open.client.is_none() && !self.ensure_client() {
            self.open.back_off();
            return;
        }
        let (Some(client), Some(model)) = (self.open.client.clone(), self.open.model()) else {
            return;
        };
        let since = self.open.link.at_ms.unwrap_or(now);
        // New mail's text may be on its way (the app's own read-ahead): the list waits for it,
        // and the answer, within the budget. Text never fetched for this: only what is cached.
        let deadline = budget.map(|b| Instant::now() + b);
        let mut letters;
        loop {
            let mut found = match self.store.to_verdict(since, BATCH) {
                Ok(v) => v,
                Err(e) => {
                    crate::log::note("OpenCode: new mail not read", e);
                    return;
                }
            };
            // Only where this Mac fetches the account (its own server or alone): a follower
            // reads none of its new mail; the lead's verdicts arrive in the feed.
            found.retain(|l| {
                !self
                    .open
                    .asked
                    .contains(&(l.account.clone(), l.entry.clone()))
                    && self.fetches(&l.account)
            });
            letters = found;
            if !letters.is_empty() || !arrival || deadline.is_none_or(|d| Instant::now() >= d) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if letters.is_empty() {
            return;
        }
        let asked = letters.len();
        crate::log::note(
            "OpenCode: reading new mail",
            format!("{asked} message(s) with {}", model.id),
        );
        let gate = Arc::new(tokio::sync::Semaphore::new(AT_ONCE));
        let mut set = JoinSet::new();
        for letter in letters {
            let (client, model, gate) = (client.clone(), model.clone(), gate.clone());
            set.spawn(async move {
                let _slot = gate.acquire().await;
                let outcome = read(&client, &model, &letter).await;
                (letter.account, letter.entry, outcome)
            });
        }
        let mut results = vec![];
        if let Some(budget) = budget {
            match tokio::time::timeout(budget, async {
                while let Some(joined) = set.join_next().await {
                    if let Ok(v) = joined {
                        results.push(v);
                    }
                }
            })
            .await
            {
                Ok(()) => {}
                // The rest is dropped with the set: the poll reads them next.
                Err(_) => set.abort_all(),
            }
        } else {
            while let Some(joined) = set.join_next().await {
                if let Ok(v) = joined {
                    results.push(v);
                }
            }
        }
        let mut failed = false;
        for (a, entry, outcome) in results {
            match outcome {
                // Filed now when the page waited for it; held otherwise, so no row moves.
                Ok(v) => {
                    crate::log::ok_or_note(
                        "OpenCode's verdict not kept",
                        self.store.keep_verdict(&a, &entry, &v, arrival),
                    );
                }
                Err(Refused::NoAnswer) => {
                    self.open.asked.insert((a, entry));
                }
                Err(Refused::Until(until)) => {
                    let until = until.max(now + 1000);
                    self.open.link.until_ms = Some(until);
                    if let Err(e) = self.store.save_opencode(&self.open.link) {
                        crate::log::note("OpenCode's limit not kept", e);
                    }
                    self.open.retry_at =
                        Instant::now() + Duration::from_millis((until - now) as u64);
                }
                Err(Refused::Password) if self.open.link.address.is_some() => {
                    // A typed server refused its password: sorting stops, and Settings says why
                    // and offers Connect again (no new word).
                    self.open.link.on = false;
                    self.open.problem = Some(OpenCodeProblem::Password);
                    self.open.client = None;
                    if let Err(e) = self.store.save_opencode(&self.open.link) {
                        crate::log::note("OpenCode's refusal not kept", e);
                    }
                    failed = true;
                }
                Err(Refused::Password | Refused::Away) => {
                    // This Mac's own (or nowhere to be): its registration may be new, so it is
                    // read again at the next turn.
                    self.open.client = None;
                    self.open.back_off();
                    failed = true;
                }
            }
        }
        if !failed {
            self.open.answered();
        }
        // More to read than one turn asked: the next comes now.
        self.open.immediate = asked == BATCH;
        // New mail's own change follows and names its conversations; later, anything held and
        // now off screen is filed (and nothing the person is looking at moves).
        if !arrival {
            crate::log::ok_or_note("change not announced", self.open_apply());
        }
    }
    /// File the held verdicts whose conversations the person can't be looking at (outside every
    /// visible scope). Called after a turn read late mail, and whenever the visible scope changes.
    pub(super) fn open_apply(&mut self) -> Result<()> {
        let visible: Vec<(String, String)> = self
            .scopes
            .iter()
            .map(|(a, scope)| (a.clone(), scope.clone()))
            .collect();
        let applied = self.store.apply_held(&visible)?;
        if applied.is_empty() {
            return Ok(());
        }
        let accounts: Vec<String> = applied
            .into_iter()
            .map(|(a, _)| a)
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        self.changed(accounts, vec![], false, true, false, false)
    }
    /// The client to call through: this Mac's own server read again now (a restarted OpenCode has
    /// a new password), or a typed one's password from the credential store.
    pub(super) fn ensure_client(&mut self) -> bool {
        if self.open.link.address.is_some() && self.open.client.is_some() {
            return true;
        }
        let (base, password) = match self.open.link.address.clone() {
            Some(address) => {
                let host = reqwest::Url::parse(&address)
                    .ok()
                    .and_then(|u| u.host_str().map(str::to_owned))
                    .unwrap_or_default();
                match read_password(&self.dir, &host, self.fixture) {
                    Some(password) => (address, password),
                    None => return false,
                }
            }
            None => match local() {
                Some(v) => {
                    self.open.absent = false;
                    v
                }
                None => {
                    self.open.absent = true;
                    self.open.client = None;
                    return false;
                }
            },
        };
        let Some(http) = self
            .open
            .client
            .as_ref()
            .map(|c| c.http.clone())
            .or_else(http)
        else {
            return false;
        };
        self.open.client = Some(Client {
            http,
            base,
            password,
        });
        true
    }
}

/// A question the person asked (know.rs), written by the server's model: the connection to write
/// with, while OpenCode is connected here.
impl Worker {
    pub(super) fn open_writer(&mut self) -> Option<Client> {
        if !self.open.link.on || self.path == NetworkPath::Offline {
            return None;
        }
        if !self.ensure_client() {
            return None;
        }
        self.open.client.clone()
    }
}
/// How long a written answer may take: the server's default model, not a decision's 150 ms.
const WRITE_TIMEOUT: Duration = Duration::from_secs(30);
#[derive(serde::Serialize)]
struct Write<'a> {
    prompt: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    model: Option<serde_json::Value>,
}
#[derive(serde::Deserialize)]
struct Written {
    data: WrittenText,
}
#[derive(serde::Deserialize)]
struct WrittenText {
    text: String,
}
pub(super) fn written_text(bytes: &[u8]) -> Option<String> {
    serde_json::from_slice::<Written>(bytes)
        .ok()
        .map(|w| w.data.text)
}

/// Use the server's default chat model. The Settings model is a decision model for sorting.
impl Client {
    pub(super) async fn generate_text(
        &self,
        prompt: &str,
        timeout: Duration,
    ) -> Option<reqwest::Response> {
        let bytes = serde_json::to_vec(&Write { prompt, model: crate::opencode::chat_model() }).ok()?;
        self.http
            .post(format!("{}/api/experimental/generate/text", self.base))
            .basic_auth("opencode", Some(self.password.as_str()))
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .timeout(timeout)
            .body(bytes)
            .send()
            .await
            .ok()
    }
}

/// One stateless generation with the server's own default model (generate/text). None for
/// anything but an answer: the server away, a refusal, a fault, or an unknown shape.
pub(super) async fn write_text(c: &Client, prompt: &str) -> Option<String> {
    let r = c.generate_text(prompt, WRITE_TIMEOUT).await?;
    if !r.status().is_success() {
        return None;
    }
    written_text(&body(r).await?)
}
/// A rule reading uses the connected client's deadline and response cap, without changing
/// the mail classifier's backoff or quota state.
pub(super) async fn decision_rows(c: &Client, ask: &serde_json::Value) -> Option<Vec<serde_json::Value>> {
    let response = c.http.post(format!("{}/api/experimental/generate/decisions", c.base))
        .basic_auth("opencode", Some(c.password.as_str()))
        .header(reqwest::header::CONTENT_TYPE, "application/json")
        .body(serde_json::to_vec(ask).ok()?).send().await.ok()?;
    if !response.status().is_success() {
        return None;
    }
    let mut reply: serde_json::Value = serde_json::from_slice(&body(response).await?).ok()?;
    match reply.pointer_mut("/data/answers")?.take() {
        serde_json::Value::Array(rows) => Some(rows),
        _ => None,
    }
}
impl Worker {
    /// The connected OpenCode server's address and password, for its agent (worker/unsub_agent.rs):
    /// None while OpenCode isn't connected, or this Mac's own server can't be found.
    pub(super) fn open_agent(&mut self) -> Option<(String, Zeroizing<String>)> {
        if !self.open.link.on || self.open.client.is_none() && !self.ensure_client() {
            return None;
        }
        self.open.client.as_ref().map(|c| (c.base.clone(), c.password.clone()))
    }
}
