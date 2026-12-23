---
type: walkthrough
title: "LeanSQL Phase 7 Walkthrough: Python DB-API Driver on the LeanSQL Engine"
description: "Replaces the Python layer, which silently ran on the system SQLite library, with one sqlite3-compatible DB-API 2.0 driver over a native Mojo extension, verified by differential tests against sqlite3."
tags:
  - mojo
  - python
  - dbapi
  - sqlalchemy
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 7 Walkthrough: Python DB-API Driver on the LeanSQL Engine

## 1. Problems Found

| Problem | Consequence |
| :--- | :--- |
| `leansql.py` was a ctypes client for `sqlite3_*` C symbols that `leansql.so` never exported. It fell back to the system `libsqlite3`. | The Phase 4 DB-API and SQLAlchemy tests passed against real SQLite, not LeanSQL. |
| `leansqlean_driver.py` (the driver that did use LeanSQL) spliced parameters into SQL with `str.replace("?", …)`. | A `?` inside a string literal consumed a parameter, and values were lost (`'lit?'` was stored as `'lit'`, NULL). |
| The tokenizer silently dropped `?`. | Real parameter binding was impossible. |
| The extension module and `leansql.py` were both named `leansql`. | Whichever came first on `sys.path` won. |
| `rowcount` was always 1, and there was no transaction handling or `sqlite3`-style errors. | Not a drop-in for `sqlite3`, and data could be committed or lost unexpectedly. |
| `test_leansql_python_driver.py` imported a non-existent `leansql_driver`, and `test_python_interop.py` called a removed API. | `tests/run_tests.sh` stopped after the Mojo suites. |

## 2. Changes

- **Engine binding** (`src/sql/tokenizer.mojo`, `src/engine/connection.mojo`): `?`, `?NNN`, `:name`, `@name` and `$name` become `TK_VARIABLE` tokens. `bind_parameters` replaces them with literal tokens that carry the exact value, so text, blobs and float `repr` are never re-quoted. Binding counts are checked with `sqlite3`'s messages. `Connection.execute_params(sql, params, names)` uses this path; the text-substitution `_substitute_params` was removed. Unbound parameters evaluate to NULL, and parameters in schema DDL are rejected.
- **Statement splitting**: tokens now record their source spans. `split_sql_statements` splits at top-level `;` and keeps `CREATE TRIGGER … END;` bodies whole.
- **Parser fixes found by the differential tests**:
  - Unrecognised statements raise `syntax error` instead of running as an empty SELECT. `VACUUM`/`ANALYZE`/`REINDEX` are no-ops, since every commit already rewrites the file and rebuilds all indexes.
  - `PRAGMA main.table_info("t")` works; SQLAlchemy uses it to check whether a table exists.
  - Quoted column aliases and quoted table names in `FROM`/`JOIN` work. A malformed column list is a syntax error instead of silently dropping `FROM` (previously `SELECT d AS "x" FROM t` returned NULLs).
  - `INSERT`/`UPDATE` accept quoted column and table names.
- **Native module `_leansql`** (`src/interop/py_export.mojo`, `PyInit__leansql`): open, execute with bound parameters (returning columns, rows, changes, lastrowid and transaction state), split, commit, rollback, in_transaction, total_changes, load_extension, close and version.
- **`leansql.py`**: a single DB-API 2.0 driver following `sqlite3` semantics:
  - legacy implicit `BEGIN` before DML, and a context manager that commits or rolls back without closing;
  - `isolation_level=None` for autocommit;
  - one statement per `execute`, plus `executescript`;
  - `rowcount`/`lastrowid`/`description` rules, `Row`, adapters, `PARSE_COLNAMES` converters, `check_same_thread`, URIs, and the full exception hierarchy with `sqlite_errorcode`.

  It has no fallback to the system SQLite. `sqlite_version_info` is `(3, 30, 0)`, so SQLAlchemy does not emit `RETURNING`/`table_xinfo`. `leansqlean_driver.py` is now an alias of `leansql`.
- **Build and tests**: `scripts/build_package.sh --shared-lib` builds `dist/_leansql.so`. `tests/run_tests.sh` builds `_leansql.so` and runs every Python test after the Mojo suites.

## 3. Verification

- **Suite 34 (`tests/interop/test_suite_34_python_dbapi.py`)**: 10 tests. Six differential scenarios run through both `sqlite3` and `leansql` and must produce identical transcripts:
  - binding;
  - transactions;
  - cursor attributes;
  - error classes;
  - `executescript` and `Row`;
  - quoting, converters and threads.

  The other tests prove the engine identity (no `libsqlite3` mapped into the process; a mutation that imports `sqlite3` makes this test fail), check SQLite's `integrity_check` on the files written, and run SQLAlchemy 2.1 ORM CRUD (create_all twice, insert/update/delete, `IntegrityError` on a UNIQUE violation).
- `bash tests/run_tests.sh`: 507/507 Mojo assertions, then all Python tests pass, now against LeanSQL.

## 4. Remaining Limitations

- Python functions cannot be called from SQL (`create_function` is accepted but has no effect), and `PARSE_DECLTYPES`, `mode=ro` URIs, `backup()` and `iterdump()` are not supported.
- The C ABI (`include/leansql.h`) is still not exported (Gap 11). The Python layer no longer depends on it.
