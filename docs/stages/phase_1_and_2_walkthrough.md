---
type: walkthrough
title: "LeanSQL Phase 1 & Phase 2 Walkthrough: SQLITE_BLOB, Hex Literals, and Multi-Page B-Tree / Overflow Persistence"
description: "Implementation walkthrough for Phase 1 (first-class SQLITE_BLOB & X'...' hex literals), Phase 2 (multi-page B-tree & overflow page persistence), and Connection._execute_insert_internal refactoring."
tags:
  - mojo
  - sqlite
  - blob
  - btree
  - overflow
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 1 & Phase 2 Walkthrough

This document summarizes the implementation and verification of **Phase 1** (First-Class `SQLITE_BLOB` & `X'...'` Hex Literals), **Phase 2** (Multi-Page B-Tree & Overflow Page Persistence), and the `_execute_insert_internal` refactoring in `src/engine/connection.mojo`.

---

## 1. Phase 1: First-Class `SQLITE_BLOB` & `X'...'` Hex Literals

1. **`Value` & `Row` (`src/engine/row.mojo`)**:
   - Added `blob_val: List[UInt8]` to `Value` (initialized, copied, and moved alongside `type_tag`).
   - Added `Value.of_blob(v: List[UInt8])`, `is_blob()`, and `to_blob()`.
   - Updated `Value.to_string()` and `Value.repr_string()` (`X'<hex>'`) for `SQLITE_BLOB`.
   - Added `Row.get_blob(idx: Int) -> List[UInt8]`.

2. **Record & Serial Type Codecs (`src/storage/serial.mojo`)**:
   - `get_serial_type(val)`: returns `12 + 2 * UInt32(len(val.blob_val))` for `SQLITE_BLOB`.
   - `encode_value(val, p)`: writes raw `blob_val` bytes directly to `p`.
   - `decode_value(serial_type, p)`: decodes even serial types `>= 12` into `Value.of_blob(...)`.

3. **SQL Lexer & Parser (`src/sql/tokenizer.mojo`, `src/sql/parser.mojo`)**:
   - Added `TK_BLOB` (`230`) in `tokenizer.mojo` to scan `X'...'` and `x'...'` hex literals.
   - Updated `parse_expr_atom` in `parser.mojo` to decode hex digit pairs into `Value.of_blob(...)`.

4. **Comparisons & Scalar Functions (`src/sql/compiler.mojo`, `src/engine/functions.mojo`)**:
   - Added byte-by-byte `SQLITE_BLOB` comparisons (`=`, `!=`, `<`, `<=`, `>`, `>=`) in `compiler.mojo`.
   - Updated `sql_length` in `functions.mojo` to return `len(v.blob_val)` for `SQLITE_BLOB`.

5. **C-ABI & Header (`src/interop/c_api.mojo`, `include/leansql.h`)**:
   - Added `column_blob`, `column_bytes`, and `bind_blob` on `CStatementContext`, plus module-level `sqlite3_column_blob`, `sqlite3_column_bytes`, and `sqlite3_bind_blob` wrappers.
   - Added `sqlite3_column_blob` and `sqlite3_bind_blob` declarations to `include/leansql.h`.

6. **Python `bytes` Marshaling (`src/interop/py_export.mojo`, `leansql.py`, `leansqlean_driver.py`)**:
   - Updated `leansql_fetch_all` in `py_export.mojo` and `Cursor.fetchone` in `leansql.py` to return Python `bytes` for `SQLITE_BLOB`.
   - Updated `Cursor.execute` in `leansql.py` and `leansqlean_driver.py` to format `bytes` / `bytearray` parameters as `X'...'`.

---

## 2. Phase 2: Multi-Page B-Tree & Overflow Page Persistence

1. **Overflow Payload Codecs (`src/storage/btree_cell.mojo`)**:
   - Added `calc_table_leaf_local_size(payload_size, usable_size)` implementing SQLite 3's `X`, `M`, `K` local payload formula.
   - Added `decode_table_leaf_cell_with_overflow` to reconstruct payloads spanning overflow page chains.
   - Added `encode_table_leaf_cell_with_overflow` to split oversized payloads across linked overflow pages.

2. **Multi-Page B-Tree Reader & Writer (`src/engine/connection.mojo`)**:
   - Added `_read_table_btree_cells` to recursively traverse `0x05` (interior) and `0x0D` (leaf) table B-tree pages with overflow reconstruction.
   - Added `_write_leaf_page`, `_write_interior_page`, and `_write_table_btree` to pack cells across multiple leaf pages and build multi-level interior B-tree pages.

3. **Disk Persistence (`_save_to_disk` & `_load_from_disk` in `src/engine/connection.mojo`)**:
   - `_save_to_disk()` writes multi-page user table B-trees and `sqlite_master` on Page 1 with accurate `rootpage` and `db_size_pages` values.
   - `_load_from_disk()` reads `reserved_space` / `usable_size` and loads multi-level B-trees and overflow pages for both `sqlite_master` and user tables.

---

## 3. Refactoring: `_execute_insert_internal` (`src/engine/connection.mojo`)

- Extracted the `STMT_INSERT` branch from `_execute_internal` into `Connection._execute_insert_internal(mut self, ins: InsertStmt) raises`, keeping `_execute_internal` concise while preserving `INSERT INTO ... SELECT`, column/default mapping, virtual table inserts, `auto_rowid` / explicit `rowid` handling, and `AFTER INSERT` triggers.

---

## 4. Verification & Test Results

- **Suite 28 (`tests/core/test_suite_28_blob.mojo`)**: **26 / 26** assertions passed.
- **Suite 29 (`tests/storage/test_suite_29_multipage_overflow.mojo`)**: **19 / 19** assertions passed (including 260-row multi-page table and 10 KB overflow BLOB disk round-trip).
- **Python `sqlite3` Parity**: `PRAGMA integrity_check` returned `'ok'` on `suite29_multipage.db`, and all 260 rows + 10 KB BLOB matched byte-for-byte.
- **Full Mojo Test Suite (`tests/run_all_test_suites.mojo`)**: **436 / 436** assertions passed across all 29 suites.
