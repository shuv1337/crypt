#!/usr/bin/env python3
"""Give a freshly migrated mailbox its server copies, so sync resumes instead of starting over.

usage: shuv-seed-copies.py OLD/inbox.sqlite NEW/mail.sqlite3

The migration keeps every message but not which server message it is, so the first sync reads
all mail again in full. The Rust store knows both: its entry ids hold the Gmail message id, or
the IMAP folder, UIDVALIDITY and UID. Run it with both apps stopped, on a store that has not
synced yet, when the old store has no unsent changes. The old store is only read.
"""
import base64, hashlib, json, sqlite3, sys

old = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
new = sqlite3.connect(sys.argv[2], isolation_level=None)

waiting = old.execute(
    "SELECT (SELECT count(*) FROM ops WHERE state='queued') + (SELECT count(*) FROM write_job"
    " WHERE state NOT IN ('applied','satisfied','conflict','rejected','gone','canceled'))").fetchone()[0]
if waiting:
    sys.exit(f"{waiting} change(s) in the old store have not reached the server yet")
if new.execute("SELECT count(*) FROM copies").fetchone()[0] or new.execute("SELECT count(*) FROM streams").fetchone()[0]:
    sys.exit("the new store has already synced")

new.execute("BEGIN IMMEDIATE")
rids = {(a, i): r for a, i, r in new.execute("SELECT account, id, rid FROM messages")}
kinds = dict(new.execute("SELECT id, kind FROM accounts"))
ADD = ("INSERT INTO copies (account, key, rid, place, uid, epoch, unread, starred, labels)"
       " VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?)")
STREAM = "INSERT INTO streams (account, place, validity, checkpoint, epoch) VALUES (?, ?, ?, ?, 1)"

for account, kind in kinds.items():
    added = skipped = 0
    if kind == "gmail":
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
            validity, _, high = checkpoint.partition(":")
            if stream.startswith(box) and validity.isdigit() and high.isdigit() and int(validity):
                b64 = stream[len(box):]
                name = base64.urlsafe_b64decode(b64 + "=" * (-len(b64) % 4)).decode()
                streams[b64] = ("INBOX" if name.upper() == "INBOX" else hashlib.sha256(name.encode()).hexdigest(), int(validity), int(high))
        for entry, unread, starred in old.execute("SELECT id, unread, starred FROM entries WHERE a=?", (account,)):
            rid = rids.get((account, entry))
            parts = entry[len(box):].split(":") if entry.startswith(box) else []
            stream = streams.get(parts[0]) if len(parts) == 3 else None
            if rid is None or not stream or int(parts[1]) != stream[1]:
                skipped += 1
                continue
            place, validity, uid = stream[0], stream[1], int(parts[2])
            new.execute(ADD, (account, f"{place}:{validity}:{uid}", rid, place, uid, unread, starred, "[]"))
            added += 1
        for place, validity, high in streams.values():
            # No modseq: the next pull lists the folder's flags once and compares.
            new.execute(STREAM, (account, place, validity, f"{validity}:{high}:0"))
    print(f"{account}: {added} copies, {skipped} skipped")
new.execute("COMMIT")
