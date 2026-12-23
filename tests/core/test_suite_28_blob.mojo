""" Phase 1 Verification: First-Class SQLITE_BLOB and X'...' Hex Literals."""

from tests.harness import TestHarness
from src.core.types import *
from src.engine.row import Value, Row
from src.engine.connection import connect
from src.storage.serial import get_serial_type, serial_type_len, encode_value, decode_value
from src.storage.record import encode_record, decode_record
from src.sql.tokenizer import tokenize_sql, TK_BLOB
from src.interop.c_api import CDatabaseContext, sqlite3_column_blob, sqlite3_column_bytes, sqlite3_bind_blob


def run_blob_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 28: SQLITE_BLOB & Hex Literals            ===")
    print("=======================================================")

    # 1. Value.of_blob & Row.get_blob
    var raw = List[UInt8]()
    raw.append(0x00)
    raw.append(0x4D)
    raw.append(0x6F)
    raw.append(0x6A)
    raw.append(0x6F)
    raw.append(0xFF)
    var v_blob = Value.of_blob(raw)
    h.assert_true("blob-1.1a", v_blob.is_blob(), "Value.of_blob has is_blob() == True")
    h.assert_equal_int("blob-1.1b", v_blob.type_tag, SQLITE_BLOB, "Value.of_blob type_tag is SQLITE_BLOB")
    h.assert_equal_int("blob-1.1c", len(v_blob.to_blob()), 6, "Value.to_blob length is 6")
    h.assert_equal("blob-1.1d", v_blob.repr_string(), "X'004d6f6a6fff'", "repr_string formats as X'...'")

    # 2. Record & Serial Type round-trips (empty, 218-byte VisualParams, 4096-byte multi-KB)
    var empty_blob = Value.of_blob(List[UInt8]())
    h.assert_equal_int("blob-2.1a", Int(get_serial_type(empty_blob)), 12, "Empty blob serial type is 12")

    var vp_bytes = List[UInt8]()
    for i in range(218):
        vp_bytes.append(UInt8((i * 37) & 0xFF))
    var big_bytes = List[UInt8]()
    for i in range(4096):
        big_bytes.append(UInt8((i * 13 + 7) & 0xFF))

    var rec_vals = List[Value]()
    rec_vals.append(empty_blob)
    rec_vals.append(Value.of_blob(vp_bytes))
    rec_vals.append(Value.of_blob(big_bytes))
    var encoded = encode_record(rec_vals)
    var decoded = decode_record(encoded)
    h.assert_equal_int("blob-2.2a", len(decoded), 3, "Decoded record has 3 values")
    h.assert_equal_int("blob-2.2b", len(decoded[0].blob_val), 0, "Empty blob round-trips")
    h.assert_equal_int("blob-2.2c", len(decoded[1].blob_val), 218, "218-byte VisualParams round-trips")
    h.assert_equal_int("blob-2.2d", Int(decoded[1].blob_val[0]), 0, "VisualParams byte 0 matches")
    h.assert_equal_int("blob-2.2e", Int(decoded[1].blob_val[217]), Int((217 * 37) & 0xFF), "VisualParams byte 217 matches")
    h.assert_equal_int("blob-2.2f", len(decoded[2].blob_val), 4096, "4096-byte multi-KB blob round-trips")
    h.assert_equal_int("blob-2.2g", Int(decoded[2].blob_val[4095]), Int((4095 * 13 + 7) & 0xFF), "4096-byte blob last byte matches")

    # 3. Tokenizer & SQL INSERT/SELECT with X'...' and x'...'
    var toks = tokenize_sql("SELECT X'4D6F6A6F', x'00ff'")
    h.assert_equal_int("blob-3.1a", toks[1].token_type, TK_BLOB, "X'...' tokenizes as TK_BLOB")
    h.assert_equal("blob-3.1b", toks[1].text, "4D6F6A6F", "X'...' text extracted")
    h.assert_equal_int("blob-3.1c", toks[3].token_type, TK_BLOB, "x'...' tokenizes as TK_BLOB")

    var db = connect(":memory:")
    _ = db.execute("CREATE TABLE assets (id INT, data BLOB)")
    _ = db.execute("INSERT INTO assets VALUES (1, X'004D6F6A6FFF')")
    _ = db.execute("INSERT INTO assets VALUES (2, x'deadbeef')")

    var cur = db.execute("SELECT id, data, typeof(data), length(data) FROM assets WHERE data = X'004D6F6A6FFF'")
    var rows = cur.fetchall()
    h.assert_equal_int("blob-3.2a", len(rows), 1, "WHERE BLOB = X'...' matches 1 row")
    h.assert_equal_int("blob-3.2b", Int(rows[0].get_int(0)), 1, "Matched row id is 1")
    h.assert_equal("blob-3.2c", rows[0].get_string(2), "blob", "typeof(data) is 'blob'")
    h.assert_equal_int("blob-3.2d", Int(rows[0].get_int(3)), 6, "length(data) is 6")
    var out_blob = rows[0].get_blob(1)
    h.assert_equal_int("blob-3.2e", len(out_blob), 6, "get_blob returns 6 bytes")
    h.assert_equal_int("blob-3.2f", Int(out_blob[0]), 0x00, "get_blob[0] == 0x00")
    h.assert_equal_int("blob-3.2g", Int(out_blob[5]), 0xFF, "get_blob[5] == 0xFF")
    db.close()

    # 4. C-ABI CStatementContext column_blob, column_bytes, bind_blob
    var cdb = CDatabaseContext(":memory:")
    _ = cdb.prepare("CREATE TABLE blobs (b BLOB)")
    _ = cdb.prepare("INSERT INTO blobs VALUES (X'CAFEBABE')")
    var cstmt = cdb.prepare("SELECT b FROM blobs")
    _ = cstmt.step()
    h.assert_equal_int("blob-4.1a", sqlite3_column_bytes(cstmt, 0), 4, "sqlite3_column_bytes returns 4")
    var cb = sqlite3_column_blob(cstmt, 0)
    h.assert_equal_int("blob-4.1b", len(cb), 4, "sqlite3_column_blob returns 4 bytes")
    h.assert_equal_int("blob-4.1c", Int(cb[0]), 0xCA, "sqlite3_column_blob[0] == 0xCA")
    var rc_bind = sqlite3_bind_blob(cstmt, 1, raw)
    h.assert_equal_int("blob-4.1d", rc_bind, SQLITE_OK, "sqlite3_bind_blob returns SQLITE_OK")


def main() raises:
    var h = TestHarness("Suite 28: SQLITE_BLOB & Hex Literals")
    run_blob_tests(h)
    h.summary()
