//! One writer for desktop choices. The UI imports old choices with seed; thereafter
//! every writer submits only changed keys. Readers wake after the replacement succeeds.
use super::catalog::{self, Action};
use crate::http::{self, Arrival, Served};
use axum::{
    body::Body,
    extract::{Extension, Query, State},
    http::{HeaderMap, Method, StatusCode},
    response::Response,
};
use inbox_core::settings::{Badge, Theme};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::sync::{Mutex, watch};

const LIMIT: usize = 512 * 1024;
const UNREADABLE: &str = "Crypt couldn't read its saved desktop preferences.";
const UNSAVED: &str = "Crypt couldn't save its desktop preferences.";
const NO_THEME: &str = "No theme with that id; list_themes lists them.";

#[derive(Clone, Default, Serialize, Deserialize)]
struct Snapshot {
    revision: u64,
    values: BTreeMap<String, Value>,
}

impl Snapshot {
    /// An old true only means enabled: until the desktop seeds its more precise choice,
    /// report Important. Keep the boolean on disk so a later seed can recover All unread.
    fn wire(&self) -> Value {
        let mut result = json!(self);
        if let Some(enabled) = self.values.get("badge").and_then(Value::as_bool) {
            result["values"]["badge"] = json!(Badge::from_flags(enabled, false));
        }
        result
    }
}

pub(crate) struct Preferences {
    file: PathBuf,
    /// The person's own theme files (`inbox_core::themes::folder`), which a chosen theme must name.
    themes: PathBuf,
    state: Mutex<Result<Snapshot, &'static str>>,
    revision: watch::Sender<u64>,
}

impl Preferences {
    pub(super) fn open(profile: &Path) -> Self {
        let file = profile.join("desktop-preferences.json");
        let snapshot = match std::fs::read(&file) {
            Ok(bytes) if bytes.len() <= LIMIT => serde_json::from_slice::<Snapshot>(&bytes).map_err(|_| UNREADABLE),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Snapshot::default()),
            _ => Err(UNREADABLE),
        };
        let (revision, _) = watch::channel(snapshot.as_ref().map_or(0, |s| s.revision));
        Self { file, themes: inbox_core::themes::folder(profile), revision, state: Mutex::new(snapshot) }
    }

    pub(super) fn themes(&self) -> &Path {
        &self.themes
    }

    pub(super) async fn snapshot(&self) -> Result<Value, &'static str> {
        self.state.lock().await.as_ref().map(Snapshot::wire).map_err(|e| *e)
    }

    pub(super) async fn seed_splits(&self, file: &Path) {
        if !self.state.lock().await.as_ref().is_ok_and(|s| !s.values.contains_key("splits")) {
            return;
        }
        let Ok(bytes) = std::fs::read(file) else { return };
        let Some(seed) = legacy_splits(&bytes) else { return };
        if let Err(why) = self.update(&seed, true).await {
            eprintln!("inbox: saved splits couldn't be imported: {why}");
        }
    }

    async fn split_snapshot(&self) -> Result<Value, &'static str> {
        let state = self.state.lock().await;
        let snapshot = state.as_ref().map_err(|e| *e)?;
        Ok(json!({"revision": snapshot.revision, "splits": snapshot.values.get("splits")}))
    }

    async fn wait(&self, after: Option<u64>) {
        let mut changes = self.revision.subscribe();
        if after == Some(*changes.borrow_and_update()) {
            let _elapsed = tokio::time::timeout(Duration::from_secs(3), changes.changed()).await;
        }
    }

    pub(crate) async fn splits(&self) -> Result<Vec<inbox_api::SavedSplit>, &'static str> {
        let state = self.state.lock().await;
        match state.as_ref().map_err(|e| *e)?.values.get("splits") {
            Some(value) => serde_json::from_value(value.clone()).map_err(|_| UNREADABLE),
            None => Ok(vec![]),
        }
    }

    pub(super) async fn update(&self, patch: &Value, only_unset: bool) -> Result<Value, &'static str> {
        let fields = patch.as_object().ok_or("Expected an object of desktop preferences.")?;
        let mut locked = self.state.lock().await;
        let current = locked.as_mut().map_err(|e| *e)?;
        let mut next = current.clone();
        // A desktop from before themes kept no theme here: its accent moved with its new
        // default theme, so a seed naming a theme brings its accent too.
        let theme_arrives = only_unset && fields.contains_key("theme") && !current.values.contains_key("theme");
        for (name, value) in fields {
            // An empty desktop default isn't an edit, and must leave room for a legacy import.
            if only_unset && name == "splits" && value.as_array().is_some_and(Vec::is_empty) {
                continue;
            }
            if only_unset
                && let Some(stored) = next.values.get(name)
                && !(theme_arrives && name == "accent")
            {
                // A legacy disabled badge stays off. For an enabled badge the desktop
                // kept the Important/All bit locally. A newer explicit choice always wins.
                if name == "badge"
                    && let Some(enabled) = stored.as_bool()
                    && let Ok(choice) = serde_json::from_value::<Badge>(value.clone())
                {
                    next.values.insert(name.clone(), json!(Badge::from_flags(enabled, choice == Badge::All)));
                }
                continue;
            }
            let rule = catalog::commands()
                .iter()
                .find(|s| matches!(s.action, Action::Preference {key,write:true,..} if key == name))
                .ok_or("Unknown desktop preference.")?;
            let valid = catalog::matches_schema(value, &rule.schema["properties"]["value"])
                && match name.as_str() {
                    "splits" => value.as_array().is_some_and(|items| {
                        let mut ids = std::collections::HashSet::new();
                        items.iter().all(|item| ids.insert(item["id"].as_str()))
                    }),
                    "signatures" => value
                        .as_object()
                        .is_some_and(|map| map.keys().all(|address| !address.is_empty() && address == &address.trim().to_lowercase())),
                    _ => true,
                };
            if valid && !only_unset && name == "theme" && !self.theme_exists(value.as_str().unwrap_or_default()) {
                return Err(NO_THEME);
            }
            if !valid {
                // A malformed legacy collection must not prevent other keys from attaching.
                if only_unset {
                    continue;
                }
                return Err("Invalid desktop preference.");
            }
            next.values.insert(name.clone(), value.clone());
        }
        if next.values == current.values {
            return Ok(current.wire());
        }
        next.revision = current.revision.checked_add(1).ok_or(UNSAVED)?;
        let bytes = serde_json::to_vec(&next).map_err(|_| UNSAVED)?;
        if bytes.len() > LIMIT {
            return Err("The desktop preferences are too large.");
        }
        // No await between replacement and publication: cancelling an HTTP request cannot
        // commit to disk while leaving the running process on an older revision.
        save(&self.file, &bytes).map_err(|_| UNSAVED)?;
        *current = next;
        self.revision.send_replace(current.revision);
        Ok(current.wire())
    }

    /// A built-in's id, or a user theme file that reads without a problem.
    fn theme_exists(&self, id: &str) -> bool {
        Theme::from_id(id).is_some() || super::theme_controls::load(&self.themes, id).is_ok()
    }
}

/// Read just the ordered splits from Rune's desktop prefs, without rewriting the source file.
fn legacy_splits(bytes: &[u8]) -> Option<Value> {
    let mut prefs: Value = serde_json::from_slice(bytes).ok()?;
    let splits = prefs.pointer_mut("/frame/labels/splits")?.take();
    (!splits.as_array()?.is_empty()).then(|| json!({"splits": splits}))
}

fn save(path: &Path, bytes: &[u8]) -> io::Result<()> {
    use std::io::Write as _;
    let tmp = path.with_extension("tmp");
    let mut opts = std::fs::OpenOptions::new();
    opts.create(true).truncate(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    inbox_platform::atomic_replace(&tmp, path)
}

#[derive(Deserialize)]
pub(super) struct Since {
    after: Option<u64>,
}

pub(super) async fn get(
    State(served): State<Arc<Served>>,
    method: Method,
    headers: HeaderMap,
    Extension(at): Extension<Arrival>,
    Query(since): Query<Since>,
) -> Response {
    if let Err(res) = http::allow_local(&served, &method, &headers, &at).await {
        return res;
    }
    let Some(agents) = super::agents() else { return http::empty(StatusCode::NOT_FOUND) };
    agents.preferences.wait(since.after).await;
    match agents.preferences.snapshot().await {
        Ok(v) => http::json(StatusCode::OK, &v),
        Err(why) => http::error(StatusCode::INTERNAL_SERVER_ERROR, why),
    }
}

pub(super) async fn put(
    State(served): State<Arc<Served>>,
    method: Method,
    headers: HeaderMap,
    Extension(at): Extension<Arrival>,
    body: Body,
) -> Response {
    if let Err(res) = http::allow_local(&served, &method, &headers, &at).await {
        return res;
    }
    let Some(agents) = super::agents() else { return http::empty(StatusCode::NOT_FOUND) };
    let bytes = match http::read(body, LIMIT, Duration::from_secs(5)).await {
        Ok(b) => b,
        Err(res) => return res,
    };
    let Ok(Value::Object(map)) = serde_json::from_slice(&bytes) else { return http::empty(StatusCode::BAD_REQUEST) };
    if map.len() != 1 {
        return http::empty(StatusCode::BAD_REQUEST);
    }
    let seed = map.contains_key("seed");
    let Some(values) = map.get(if seed { "seed" } else { "changes" }) else { return http::empty(StatusCode::BAD_REQUEST) };
    match agents.preferences.update(values, seed).await {
        Ok(v) => http::json(StatusCode::OK, &v),
        Err(why) => write_error(why),
    }
}

/// Paired browsers can read and change saved splits without receiving the other desktop keys.
pub(super) async fn splits_get(
    State(served): State<Arc<Served>>,
    method: Method,
    headers: HeaderMap,
    Extension(at): Extension<Arrival>,
    Query(since): Query<Since>,
) -> Response {
    let standing = match http::let_in(&served, &method, &headers, &at, false).await {
        Ok(standing) => standing,
        Err(res) => return res,
    };
    let Some(agents) = super::agents() else { return http::empty(StatusCode::NOT_FOUND) };
    agents.preferences.wait(since.after).await;
    if let Err(res) = http::still_in(&served, &standing) {
        return res;
    }
    match agents.preferences.split_snapshot().await {
        Ok(v) => http::json(StatusCode::OK, &v),
        Err(why) => write_error(why),
    }
}

pub(super) async fn splits_put(
    State(served): State<Arc<Served>>,
    method: Method,
    headers: HeaderMap,
    Extension(at): Extension<Arrival>,
    body: Body,
) -> Response {
    let standing = match http::let_in(&served, &method, &headers, &at, false).await {
        Ok(standing) => standing,
        Err(res) => return res,
    };
    let Some(agents) = super::agents() else { return http::empty(StatusCode::NOT_FOUND) };
    let bytes = match http::read(body, LIMIT, Duration::from_secs(5)).await {
        Ok(b) => b,
        Err(res) => return res,
    };
    if let Err(res) = http::still_in(&served, &standing) {
        return res;
    }
    let Ok(splits @ Value::Array(_)) = serde_json::from_slice(&bytes) else { return http::empty(StatusCode::BAD_REQUEST) };
    match agents.preferences.update(&json!({"splits": splits}), false).await {
        Ok(v) => http::json(StatusCode::OK, &json!({"revision": v["revision"], "splits": v["values"]["splits"]})),
        Err(why) => write_error(why),
    }
}

fn write_error(why: &'static str) -> Response {
    http::error(if matches!(why, UNREADABLE | UNSAVED) { StatusCode::INTERNAL_SERVER_ERROR } else { StatusCode::BAD_REQUEST }, why)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn legacy_splits_seed_once_and_empty_writes_survive_a_restart() {
        let mut random = [0_u8; 16];
        use ring::rand::SecureRandom as _;
        ring::rand::SystemRandom::new().fill(&mut random).unwrap();
        let dir = std::env::temp_dir().join(format!("crypt-split-test-{:032x}", u128::from_be_bytes(random)));
        std::fs::create_dir(&dir).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
        }
        let _cleanup = Cleanup(dir.clone());
        let desktop = dir.join("prefs.json");
        let saved = json!([
            {"id": "s12", "name": "Work", "query": "from:example.org"},
            {"id": "s2", "name": "Receipts", "query": "subject:receipt"}
        ]);
        let legacy = serde_json::to_vec(&json!({"frame": {"labels": {"splits": saved}}, "settings": {"theme": "old"}})).unwrap();
        std::fs::write(&desktop, &legacy).unwrap();
        let prefs = Preferences::open(&dir);
        prefs.update(&json!({"splits": [], "bundles": true}), true).await.unwrap();
        assert_eq!(prefs.split_snapshot().await.unwrap(), json!({"revision": 1, "splits": null}));

        prefs.seed_splits(&desktop).await;
        assert_eq!(prefs.split_snapshot().await.unwrap(), json!({"revision": 2, "splits": saved}));
        assert_eq!(prefs.snapshot().await.unwrap()["values"]["bundles"], true);
        assert_eq!(std::fs::read(&desktop).unwrap(), legacy);
        prefs.update(&json!({"splits": []}), false).await.unwrap();
        drop(prefs);

        let prefs = Preferences::open(&dir);
        prefs.seed_splits(&desktop).await;
        prefs.update(&json!({"splits": saved}), true).await.unwrap();
        assert_eq!(prefs.split_snapshot().await.unwrap(), json!({"revision": 3, "splits": []}));
    }
}
