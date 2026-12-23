---
type: guide
title: "Python Driver & Native Extension Module (leansql.py / _leansql.so)"
description: "How the LeanSQL Python layer is built and used: the native CPython module _leansql.so exported from Mojo, and the sqlite3-compatible DB-API 2.0 driver leansql.py on top of it."
tags:
  - mojo
  - python
  - dbapi
  - extension
version: "2.0"
last_updated: "2026-12-23"
status: active
---

# Python Driver & Native Extension Module

LeanSQL's Python support has two layers:

| Layer | File | Role |
| :--- | :--- | :--- |
| Native module | `src/interop/py_export.mojo` → `_leansql.so` | CPython extension exported from Mojo with `PythonModuleBuilder` (`PyInit__leansql`). It is a thin binding to the engine. |
| DB-API 2.0 driver | `leansql.py` | Drop-in replacement for the standard `sqlite3` module, built on `_leansql`. This is what applications import. |

`leansql.py` never falls back to the system SQLite library. If `_leansql.so` cannot be found,
`import leansql` raises `ImportError` with the build command. (`leansqlean_driver.py` is a
deprecated alias of `leansql`.)

---

## 1. Build

```bash
source ~/conda/bin/activate mojo
bash scripts/build_package.sh --shared-lib          # writes dist/_leansql.so
# or, next to leansql.py:
mojo build --emit shared-lib -I . src/interop/py_export.mojo -o _leansql.so
```

`leansql.py` loads `_leansql` from the import path, from its own directory, or from `dist/`.

---

## 2. Use (as `sqlite3`)

```python
import leansql as sqlite3

con = sqlite3.connect("app.db")
con.execute("CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT UNIQUE, avatar BLOB)")
with con:                                   # commits, or rolls back on exception
    con.execute("INSERT INTO users (name, avatar) VALUES (?, ?)", ("Ñandú", b"\x89PNG"))
    con.execute("INSERT INTO users (name) VALUES (:name)", {"name": "Bob"})
con.row_factory = sqlite3.Row
for row in con.execute("SELECT id, name FROM users ORDER BY id"):
    print(row["id"], row["name"])
con.close()
```

SQLAlchemy uses its standard SQLite dialect with `module=leansql`:

```python
from sqlalchemy import create_engine
import leansql
engine = create_engine("sqlite:///app.db", module=leansql)
```

### Behaviour (same as `sqlite3`)

- **Parameters**: `qmark` (`?`, `?NNN`) and named (`:x`, `@x`, `$x`, bound from a dict). Values are bound by the engine as literal tokens, never spliced into SQL text, so `?` inside string literals, quotes and non-ASCII text are safe. Supported types are `None`, `int` (64-bit), `float`, `str` and `bytes`/`bytearray`/`memoryview`, plus registered adapters (`date`/`datetime` by default). A wrong number of bindings raises `ProgrammingError`.
- **Transactions** (legacy `isolation_level` control): an implicit `BEGIN` comes before `INSERT/UPDATE/DELETE/REPLACE`. `commit()`/`rollback()` end the transaction, and `with con:` commits or rolls back without closing. `isolation_level = None` means autocommit, and `close()` discards uncommitted work.
- **Cursor**: `rowcount` holds the number of changed rows for DML and `-1` otherwise (`executemany` sums them). `lastrowid` is updated by INSERT/REPLACE. `description` gives 7-tuples (also for empty results). Also supported: `fetchone/fetchmany/fetchall`, iteration and `arraysize`.
- **Statements**: `execute()` runs exactly one statement, and passing more raises `ProgrammingError`. `executescript()` runs many: it commits first and keeps `CREATE TRIGGER ... END;` bodies whole.
- **Errors**: the standard hierarchy. Constraint violations raise `IntegrityError`, SQL errors raise `OperationalError`, and API misuse raises `ProgrammingError`. Each exception carries `sqlite_errorcode` / `sqlite_errorname`.
- **Rows**: `sqlite3.Row`-compatible `leansql.Row` (index and case-insensitive name access, `keys()`), and `PARSE_COLNAMES` converters.

`sqlite_version_info` is `(3, 30, 0)`: the SQL dialect level the engine implements. It is kept
below 3.31/3.35 so that clients do not use `PRAGMA table_xinfo` or `RETURNING`, which LeanSQL
does not support yet.

### Not supported

- Python callables as SQL functions, aggregates or collations. `create_function` is accepted (SQLAlchemy calls it on connect) but the function cannot be called from SQL.
- `detect_types=PARSE_DECLTYPES`, `mode=ro` URIs, `backup()`, `blobopen()` and `iterdump()`.
- Concurrency: a connection must be used from the thread that created it (`check_same_thread`).

---

## 3. Native module API (`_leansql`)

| Function | Returns |
| :--- | :--- |
| `open(path)` | connection handle (int) |
| `execute(handle, sql, params, names)` | `(column_names, rows, changes, lastrowid, in_transaction)` |
| `split(sql)` | list of statement strings |
| `commit(handle)`, `rollback(handle)`, `close(handle)` | `None` |
| `in_transaction(handle)`, `total_changes(handle)` | bool / int |
| `load_extension(handle, path, entrypoint)`, `version()` | `None` / str |

`params` is a list of `(type_tag, value)` pairs: 1 int, 2 float, 3 str, 4 bytes as a hex
string, 5 `None`. `names` lists parameter names for dict binding and is empty for positional
binding. `leansql.py` builds both.

---

## 4. Tests

`bash tests/run_tests.sh` builds `_leansql.so` and runs, after the Mojo suites:

- `tests/interop/test_suite_34_python_dbapi.py`: runs the same scenarios through `sqlite3` and `leansql` and requires identical results. It also checks that no system `libsqlite3` is loaded, runs SQLAlchemy ORM CRUD, and verifies the written files with SQLite's `integrity_check`.
- `test_leansql_python_driver.py`, `test_phase4_dbapi_sqlalchemy.py`, `test_python_interop.py`.
