---
type: walkthrough
title: "LeanSQL Phase 8 Walkthrough: Query-Side Semantics (rowid, Views, CTEs, Triggers)"
description: "Fixes for Gap 9: rowid aliases, queryable views, CTE scoping, per-row BEFORE/AFTER triggers with OLD/NEW, and ALTER propagation, verified against sqlite3."
tags:
  - mojo
  - sqlite
  - views
  - triggers
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 8 Walkthrough: Query-Side Semantics

## 1. Bugs Fixed

| Before | After |
| :--- | :--- |
| `rowid`, `oid` and `_rowid_` returned NULL. | Every table row carries a hidden trailing `rowid` column, usable in SELECT, WHERE, ORDER BY, UPDATE and DELETE (and in JOINs as `alias.rowid`). `SELECT *` omits it. `oid`/`_rowid_` resolve to it unless a real column has that name. |
| Views were saved but every query on them failed with `no such table`. | Views run as subqueries in `FROM` and in JOINs, including views of views. `CREATE VIEW v(a, b)` column lists work, and circular definitions are detected. |
| **A CTE became a permanent table**: `WITH c AS (...) SELECT ...` left a table `c` in the schema, and the next write stored it in the file. | CTE tables exist only while their query runs, including when it fails. They shadow schema tables of the same name, as in SQLite. |
| Triggers had several problems. | Triggers fire per row (`FOR EACH ROW`) from their stored SQL: BEFORE/AFTER INSERT, UPDATE and DELETE; `OLD.`/`NEW.` (including `.rowid`) bound as values; `WHEN`; `UPDATE OF`; multi-statement bodies. A trigger does not re-fire itself. A top-level statement on a table with triggers is atomic: if a trigger fails, the statement and everything its triggers did are undone. Nested statements don't write to disk; the outer statement writes once. |
| (triggers, continued) BEFORE triggers never fired. | |
| (triggers, continued) `OLD.`/`NEW.` were not substituted. | |
| (triggers, continued) UPDATE/DELETE triggers fired once per statement. | |
| (triggers, continued) Only the first statement of a body ran. | |
| (triggers, continued) `UPDATE OF` attached the trigger to a table named `''`, and `WHEN` was ignored. | |
| A malformed trigger body was only noticed when the trigger fired. | Body and `WHEN` are parsed at `CREATE TRIGGER` time. Triggers on views and `INSTEAD OF` are rejected with clear errors. |
| `ALTER TABLE RENAME COLUMN` left views and triggers using the old name. | Views and triggers that reference the table are rewritten (identifier-level, see limitations). |
| `SELECT rowid, *` and `SELECT t.*, x` returned a literal `'*'`. | `*` and `t.*` expand anywhere in the column list. Qualified columns are labelled like SQLite (`t.n` → `n`). |

## 2. Verification

- **Suite 35 (`tests/engine/test_suite_35_query_semantics.mojo`)**: 22 assertions. It covers every row of the table above, plus behaviour after reopening and SQLite's `integrity_check`. It also checks that SQLite runs the stored view and that no CTE leftovers exist. A mutation that reintroduces the CTE leak makes it fail.
- **Suite 34**: a new differential scenario runs the same 33 steps through `sqlite3` and `leansql` with identical results (rows and error classes).
- `bash tests/run_tests.sh`: 529 / 529 Mojo assertions, then all Python tests.

## 3. Remaining Limitations

- `RAISE()` in trigger bodies, `INSTEAD OF` triggers (and therefore writable views), and `recursive_triggers` are not supported.
- RENAME COLUMN rewrites matching identifiers in views and triggers that mention the table. A column of the same name in another table referenced by the same view or trigger would also be renamed (SQLite resolves names exactly).
- Views are re-evaluated on every query; they are not flattened or optimised.
