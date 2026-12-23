""" Suite 33: SQLite File Compatibility & Corruption Regression.

Every database LeanSQL writes is checked by the reference SQLite library (via Python's
`sqlite3`) with PRAGMA integrity_check, and the reverse direction (SQLite writes, LeanSQL
reads and writes back) is exercised too. Covers the corruption bugs found in the
post-roadmap gap review: lossy DDL rewrite, dropped indexes/views/triggers, close() writing
on read-only sessions, duplicate CREATE TABLE, uncommitted transactions persisted on close,
INTEGER PRIMARY KEY handling, constraint enforcement, UTF-8 text and hot-journal recovery.
"""

from std.python import Python, PythonObject
from tests.harness import TestHarness
from src.engine.row import Value
from src.engine.connection import connect, Connection
from src.vfs.vfs_os import VFS


def _remove_db_files(path: String) raises:
    var vfs = VFS()
    for suffix in ["", "-wal", "-shm", "-journal", "-leansql-tmp"]:
        if vfs.file_exists(path + suffix):
            vfs.delete_file(path + suffix)


def _error_of(mut db: Connection, sql: String) -> String:
    """ Runs `sql` and returns the error message, or "" if it succeeded."""
    try:
        _ = db.execute(sql)
    except e:
        return String(e)
    return ""


def _scalar(mut db: Connection, sql: String) raises -> String:
    var cur = db.execute(sql)
    var rows = cur.fetchall()
    if len(rows) == 0:
        return "<no rows>"
    return rows[0].get_string(0)


def _integrity(sqlite3: PythonObject, path: String) raises -> String:
    var c = sqlite3.connect(path)
    var res = String(c.execute("PRAGMA integrity_check").fetchone()[0])
    c.close()
    return res


def _py_scalar(sqlite3: PythonObject, path: String, sql: String) raises -> String:
    var c = sqlite3.connect(path)
    var res = String(c.execute(sql).fetchone()[0])
    c.close()
    return res


def _file_digest(path: String) raises -> String:
    var hashlib = Python.import_module("hashlib")
    var builtins = Python.import_module("builtins")
    var f = builtins.open(path, "rb")
    var digest = String(hashlib.md5(f.read()).hexdigest())
    f.close()
    return digest


def run_sqlite_file_compat_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 33: SQLite File Compatibility             ===")
    print("=======================================================")
    var sqlite3 = Python.import_module("sqlite3")

    # 1. Full schema round trip, verified by SQLite
    var path = "suite33_schema.db"
    _remove_db_files(path)
    var db = connect(path)
    _ = db.execute("CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE COLLATE NOCASE, qty INT CHECK (qty >= 0) DEFAULT 0, note VARCHAR(40), \"order\" INTEGER DEFAULT 1)")
    _ = db.execute("CREATE TABLE tag (name TEXT PRIMARY KEY, item_id INTEGER REFERENCES item (id) ON DELETE SET NULL)")
    _ = db.execute("CREATE INDEX item_qty ON item (qty DESC, note)")
    _ = db.execute("CREATE UNIQUE INDEX item_note ON item (note) WHERE note IS NOT NULL")
    _ = db.execute("CREATE INDEX item_order ON item (\"order\")")
    _ = db.execute("CREATE INDEX item_lower ON item (lower(code))")
    _ = db.execute("CREATE VIEW cheap AS SELECT id, code FROM item WHERE qty < 3")
    _ = db.execute("CREATE TABLE audit (msg TEXT)")
    _ = db.execute("CREATE TRIGGER item_ins AFTER INSERT ON item BEGIN INSERT INTO audit VALUES (NEW.code); END")
    _ = db.execute("BEGIN")
    for i in range(400):
        var pad = String()
        for _ in range((i % 9) * 150):
            pad += "x"
        var note = "NULL" if i % 4 == 0 else "'nota " + String(i) + " ñandú " + pad + "'"
        _ = db.execute("INSERT INTO item (code, qty, note, \"order\") VALUES ('c" + String(i) + "', " + String(i % 7) + ", " + note + ", " + String(i % 5) + ")")
    _ = db.execute("COMMIT")
    _ = db.execute("INSERT INTO tag VALUES ('red', 1)")
    _ = db.execute("PRAGMA user_version = 33")

    h.assert_true("compat-1.1a", _error_of(db, "CREATE TABLE item (a INT)").startswith("table item already exists"), "Duplicate CREATE TABLE is rejected")
    h.assert_equal("compat-1.1b", _error_of(db, "CREATE TABLE IF NOT EXISTS item (a INT)"), "", "CREATE TABLE IF NOT EXISTS is a no-op")
    h.assert_true("compat-1.1c", _error_of(db, "INSERT INTO item (code) VALUES ('C5')").startswith("UNIQUE constraint failed"), "UNIQUE COLLATE NOCASE enforced")
    h.assert_true("compat-1.1d", _error_of(db, "INSERT INTO item (code, qty) VALUES ('neg', -1)").startswith("CHECK constraint failed"), "CHECK constraint enforced")
    h.assert_true("compat-1.1e", _error_of(db, "INSERT INTO item (qty) VALUES (1)").startswith("NOT NULL constraint failed"), "NOT NULL enforced")
    h.assert_true("compat-1.1f", _error_of(db, "INSERT INTO item (id, code) VALUES (1, 'dup')").startswith("UNIQUE constraint failed"), "INTEGER PRIMARY KEY duplicate rejected")
    h.assert_true("compat-1.1g", _error_of(db, "INSERT INTO tag VALUES ('red', 2)").startswith("UNIQUE constraint failed"), "TEXT PRIMARY KEY duplicate rejected (not a rowid)")
    h.assert_equal("compat-1.1h", _scalar(db, "SELECT COUNT(*) FROM item"), "400", "Failed statements left no partial rows")
    _ = db.execute("ALTER TABLE item ADD COLUMN extra TEXT DEFAULT 'e'")
    _ = db.execute("ALTER TABLE item RENAME COLUMN note TO remark")
    db.close()

    h.assert_equal("compat-1.2a", _integrity(sqlite3, path), "ok", "SQLite integrity_check passes on LeanSQL-written schema")
    h.assert_equal("compat-1.2b", _py_scalar(sqlite3, path, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index'"), "6", "All indexes persisted (2 autoindexes + 4 explicit)")
    h.assert_equal("compat-1.2c", _py_scalar(sqlite3, path, "SELECT COUNT(*) FROM sqlite_master WHERE type IN ('view', 'trigger')"), "2", "View and trigger persisted")
    var pad150 = String()
    for _ in range(150):
        pad150 += "x"
    h.assert_equal("compat-1.2d", _py_scalar(sqlite3, path, "SELECT remark FROM item WHERE id = 2"), "nota 1 ñandú " + pad150, "UTF-8 text and renamed column round-trip")
    h.assert_equal("compat-1.2e", _py_scalar(sqlite3, path, "SELECT COUNT(*) FROM audit"), "400", "Trigger rows persisted")
    h.assert_equal("compat-1.2f", _py_scalar(sqlite3, path, "PRAGMA user_version"), "33", "user_version persisted in the header")
    h.assert_equal("compat-1.2g", _py_scalar(sqlite3, path, "SELECT seq FROM sqlite_sequence WHERE name = 'item'"), "400", "sqlite_sequence maintained for AUTOINCREMENT")
    h.assert_true("compat-1.2h", _py_scalar(sqlite3, path, "SELECT sql FROM sqlite_master WHERE name = 'item'").find("CHECK (qty >= 0)") >= 0, "Original DDL text preserved")

    var db2 = connect(path)
    h.assert_equal("compat-1.3a", _scalar(db2, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'view'"), "1", "View definition loaded on reopen")
    _ = db2.execute("INSERT INTO item (code) VALUES ('after-reopen')")
    h.assert_equal("compat-1.3b", _scalar(db2, "SELECT COUNT(*) FROM audit"), "401", "Trigger still fires after reopen")
    h.assert_equal("compat-1.3c", _scalar(db2, "SELECT extra FROM item WHERE id = 3"), "e", "ADD COLUMN default applies to old rows")
    db2.close()
    h.assert_equal("compat-1.3d", _integrity(sqlite3, path), "ok", "integrity_check still ok after reopen + write")

    # 2. Read-only sessions never modify the file; close() discards an open transaction
    var digest_before = _file_digest(path)
    var ro = connect(path)
    _ = _scalar(ro, "SELECT COUNT(*) FROM item")
    ro.close()
    h.assert_equal("compat-2.1a", _file_digest(path), digest_before, "SELECT-only session leaves the file byte-identical")
    var tx = connect(path)
    _ = tx.execute("BEGIN")
    _ = tx.execute("DELETE FROM item")
    _ = tx.execute("CREATE TABLE scratch (x)")
    tx.close()
    h.assert_equal("compat-2.1b", _file_digest(path), digest_before, "Uncommitted transaction is not written on close")
    var tx2 = connect(path)
    _ = tx2.execute("BEGIN")
    _ = tx2.execute("DELETE FROM item WHERE id > 10")
    _ = tx2.execute("ROLLBACK")
    h.assert_equal("compat-2.1c", _scalar(tx2, "SELECT COUNT(*) FROM item"), "401", "ROLLBACK restores rows")
    h.assert_true("compat-2.1d", _error_of(tx2, "SELECT * FROM scratch").startswith("no such table"), "Rolled-back DDL is gone")
    tx2.close()

    # 3. SQLite-written file: INTEGER PRIMARY KEY values, DROP TABLE, foreign writes
    var path3 = "suite33_sqlite_made.db"
    _remove_db_files(path3)
    var c = sqlite3.connect(path3)
    _ = c.execute("CREATE TABLE users (\n\tid INTEGER NOT NULL, \n\tname VARCHAR(255) NOT NULL, \n\tPRIMARY KEY (id)\n)")
    _ = c.execute("CREATE INDEX ix_users_name ON users (name)")
    _ = c.execute("CREATE TABLE junk (x)")
    _ = c.execute("INSERT INTO users (id, name) VALUES (7, 'seven'), (9, 'nine')")
    c.commit()
    c.close()
    var db3 = connect(path3)
    h.assert_equal("compat-3.1a", _scalar(db3, "SELECT id FROM users WHERE name = 'nine'"), "9", "INTEGER PRIMARY KEY read from the rowid")
    _ = db3.execute("INSERT INTO users (name) VALUES ('ten')")
    h.assert_equal("compat-3.1b", _scalar(db3, "SELECT id FROM users WHERE name = 'ten'"), "10", "New rowid continues after the max")
    _ = db3.execute("INSERT INTO users (name) VALUES ('eleven'), ('twelve')")
    h.assert_equal("compat-3.1d", _scalar(db3, "SELECT COUNT(*) FROM users"), "5", "Multi-row VALUES inserts every row")
    h.assert_true("compat-3.1e", _error_of(db3, "INSERT INTO users (id, name) VALUES (20, 'a'), (20, 'b')").startswith("UNIQUE constraint failed"), "Multi-row insert is atomic on conflict")
    h.assert_equal("compat-3.1f", _scalar(db3, "SELECT COUNT(*) FROM users"), "5", "No row of the failed multi-row insert was kept")
    _ = db3.execute("DROP TABLE junk")
    h.assert_true("compat-3.1c", _error_of(db3, "DROP TABLE junk").startswith("no such table"), "DROP TABLE removes the table")
    db3.close()
    h.assert_equal("compat-3.2a", _integrity(sqlite3, path3), "ok", "integrity_check ok after LeanSQL writes to SQLite file")
    h.assert_equal("compat-3.2b", _py_scalar(sqlite3, path3, "SELECT group_concat(id) FROM (SELECT id FROM users ORDER BY id)"), "7,9,10,11,12", "SQLite sees LeanSQL's rows")
    h.assert_equal("compat-3.2c", _py_scalar(sqlite3, path3, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'junk'"), "0", "Dropped table gone for SQLite")

    # 4. A file that is not a database is never overwritten
    var path4 = "suite33_not_a_db.txt"
    _remove_db_files(path4)
    var builtins = Python.import_module("builtins")
    var tf = builtins.open(path4, "w")
    _ = tf.write("this is not a database, it is a text file with more than one hundred bytes in it............")
    tf.close()
    var digest_txt = _file_digest(path4)
    var bad = connect(path4)
    h.assert_true("compat-4.1a", _error_of(bad, "CREATE TABLE t (a)").startswith("file is not a database"), "Non-database file refused")
    bad.close()
    h.assert_equal("compat-4.1b", _file_digest(path4), digest_txt, "Non-database file left untouched")

    # 5. Hot journal from a crashed SQLite writer is rolled back on open
    var path5 = "suite33_hot.db"
    _remove_db_files(path5)
    var c5 = sqlite3.connect(path5)
    _ = c5.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
    for _ in range(1500):
        _ = c5.execute("INSERT INTO t (v) VALUES ('orig')")
    c5.commit()
    c5.close()
    var subprocess = Python.import_module("subprocess")
    var sys = Python.import_module("sys")
    var crash = "import sqlite3, os\nc = sqlite3.connect('" + path5 + "')\nc.execute('PRAGMA cache_size=1')\nc.execute('BEGIN')\nc.execute(\"UPDATE t SET v = 'CRASHED'\")\nos._exit(0)\n"
    _ = subprocess.run(Python.list(sys.executable, "-c", crash))
    h.assert_true("compat-5.1a", VFS().file_exists(path5 + "-journal"), "Crash left a hot journal")
    var db5 = connect(path5)
    h.assert_equal("compat-5.1b", _scalar(db5, "SELECT COUNT(*) FROM t WHERE v = 'CRASHED'"), "0", "Hot journal rolled back by LeanSQL")
    db5.close()
    h.assert_equal("compat-5.1c", _integrity(sqlite3, path5), "ok", "integrity_check ok after LeanSQL recovery")

    for p in [path, path3, path4, path5]:
        _remove_db_files(p)
