# Gmail over IMAP: stop deletions from forcing a full All Mail rescan

> **Status (2026-12-15): shelved, superseded.** Kyle's Gmail moved to Crypt's Gmail API mode,
> using his own Google Cloud OAuth client (project `crypt-mail-517808`, published In production,
> scope `gmail.modify`, Desktop client), added with `CRYPT_GOOGLE_SIGN_IN=1`. Gmail's
> `history.list` names deletions and label changes exactly, so this rescan can't happen there.
> Verified live: trash, then undo, on the API account. Both jobs were `applied`, and the
> `gmail-visible-history-v1` checkpoint only advanced (25786299 → 25786332 → 25786367) with no
> continuation. The IMAP fix below stays here in case Gmail over IMAP is ever needed again.

Revision 3. It takes in two rounds of GPT-6.3 Astra review; every point it relied on was checked against the
code before being adopted (see "Review reconciliation" at the end).

## Problem

After an IMAP account's first full sync, Crypt keeps each folder current with CONDSTORE
(`quick_plan_once`, `crates/source-imap/src/lib.rs` ~780–868). Gmail has CONDSTORE but not
QRESYNC, so the server never names the messages that left a folder.

When mail leaves `[Gmail]/All Mail` (trash, spam, permanent delete), the count check fails:

- ~808: `!self.qresync && exists != here.len() + new.len()` → `return Ok(None)`
- ~856: the same check after VANISHED → `return Ok(None)`

`None` sends `pull_window` down the full path (~1320–1335): `flag_page` (~949) over every stored
message, then `plan()` (~1128). For this mailbox that's ~190k messages at the 20 KiB/s Gmail IMAP
cap, about 1.5 h, with "Downloading · N so far" shown throughout.

This happens for trashes made inside Crypt too, not only in other clients. Gmail's known state is
the physical `imap_location` rows (`crates/inbox-store/src/imap.rs:284–291`), loaded once per
session. Crypt's Gmail trash rewrites X-GM-LABELS and settles memberships, but it doesn't remove
the old All Mail location, so the next count still comes up short.

Archive, label, read and star edits stay in All Mail and use CHANGEDSINCE, so All Mail stays
incremental. (Archive does trigger an Inbox rescan, because Inbox is excluded from the label
shortcut at ~1242–1245. Inbox is small, so that's cheap. Out of scope.)

## Step 0: confirm live before writing code

Preconditions: the current catch-up has finished. All Mail's checkpoint is a three-field
`gen:high:modseq` with `continuation` NULL. The connection is unmetered (metered paths run
`new_only` and never reconcile).

1. Restart the sync service with `INBOX_LOG=1`. The native build runs a separate `--serve`
   service whose stderr goes to `profile/service.log`, and a matching running service is reused
   (`apps/desktop/src/mailer.rs:425–446`, `crates/inbox-server/src/registration.rs:413–470`).
   So stop both processes, start fresh, and check `/proc/<serve pid>/environ` has `INBOX_LOG`.
2. Trash one **already-archived** message in Gmail's web UI. That isolates All Mail from Inbox
   effects. Wait for a sync round.
3. Expected if the diagnosis is right:
   - `service.log` gets `source-imap: folder read whole (CONDSTORE/QRESYNC couldn't say what
     changed)`. The line names no folder and can repeat on resumed pages, so use the next item
     as the proof.
   - All Mail's `continuation` becomes `<gen>:0:0:f:<watermark>:<UID of the 64th known message>`
     and climbs toward `:4294967295`. It does **not** start at `:0`: the first committed flag
     page already records its last UID (`lib.rs:1013–1014`). The checkpoint becomes
     `partial:<same>`.
4. Wait for that to finish. Then repeat with a trash done *inside Crypt* on another archived
   message. Expected: the same thing.

If step 3 doesn't reproduce, stop and rethink; don't write the fix.

### Step 0 result (2026-12-14, 23:54 PST): reproduced

Run inside Crypt (Kyle asked to use Crypt's own tools; the Gmail-web variant was skipped, since
both go through the same count check).

- Preconditions held: All Mail checkpoint `1:407918:25786098`, continuation NULL, path
  `Unmetered`, and the `--serve` process had `INBOX_LOG=1` (checked in `/proc/<pid>/environ`).
- Test message: a year-old archived Netdata "Recovered" alert, only in All Mail (UID 392606).
  Trashed with `update_conversations` (operation 2942) at 23:54:17.
- Within 15 s: checkpoint `partial:1:0:0:f:25786121:532`, continuation
  `1:0:0:f:25786121:532`, climbing ~2k UIDs per 15 s. `service.log` repeats
  `source-imap: folder read whole (CONDSTORE/QRESYNC couldn't say what changed)` on every page.
  `account_state` showed stage `IMAP FETCH stored flags`, position `[…, 190105]`, an ETA of
  ~5,400 s. Diagnosis confirmed: one trash inside Crypt → a full ~1.5 h All Mail rescan.

### Side finding: undoing a Gmail-IMAP trash can fail as a conflict

`undo` on operation 2942 at 23:57:28 created write job 4820 in state `conflict`, reason `undo`.
Nothing went to the server, and the message stayed in Gmail's Trash although the tool answered
`{"undone":2942}`. Restored by hand: `untrash` (op 2944, which also added Inbox), then `done`
(op 2945). The final state is only in All Mail, matching the original.

The conflict comes from `Store::undo` (`inbox-store/src/outbox.rs:725–743`): either a "later"
job on the same field, or `value()` (memberships) not matching the trash's desired state at that
moment. Afterwards, memberships did match (Trash only), so the mismatch was likely transient,
during the rescan or settle. Unconfirmed. Two problems for the person:

1. An undo that silently does nothing: the tool and UI report success.
2. Probably the same stale All Mail `imap_location` root cause. **Track separately; not in this
   fix's scope.** Reproduce after the fix lands (trash → undo with no rescan running) to see
   whether it persists.

## Fix (Gmail-only): stable UID reconciliation on a short count

Keep the existing incremental planner and its CHANGEDSINCE pass. In `quick_plan_once`, only when
`self.gmail() && !self.qresync` and the count doesn't add up:

1. **List by UID, not by position.** Issue `UID SEARCH UID lo:hi` over `1..=high` in bounded
   ranges from the existing `quick_ranges` (~2002–2028), through `wire.search_uids`. UID ranges
   don't shift when something is expunged mid-listing, unlike `inventory_search`'s
   sequence-number windows (~899–900). This needs no `State` plumbing.
2. **Use set arithmetic, not summed lengths.** `listed` = UIDs ≤ high from step 1.
   `above` = new UIDs > high (the existing search). `here` = known UIDs.
   - `gone = here − (listed ∪ above)`, only when both searches are complete. This also catches
     known UIDs above the checkpoint's `high` that left after an earlier committed page, which
     matters once interrupted plans are resumed (below).
   - `listed − here` (UIDs ≤ high the server has that we don't): fetch them like new mail,
     or reject the quick plan if there are unexpectedly many.
   - `really_new = above − here`. A known UID above `high` (from an Inbox head check, which
     commits entries without advancing the checkpoint, `inbox-engine/src/worker/scheduling.rs:685–700, 869–870`,
     or from `gmail_departures`) is already here, not new. It still goes to the label/flag
     refresh.
   - Accept only if `exists == |listed ∪ above|` with distinct UIDs, and every range reply was
     complete. Otherwise return `None` (full read), as today.
3. Emit `RemoveEntry` for `gone`, as the QRESYNC path does. `gmail_departures` (`gmail.rs:257–282`)
   then resolves each by X-GM-MSGID, so a move to Trash or a lost label isn't recorded as a
   deletion. Keep its ordering after the original-folder FETCHes, because the lookup changes the
   selected mailbox.
4. Carry on to the existing CHANGEDSINCE pass. Keep the original EXAMINE watermark, the
   generation checks, the legacy-binding guard and a monotonic `high`. Don't move the watermark
   to a later observation.

**No departure threshold.** The full path emits the same `RemoveEntry`s through the same
`gmail_departures` (~1146–1148, 1369), so falling back would add a 190k flag scan without saving
a single lookup. Batching Gmail identity lookups is a separate optimization, not in this change.

**Not every non-QRESYNC server, yet.** Plain CONDSTORE servers search above `high` only when the
count rises (~799), so equal-count arrive+expunge cases need more work before generalizing.
iCloud reports QRESYNC (`docs/engine.md:901–907`) and Outlook reports no CONDSTORE, so neither
would gain from this change anyway.

## Interrupted incremental reconciliation (folded in)

Today a quick plan with more than one page of work ends each page as `Window("g:high:next")`
(~1370–1376). That overwrites the checkpoint with `partial:<cursor>`
(`inbox-store/src/lib.rs:807–810`), and a resumed pull parses the token with `after = 0`, skips
the quick planner (~1320–1324) and runs the full flag scan.

That's likely, not rare. The first page is 32 items, later background pages are 8, or 2 under
slowdown (`worker/pacing.rs:55–57`). Every mail action queued in Crypt aborts the running sync
(`worker/mail.rs:329–343`), and so do going offline and rate-limit recovery. So a bulk clean-up
inside Crypt (25 trashes = 25 aborts) would hit it routinely. A 1–32 item reconciliation fits in
one page and is safe: an interruption during the UID listing leaves the old checkpoint alone.

Design, with no new token format:

1. Track in memory that a plan came from `quick_plan`. Its intermediate pages end as
   `PageEnd::More("g:high:next")` instead of `Window`. `More` writes only the continuation and
   keeps the previous complete checkpoint (`inbox-store/src/lib.rs:803–805`). The engine already
   paginates `More` the same way as `Window` (`worker.rs:3657–3660`). Full inventory and flag
   scans keep `Window`.
2. On a fresh session with no in-memory plan: if the continuation is a valid three-number cursor
   **and** the retained checkpoint is a valid same-generation `g:high:modseq`, re-enter
   `quick_plan` from that checkpoint against freshly loaded `known`. Never trust the
   continuation's `high`/`next` as completed work.
3. Keep that pairing across `new_only` policy pages, which today return a `Window` cursor
   (~1304–1308). Otherwise a metered interruption still drops the checkpoint.
4. Everything else follows existing recovery.

Cost of a resume: the UID listing and some label refreshes repeat. That's acceptable; a full
stored-flag scan is not.

Rollback is safe. An older binary parses the unchanged numeric token, sees a continuation, and
does its existing full reconciliation: slow but recoverable. A new suffix such as `:q:` would
instead fail `Cursor::parse` (~168–176) → `InvalidCheckpoint` → `Fault::Stale`
(`inbox-api/src/fault.rs:53`) → retry with backoff, indefinitely. So don't add one.

## Tests

The existing fixtures can't exercise this. `scripts/gmail-fixture.ts` is HTTP Gmail API only,
and `scripts/dovecot-shared` is stock Dovecot with QRESYNC. Instead, extend the scripted TCP
fixture pattern in `crates/source-imap/src/wire.rs:1495–1553` and assert the commands sent and
the changes returned:

- CONDSTORE without QRESYNC, X-GM-EXT-1 advertised
- one and many departures; departure at `high`; sparse UIDs
- an expunge between two range searches (the shifting-window case): no false removals
- a known UID above `high` plus a genuinely new one: no double count, no fallback
- a range reply that's incomplete or a count that still doesn't add up → full read
- a UIDVALIDITY change → full read
- `gmail_departures`: trash (kept, relocated) vs permanent delete (removed)
- interruption after the first and after a later committed page, combined with departures,
  arrivals, changed labels, a generation change and a metered (`new_only`) read. Assert the
  stored checkpoint stays the complete three-field one until the final page, and the resumed
  pull issues no stored-flag FETCH
- rollback: the old `Cursor::parse` accepts every token the new code writes

Plus a pure-function unit test of the `gone` / `really_new` arithmetic next to `quick_ranges`.
Run `cargo test -p source-imap` (through `shuvdev-cargo-gate` on shuvdev).

## Verify live

1. Branch off `shuv/dev23-shared-tabs`. Bump the version in `scripts/shuv-build.sh` (it
   hardcodes `0.0.0-dev-23-shuv`) so the new service doesn't look like the running one and get
   reused. Run the Cargo step through `shuvdev-cargo-gate` on shuvdev.
2. Install alongside the current binary, keeping it for rollback. Stop both the GUI and the
   `--serve` process, then confirm the new version in `service.log`'s `serving on` line.
3. With `INBOX_LOG=1`: trash 1, then 25 archived messages in Gmail's web UI, then 25 inside
   Crypt. Pass when there's no `folder read whole`, All Mail's continuation never gains an
   `:f:` stored-flag cursor, and the messages leave Crypt within a round or two.
   Don't use "the band never says Downloading" as the pass test: a multi-page reconciliation
   briefly shows Downloading even when it works.
4. Archive 25 in Gmail's web UI: All Mail stays incremental (Inbox may rescan, as today).

## Timing expectations

About 372 `UID SEARCH UID` range commands of ≤512 UIDs for ~190k messages. Transfer is ~1.3 MB
(about a minute at the cap). Round trips and pacing (`worker/pacing.rs:63–89`) can stretch that
to a few minutes, especially behind interactive work. That's still far below the ~1.5 h flag
scan.

## Upstream

Generic and contained in `source-imap`. Once it has run live for a few days, offer it to
`anomalyco/crypt`. That's an upstream PR, so it needs Kyle's explicit go-ahead and a second
confirmation of the exact PR before it is opened.

## Open questions

None. (Rev 2 asked whether to fold in the interrupted-reconciliation fix. Rev 3 folds it in,
using `PageEnd::More`; see the table.)

## Review reconciliation (GPT-6.3 Astra, rev 1 → rev 3)

| Finding | Verdict | Evidence checked |
|---|---|---|
| B1: sequence windows shift under expunge; count recheck can pass while wrong | Adopted: stable UID ranges | `lib.rs:899–900` uses `UID SEARCH {lo}:{hi} ALL` with sequence numbers |
| B2: `here` and `new` can overlap | Adopted: set arithmetic | `scheduling.rs:685–700, 869–870` commit head-check entries without moving the checkpoint |
| S3: Step 0 continuation and log expectations wrong | Adopted | `lib.rs:1013–1014`, `1328–1331`; separate `--serve` service |
| S4: no 2,000 threshold | Adopted | `lib.rs:1146–1148, 1369`; `gmail.rs:88–106` |
| S5: interrupted reconciliation regresses to a flag scan | Adopted as a documented limitation plus an open question | `lib.rs:1311–1335`, a token without `:f:` → `after = 0` |
| S6: Gmail-only; keep CHANGEDSINCE; no `State` plumbing | Adopted | `lib.rs:799`; `docs/engine.md:901–907` |
| S7: fixtures can't test Gmail IMAP | Adopted: scripted TCP fixture | `wire.rs:1495` |
| Nit: timing is more than a minute | Adopted | `lib.rs:883–901` |
| Nit: archive triggers an Inbox rescan | Noted, out of scope | `lib.rs:1242–1245`; Inbox is small |
| Nit: build identity and Cargo gate | Adopted | `scripts/shuv-build.sh:4–8` |
| Crypt's own trash has the same problem | Adopted into Problem | `inbox-store/src/imap.rs:284–291` |
| Rev 3, fold in interruption: pages are small and Crypt actions abort sync | Adopted | `worker/pacing.rs:55–57`; `worker/mail.rs:329–343` |
| Rev 3, use `PageEnd::More` (keeps the complete checkpoint), not a new token suffix | Adopted | `inbox-store/src/lib.rs:803–805`; `worker.rs:3657–3660`; `fault.rs:53` |
| Rev 3, `gone = here − (listed ∪ above)`; handle `listed − here` | Adopted | needed once interrupted plans are resumed |
| Rev 3, keep the pairing across `new_only` pages | Adopted | `lib.rs:1304–1308` returns `Window` |
