---
type: walkthrough
title: "LeanSQL Phase 3 Walkthrough: Multi-Connection Concurrency, Cache Coherence & WAL Mode"
description: "Implementation walkthrough for Phase 3: file_change_counter cache coherence, -wal/-shm frame codecs, and PRAGMA journal_mode=WAL / wal_checkpoint."
tags:
  - mojo
  - sqlite
  - wal
  - concurrency
  - cache-coherence
  - walkthrough
version: "1.0"
last_updated: "2026-12-23"
status: completed
---

# LeanSQL Phase 3 Walkthrough: Multi-Connection Concurrency, Cache Coherence & WAL Mode

This document summarizes the implementation and verification of **Phase 3** (Multi-Connection Concurrency, Cache Coherence & WAL Mode).

---

## 1. WAL Frame & `-wal` / `-shm` Codecs (`src/vfs/journal.mojo`)

- Added `JOURNAL_MODE_WAL = 6`, `WAL_MAGIC_LE = 0x377F0682`, `WAL_HEADER_SIZE = 32`, and `WAL_FRAME_HEADER_SIZE = 24`.
- Added `WalFrame` struct (`pgno`, `db_size_after_commit`, `data`).
- Added `write_wal_file(db_path, page_size, frames)` to write the 32-byte WAL header, 24-byte frame headers, and page payloads to `<db_path>-wal`, and a 32-byte index header to `<db_path>-shm`.
- Added `read_wal_frames(db_path, page_size)` to read committed WAL frames from `<db_path>-wal`.

---

## 2. Cache Coherence & WAL Mode in `Connection` (`src/engine/connection.mojo`)

- Added `file_change_counter: UInt32` and `journal_mode: Int` fields to `Connection`.
- Added `_read_disk_change_counter()` (reads bytes `24..27` of the database header) and `_sync_if_stale()`, called at the start of `STMT_SELECT`, `_execute_insert_internal`, `STMT_UPDATE`, and `STMT_DELETE` so separate connections automatically reload when another connection commits.
- Updated `_save_to_disk()` to increment `file_change_counter` and write `-wal` / `-shm` files when `journal_mode == JOURNAL_MODE_WAL`.
- Updated `_load_from_disk()` to store `file_change_counter` and overlay committed `-wal` frames onto the loaded database buffer.
- Added `PRAGMA journal_mode` (getter/setter for `DELETE`, `PERSIST`, `TRUNCATE`, `MEMORY`, `OFF`, `WAL`) and `PRAGMA wal_checkpoint`.

---

## 3. Verification & Test Results

- **Suite 30 (`tests/vfs/test_suite_30_concurrency_wal.mojo`)**: **8 / 8** assertions passed (multi-connection cache coherence, interleaved writes, `PRAGMA journal_mode=WAL`, `-wal`/`-shm` creation, and `PRAGMA wal_checkpoint`).
- **Full Mojo Test Suite (`tests/run_all_test_suites.mojo`)**: **444 / 444** assertions passed across all 30 suites.
