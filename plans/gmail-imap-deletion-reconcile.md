# Gmail over IMAP: stop deletions from forcing a full All Mail rescan

## Problem

After an IMAP account's first full sync, Crypt keeps each folder current with CONDSTORE
(`quick_plan_once`, `crates/source-imap/src/lib.rs` ~780). Gmail has CONDSTORE but not QRESYNC,
so the server never names the messages that left a folder.

When mail leaves `[Gmail]/All Mail` (trash, spam, permanent delete, from any client), the count
check fails:

- line ~808: `!self.qresync && exists != here.len() + new.len()` → `return Ok(None)`
- line ~856: the same check after VANISHED → `return Ok(None)`

`None` sends `pull_window` down the full path: `flag_page` over every stored message, then
`plan()` (`inventory_search` plus a known-vs-server diff). For this mailbox that's ~190k messages
at the 20 KiB/s Gmail IMAP cap, about 1.5 h, with "Downloading · N so far" shown the whole time.

Archive, label, read and star edits don't hit this. They stay in All Mail, so the count still
adds up and CHANGEDSINCE re-fetches only the changed UIDs.

## Step 0: confirm before writing code (after tonight's catch-up finishes)

1. Wait until All Mail's `checkpoints.continuation` is NULL and the band no longer says
   Downloading.
2. Restart Crypt with `INBOX_LOG=1` (the `crypt-shuvcode-patched` systemd user unit) so
   `source-imap: folder read whole (CONDSTORE/QRESYNC couldn't say what changed)` reaches the log.
3. Trash one message in Gmail's web UI. Wait for the next sync round.
4. Expected if the diagnosis is right: that log line, All Mail's `continuation` going back to
   `…:f:<modseq>:0`, and the band saying Downloading again.
5. Repeat with a trash done *inside Crypt*, to learn whether its own actions avoid it.

If step 4 doesn't reproduce, stop and rethink; don't write the fix.

## Fix: emulate VANISHED with one UID listing

In `quick_plan_once`, when there is no QRESYNC and the count is short
(`exists < here.len() + new.len()`):

1. List the folder's current UIDs with the existing windowed `inventory_search`. It already
   copes with huge, sparse UID spaces, and its cost is about 7 bytes per UID: roughly 1.3 MB,
   about a minute at the cap for ~190k messages.
2. `gone` = UIDs here that aren't in that listing. Recheck `exists == here - gone + new`; if it
   still doesn't add up, or the listing came back incomplete, return `None` as today (full read).
3. Emit `RemoveEntry` for `gone` as the QRESYNC path does. On Gmail, `gmail_departures` then
   checks each one's X-GM-MSGID, so a move into Trash, or a lost label, isn't recorded as a
   deletion.
4. Carry on to the existing CHANGEDSINCE flag/label pass unchanged.

The other direction (`exists > here + new`, mail appearing below `high`) is rare and keeps the
full read. Out of scope.

### Plumbing

- `quick_plan_once` takes `&mut wire::Wire`, but `inventory_search` needs `&mut State` (it
  reconnects). Give `quick_plan_once` the `State`, or pass the listing in from `quick_plan`.
- Keep it Gmail-only at first (`self.gmail()`), or apply it to any non-QRESYNC server? Plain
  CONDSTORE servers (iCloud, Exchange) have the same blind spot. **Decision for review.**

### Guardrail

`gmail_departures` does one X-GM-MSGID lookup per departed message. A bulk delete of thousands
means thousands of round trips. Proposal: if `gone` is over a threshold (say 2,000), fall back to
the full read as today. **Decision for review: threshold, or no guard.**

## Tests

- Unit: extract the "diff the listing against what's here" logic as a pure function next to
  `quick_ranges`, and test it (gone in the middle, gone at `high`, empty listing, sparse UIDs).
- Fixture: check whether the `scripts/dovecot-shared` / `gmail-fixture.ts` harness can do a
  CONDSTORE-only folder. If so, add a case: sync, expunge 3, assert no full read and 3 removals.
- `cargo test -p source-imap` through `shuvdev-cargo-gate`.

## Verify live

1. Build with `scripts/shuv-build.sh native` on a branch off `shuv/dev23-shared-tabs`.
2. Install it the same way as the current patched build, keeping the previous binary for
   rollback.
3. Repeat step 0: trash 1 message, then 25, in Gmail's web UI. Expected: no
   `folder read whole` line, the band never says Downloading, and the messages leave Crypt
   within one sync round.
4. Archive 25 in Gmail's web UI: still incremental, no regression.

## Upstream

The fix is generic and contained in `source-imap`. Once it has run live for a few days, offer it
upstream to `anomalyco/crypt`. That's an upstream PR, so it needs Kyle's explicit go-ahead and a
second confirmation of the exact PR before it is opened.

## Open questions

1. Gmail-only, or every server without QRESYNC?
2. A threshold on `gone`, and at what size?
3. Is there anything else worth doing while Crypt is restarted for step 0?
