---
type: walkthrough
title: "LeanSQL Phase 6 Walkthrough: SQLite File-Format Fidelity & Corruption Fixes"
description: "Fixes for the file-corruption bugs found in the post-roadmap review: faithful schema persistence, index b-trees, constraint enforcement, transactional writes, SQLite-compatible locking and journaling."
tags:
  - mojo
  - sqlite
  - file-format
  - corruption
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 6 Walkthrough: SQLite File-Format Fidelity & Corruption Fixes

A review after Phase 5 checked every file LeanSQL writes with the reference SQLite library
(`PRAGMA integrity_check`) and found that LeanSQL could corrupt or lose data in real SQLite
databases. This phase fixes those bugs. Every fix is verified by Suite 33, which uses the real
`sqlite3` library through Mojo's Python interop.

---

## 1. Bugs Fixed

| # | Bug (before) | Fix |
| :--- | :--- | :--- |
| 1 | `close()` always rewrote the file, so a SELECT-only session on a real database left it unreadable by SQLite. | `close()` writes nothing. Autocommit statements are already on disk, and an open transaction is rolled back, as in SQLite. |
| 2 | DDL in `sqlite_master` was rebuilt from a lossy AST: `PRIMARY KEY (id)` became a column named `PRIMARY`, and `NOT NULL`, declared types, `CHECK`, FKs and `COLLATE` were lost. | The original `CREATE` text is stored (SQLite's canonical form) and edited textually for `ALTER TABLE` ([src/sql/ddl_text.mojo](../../src/sql/ddl_text.mojo)). |
| 3 | Indexes, views and triggers were never written, so all 71 indexes of a real database were deleted on the first write. Implicit `sqlite_autoindex_*` indexes were missing too, which SQLite reports as "malformed". | Real index b-trees are written for explicit indexes (including `DESC`, `COLLATE`, expression and partial indexes) and for autoindexes, which are named exactly as SQLite derives them. Views, triggers and uninterpreted entries (such as virtual tables) are persisted. |
| 4 | Every statement wrote to disk even inside `BEGIN`, so `ROLLBACK` couldn't undo disk state and `close()` persisted uncommitted work. | Writes inside a transaction are deferred to `COMMIT`. `BEGIN`/`SAVEPOINT` snapshot the schema too, so rolled-back DDL disappears. |
| 5 | A duplicate `CREATE TABLE` was accepted, producing two `sqlite_master` rows for one name. `IF NOT EXISTS` was parsed as a table named `IF`. | The name check covers tables, views and indexes, and `IF [NOT] EXISTS` is supported. `DROP TABLE` (previously a silent no-op) is implemented. |
| — | Any `PRIMARY KEY` column was used as the rowid, so a `TEXT` key converted to integer 0 and the next row overwrote the previous one. | Only an `INTEGER PRIMARY KEY` is a rowid alias, following SQLite's rules, including the `INTEGER PRIMARY KEY DESC` quirk. On disk the alias is stored as NULL; on read it is filled from the rowid. |
| — | `NOT NULL`, `UNIQUE` and `CHECK` were not enforced, and SQLite's integrity check reports violations of all three. | All three are enforced. Every INSERT/UPDATE is atomic and restores the table on any violation. |
| — | `INSERT … VALUES (…), (…)` silently stored only the first row. | Multi-row VALUES is supported and atomic. |
| — | Non-ASCII text was double-encoded by the tokenizer and by `?` binding (`'ñ'` was stored as `'Ã±'`). A `?` inside a string literal consumed a parameter, and values were lost. | The tokenizer and binder copy UTF-8 byte ranges. `?` is skipped inside literals, quoted identifiers and comments. |
| — | A load failure, or a file that was not a database, silently produced an empty database that the next write would overwrite. | A failed open blocks every statement with the error. Schema features LeanSQL cannot write back (WITHOUT ROWID, generated columns, unparseable DDL) make the connection read-only. |
| — | Stale or partial WAL frames were applied blindly; a later save left an old `-wal` behind, which SQLite would replay over the new data. | WAL frames are validated like SQLite's recovery does (salts, checksum chain, commit frame), and any WAL is merged and removed on write. |
| — | The whole file was rewritten in place with no locks and no journal. A crash mid-write corrupted it, and a concurrent SQLite reader could see a half-written file. | Writes follow SQLite's protocol: `fcntl` locks (SHARED/RESERVED/PENDING/EXCLUSIVE), a `-journal` of the old logical image, in-place write, and journal deletion as the commit point. The loader rolls back hot journals (including SQLite's multi-segment ones). SQLite rolls back LeanSQL's. |
| — | Header fields were reset: `user_version` and `application_id` were lost and the schema cookie never changed (so SQLite connections kept a stale schema). | Header fields are preserved and the schema cookie is bumped on every write. The change counter is checked under the lock, so a commit based on stale data is refused instead of overwriting another connection's changes. |
| — | `dlopen` was declared via raw `external_call`, which conflicts with the Mojo Python runtime, so `leansql.so` and any program using Python failed to build. | `DynamicLibrary` uses `std.ffi.OwnedDLHandle`. |

Also changed: `"double quoted"` tokens are identifiers that fall back to strings (SQLite's rule), so
indexes such as `ON t ("order")` index the column. Backtick/bracket identifiers, comments and
`schema.name` are accepted. Opening `data/example.db` (13 MB) takes about 0.3 s instead of about
3.9 s, because b-tree loads append in rowid order.

---

## 2. Verification

- **Suite 33 (`tests/storage/test_suite_33_sqlite_file_compat.mojo`)**: 38 assertions. Each database LeanSQL writes passes SQLite's `integrity_check`. The suite covers SELECT-only sessions leaving files byte-identical, uncommitted transactions not being written, SQLite → LeanSQL → SQLite round trips, refusing non-database files, and hot-journal recovery after a simulated SQLite crash.
- A mutation check reintroduced two of the old bugs (`close()` saving; autoindexes not written). Suite 33 fails on both.
- `data/example.db` (40 tables, 71 indexes): after LeanSQL inserts, updates and deletes, SQLite reports `integrity_check = ok`, the schema text is identical, and all other rows match the original exactly.
- **Full suite**: 507 / 507 assertions across 33 suites, 0 compiler warnings, repeatable runs (suites 29/30/32 now start from fresh files).

## 3. Known Limitations (not addressed in this phase)

- `SELECT rowid` returns NULL, and views are stored and persisted but cannot be queried.
- `BEFORE` triggers are stored but never fired. `ALTER TABLE RENAME COLUMN` does not rewrite views or triggers that reference the column.
- Concurrency uses whole-file rewrites under an EXCLUSIVE lock (5 s busy timeout), so there is no reader/writer concurrency. LeanSQL's `journal_mode=WAL` writes a redundant, valid WAL copy, not real WAL.
- The Python layer (`leansql.py` falling back to system `libsqlite3`, `leansqlean_driver.py` string-splicing `?`, the C-ABI having no exported symbols) is unchanged.
