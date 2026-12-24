# sqlite

Typed SQLite over the system `libsqlite3`. Connections use serialized
(`OPEN_FULLMUTEX`) access, extended errors, foreign keys, and disabled extension
loading. Writable connections set `synchronous = NORMAL` and request
`PRAGMA journal_mode = WAL`. `Db.open` reads back the mode SQLite returns; if it is
not `wal`, the `main` row's file column from SQLite's `PRAGMA database_list` decides
whether the connection is a real file: a writable file database then fails closed with an
error naming the returned mode (and no path), while memory databases and SQLite's
temporary database keep their native journal mode. Read-only connections never request
WAL. SQLite URI names such as
`file::memory:`, `file:...?mode=memory&cache=shared`, and `file:` follow the system
library's URI support and are treated as memory or temporary databases without
inspecting the spelling.

## Package manifest

Because `sqlite` declares `caps: [.Db]` and links `libsqlite3`/`winsqlite3` through C FFI, a
root package depending on it must grant both in its `package.blood`:

```blood
caps: [.Db]
ffi: .Some { value: Ffi {} }
deps: [Dep { name: "sqlite", caps: [.Db], allow_ffi: true }]
```

## Ownership

- `Db.begin_immediate(move db)` returns `Result<Tx, DbFailed>`.
- `Db.begin_deferred(move db)` returns `Result<ReadTx, DbFailed>`.
- `DbFailed { db, error }` returns the connection even when beginning fails.
- `Tx.commit(move tx)`, `Tx.rollback(move tx)`, and
  `ReadTx.close(move rx)` return `DbOutcome { db, result }`.
  Inspect `result` after retaining or closing `db`.
- `Tx` and `ReadTx` own the linear connection. There is no second `Db` to close.
- `db.write_tx(|mut tx| ...)` and `db.read_tx(|mut rx| ...)` restore
  the caller's mutable `Db` before returning either success or failure.
  A failed commit rolls back first.
- `tx.savepoint(name, |mut tx| ...)` is strictly scoped: `Ok` releases,
  `Err` rolls back and releases. Names are validated and quoted.

`ReadTx` enables `query_only` and installs a read-only authorizer: `SELECT`,
column reads, functions, recursive CTEs and FTS5's internal `data_version`
pragma pass, while DDL, DML, pragmas, `ATTACH`/`DETACH` and transaction control
fail in `prepare`. Closing always uninstalls the authorizer, rolls back, and
restores the connection's prior `query_only` value, reporting the first error
after every cleanup step has run. Writes through previously prepared statements
are also rejected while the snapshot is active.

`Db.close(move db)` uses `sqlite3_close_v2`: outstanding statements retain the
connection until the last is finalized. It neither frees their storage early nor
loses a connection on `SQLITE_BUSY`. Every linear `Stmt` must still be closed.

## Statements

`Row` no longer exists. Call getters directly on `Stmt`, after `step()` returns
`true`. SQLite's authoritative `data_count` state rejects getters before the
first row, after `DONE`, after reset, or after an error. Getters also check column
bounds and SQLite types; returned strings and blobs own their bytes.

`prepare` rejects empty/comment-only SQL and multiple statements. `exec` accepts
scripts, including an empty script. `query_int` and `query_text` reject missing
rows and mismatched types rather than manufacturing a value.

```blood
provide { sqlite.SqliteSys } {
    let db = sqlite.Db.open_memory()?
    defer { sqlite.Db.close(move db) ?? () }
    db.exec("CREATE TABLE note (body TEXT)")?
    let _: i64 = db.write_tx(|mut tx| try {
        tx.exec_params("INSERT INTO note VALUES (?1)", [
            .Text("first note"),
        ])?
        .Ok(1i64)
    } catch { err => .Err(err) })?
    let st = db.prepare("SELECT body FROM note")?
    defer { sqlite.Stmt.close(move st) ?? () }
    assert st.step()?
    assert st.text(0)? == "first note"
}
```

Scoped helpers (`Db.write_tx`, `Db.read_tx`, and `Tx.savepoint`) declare their
callback return as `from {}`, so returned values are statically checked not to
borrow the transaction and move out directly with no `T: Clone` bound or clone.

## Backups

`Db.vacuum_into(mut db, dest)` writes one transactionally consistent copy of the
database with SQLite's `VACUUM INTO`, and the copy opens with any SQLite build
and with `Db.open_readonly`. The destination's directory is resolved exactly as
`Db.open` resolves a database path's parent, so a symlinked parent directory
(macOS `/tmp`) names the real directory and the file name is joined back
untouched; the leaf is probed without following a link before any SQL runs, so an
existing file (a 0-byte one included), a directory, or a symbolic link standing at
`dest` is refused and a backup never overwrites an earlier file or writes through
a link. The path is written as a quoted SQL literal with
every `'` doubled, so no byte of a file name can end the literal early. An empty
path, a path with a NUL byte, and `:memory:` (which names a database, never a
file) are refused before SQL runs, and so is a connection opened with
`Db.open_memory()`: `SQLITE_OPEN_MEMORY` makes `VACUUM INTO` step to DONE and
write nothing, so the error is reported instead of a backup that was never
written.

`Db.open_memory()`, `Db.open(":memory:", mode)` for any mode, and
`Db.open(any_name, OpenMode.Memory)` open SQLite's in-memory database: no
`:memory:`, `:memory:-wal` or `:memory:-shm` is ever created, and no filesystem
entry is created for an `OpenMode.Memory` name. `Db.open("", OpenMode.ReadWrite {
create: true })` opens SQLite's private temporary database, which disappears when
the connection closes. Neither kind requires WAL; both keep SQLite's native journal
mode. When the system `libsqlite3` supports URI filenames (`SQLITE_USE_URI`),
`Db.open` also accepts SQLite's memory and temporary URI spellings such as
`file::memory:` and `file:name?mode=memory&cache=shared`. A writable file database
that SQLite declines to put in WAL (for example a URI with `?immutable=1`, or a file
system without shared memory) is refused instead of silently using another journal
mode. A file connection refuses a symbolic link standing at the database path itself,
while a symlinked parent directory (macOS `/tmp`) is resolved first, so
`Db.open("/tmp/app.db", ...)` works.

Tests require the system `/usr/bin/sqlite3` executable for the differential test.
Temporary directories are removed with `defer`, including on failures.
