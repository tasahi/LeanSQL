---
type: walkthrough
title: "LeanSQL Phase 4 Walkthrough: Full Python DB-API 2.0 & SQLAlchemy Compatibility"
description: "Implementation walkthrough for Phase 4: native sqlite3_bind_* C-ABI bindings, column metadata, DB-API 2.0 compliance, and SQLAlchemy pysqlite dialect support."
tags:
  - mojo
  - sqlite
  - dbapi
  - sqlalchemy
  - c-abi
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 4 Walkthrough: Full Python DB-API 2.0 & SQLAlchemy Compatibility

This document summarizes the implementation and verification of **Phase 4** (Full Python DB-API 2.0 & SQLAlchemy Compatibility).

---

## 1. Native `sqlite3_bind_*` & Column Metadata (`src/interop/c_api.mojo`, `include/leansql.h`, `src/engine/connection.mojo`)

- **`src/engine/connection.mojo`**: Updated `_substitute_params` to escape single quotes (`'` -> `''`) in `SQLITE_TEXT` and format `SQLITE_BLOB` via `repr_string()`.
- **`src/sql/tokenizer.mojo`**: Updated string literal scanning to unescape SQL-standard doubled quotes (`''` -> `'`).
- **`src/interop/c_api.mojo`**:
  - Replaced `bound_blobs` on `CStatementContext` with `bound_params: List[Value]`.
  - Added `bind_null`, `bind_int64`, `bind_double`, `bind_text`, `bind_blob`, `clear_bindings`, and `column_name` methods, plus module-level `sqlite3_bind_*` and `sqlite3_column_name` wrappers.
  - Added `CDatabaseContext.execute_bound(mut self, mut stmt: CStatementContext) raises -> Int`.
- **`include/leansql.h`**: Added C declarations for `sqlite3_bind_null`, `sqlite3_bind_int64`, `sqlite3_bind_double`, `sqlite3_bind_text`, and `sqlite3_clear_bindings`.

---

## 2. Python Extension & DB-API 2.0 / SQLAlchemy (`src/interop/py_export.mojo`, `leansql.py`, `leansqlean_driver.py`)

- **`src/interop/py_export.mojo`**: Added `leansql_fetch_all_with_meta` returning `(col_names, rows)` and registered `"fetch_all_with_meta"` in `PyInit_leansql`.
- **`leansql.py`**:
  - Added DB-API 2.0 module globals (`apilevel = "2.0"`, `threadsafety = 1`, `paramstyle = "qmark"`, `sqlite_version_info = (3, 45, 0)`, `Binary = bytes`, and standard DB-API exception hierarchy).
  - Replaced string-interpolated `?` substitution with native `sqlite3_bind_*` calls (`Cursor._bind_parameters`).
  - Added `Cursor.lastrowid`, `Cursor.arraysize`, `Cursor.fetchmany`, `Cursor.__iter__`, and `Connection` context manager / `isolation_level` / `in_transaction` / `create_function` support for SQLAlchemy's `pysqlite` dialect.
- **`leansqlean_driver.py`**: Added DB-API 2.0 module attributes, `cursor.description` population via `fetch_all_with_meta`, `lastrowid`, `arraysize`, and safe quote escaping.

---

## 3. Verification & Test Results

- **Suite 31 (`tests/interop/test_suite_31_c_abi_bind.mojo`)**: **15 / 15** assertions passed (native `sqlite3_bind_*`, `sqlite3_column_name`, quoted strings, `BLOB`, `NULL`).
- **Full Mojo Test Suite (`tests/run_all_test_suites.mojo`)**: **459 / 459** assertions passed across all 31 suites.
- **Python DB-API 2.0 & SQLAlchemy (`tests/interop/test_phase4_dbapi_sqlalchemy.py`)**: **3 / 3** tests passed, including `create_engine(..., module=leansql)` and `Session` ORM CRUD with `UserAccount`.
