# Gmail over IMAP: stop deletions from forcing a full All Mail rescan

Revision 2. It takes in a GPT-6.3 Astra review; every point it relied on was checked against the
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

## Fix (Gmail-only): stable UID reconciliation on a short count

Keep the existing incremental planner and its CHANGEDSINCE pass. In `quick_plan_once`, only when
`self.gmail() && !self.qresync` and the count doesn't add up:

1. **List by UID, not by position.** Issue `UID SEARCH UID lo:hi` over `1..=high` in bounded
   ranges from the existing `quick_ranges` (~2002–2028), through `wire.search_uids`. UID ranges
   don't shift when something is expunged mid-listing, unlike `inventory_search`'s
   sequence-number windows (~899–900). This needs no `State` plumbing.
2. **Use set arithmetic, not summed lengths.** `listed` = UIDs ≤ high from step 1.
   `above` = new UIDs > high (the existing search). `here` = known UIDs.
   - `gone = here ∩ [1, high] − listed`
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

## Known limitation: interrupted reconciliation still regresses

A quick plan with more than one page of work (removals + refreshes over 32 or 64 per page) ends
pages as `Window("g:high:next")` (~1370–1376). If that's interrupted (restart, or a write
preempting sync, `worker/mail.rs:329–335`), the next pull sees a continuation with no `:f:`,
parses `after = 0`, skips the quick planner (~1320–1324) and runs the full flag scan. This is
pre-existing behaviour and also hits large CHANGEDSINCE batches today.

Proposed: document it in this change, and fix it as a follow-up by carrying a "quick" marker in
the token so a resumed pull re-enters `quick_plan` instead of `flag_page`. **Decision for
review: fold it in now, or follow up.**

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

1. The interrupted-reconciliation fix: in this change, or a follow-up? (Recommendation: a
   follow-up. It's a separate token-format change with its own migration risk.)

## Review reconciliation (GPT-6.3 Astra, rev 1 → rev 2)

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
