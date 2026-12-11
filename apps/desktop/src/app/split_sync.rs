//! The browser's saved splits use the same preference and revision stream as the desktop.

use inbox_api::SavedSplit;

/// Keep edits made while a snapshot was on its way, without putting back untouched local
/// copies. The service's order stays intact; newly made local splits go at the end.
fn rebase(base: &[SavedSplit], local: &[SavedSplit], mut shared: Vec<SavedSplit>) -> Vec<SavedSplit> {
    shared.retain_mut(|split| {
        let Some(before) = base.iter().find(|s| s.id == split.id) else { return true };
        let Some(edit) = local.iter().find(|s| s.id == split.id) else { return false };
        if edit.name != before.name {
            split.name.clone_from(&edit.name);
        }
        true
    });
    for split in local {
        if !base.iter().chain(&shared).any(|s| s.id == split.id) {
            shared.push(split.clone());
        }
    }
    shared
}

#[cfg(target_arch = "wasm32")]
mod browser {
    use super::{SavedSplit, rebase};
    use crate::app::{App, Duration, Instant, Mailer, Tx};
    use std::sync::mpsc::{self, Receiver};

    const PATH: &str = "/api/preferences/splits";
    const RETRY: Duration = Duration::from_secs(3);

    #[derive(serde::Deserialize)]
    struct Snapshot {
        revision: u64,
        splits: Option<Vec<SavedSplit>>,
    }

    struct Reply {
        snapshot: Option<Snapshot>,
        written: Option<Vec<SavedSplit>>,
    }

    #[derive(Default)]
    pub(in crate::app) struct Sync {
        known: Option<Vec<SavedSplit>>,
        revision: Option<u64>,
        waiting: Option<Receiver<Reply>>,
        retry: Option<Instant>,
    }

    pub(in crate::app) fn tick(s: &mut App, tx: &mut Tx) -> bool {
        if !s.engine.as_ref().is_some_and(Mailer::remote) {
            return false;
        }
        let now = Instant::now();
        let sync = &mut s.split_sync;
        if let Some(retry) = sync.retry.filter(|&at| at > now) {
            tx.wake_after(retry - now);
            return false;
        }
        let mut changed = false;
        if let Some(waiting) = &sync.waiting {
            let Ok(Reply { snapshot, written }) = waiting.try_recv() else { return false };
            sync.waiting = None;
            let Some(snapshot) = snapshot else {
                sync.retry = Some(now + RETRY);
                tx.wake_after(RETRY);
                return false;
            };
            sync.revision = Some(snapshot.revision);
            if let Some(shared) = snapshot.splits {
                let base = written.as_ref().or(sync.known.as_ref()).expect("the first read recorded the local splits");
                let local = s.mail.own_splits();
                let merged = rebase(base, local, shared.clone());
                sync.known = Some(shared);
                if local != merged {
                    let fx = s.mail.apply_synced_splits(merged);
                    s.run(fx, Some(tx));
                    changed = true;
                }
            }
        }
        let local = s.mail.own_splits();
        let sync = &mut s.split_sync;
        let known = sync.known.get_or_insert_with(|| local.to_vec());
        // The first call is always a read. Local defaults and cached splits are never seeded by
        // the browser; only a change relative to what the browser started with can be uploaded.
        let written = sync.revision.filter(|_| known.as_slice() != local).map(|_| local.to_vec());
        let path = match (sync.revision, &written) {
            (Some(revision), None) => format!("{PATH}?after={revision}"),
            _ => PATH.to_owned(),
        };
        let (send, receive) = mpsc::channel();
        sync.waiting = Some(receive);
        let wake = s.wake_up();
        wasm_bindgen_futures::spawn_local(async move {
            let body = written.as_ref().map(|splits| serde_json::json!(splits));
            let method = if body.is_some() { "PUT" } else { "GET" };
            let snapshot = crate::web::call_json(method, &path, body.as_ref()).await.ok()
                .and_then(|value| serde_json::from_value(value).ok());
            let _sent = send.send(Reply { snapshot, written });
            wake();
        });
        changed
    }
}

#[cfg(target_arch = "wasm32")]
pub(super) use browser::{Sync, tick};

#[cfg(test)]
mod tests {
    use super::*;

    fn split(id: &str, name: &str) -> SavedSplit {
        SavedSplit { id: id.into(), name: name.into(), query: format!("from:{id}") }
    }

    #[test]
    fn blank_browser_adopts_desktop_splits_in_order() {
        let desktop = vec![split("s2", "Work"), split("s1", "Family")];
        assert_eq!(rebase(&[], &[], desktop.clone()), desktop);
    }

    #[test]
    fn edit_during_read_changes_only_the_edited_splits() {
        let base = [split("s1", "Before"), split("s2", "Remove")];
        let local = [split("s1", "Renamed"), split("s4", "New")];
        let mut remote = split("s1", "Before");
        remote.query = "from:new-query".into();
        let shared = vec![split("s3", "From desktop"), base[1].clone(), remote.clone()];
        remote.name = "Renamed".into();
        assert_eq!(rebase(&base, &local, shared), [split("s3", "From desktop"), remote, local[1].clone()]);
    }

    #[test]
    fn cleared_shared_collection_does_not_resurrect_untouched_browser_cache() {
        let cached = [split("s1", "Old")];
        assert!(rebase(&cached, &cached, vec![]).is_empty());
    }
}
