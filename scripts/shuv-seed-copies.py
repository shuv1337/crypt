#!/usr/bin/env python3
"""Give a freshly migrated mailbox its server copies, so sync resumes instead of starting over.

usage: shuv-seed-copies.py OLD/inbox.sqlite NEW/mail.sqlite3 [--top-up]

The migration keeps every message but not which server message it is, so the first sync reads
all mail again in full. The Rust store knows both: its entry ids hold the Gmail message id, or
the IMAP folder, UIDVALIDITY and UID. Run it with both apps stopped, on a store that has not
synced yet, when the old store has no unsent changes. The old store is only read. --top-up adds
only the folders and messages an earlier run left out.
"""
import base64, hashlib, json, re, sqlite3, sys

top_up = "--top-up" in sys.argv[3:]

old = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
new = sqlite3.connect(sys.argv[2], isolation_level=None)

waiting = old.execute(
    "SELECT (SELECT count(*) FROM ops WHERE state='queued') + (SELECT count(*) FROM write_job"
    " WHERE state NOT IN ('applied','satisfied','conflict','rejected','gone','canceled'))").fetchone()[0]
if waiting:
    sys.exit(f"{waiting} change(s) in the old store have not reached the server yet")
if not top_up and (new.execute("SELECT count(*) FROM copies").fetchone()[0] or new.execute("SELECT count(*) FROM streams").fetchone()[0]):
    sys.exit("the new store has already synced")

new.execute("BEGIN IMMEDIATE")
linked = set()
rids = {(a, i): r for a, i, r in new.execute("SELECT account, id, rid FROM messages")}
for (rid,) in new.execute("SELECT rid FROM copies"):
    linked.add(rid)
begun = set(new.execute("SELECT account, place FROM streams"))
kinds = dict(new.execute("SELECT id, kind FROM accounts"))
ADD = ("INSERT INTO copies (account, key, rid, place, uid, epoch, unread, starred, labels)"
       " VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?)")
STREAM = "INSERT INTO streams (account, place, validity, checkpoint, epoch) VALUES (?, ?, ?, ?, 1)"

for account, kind in kinds.items():
    added = skipped = 0
    if kind == "gmail" and (account, "") not in begun:
        row = old.execute("SELECT checkpoint FROM checkpoints WHERE a=? AND stream='gmail-history-v1'", (account,)).fetchone()
        if not row or not row[0].isdigit():
            print(f"{account}: no saved history id, left to sync from the start")
            continue
        message, label = f"{account}:g:m:", f"{account}:g:l:"
        labels = {}
        for entry, box in old.execute("SELECT entry, box FROM memberships WHERE a=?", (account,)):
            if box.startswith(label):
                labels.setdefault(entry, []).append(box[len(label):])
        for entry, unread, starred in old.execute("SELECT id, unread, starred FROM entries WHERE a=?", (account,)):
            rid = rids.get((account, entry))
            if rid is None or not entry.startswith(message):
                skipped += 1
                continue
            new.execute(ADD, (account, entry[len(message):], rid, "", 0, unread, starred, json.dumps(sorted(labels.get(entry, [])))))
            added += 1
        new.execute(STREAM, (account, "", 0, row[0]))
    elif kind == "imap":
        box = f"{account}:box:"
        streams = {}
        for stream, checkpoint in old.execute("SELECT stream, checkpoint FROM checkpoints WHERE a=?", (account,)):
            # "<validity>:<high>", or "partial:<validity>:…" while a recheck of the folder is under way.
            m = re.fullmatch(r"(?:partial:)?([1-9]\d*):(\d+)(:.*)?", checkpoint)
            if stream.startswith(box) and m:
                b64 = stream[len(box):]
                name = base64.urlsafe_b64decode(b64 + "=" * (-len(b64) % 4)).decode()
                streams[b64] = ("INBOX" if name.upper() == "INBOX" else hashlib.sha256(name.encode()).hexdigest(), int(m[1]), 0 if checkpoint.startswith("partial:") else int(m[2]))
        # The migration also files each folder under the old store's name for it. Sync never uses
        # those, and choosing an archive folder fails while a mailbox has two.
        keep = [place for place, _, _ in streams.values()]
        marks = ",".join("?" * len(keep))
        for table, column in (("places", "key"), ("imap_filing", "place")):
            new.execute(f"DELETE FROM {table} WHERE account=? AND {column} NOT IN ({marks})", (account, *keep))
        highest = {}
        for entry, unread, starred in old.execute("SELECT id, unread, starred FROM entries WHERE a=?", (account,)):
            rid = rids.get((account, entry))
            if rid in linked:
                continue
            parts = entry[len(box):].split(":") if entry.startswith(box) else []
            stream = streams.get(parts[0]) if len(parts) == 3 else None
            if rid is None or not stream or int(parts[1]) != stream[1]:
                skipped += 1
                continue
            place, validity, uid = stream[0], stream[1], int(parts[2])
            highest[place] = max(highest.get(place, 0), uid)
            new.execute(ADD, (account, f"{place}:{validity}:{uid}", rid, place, uid, unread, starred, "[]"))
            added += 1
        for place, validity, high in streams.values():
            if (account, place) in begun:
                continue
            high = max(high, highest.get(place, 0))
            # No modseq: the next pull lists the folder's flags once and compares.
            new.execute(STREAM, (account, place, validity, f"{validity}:{high}:0"))
    print(f"{account}: {added} copies, {skipped} skipped")
new.execute("COMMIT")
