""" Suite 35: Query-Side Semantics — rowid, views, CTE scoping, triggers, ALTER propagation.

Covers Gap 9 of the roadmap: `rowid`/`oid`/`_rowid_`, querying views (also in JOINs and after
reopen), CTEs that never leak into the schema or the file, per-row BEFORE/AFTER triggers with
OLD/NEW, WHEN and UPDATE OF, multi-statement trigger bodies, statement atomicity when a trigger
fails, and RENAME COLUMN reaching views and triggers. Files are checked with the reference
SQLite library.
"""

from std.python import Python, PythonObject
from tests.harness import TestHarness
from src.engine.connection import connect, Connection
from src.vfs.vfs_os import VFS


def _remove_db_files(path: String) raises:
    var vfs = VFS()
    for suffix in ["", "-wal", "-shm", "-journal", "-leansql-tmp"]:
        if vfs.file_exists(path + suffix):
            vfs.delete_file(path + suffix)


def _all(mut db: Connection, sql: String) raises -> String:
    """ All rows as 'v1,v2|v1,v2' for compact assertions."""
    var cur = db.execute(sql)
    var rows = cur.fetchall()
    var s = String()
    for r in range(len(rows)):
        if r > 0:
            s += "|"
        for c in range(len(rows[r].values)):
            if c > 0:
                s += ","
            s += rows[r].get_string(c)
    return s


def _error_of(mut db: Connection, sql: String) -> String:
    try:
        _ = db.execute(sql)
    except e:
        return String(e)
    return ""


def _py_scalar(sqlite3: PythonObject, path: String, sql: String) raises -> String:
    var c = sqlite3.connect(path)
    var res = String(c.execute(sql).fetchone()[0])
    c.close()
    return res


def run_query_semantics_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 35: rowid, Views, CTEs & Triggers         ===")
    print("=======================================================")
    var sqlite3 = Python.import_module("sqlite3")
    var path = "suite35_semantics.db"
    _remove_db_files(path)
    var db = connect(path)
    _ = db.execute("CREATE TABLE t (a TEXT, n INT)")
    _ = db.execute("INSERT INTO t VALUES ('x', 1), ('y', 2), ('z', 3)")

    # 1. rowid and its aliases
    h.assert_equal("sem-1.1a", _all(db, "SELECT rowid, oid, _rowid_, a FROM t WHERE rowid > 1"), "2,2,2,y|3,3,3,z", "rowid/oid/_rowid_ readable and filterable")
    h.assert_equal("sem-1.1b", _all(db, "SELECT * FROM t WHERE rowid = 1"), "x,1", "SELECT * hides rowid")
    _ = db.execute("UPDATE t SET n = n * 10 WHERE rowid = 3")
    _ = db.execute("DELETE FROM t WHERE oid = 1")
    h.assert_equal("sem-1.1c", _all(db, "SELECT rowid, * FROM t"), "2,y,2|3,z,30", "rowid in UPDATE/DELETE and mixed with *")

    # 2. CTEs are scoped to their query
    h.assert_equal("sem-2.1a", _all(db, "WITH c AS (SELECT a FROM t) SELECT * FROM c"), "y|z", "CTE query")
    h.assert_equal("sem-2.1b", _all(db, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'c'"), "0", "CTE does not leak into the schema")
    h.assert_equal("sem-2.1c", _error_of(db, "CREATE TABLE c (x)"), "", "CTE name is free afterwards")

    # 3. Views
    _ = db.execute("CREATE VIEW v(name, num) AS SELECT a, n FROM t WHERE n > 1")
    _ = db.execute("CREATE VIEW vv AS SELECT name FROM v")
    h.assert_equal("sem-3.1a", _all(db, "SELECT * FROM v ORDER BY num DESC"), "z,30|y,2", "View with column list")
    h.assert_equal("sem-3.1b", _all(db, "SELECT * FROM vv"), "y|z", "View over a view")
    h.assert_equal("sem-3.1c", _all(db, "SELECT t.a, v.num FROM t JOIN v ON t.a = v.name ORDER BY v.num"), "y,2|z,30", "View in a JOIN")

    # 4. Triggers
    _ = db.execute("CREATE TABLE log (m TEXT)")
    _ = db.execute("CREATE TRIGGER tu AFTER UPDATE OF n ON t WHEN NEW.n > 100 BEGIN INSERT INTO log VALUES (OLD.a || ':' || OLD.n || '->' || NEW.n); INSERT INTO log VALUES ('second'); END")
    _ = db.execute("CREATE TRIGGER tb BEFORE INSERT ON t BEGIN INSERT INTO log VALUES ('before ' || NEW.a); END")
    _ = db.execute("CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO log VALUES ('deleted ' || OLD.a || ' ' || OLD.rowid); END")
    _ = db.execute("UPDATE t SET n = n * 10")
    _ = db.execute("UPDATE t SET a = a || '!'")
    _ = db.execute("INSERT INTO t VALUES ('w', 5)")
    _ = db.execute("DELETE FROM t WHERE a = 'w'")
    h.assert_equal("sem-4.1a", _all(db, "SELECT m FROM log ORDER BY rowid"), "z:30->300|second|before w|deleted w 4", "Per-row OLD/NEW, WHEN, UPDATE OF, BEFORE, multi-statement body")
    h.assert_true("sem-4.1b", _error_of(db, "CREATE TRIGGER bad AFTER INSERT ON t BEGIN INSRT INTO log VALUES (1); END").find("syntax error") >= 0, "Malformed trigger body rejected at CREATE")
    _ = db.execute("CREATE TRIGGER fail AFTER INSERT ON t BEGIN INSERT INTO log VALUES ('partial'); INSERT INTO nowhere VALUES (1); END")
    h.assert_true("sem-4.1c", _error_of(db, "INSERT INTO t VALUES ('q', 9)").startswith("no such table"), "Failing trigger fails the statement")
    h.assert_equal("sem-4.1d", _all(db, "SELECT COUNT(*) FROM log WHERE m = 'partial' OR m = 'before q'"), "0", "Trigger effects undone with the statement")
    h.assert_equal("sem-4.1e", _all(db, "SELECT COUNT(*) FROM t WHERE a = 'q'"), "0", "Row of the failed statement not inserted")
    _ = db.execute("DROP TRIGGER fail")
    h.assert_true("sem-4.1f", _error_of(db, "CREATE TRIGGER tv AFTER INSERT ON v BEGIN SELECT 1; END").startswith("cannot create trigger on view"), "Triggers on views rejected")

    # 5. RENAME COLUMN reaches views and triggers
    _ = db.execute("ALTER TABLE t RENAME COLUMN n TO num")
    h.assert_equal("sem-5.1a", _all(db, "SELECT * FROM v ORDER BY num"), "y!,20|z!,300", "View follows renamed column")
    _ = db.execute("UPDATE t SET num = 5000 WHERE a = 'z!'")
    h.assert_equal("sem-5.1b", _all(db, "SELECT m FROM log ORDER BY rowid DESC LIMIT 2"), "second|z!:300->5000", "Trigger follows renamed column")
    db.close()

    # 6. Everything survives reopen, and SQLite agrees
    var db2 = connect(path)
    _ = db2.execute("INSERT INTO t VALUES ('r', 1)")
    h.assert_equal("sem-6.1a", _all(db2, "SELECT m FROM log ORDER BY rowid DESC LIMIT 1"), "before r", "Triggers fire after reopen")
    h.assert_equal("sem-6.1b", _all(db2, "SELECT name FROM vv ORDER BY name"), "y!|z!", "Views query after reopen")
    db2.close()
    var check = sqlite3.connect(path)
    h.assert_equal("sem-6.2a", String(check.execute("PRAGMA integrity_check").fetchone()[0]), "ok", "SQLite integrity_check ok")
    check.close()
    h.assert_equal("sem-6.2b", _py_scalar(sqlite3, path, "SELECT group_concat(name) FROM (SELECT name FROM vv ORDER BY name)"), "y!,z!", "SQLite runs the stored view")
    h.assert_equal("sem-6.2c", _py_scalar(sqlite3, path, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'c' AND type = 'table'"), "1", "Only the real table c exists (no CTE leftovers)")
    _remove_db_files(path)
