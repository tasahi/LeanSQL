""" Phase 3 Verification: Multi-Connection Concurrency, Cache Coherence & WAL Mode."""

from tests.harness import TestHarness
from src.engine.connection import connect
from src.vfs.vfs_os import VFS



def _remove_db_files(path: String) raises:
    """ Starts each run from a fresh database (and drops any -wal/-shm left by a previous run)."""
    var vfs = VFS()
    for suffix in ["", "-wal", "-shm", "-leansql-tmp"]:
        if vfs.file_exists(path + suffix):
            vfs.delete_file(path + suffix)

def run_concurrency_wal_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 30: Multi-Connection & WAL Mode           ===")
    print("=======================================================")

    var db_path = "suite30_concurrency.db"
    _remove_db_files(db_path)

    # 1. Two connections: con1 writes, con2 reads without reopening
    var con1 = connect(db_path)
    _ = con1.execute("CREATE TABLE log (id INT, msg TEXT)")
    _ = con1.execute("INSERT INTO log VALUES (1, 'from_con1')")

    var con2 = connect(db_path)
    var cur_init = con2.execute("SELECT COUNT(*) FROM log")
    var r_init = cur_init.fetchall()
    h.assert_equal_int("wal-1.1a", Int(r_init[0].get_int(0)), 1, "con2 sees initial 1 row")

    # con1 writes a new row; con2 should automatically sync via file_change_counter
    _ = con1.execute("INSERT INTO log VALUES (2, 'second_from_con1')")
    var cur_sync = con2.execute("SELECT COUNT(*) FROM log")
    var r_sync = cur_sync.fetchall()
    h.assert_equal_int("wal-1.1b", Int(r_sync[0].get_int(0)), 2, "con2 sees con1's new row without reopening")

    # 2. Interleaved write from con2; con1 sees it without losing its own writes
    _ = con2.execute("INSERT INTO log VALUES (3, 'from_con2')")
    var cur_c1 = con1.execute("SELECT COUNT(*) FROM log")
    var r_c1 = cur_c1.fetchall()
    h.assert_equal_int("wal-1.2a", Int(r_c1[0].get_int(0)), 3, "con1 sees all 3 rows after interleaved con2 write")

    # 3. PRAGMA journal_mode=WAL, -wal/-shm creation, and wal_checkpoint
    var cur_jm = con1.execute("PRAGMA journal_mode=WAL")
    var r_jm = cur_jm.fetchall()
    h.assert_equal("wal-2.1a", r_jm[0].get_string(0), "wal", "PRAGMA journal_mode=WAL returns 'wal'")

    _ = con1.execute("INSERT INTO log VALUES (4, 'wal_row')")
    var vfs = VFS()
    h.assert_true("wal-2.1b", vfs.file_exists(db_path + "-wal"), "-wal file created on WAL write")
    h.assert_true("wal-2.1c", vfs.file_exists(db_path + "-shm"), "-shm file created on WAL write")

    var cur_c2_wal = con2.execute("SELECT COUNT(*) FROM log")
    var r_c2_wal = cur_c2_wal.fetchall()
    h.assert_equal_int("wal-2.1d", Int(r_c2_wal[0].get_int(0)), 4, "con2 sees WAL-committed 4th row")

    var cur_ckpt = con1.execute("PRAGMA wal_checkpoint")
    var r_ckpt = cur_ckpt.fetchall()
    h.assert_equal_int("wal-2.1e", Int(r_ckpt[0].get_int(0)), 0, "PRAGMA wal_checkpoint returns busy=0")

    con1.close()
    con2.close()


def main() raises:
    var h = TestHarness("Suite 30: Multi-Connection & WAL Mode")
    run_concurrency_wal_tests(h)
    h.summary()
