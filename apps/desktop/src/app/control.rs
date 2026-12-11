//! The service's copy of the person's desktop choices (/api/desktop/preferences): one sparse
//! dictionary of flat keys, seeded from what this Mac already has on the first attach, changed one
//! key at a time, and watched over a revision long poll. The service serializes its answers; a call
//! waits on the link's own thread, never this frame.

use std::collections::BTreeMap;

use serde_json::{Value, json};

use super::*;
use crate::host::Host;

/// The choices the service keeps, by name. One the person never set is absent.
const KEYS: [&str; 26] = [
    "appearance", "theme", "accent", "text_size", "density", "bundles", "done_after_copy", "auto_archive_signin_codes", "keybindings_preset", "notify", "badge", "keep_running", "spellcheck", "signatures", "snippets", "splits", "pinned_labels", "tab", "nav_hidden", "morning_brief", "reader", "contact_pictures", "gravatar", "open_motion", "view_layout", "split_width",
];
/// The built-in inbox tabs a choice can name (a split's tab isn't one of them).
const TABS: [&str; 3] = ["important", "feed", "other"];
/// The service's path.
const PATH: &str = "/api/desktop/preferences";
/// How long to wait after a service that couldn't be asked, at first and at most.
const BACKOFF: Duration = Duration::from_secs(1);
const BACKOFF_MAX: Duration = Duration::from_secs(30);

/// What the app last saw a key as, and the choices it compares against. The collections are
/// compared in place; only a change makes a snapshot of the whole dictionary.
#[derive(Default)]
struct Known {
    values: BTreeMap<String, Value>,
    settings: u64,
    bundles: bool,
    nav_hidden: bool,
    done_after_copy: bool,
    badge: crate::native::Badge,
    keep_running: bool,
    notify: crate::native::Notify,
    tab: Option<&'static str>,
    splits: Vec<crate::mail::splits::Saved>,
    pinned: Vec<String>,
    initialized: bool,
}

impl Known {
    /// This frame's choices, and the cheap marks another frame compares against.
    fn capture(s: &App) -> Known {
        let settings = s.mail.settings();
        let mut values = BTreeMap::new();
        values.insert("appearance".to_owned(), json(settings.appearance));
        values.insert("theme".to_owned(), json(&settings.theme));
        values.insert("accent".to_owned(), json(settings.accent));
        values.insert("text_size".to_owned(), json(settings.text_size));
        values.insert("density".to_owned(), json(s.mail.view().density));
        values.insert("bundles".to_owned(), json(s.mail.bundles()));
        values.insert("done_after_copy".to_owned(), json(crate::mail::smart::done_after_copy()));
        values.insert("auto_archive_signin_codes".to_owned(), json(settings.auto_archive_signin_codes));
        values.insert("keybindings_preset".to_owned(), json(crate::keybindings::preset()));
        values.insert("notify".to_owned(), json(s.native.prefs.notify));
        values.insert("badge".to_owned(), json(s.native.prefs.badge_choice()));
        values.insert("keep_running".to_owned(), json(s.native.prefs.keep_running));
        values.insert("spellcheck".to_owned(), json(settings.spellcheck));
        values.insert("signatures".to_owned(), json(&settings.signatures));
        values.insert("snippets".to_owned(), json(&settings.snippets));
        values.insert("splits".to_owned(), json(&s.mail.labels().splits));
        values.insert("pinned_labels".to_owned(), json(&s.mail.labels().pinned));
        values.insert("tab".to_owned(), json(tab(s)));
        values.insert("nav_hidden".to_owned(), json(s.mail.nav_hidden()));
        values.insert("morning_brief".to_owned(), json(settings.morning_brief));
        values.insert("reader".to_owned(), json(settings.reader));
        values.insert("contact_pictures".to_owned(), json(settings.contact_pictures));
        values.insert("gravatar".to_owned(), json(settings.gravatar));
        values.insert("open_motion".to_owned(), json(settings.open_motion));
        values.insert("view_layout".to_owned(), json(settings.view_layout));
        values.insert("split_width".to_owned(), json(settings.split_width));
        Known {
            values,
            settings: s.mail.revisions().settings,
            bundles: s.mail.bundles(),
            nav_hidden: s.mail.nav_hidden(),
            done_after_copy: crate::mail::smart::done_after_copy(),
            badge: s.native.prefs.badge_choice(),
            keep_running: s.native.prefs.keep_running,
            notify: s.native.prefs.notify,
            tab: tab(s),
            splits: s.mail.labels().splits.clone(),
            pinned: s.mail.labels().pinned.clone(),
            initialized: true,
        }
    }
}

/// The built-in tab on screen, if one is.
fn tab(s: &App) -> Option<&'static str> {
    let tab = s.mail.route().tab.or(s.mail.list().active_tab)?;
    TABS.into_iter().find(|t| *t == tab)
}

/// Whether the person (not an answer from the service) changed a choice since "known". Cheap
/// reads only: the one snapshot is made when this says yes.
fn differs(s: &App, known: &Known) -> bool {
    s.mail.revisions().settings != known.settings
        || s.mail.bundles() != known.bundles
        || s.mail.nav_hidden() != known.nav_hidden
        || crate::mail::smart::done_after_copy() != known.done_after_copy
        || s.native.prefs.badge_choice() != known.badge
        || s.native.prefs.keep_running != known.keep_running
        || s.native.prefs.notify != known.notify
        || tab(s) != known.tab
        || s.mail.labels().pinned != known.pinned
        || s.mail.labels().splits != known.splits
}

/// The keys whose values differ, as the dictionary an edit sends.
fn changes(known: &Known, now: &Known) -> BTreeMap<String, Value> {
    let mut out = BTreeMap::new();
    for key in KEYS {
        if known.values.get(key) != now.values.get(key)
            && let Some(value) = now.values.get(key)
        {
            out.insert(key.to_owned(), value.clone());
        }
    }
    out
}

/// Applies the service's answers, one key at a time. A key with a local edit still on its way is
/// left alone, so an answer asked for before the edit can't put the old value back. Returns
/// whether anything the app shows changed.
fn apply(s: &mut App, tx: &mut rune::Tx, values: &BTreeMap<String, Value>, held: &[String]) -> bool {
    let holds = |key: &str| held.iter().any(|k| k == key);
    let mut changed = false;
    if !holds("appearance")
        && let Some(v) = values.get("appearance").and_then(|v| serde_json::from_value::<inbox_core::Appearance>(v.clone()).ok())
        && s.mail.settings().appearance != v
    {
        s.send(Event::SetAppearance(v), tx);
        changed = true;
    }
    // Before the accent: a theme brings its own accent. An accent the service changed too (since
    // the app last saw it) wins; one it didn't change gives way, and the theme's goes back to it.
    let mut theme_brought_accent = false;
    if !holds("theme")
        && let Some(v) = values.get("theme").and_then(|v| serde_json::from_value::<inbox_core::ThemeId>(v.clone()).ok())
        && s.mail.settings().theme != v
    {
        s.send(Event::SetTheme(v), tx);
        theme_brought_accent = values.get("accent") == s.control.known.values.get("accent");
        if theme_brought_accent {
            s.control.pending.insert("accent".to_owned(), json(s.mail.settings().accent));
        }
        changed = true;
    }
    if !holds("accent")
        && !theme_brought_accent
        && let Some(v) = values.get("accent").and_then(|v| serde_json::from_value::<inbox_core::Accent>(v.clone()).ok())
        && s.mail.settings().accent != v
    {
        s.send(Event::SetAccent(v), tx);
        changed = true;
    }
    if !holds("text_size")
        && let Some(v) = values.get("text_size").and_then(|v| serde_json::from_value::<inbox_core::TextSize>(v.clone()).ok())
        && s.mail.settings().text_size != v
    {
        s.send(Event::SetTextSize(v), tx);
        changed = true;
    }
    if !holds("density")
        && let Some(v) = values.get("density").and_then(|v| serde_json::from_value::<inbox_core::Density>(v.clone()).ok())
        && s.mail.view().density != v
    {
        s.send(Event::SetDensity(v), tx);
        changed = true;
    }
    if !holds("spellcheck")
        && let Some(v) = values.get("spellcheck").and_then(Value::as_bool)
        && s.mail.settings().spellcheck != v
    {
        s.send(Event::SetSpellcheck(v), tx);
        changed = true;
    }
    if !holds("morning_brief")
        && let Some(v) = values.get("morning_brief").and_then(Value::as_bool)
        && s.mail.settings().morning_brief != v
    {
        s.send(Event::SetMorningBrief(v), tx);
        changed = true;
    }
    if !holds("reader")
        && let Some(v) = values.get("reader").and_then(|v| serde_json::from_value::<inbox_core::settings::ReaderStyle>(v.clone()).ok())
        && s.mail.settings().reader != v
    {
        s.send(Event::SetReaderStyle(v), tx);
        changed = true;
    }
    if !holds("open_motion")
        && let Some(v) = values.get("open_motion").and_then(|v| serde_json::from_value::<inbox_core::settings::OpenMotion>(v.clone()).ok())
        && s.mail.settings().open_motion != v
    {
        s.send(Event::SetOpenMotion(v), tx);
        changed = true;
    }
    if !holds("view_layout")
        && let Some(v) = values.get("view_layout").and_then(|v| serde_json::from_value::<inbox_core::settings::ViewLayout>(v.clone()).ok())
        && s.mail.settings().view_layout != v
    {
        s.send(Event::SetViewLayout(v), tx);
        changed = true;
    }
    if !holds("split_width")
        && let Some(v) = values.get("split_width").and_then(Value::as_u64).and_then(|v| u16::try_from(v).ok())
        && s.mail.settings().split_width != v
    {
        s.send(Event::SetSplitWidth(v), tx);
        changed = true;
    }
    if !holds("contact_pictures")
        && let Some(v) = values.get("contact_pictures").and_then(Value::as_bool)
        && s.mail.settings().contact_pictures != v
    {
        s.send(Event::SetContactPictures(v), tx);
        changed = true;
    }
    if !holds("gravatar")
        && let Some(v) = values.get("gravatar").and_then(Value::as_bool)
        && s.mail.settings().gravatar != v
    {
        s.send(Event::SetGravatar(v), tx);
        changed = true;
    }
    if !holds("bundles")
        && let Some(v) = values.get("bundles").and_then(Value::as_bool)
        && s.mail.bundles() != v
    {
        s.send(Event::SetBundles(v), tx);
        changed = true;
    }
    if !holds("nav_hidden")
        && let Some(v) = values.get("nav_hidden").and_then(Value::as_bool)
        && s.mail.nav_hidden() != v
    {
        s.send(Event::SetNavigator(!v), tx);
        changed = true;
    }
    if !holds("done_after_copy")
        && let Some(v) = values.get("done_after_copy").and_then(Value::as_bool)
        && crate::mail::smart::done_after_copy() != v
    {
        s.send(Event::Glance(crate::mail::smart::Act::DoneAfterCopy(v)), tx);
        changed = true;
    }
    if !holds("auto_archive_signin_codes")
        && let Some(v) = values.get("auto_archive_signin_codes").and_then(Value::as_bool)
        && s.mail.settings().auto_archive_signin_codes != v
    {
        s.send(Event::SetAutoArchiveSignin(v), tx);
        changed = true;
    }
    if !holds("keybindings_preset")
        && let Some(v) = values.get("keybindings_preset").and_then(|v| serde_json::from_value::<inbox_core::KeymapPreset>(v.clone()).ok())
        && crate::keybindings::preset() != v
    {
        crate::keybindings::reload();
        if crate::keybindings::preset() != v {
            s.send(Event::SetKeymapPreset(v), tx);
        }
        changed = true;
    }
    if !holds("notify")
        && let Some(v) = values.get("notify").and_then(|v| serde_json::from_value::<crate::native::Notify>(v.clone()).ok())
        && s.native.prefs.notify != v
    {
        s.set_mac(crate::native::MacChange::Notify(v), tx);
        changed = true;
    }
    if !holds("badge")
        && let Some(v) = values.get("badge").and_then(|v| serde_json::from_value::<crate::native::Badge>(v.clone()).ok())
        && s.native.prefs.badge_choice() != v
    {
        s.set_mac(crate::native::MacChange::Badge(v), tx);
        changed = true;
    }
    if !holds("keep_running")
        && let Some(v) = values.get("keep_running").and_then(Value::as_bool)
        && s.native.prefs.keep_running != v
    {
        s.set_mac(crate::native::MacChange::KeepRunning(v), tx);
        changed = true;
    }
    if !holds("signatures")
        && let Some(v) = values.get("signatures").and_then(|v| serde_json::from_value::<BTreeMap<String, inbox_core::Signature>>(v.clone()).ok())
    {
        let now = s.mail.settings().signatures.clone();
        if now != v {
            for address in now.keys().filter(|a| !v.contains_key(*a)) {
                s.send(Event::SetSignature(address.clone(), inbox_core::Signature::default()), tx);
            }
            for (address, signature) in &v {
                if now.get(address) != Some(signature) {
                    s.send(Event::SetSignature(address.clone(), signature.clone()), tx);
                }
            }
            changed = true;
        }
    }
    if !holds("snippets")
        && let Some(v) = values.get("snippets").and_then(|v| serde_json::from_value::<Vec<inbox_core::Snippet>>(v.clone()).ok())
        && s.mail.settings().snippets != v
    {
        let fx = s.mail.set_snippets(v);
        s.run(fx, Some(tx));
        changed = true;
    }
    if !holds("pinned_labels")
        && let Some(v) = values.get("pinned_labels").and_then(|v| serde_json::from_value::<Vec<String>>(v.clone()).ok())
        && s.mail.labels().pinned != v
    {
        let mut labels = s.mail.labels().clone();
        labels.pinned = v;
        s.mail.set_labels(labels);
        s.save_panes();
        changed = true;
    }
    if !holds("splits")
        && let Some(v) = values.get("splits").and_then(|v| serde_json::from_value::<Vec<crate::mail::splits::Saved>>(v.clone()).ok())
        && s.mail.labels().splits != v
    {
        let fx = s.mail.apply_synced_splits(v);
        s.run(fx, Some(tx));
        changed = true;
    }
    if !holds("tab") && let Some(value) = values.get("tab") {
        let selected = value.as_str().and_then(|t| TABS.into_iter().find(|x| *x == t));
        if !s.control.attached || selected != s.control.last_service_tab {
            // A new selection may wait for the inbox. Clearing it cancels deferred navigation.
            s.control.wanted_tab = selected.filter(|&v| tab(s) != Some(v));
            s.control.last_service_tab = selected;
        }
    }
    changed
}

/// The long poll's asks, and its one answer each.
enum Ask {
    Seed(BTreeMap<String, Value>),
    Watch(u64),
    Change(BTreeMap<String, Value>),
    Finish(BTreeMap<String, Value>, std::sync::mpsc::Sender<()>),
}

#[derive(serde::Deserialize)]
struct Reply {
    revision: u64,
    #[serde(default)]
    values: BTreeMap<String, Value>,
}

enum Told {
    Answer(Reply),
    Failed,
}

/// The worker thread: one blocking call at a time, waking the window after each answer.
struct Link {
    asks: std::sync::mpsc::Sender<Ask>,
    told: std::sync::mpsc::Receiver<Told>,
}

impl Link {
    fn start(profile: &std::path::Path, wake: Arc<dyn Fn() + Send + Sync>) -> Option<Link> {
        use inbox_server::local::call;
        let (asks, asks_rx) = std::sync::mpsc::channel::<Ask>();
        let (told, told_rx) = std::sync::mpsc::channel::<Told>();
        let profile = profile.to_path_buf();
        let work = move || {
            while let Ok(ask) = asks_rx.recv() {
                let (method, path, body) = match ask {
                    Ask::Finish(changes, finished) => {
                        let _saved = call(&profile, "PUT", PATH, Some(&json!({"changes":changes})));
                        let _done = finished.send(());
                        return;
                    }
                    Ask::Seed(seed) => ("PUT", PATH.to_owned(), Some(json!({ "seed": seed }))),
                    Ask::Watch(after) => ("GET", format!("{PATH}?after={after}"), None),
                    Ask::Change(changes) => ("PUT", PATH.to_owned(), Some(json!({ "changes": changes }))),
                };
                let answer = call(&profile, method, &path, body.as_ref())
                    .map_err(|e| e.to_string())
                    .and_then(|v| serde_json::from_value::<Reply>(v).map_err(|_| "Crypt's service gave an answer that couldn't be read.".to_owned()))
                    .map_or_else(|_| Told::Failed, Told::Answer);
                if told.send(answer).is_err() {
                    return;
                }
                wake();
            }
        };
        std::thread::Builder::new().name("inbox-control".into()).spawn(work).ok()?;
        Some(Link { asks, told: told_rx })
    }
}

impl Control {
    /// Says when a long poll may go again after a service that couldn't answer.
    fn failed(&mut self) {
        self.in_flight = false;
        self.retry = Some(Instant::now() + self.backoff);
        self.backoff = (self.backoff * 2).min(BACKOFF_MAX);
    }

    fn ask(&mut self, ask: Ask) {
        let sent = self.link.as_ref().is_some_and(|link| link.asks.send(ask).is_ok());
        if sent {
            self.in_flight = true;
        } else {
            self.link = None;
            self.failed();
        }
    }
}

/// The desktop choices the service keeps.
pub(super) struct Control {
    link: Option<Link>,
    /// The service's revision last applied.
    revision: Option<u64>,
    /// The first attach has been answered: watch from then on.
    attached: bool,
    /// One ask is out; the next waits for its answer.
    in_flight: bool,
    /// No ask before this time (the service couldn't be reached).
    retry: Option<Instant>,
    backoff: Duration,
    /// Local edits the service hasn't echoed back yet: its answers leave these keys alone.
    pending: BTreeMap<String, Value>,
    /// The service's inbox tab, while the person is elsewhere in the app.
    wanted_tab: Option<&'static str>,
    last_service_tab: Option<&'static str>,
    known: Known,
}

impl Default for Control {
    fn default() -> Control {
        Control { link: None, revision: None, attached: false, in_flight: false, retry: None, backoff: BACKOFF, pending: BTreeMap::new(), wanted_tab: None, last_service_tab: None, known: Known::default() }
    }
}

/// Keeps the service's copy of the choices current, and the app's. False with no service (the
/// engine in this process, or the store, is the whole truth then).
pub(super) fn tick(s: &mut App, tx: &mut rune::Tx) -> bool {
    if !s.engine.as_ref().is_some_and(Mailer::remote) {
        return false;
    }
    if !s.control.known.initialized {
        s.control.known = Known::capture(s);
    }
    // A choice the person made while an ask was out waits for its answer (pending), so that
    // answer is applied around it. Taken before any answer is applied: one asked for before the
    // choice can't put the old value back.
    if differs(s, &s.control.known) {
        let now = Known::capture(s);
        let edits = changes(&s.control.known, &now);
        if edits.contains_key("tab") {
            s.control.wanted_tab = None;
        }
        s.control.known = now;
        s.control.pending.extend(edits);
    }
    let mut changed = answers(s, tx);
    if let Some(wanted) = s.control.wanted_tab {
        if tab(s) == Some(wanted) {
            s.control.wanted_tab = None;
        } else if s.mail.splits_here() && s.mail.open_key().is_none() && s.mail.finder().is_none() && s.composer.draft.is_none() && *s.mail.overlay() == Overlay::None {
            s.send(Event::SetTab(wanted), tx);
            s.control.wanted_tab = None;
            s.control.known = Known::capture(s);
            changed = true;
        }
    }
    let waiting = s.control.retry.is_some_and(|at| Instant::now() < at);
    if s.control.link.is_none() && !waiting {
        let wake = s.wake_up();
        s.control.link = Link::start(&s.profile.path, wake);
        if s.control.link.is_none() {
            s.control.failed();
        }
    }
    if waiting || s.control.link.is_none() {
        return changed;
    }
    if s.control.in_flight {
        return changed;
    }
    if !s.control.attached {
        let seed = s.control.known.values.clone();
        s.control.ask(Ask::Seed(seed));
    } else if !s.control.pending.is_empty() {
        s.control.ask(Ask::Change(s.control.pending.clone()));
    } else if let Some(revision) = s.control.revision {
        s.control.ask(Ask::Watch(revision));
    }
    changed
}

/// Takes what the link has answered, applying each answer's choices. Returns whether the app
/// changed.
fn answers(s: &mut App, tx: &mut rune::Tx) -> bool {
    let mut told = Vec::new();
    if let Some(link) = &s.control.link {
        while let Ok(answer) = link.told.try_recv() {
            told.push(answer);
        }
    }
    let mut changed = false;
    for answer in told {
        s.control.in_flight = false;
        match answer {
            Told::Failed => s.control.failed(),
            Told::Answer(reply) => {
                s.control.backoff = BACKOFF;
                s.control.retry = None;
                // One ask is out at a time, so this answer is the newest (a service that
                // restarted may have a lower revision). What it has of an edit is the edit;
                // anything else stays on its way.
                let mut pending = BTreeMap::new();
                for (key, value) in std::mem::take(&mut s.control.pending) {
                    if reply.values.get(&key) != Some(&value) {
                        pending.insert(key, value);
                    }
                }
                s.control.pending = pending;
                let held: Vec<String> = s.control.pending.keys().cloned().collect();
                if apply(s, tx, &reply.values, &held) {
                    changed = true;
                    // What the app shows now is what the next frame compares against: applying
                    // the service's answer isn't a choice the person made.
                    s.control.known = Known::capture(s);
                }
                if s.control.revision != Some(reply.revision) {
                    crate::keybindings::reload();
                }
                s.control.revision = Some(reply.revision);
                s.control.attached = true;
            }
        }
    }
    changed
}

/// A JSON value of anything the model keeps.
fn json<T: serde::Serialize>(value: T) -> Value {
    serde_json::to_value(value).unwrap_or(Value::Null)
}

/// On normal quit, let the existing worker finish the last local edits before stopping the service.
/// Queue behind any previous write, so an older request cannot undo a newer local choice.
pub(super) fn finish(s: &App) {
    let Some(link) = &s.control.link else { return };
    if !s.control.known.initialized { return; }
    let mut edits = s.control.pending.clone();
    if differs(s, &s.control.known) { edits.extend(changes(&s.control.known, &Known::capture(s))); }
    if edits.is_empty() { return; }
    let (done, wait) = std::sync::mpsc::channel();
    if link.asks.send(Ask::Finish(edits, done)).is_ok() {
        let _done = wait.recv_timeout(Duration::from_secs(4));
    }
}
