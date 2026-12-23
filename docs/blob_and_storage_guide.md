---
type: user-guide
title: "Working with Binary BLOBs & Large Databases in LeanSQL"
description: "User guide for storing and querying binary BLOB data, X'...' hex literals, and multi-page / overflow-page SQLite 3 databases in LeanSQL."
tags:
  - mojo
  - sqlite
  - blob
  - user-guide
  - storage
version: "1.0"
last_updated: "2026-12-23"
status: active
---

# Working with Binary BLOBs & Large Databases in LeanSQL

LeanSQL supports first-class binary `BLOB` values, standard SQL `X'...'` hex literals, and full multi-page B-tree + overflow page persistence compatible with standard SQLite 3.

---

## 1. Using `BLOB` Columns & `X'...'` Hex Literals in SQL

You can store, filter, and inspect raw binary payloads directly in SQL using `X'...'` or `x'...'` hex literals:

```sql
CREATE TABLE assets (id INTEGER PRIMARY KEY, data BLOB);

INSERT INTO assets VALUES (1, X'004D6F6A6FFF');
INSERT INTO assets VALUES (2, x'deadbeef');

SELECT id, typeof(data), length(data)
FROM assets
WHERE data = X'004D6F6A6FFF';
```

- `typeof(data)` returns `'blob'`.
- `length(data)` returns the exact byte length of the `BLOB`.
- Comparisons (`=`, `!=`, `<`, `<=`, `>`, `>=`) compare `BLOB`s byte-by-byte.

---

## 2. Reading & Writing `BLOB`s in Mojo

```mojo
from leansql import connect

def main() raises:
    var db = connect("app.db")
    _ = db.execute("CREATE TABLE assets (id INT, data BLOB)")
    _ = db.execute("INSERT INTO assets VALUES (1, X'CAFEBABE')")

    var cur = db.execute("SELECT data FROM assets WHERE id = 1")
    var rows = cur.fetchall()
    var raw_bytes: List[UInt8] = rows[0].get_blob(0)
    print("Read", len(raw_bytes), "bytes")
    db.close()
```

---

## 3. Reading & Writing `BLOB`s in Python

`leansql.py` accepts Python `bytes` / `bytearray` / `memoryview` parameters and returns `bytes` for `BLOB` columns (`leansqlean_driver` is a deprecated alias of the same module):

```python
import leansql

con = leansql.connect("app.db")
cur = con.cursor()
cur.execute("CREATE TABLE assets (id INT, data BLOB)")

payload = bytes(range(256))
cur.execute("INSERT INTO assets VALUES (?, ?)", (1, payload))

row = cur.execute("SELECT data FROM assets WHERE id = 1").fetchone()
assert isinstance(row[0], bytes) and row[0] == payload
con.close()
```

---

## 4. Large Tables & Multi-KB Records (SQLite 3 Interoperability)

LeanSQL automatically splits large tables across multiple 4 KB B-tree pages and chains overflow pages for records exceeding a single page:

- **No 4 KB row limit**: Multi-KB `BLOB` or `TEXT` payloads (e.g., 10 KB+ assets, images, or serialized structs) are stored and reloaded without truncation.
- **No single-page table limit**: Tables with hundreds or thousands of rows span multiple leaf and interior B-tree pages.
- **Standard SQLite 3 format**: `.db` files written by LeanSQL can be opened and verified with standard `sqlite3` (`PRAGMA integrity_check` returns `ok`), and `.db` files created by `sqlite3` can be opened and queried directly in LeanSQL.

---

## 5. Multi-Connection Concurrency & WAL Mode

LeanSQL supports multiple concurrent connections to the same `.db` file with automatic cache coherence:

- **Automatic Cache Coherence**: Connections track `file_change_counter` in the database header and automatically reload when another connection commits changes.
- **WAL Mode**: Enable Write-Ahead Logging with `PRAGMA journal_mode=WAL;` (creates `-wal` and `-shm` files) and checkpoint with `PRAGMA wal_checkpoint;`.

---

## 6. Python DB-API 2.0 & SQLAlchemy Usage

`leansql.py` provides DB-API 2.0 compatibility (`apilevel = "2.0"`, `paramstyle = "qmark"`, `cursor.description`, parameters bound natively by the engine) and can be passed directly to SQLAlchemy's `sqlite` dialect:

```python
from sqlalchemy import create_engine
import leansql

engine = create_engine("sqlite:///app.db", module=leansql)
```
