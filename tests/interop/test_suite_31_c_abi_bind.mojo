""" Phase 4 Verification: Native C-ABI Parameter Binding & Column Metadata."""

from tests.harness import TestHarness
from src.core.types import *
from src.interop.c_api import (
    CDatabaseContext,
    CStatementContext,
    sqlite3_bind_null,
    sqlite3_bind_int64,
    sqlite3_bind_double,
    sqlite3_bind_text,
    sqlite3_bind_blob,
    sqlite3_column_name,
    sqlite3_column_blob,
    sqlite3_column_bytes,
    SQLITE_OK,
    SQLITE_ROW,
    SQLITE_NULL,
)


def run_c_abi_bind_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 31: C-ABI Bindings & Column Metadata      ===")
    print("=======================================================")

    var db = CDatabaseContext(":memory:")
    var s_crt = db.prepare("CREATE TABLE users (id INT, name TEXT, score REAL, avatar BLOB, note TEXT)")
    _ = s_crt.step()

    var s_ins = CStatementContext("INSERT INTO users VALUES (?, ?, ?, ?, ?)")
    var avatar = List[UInt8]()
    avatar.append(0x89)
    avatar.append(0x50)
    avatar.append(0x4E)
    avatar.append(0x47)

    h.assert_equal_int("bind-1.1a", sqlite3_bind_int64(s_ins, 1, 42), SQLITE_OK, "bind_int64 returns SQLITE_OK")
    h.assert_equal_int("bind-1.1b", sqlite3_bind_text(s_ins, 2, "O'Reilly"), SQLITE_OK, "bind_text with quote returns SQLITE_OK")
    h.assert_equal_int("bind-1.1c", sqlite3_bind_double(s_ins, 3, 98.5), SQLITE_OK, "bind_double returns SQLITE_OK")
    h.assert_equal_int("bind-1.1d", sqlite3_bind_blob(s_ins, 4, avatar), SQLITE_OK, "bind_blob returns SQLITE_OK")
    h.assert_equal_int("bind-1.1e", sqlite3_bind_null(s_ins, 5), SQLITE_OK, "bind_null returns SQLITE_OK")

    _ = db.execute_bound(s_ins)

    var s_sel = CStatementContext("SELECT id, name, score, avatar, note FROM users WHERE id = ?")
    _ = sqlite3_bind_int64(s_sel, 1, 42)
    _ = db.execute_bound(s_sel)

    h.assert_equal("bind-2.1a", sqlite3_column_name(s_sel, 0), "id", "column_name(0) == 'id'")
    h.assert_equal("bind-2.1b", sqlite3_column_name(s_sel, 1), "name", "column_name(1) == 'name'")
    h.assert_equal("bind-2.1c", sqlite3_column_name(s_sel, 3), "avatar", "column_name(3) == 'avatar'")

    h.assert_equal_int("bind-2.2a", s_sel.step(), SQLITE_ROW, "step returns SQLITE_ROW")
    h.assert_equal_int("bind-2.2b", Int(s_sel.column_int64(0)), 42, "bound id == 42")
    h.assert_equal("bind-2.2c", s_sel.column_text(1), "O'Reilly", "bound text with quote round-trips")
    h.assert_equal_float("bind-2.2d", s_sel.column_double(2), 98.5, 0.001, "bound double == 98.5")
    h.assert_equal_int("bind-2.2e", sqlite3_column_bytes(s_sel, 3), 4, "bound blob bytes == 4")
    h.assert_equal_int("bind-2.2f", Int(sqlite3_column_blob(s_sel, 3)[0]), 0x89, "bound blob[0] == 0x89")
    h.assert_equal_int("bind-2.2g", s_sel.column_type(4), SQLITE_NULL, "bound NULL has SQLITE_NULL")


def main() raises:
    var h = TestHarness("Suite 31: C-ABI Bindings & Column Metadata")
    run_c_abi_bind_tests(h)
    h.summary()
