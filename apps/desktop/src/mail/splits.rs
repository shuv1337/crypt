//! The person's own splits: saved searches over the inbox, each a tab after the engine's splits
//! (Important, Feed, Other) and before the pinned labels. Splits are kept with the service's
//! preferences, with a local copy in the frame (`LabelFold::splits`). Its tab counts the
//! conversations in the inbox in view that match it and are unread (the engine's SearchMail,
//! asked when the tabs first show and again after a change, at most once a second); chosen, its
//! conversations take the list's place as search's results do, with the band's tabs kept.

use std::collections::HashSet;

use inbox_core::Group;

use super::strip::Tabbed;
use super::*;

pub use inbox_api::SavedSplit as Saved;

/// What the person does with their splits.
#[derive(Clone, Debug, PartialEq)]
pub enum Act {
    /// Show this split's conversations in the list's place, its tab current.
    Open(String),
    /// Make a split of these words, name it and show it.
    New(String),
    /// Take this split away (Undo puts it back where it was).
    Remove(String),
    /// The command menu asks for the new name of the split on screen.
    RenameAsk,
    /// This split is called this from now on.
    Rename(String, String),
}

/// The verb "Rename this split" puts before the command field.
pub const RENAME_VERB: &str = "Rename this split ";
/// How long a split's name is at most, cut at a word.
const NAME_MAX: usize = 24;
/// The least time between two counts of one split.
const COUNT_GAP: f64 = 1.0;

/// The splits' counts and what Undo can put back. Not kept between runs.
#[derive(Debug, Default)]
pub struct Own {
    /// By (split, the engine's scope it was counted in).
    counts: HashMap<(String, String), Tally>,
    /// Bumped by each change the engine announces: a count answered in an earlier round is
    /// asked again.
    round: u64,
    /// Splits taken away: (undo id, where it was, the split).
    removed: Vec<(u64, usize, Saved)>,
    undos: u64,
    /// Where each split's cursor was when the person left it, by (the inbox, the split).
    places: HashMap<(String, String), Item>,
    /// Counts were held back by an open search: asked again once it closes.
    held: bool,
}

#[derive(Debug)]
struct Tally {
    unread: usize,
    /// How many conversations match, once the split's list has answered: none hides its tab.
    total: Option<usize>,
    /// The round the count shown was asked in.
    answered: Option<u64>,
    /// A count on its way, asked in this round.
    asking: Option<u64>,
    asked_at: f64,
}

impl Default for Tally {
    fn default() -> Tally {
        Tally { unread: 0, total: None, answered: None, asking: None, asked_at: f64::NEG_INFINITY }
    }
}

/// First labels of a mail service's sending subdomain: the organisation's label is the next one.
const SENDING: &[&str] = &["mail", "email", "e", "em", "news", "newsletter", "info", "notifications", "notify", "alerts", "updates", "hello", "team", "noreply", "no-reply"];

/// Whether the engine can read a split's search: it refuses one with no words ("from:" as it's
/// typed) and one over 1,024 bytes. A split it can't read holds nothing.
pub fn readable(query: &str) -> bool {
    inbox_core::search_text::readable(&find::engine_text(query))
}

/// A split's name from its words. One from: or to: of a domain or an address is the domain's
/// organisation ("from:mail.notion.so" is "Notion"); anything else is its words with the
/// operators' prefixes dropped, the quotes removed, the first letter capitalized, at most 24
/// characters cut at a word ("from:stripe.com invoice" is "Stripe.com invoice").
pub fn name_of(query: &str) -> String {
    if let [t] = find::tokens(query).as_slice()
        && matches!(t.op.as_deref(), Some("from" | "to"))
        && let Some(org) = organisation(&t.value)
    {
        return cut(&capitalized(org), NAME_MAX);
    }
    let words: Vec<String> = find::tokens(query).into_iter().map(|t| t.value.trim().to_owned()).filter(|w| !w.is_empty()).collect();
    let mut name = words.join(" ");
    if name.is_empty() {
        name = query.trim().replace('"', "");
    }
    cut(&capitalized(&name), NAME_MAX)
}

fn capitalized(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}

/// A domain's or an address's first label, past a mail service's sending subdomain; None where
/// the value isn't a domain ("from:ana").
fn organisation(value: &str) -> Option<&str> {
    let domain = value.trim().rsplit('@').next()?;
    let labels: Vec<&str> = domain.split('.').collect();
    if labels.len() < 2 || labels.iter().any(|l| l.is_empty()) {
        return None;
    }
    let skip = labels.len() > 2 && SENDING.iter().any(|s| labels[0].eq_ignore_ascii_case(s));
    Some(labels[usize::from(skip)])
}

/// At most `max` characters, cut at the last word that fits (a single long word is cut there).
fn cut(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_owned();
    }
    let head: String = s.chars().take(max).collect();
    if s.chars().nth(max).is_some_and(char::is_whitespace) {
        return head.trim_end().to_owned();
    }
    match head.rfind(char::is_whitespace) {
        Some(at) if !head[..at].trim().is_empty() => head[..at].trim_end().to_owned(),
        _ => head,
    }
}

/// Keep the wire format of the old sequential IDs, but give each device its own IDs.
fn new_id() -> String {
    #[cfg(target_arch = "wasm32")]
    let random = crate::web::random();
    #[cfg(not(target_arch = "wasm32"))]
    let random = std::hash::BuildHasher::hash_one(&std::collections::hash_map::RandomState::new(), ());
    let n = 100_000_000_000_000_000 + random % 900_000_000_000_000_000;
    format!("s{n}")
}

impl Mail {
    /// The person's own splits, in the order made.
    pub fn own_splits(&self) -> &[Saved] {
        &self.labels.splits
    }

    /// A service update may remove or change the split this window is showing.
    pub fn apply_synced_splits(&mut self, splits: Vec<Saved>) -> Effects {
        let mut fx = Effects::default();
        let same_query = |old: &Saved| splits.iter().any(|s| s.id == old.id && s.query == old.query);
        let restart = self.split_shown().filter(|s| !same_query(s)).map(|s| s.id.clone());
        if restart.is_some() {
            self.drop_split(&mut fx);
        }
        let kept: HashSet<_> = self.labels.splits.iter().filter(|s| same_query(s)).map(|s| s.id.as_str()).collect();
        self.own.counts.retain(|(id, _), _| kept.contains(id.as_str()));
        self.labels.splits = splits;
        self.revs.list += 1;
        fx.push(Effect::SavePanes);
        if let Some(id) = restart {
            self.open_split(id, self.last_now, &mut fx);
        }
        fx
    }

    /// The person's split whose conversations are on screen (in the list's place).
    pub fn split_shown(&self) -> Option<&Saved> {
        let id = self.finder.as_ref()?.split.as_deref()?;
        self.labels.splits.iter().find(|s| s.id == id)
    }

    /// The person's splits' tabs, after the engine's splits (none of which is current while one
    /// of these is on screen); `counts` where the tabs' counts are shown.
    pub(super) fn own_tabs(&self, out: &mut Vec<Tabbed>, counts: bool) {
        if self.labels.splits.is_empty() {
            return;
        }
        let shown = self.split_shown().map(|s| s.id.clone());
        if shown.is_some() {
            for t in out.iter_mut() {
                t.active = false;
            }
        }
        let scope = self.scope_string();
        for s in &self.labels.splits {
            let here = shown.as_deref() == Some(s.id.as_str());
            let tally = self.own.counts.get(&(s.id.clone(), scope.clone()));
            // A split with nothing in it hides unless it's the one on screen.
            if !here && tally.and_then(|t| t.total) == Some(0) {
                continue;
            }
            let unread = if counts { tally.map_or(0, |t| t.unread) } else { 0 };
            out.push(Tabbed { key: format!("own-{}", s.id), name: s.name.clone(), active: here, unread, event: Event::Split(Act::Open(s.id.clone())) });
        }
    }

    /// Before an event: a tab or a place chosen leaves the split on screen; search opened on it
    /// takes its words to the field.
    pub(super) fn splits_before(&mut self, event: &Event, fx: &mut Effects) {
        if self.finder.as_ref().is_none_or(|f| f.split.is_none()) {
            return;
        }
        match event {
            Event::SetTab(_) | Event::SetScope(_) => self.drop_split(fx),
            // A search made from the split keeps its cursor for when the person comes back.
            Event::FindOpen | Event::FindWith(_) => {
                self.keep_place();
                if let Some(f) = &mut self.finder {
                    f.split = None;
                    f.in_field = true;
                    f.hushed = Some(f.query.clone());
                    f.stale = true;
                    fx.push(Effect::SetFind(f.query.clone()));
                    fx.push(Effect::SelectFind);
                }
                self.ask_find(None);
                self.revs.list += 1;
            }
            // Letters typed where search would take them: a search of them.
            Event::FindQuery(_) => {
                self.keep_place();
                if let Some(f) = &mut self.finder {
                    f.split = None;
                    f.in_field = true;
                }
            }
            _ => {}
        }
    }

    /// The split on screen keeps its cursor for when the person comes back to it, as the
    /// engine's tabs keep theirs.
    fn keep_place(&mut self) {
        if let (Some(id), Some(item)) = (self.split_shown().map(|s| s.id.clone()), self.cursor()) {
            self.own.places.insert((self.scope_id(), id), item);
        }
    }

    /// The split on screen goes: the list is back as it was under it.
    fn drop_split(&mut self, fx: &mut Effects) {
        if self.finder.as_ref().is_none_or(|f| f.split.is_none()) {
            return;
        }
        self.keep_place();
        if let Some(f) = self.finder.as_mut() {
            f.split = None;
        }
        self.close_finder(fx);
    }

    /// Escape on a split: back to the list, on the inbox's first tab. False where no split is
    /// on screen.
    pub(super) fn split_home(&mut self, fx: &mut Effects) -> bool {
        if self.finder.as_ref().is_none_or(|f| f.split.is_none()) {
            return false;
        }
        self.keep_place();
        if let Some(f) = self.finder.as_mut() {
            f.split = None;
        }
        self.close_finder(fx);
        let now = self.last_now;
        if let Some(first) = self.live_tabs().into_iter().next().filter(|t| !t.active) {
            fx.extend(self.step_inner(first.event, now));
        }
        true
    }

    pub(super) fn split_act(&mut self, act: Act, now: f64, fx: &mut Effects) {
        match act {
            Act::Open(id) => self.open_split(id, now, fx),
            Act::New(query) => {
                let query = query.trim().to_owned();
                if query.is_empty() {
                    return;
                }
                // The same words twice are one split.
                if let Some(id) = self.labels.splits.iter().find(|s| s.query == query).map(|s| s.id.clone()) {
                    return self.open_split(id, now, fx);
                }
                let id = new_id();
                self.labels.splits.push(Saved { id: id.clone(), name: name_of(&query), query });
                self.revs.list += 1;
                fx.push(Effect::SavePanes);
                self.open_split(id, now, fx);
            }
            Act::Remove(id) => {
                let Some(at) = self.labels.splits.iter().position(|s| s.id == id) else { return };
                if self.split_shown().is_some_and(|s| s.id == id) {
                    self.split_home(fx);
                }
                let saved = self.labels.splits.remove(at);
                self.own.undos += 1;
                let undo = self.own.undos;
                self.own.removed.push((undo, at, saved));
                self.revs.list += 1;
                fx.push(Effect::SavePanes);
                self.show_notice(NoticeKind::Deleted, "Split removed".to_owned(), None, UndoRef::Split(undo), now, fx);
            }
            Act::RenameAsk => {
                if self.split_shown().is_some() {
                    fx.extend(self.step_inner(Event::CommandsWith(RENAME_VERB.into()), now));
                }
            }
            Act::Rename(id, name) => {
                let name = name.trim();
                if let Some(s) = self.labels.splits.iter_mut().find(|s| s.id == id)
                    && !name.is_empty()
                    && s.name != name
                {
                    s.name = name.to_owned();
                    self.revs.list += 1;
                    fx.push(Effect::SavePanes);
                }
            }
        }
    }

    /// Undo of "Split removed": the split is back where it was.
    pub(super) fn split_back(&mut self, undo: u64, fx: &mut Effects) {
        let Some(i) = self.own.removed.iter().position(|r| r.0 == undo) else { return };
        let (_, at, saved) = self.own.removed.remove(i);
        if self.labels.splits.iter().any(|s| s.id == saved.id) {
            return;
        }
        let at = at.min(self.labels.splits.len());
        self.labels.splits.insert(at, saved);
        self.revs.list += 1;
        fx.push(Effect::SavePanes);
    }

    /// A split's conversations in the list's place: search's results for its words in the inbox
    /// in view, marked as the split's (the band keeps its tabs, no field). From another split the
    /// last one's rows stay until these land, so the list never blanks between them.
    fn open_split(&mut self, id: String, now: f64, fx: &mut Effects) {
        let Some(saved) = self.labels.splits.iter().find(|s| s.id == id).cloned() else { return };
        if !self.splits_here() {
            // From a pinned label: the inbox it was gone to from.
            let home = self.home.clone();
            fx.extend(self.step_inner(Event::SetScope(home), now));
            if !self.splits_here() {
                return;
            }
        }
        if self.split_shown().is_some_and(|s| s.id == id) {
            return;
        }
        // The split left keeps its cursor for when the person comes back to it.
        self.keep_place();
        let key = format!("own-{id}");
        let old = self.finder.take();
        let before = old.as_ref().map_or_else(|| self.selection.clone(), |f| f.before.clone());
        let mut f = Finder::new(saved.query, before);
        f.in_field = false;
        f.split = Some(id);
        // The split before it keeps the rows on screen until these land, unless this search
        // can't be read: nothing of its own is coming, and its pane says so at once.
        if readable(&f.query) && let Some(old) = old.filter(|o| o.split.is_some()) {
            f.hits = old.hits;
            f.answered = old.answered;
            f.total = old.total;
            f.generation = old.generation;
        }
        self.keys_to_list();
        self.finder = Some(f);
        self.clear_picks();
        self.set_overlay(Overlay::None);
        // The results show, not a conversation read till now (the cursor goes to them).
        if matches!(self.selection, Selection::Reading { .. }) {
            self.set_selection(Selection::Empty);
        }
        self.ask_find(None);
        self.revs.list += 1;
        fx.push(Effect::RevealTab(key));
        fx.push(Effect::Focus(FocusTarget::List));
    }

    /// A split's unread count moves with an action on one of its rows, before the count asked
    /// again lands: the engine's tabs move theirs as their list does.
    pub(super) fn split_count_moved(&mut self, id: &str, delta: isize) {
        let scope = self.scope_string();
        if let Some(t) = self.own.counts.get_mut(&(id.to_owned(), scope)) {
            t.unread = t.unread.saturating_add_signed(delta);
        }
    }

    /// The row a split's cursor was on when the person left it, taken once.
    pub(super) fn split_place(&mut self, id: &str) -> Option<Item> {
        let scope = self.scope_id();
        self.own.places.remove(&(scope, id.to_owned()))
    }

    /// A first page of a split's matches lands without search's top results: its rows start at
    /// the dated ones (each top result is listed again in its place).
    pub(super) fn split_page(&mut self, mut page: inbox_api::SearchPage) -> inbox_api::SearchPage {
        if let Some(id) = self.finder.as_ref().and_then(|f| f.split.clone()) {
            let top = page.top.min(page.hits.len());
            page.hits.drain(..top);
            page.top = 0;
            // Its answer knows how many conversations match it: one with nothing in it hides.
            self.own.counts.entry((id, self.scope_string())).or_default().total = Some(page.total);
        }
        page
    }

    /// The counts to ask for: each split's in the inbox in view, where its tabs show, at most once a second each, never twice at once.
    pub(super) fn split_asks(&mut self) -> Vec<Req> {
        if self.labels.splits.is_empty() || !self.splits_here() {
            return Vec::new();
        }
        // A search that isn't a split keeps the engine's pageable searches to itself: none while
        // it's open, and every count again once it closes.
        if self.counts_held() {
            self.own.held = true;
            return Vec::new();
        }
        if std::mem::take(&mut self.own.held) {
            self.own.round += 1;
        }
        let scope = self.scope_string();
        let (now, round) = (self.last_now, self.own.round);
        let mut out = Vec::new();
        for s in &self.labels.splits {
            // A search the engine can't read has no unread of its own: no count of the whole
            // inbox's. A split that asks for read mail has no unread that match it either.
            let Some(text) = inbox_core::search_text::unread_split_text(&s.query, &find::engine_text(&s.query)) else { continue };
            let t = self.own.counts.entry((s.id.clone(), scope.clone())).or_default();
            if t.asking.is_some() || t.answered == Some(round) || now - t.asked_at < COUNT_GAP {
                continue;
            }
            t.asking = Some(round);
            t.asked_at = now;
            // The filter first: the last word is matched as the list's is (a word's start).
            out.push(Req::SplitCount { id: s.id.clone(), scope: scope.clone(), text });
        }
        out
    }

    /// When a count held back by its second is next due, for the app's wake.
    pub fn split_wake(&self) -> Option<f64> {
        if self.labels.splits.is_empty() || !self.splits_here() || self.counts_held() {
            return None;
        }
        let round = self.own.round;
        self.own.counts.values().filter(|t| t.asking.is_none() && t.answered != Some(round)).map(|t| t.asked_at + COUNT_GAP).filter(|t| *t > self.last_now).reduce(f64::min)
    }

    /// A search that isn't a split is open: the splits' counts wait for it to close.
    fn counts_held(&self) -> bool {
        self.finder.as_ref().is_some_and(|f| f.split.is_none())
    }

    pub(super) fn split_counted(&mut self, id: String, scope: String, result: Result<Answer, Fault>) {
        let Some(t) = self.own.counts.get_mut(&(id, scope)) else { return };
        let asked = t.asking.take();
        // One that failed isn't asked again until the next change.
        t.answered = asked;
        if let Ok(Answer::SearchPage(p)) = result
            && t.unread != p.total
        {
            t.unread = p.total;
            // Unread mail that matches is mail that matches: a split known to hold nothing is
            // worth showing again.
            if p.total > 0 && t.total == Some(0) {
                t.total = None;
            }
            self.revs.list += 1;
        }
    }

    pub(super) fn split_unsent(&mut self, id: String, scope: String) {
        if let Some(t) = self.own.counts.get_mut(&(id, scope)) {
            t.asking = None;
        }
    }

    /// The engine said mail changed: every count is asked again.
    pub(super) fn splits_changed(&mut self, c: &Changed) {
        if c.list || c.directory || c.whole_account {
            self.own.round += 1;
        }
        // The mail that could match them changed: a split whose list said it held nothing shows
        // again, as one never opened this run does, until it's opened and found empty once
        // more. No extra ask is made for it. Directory-only news (a draft, a sign-in) can't
        // make mail match, nor can a reader page arriving (a list change with no directory in
        // it).
        if c.directory && (c.list || c.whole_account) {
            for t in self.own.counts.values_mut() {
                if t.total == Some(0) {
                    t.total = None;
                }
            }
        }
    }

    /// The command menu's rows for the split on screen, and for a search that could be one.
    pub(super) fn split_commands(&self) -> Vec<Command> {
        let row = |label: &str, event: Event| Command { group: Group::Layout, label: label.to_owned(), event, keys: Vec::new(), chord: None, checked: None };
        let mut out = Vec::new();
        if let Some(s) = self.split_shown() {
            out.push(row("Remove this split", Event::Split(Act::Remove(s.id.clone()))));
            out.push(row("Rename this split", Event::Split(Act::RenameAsk)));
        } else if let Some(q) = self.finder.as_ref().map(|f| f.query.trim()).filter(|q| !q.is_empty()) {
            out.push(row("Make this search a split", Event::Split(Act::New(q.to_owned()))));
        }
        out
    }

    /// Right after "Search mail for “…”": the same words as a split.
    pub(super) fn new_split_row(&self, query: &str) -> Vec<Command> {
        // Words that read as a rule are offered as one (mail/rules.rs), not as a split too.
        if !self.plain() || commands::mail_matches(self, query).is_empty() || !super::rules::typed(query).is_empty() {
            return Vec::new();
        }
        let q = query.trim();
        vec![Command { group: Group::Mail, label: format!("New split: “{q}”"), event: Event::Split(Act::New(q.to_owned())), keys: Vec::new(), chord: None, checked: None }]
    }

    /// "Rename this split": the words typed after the verb as the one command, or nothing yet.
    pub(super) fn split_rename_matches(&self, query: &str) -> Option<Vec<Command>> {
        if self.command_verb != RENAME_VERB {
            return None;
        }
        let Some(s) = self.split_shown() else { return Some(Vec::new()) };
        let name = query.strip_prefix(RENAME_VERB)?.trim();
        if name.is_empty() {
            return Some(Vec::new());
        }
        Some(vec![Command { group: Group::Layout, label: format!("Rename this split “{name}”"), event: Event::Split(Act::Rename(s.id.clone(), name.to_owned())), keys: Vec::new(), chord: None, checked: None }])
    }
}
