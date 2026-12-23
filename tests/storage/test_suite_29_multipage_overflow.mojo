""" Phase 2 Verification: Multi-Page B-Tree & Overflow Page Persistence."""

from tests.harness import TestHarness
from src.vfs.vfs_os import VFS
from src.core.types import *
from src.engine.row import Value
from src.engine.connection import connect
from src.storage.btree_cell import (
    calc_table_leaf_local_size,
    encode_table_leaf_cell_with_overflow,
    decode_table_leaf_cell_with_overflow,
)
from src.ext.crypto import hex_encode



def _remove_db_files(path: String) raises:
    """ Starts each run from a fresh database (and drops any -wal/-shm left by a previous run)."""
    var vfs = VFS()
    for suffix in ["", "-wal", "-shm", "-leansql-tmp"]:
        if vfs.file_exists(path + suffix):
            vfs.delete_file(path + suffix)

def run_multipage_overflow_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 29: Multi-Page B-Tree & Overflow Pages    ===")
    print("=======================================================")

    # 1. calc_table_leaf_local_size
    h.assert_equal_int("mp-1.1a", calc_table_leaf_local_size(200, 4096), 200, "200 B fits locally in 4096 B page")
    h.assert_equal_int("mp-1.1b", calc_table_leaf_local_size(4061, 4096), 4061, "4061 B (X=4061) fits locally")
    var l_5000 = calc_table_leaf_local_size(5000, 4096)
    h.assert_true("mp-1.1c", l_5000 < 5000 and l_5000 >= 489, "5000 B overflows with valid local size")

    # 2. Overflow cell encode/decode round-trip (200 B, 5000 B, 20000 B)
    var sizes = List[Int]()
    sizes.append(200)
    sizes.append(5000)
    sizes.append(20000)

    for s_idx in range(len(sizes)):
        var sz = sizes[s_idx]
        var payload = List[UInt8](capacity=sz)
        for i in range(sz):
            payload.append(UInt8((i * 19 + 3) & 0xFF))
        var pages = List[List[UInt8]]()
        var root_p = List[UInt8](capacity=4096)
        for _ in range(4096):
            root_p.append(0)
        pages.append(root_p^)

        var enc = encode_table_leaf_cell_with_overflow(Int64(s_idx + 1), payload, 4096, 4096, pages)
        for b in range(len(enc)):
            pages[0][100 + b] = enc[b]

        # Flatten pages into a single buffer
        var flat = List[UInt8](capacity=len(pages) * 4096)
        for p_i in range(len(pages)):
            for b_i in range(4096):
                flat.append(pages[p_i][b_i])

        var dec = decode_table_leaf_cell_with_overflow(flat, 100, 4096, 4096)
        h.assert_equal_int("mp-2.1-" + String(sz) + "-len", len(dec.payload), sz, "Overflow round-trip length matches")
        h.assert_equal_int("mp-2.1-" + String(sz) + "-b0", Int(dec.payload[0]), Int(payload[0]), "Overflow byte 0 matches")
        h.assert_equal_int("mp-2.1-" + String(sz) + "-blast", Int(dec.payload[sz - 1]), Int(payload[sz - 1]), "Overflow last byte matches")

    # 3. Multi-page B-Tree + Overflow disk persistence (260 rows + 10 KB BLOB)
    var db_path = "suite29_multipage.db"
    _remove_db_files(db_path)
    var db = connect(db_path)
    _ = db.execute("CREATE TABLE items (id INT, label TEXT)")
    _ = db.execute("CREATE TABLE assets (id INT, data BLOB)")

    for i in range(1, 261):
        _ = db.execute("INSERT INTO items VALUES (" + String(i) + ", 'item_row_payload_" + String(i) + "_padding_text')")

    var big_blob = List[UInt8](capacity=10240)
    for i in range(10240):
        big_blob.append(UInt8((i * 29 + 5) & 0xFF))
    var big_hex = hex_encode(big_blob)
    _ = db.execute("INSERT INTO assets VALUES (1, X'" + big_hex + "')")
    db.commit()
    db.close()

    # Reopen and verify
    var db2 = connect(db_path)
    var c1 = db2.execute("SELECT COUNT(*) FROM items")
    var r1 = c1.fetchall()
    h.assert_equal_int("mp-3.1a", Int(r1[0].get_int(0)), 260, "Reopened multi-page table has 260 rows")

    var c2 = db2.execute("SELECT id, label FROM items WHERE id = 255")
    var r2 = c2.fetchall()
    h.assert_equal_int("mp-3.1b", len(r2), 1, "Found row 255 in multi-page table")
    h.assert_equal("mp-3.1c", r2[0].get_string(1), "item_row_payload_255_padding_text", "Row 255 text matches")

    var c3 = db2.execute("SELECT id, data FROM assets WHERE id = 1")
    var r3 = c3.fetchall()
    h.assert_equal_int("mp-3.2a", len(r3), 1, "Found overflow asset row")
    var got_blob = r3[0].get_blob(1)
    h.assert_equal_int("mp-3.2b", len(got_blob), 10240, "10 KB overflow BLOB length matches")
    h.assert_equal_int("mp-3.2c", Int(got_blob[0]), Int(big_blob[0]), "10 KB BLOB byte 0 matches")
    h.assert_equal_int("mp-3.2d", Int(got_blob[10239]), Int(big_blob[10239]), "10 KB BLOB last byte matches")
    db2.close()


def main() raises:
    var h = TestHarness("Suite 29: Multi-Page B-Tree & Overflow Pages")
    run_multipage_overflow_tests(h)
    h.summary()
