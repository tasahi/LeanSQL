"""Suite 34: Python DB-API 2.0 driver (`leansql`) — differential tests against `sqlite3`.

Each scenario runs the same operations against the standard library `sqlite3` module and
against `leansql`, and the observable results must match: rows, rowcount, lastrowid,
description, in_transaction and exception classes. The suite also proves `leansql` is backed
by the LeanSQL engine (the system SQLite library is never loaded), checks files written by
`leansql` with SQLite's integrity_check, and runs SQLAlchemy ORM CRUD when available.
"""

import decimal
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)
import leansql  # noqa: E402


def _outcome(fn):
    """Result of fn(), or the name of the DB-API exception class it raised."""
    try:
        return ("ok", fn())
    except (sqlite3.Error, leansql.Error, OverflowError) as exc:
        name = type(exc).__name__
        return ("error", name)


class Differential(unittest.TestCase):
    """Runs a scenario on both modules and compares the transcripts."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="leansql_dbapi_")

    def tearDown(self):
        for name in os.listdir(self.tmp):
            os.remove(os.path.join(self.tmp, name))
        os.rmdir(self.tmp)

    def both(self, scenario):
        results = {}
        for mod in (sqlite3, leansql):
            path = os.path.join(self.tmp, f"{mod.__name__}.db")
            log = []
            scenario(mod, path, log)
            results[mod.__name__] = log
        self.assertEqual(results["leansql"], results["sqlite3"])
        return results["leansql"]

    # -- parameter binding ------------------------------------------------------------------
    def test_parameter_binding(self):
        def scenario(mod, path, log):
            con = mod.connect(path)
            con.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b BLOB, c REAL, d INTEGER)")
            rows = [
                ("lit?", "it's ñandú ☃", 0.1),
                ("x", None, 1 / 3),
                ("y", b"\x00\xff\x10'", 1e300),
                ("z", True, -2.5),
            ]
            for a, b, c in rows:
                con.execute("INSERT INTO t (a, b, c) VALUES (?, ?, ?)", (a, b, c))
            con.execute("INSERT INTO t (a, d) VALUES (:name, :num)", {"num": 2 ** 63 - 1, "name": "named"})
            con.execute("INSERT INTO t (a, d) VALUES (?2, ?1)", (-(2 ** 63), "numbered"))
            con.execute("INSERT INTO t (a) VALUES ('?')")
            log.append(con.execute("SELECT id, a, b, c, d FROM t ORDER BY id").fetchall())
            log.append(con.execute("SELECT a FROM t WHERE a = ? AND id > ?", ("x", 0)).fetchall())
            log.append(_outcome(lambda: con.execute("SELECT ?, ?", (1,))))
            log.append(_outcome(lambda: con.execute("SELECT ?", (1, 2))))
            log.append(_outcome(lambda: con.execute("SELECT :a", {"b": 1})))
            log.append(_outcome(lambda: con.execute("SELECT ?", (object(),))))
            log.append(_outcome(lambda: con.execute("SELECT ?", (2 ** 64,))))
            con.commit()
            con.close()
        self.both(scenario)

    # -- transactions -----------------------------------------------------------------------
    def test_transactions(self):
        def scenario(mod, path, log):
            con = mod.connect(path)
            con.execute("CREATE TABLE t (v INTEGER)")
            log.append(con.in_transaction)            # DDL does not open a transaction
            con.execute("INSERT INTO t VALUES (1)")
            log.append(con.in_transaction)            # implicit BEGIN before DML
            con.rollback()
            log.append(con.execute("SELECT COUNT(*) FROM t").fetchone())
            con.execute("INSERT INTO t VALUES (2)")
            con.commit()
            log.append(con.in_transaction)
            with con:
                con.execute("INSERT INTO t VALUES (3)")
            log.append(con.in_transaction)
            try:
                with con:
                    con.execute("INSERT INTO t VALUES (4)")
                    raise KeyError("boom")
            except KeyError:
                pass
            log.append(con.execute("SELECT v FROM t ORDER BY v").fetchall())
            con.execute("INSERT INTO t VALUES (5)")
            con.close()                               # uncommitted work is discarded
            con = mod.connect(path)
            log.append(con.execute("SELECT v FROM t ORDER BY v").fetchall())
            con.isolation_level = None                # autocommit
            con.execute("INSERT INTO t VALUES (6)")
            log.append(con.in_transaction)
            con.close()
            con = mod.connect(path)
            log.append(con.execute("SELECT v FROM t ORDER BY v").fetchall())
            con.execute("INSERT INTO t VALUES (7)")
            con.isolation_level = None                # switching to autocommit commits
            log.append(con.in_transaction)
            con.close()
            con = mod.connect(path)
            log.append(con.execute("SELECT COUNT(*) FROM t").fetchone())
            con.close()
        self.both(scenario)

    # -- cursor attributes ------------------------------------------------------------------
    def test_rowcount_lastrowid_description(self):
        def scenario(mod, path, log):
            con = mod.connect(path)
            cur = con.cursor()
            log.append((cur.rowcount, cur.lastrowid, cur.description, cur.arraysize))
            cur.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
            log.append((cur.rowcount, cur.description))
            cur.execute("INSERT INTO t (v) VALUES ('a')")
            log.append((cur.rowcount, cur.lastrowid))
            cur.executemany("INSERT INTO t (v) VALUES (?)", [("b",), ("c",), ("d",)])
            log.append(cur.rowcount)
            cur.execute("UPDATE t SET v = v || '!' WHERE id > 1")
            log.append((cur.rowcount, cur.lastrowid))
            cur.execute("DELETE FROM t WHERE id = 4")
            log.append(cur.rowcount)
            cur.execute("SELECT id, v FROM t ORDER BY id")
            log.append((cur.rowcount, [d[0] for d in cur.description]))
            log.append(cur.fetchone())
            cur.arraysize = 2
            log.append(cur.fetchmany())
            log.append(cur.fetchall())
            log.append(cur.fetchone())
            log.append([r for r in con.execute("SELECT v FROM t ORDER BY id")])
            cur.execute("SELECT v FROM t WHERE id = 99")
            log.append(([d[0] for d in cur.description], cur.fetchall()))
            con.commit()
            con.close()
        self.both(scenario)

    # -- errors -----------------------------------------------------------------------------
    def test_error_classes(self):
        def scenario(mod, path, log):
            con = mod.connect(path)
            con.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, code TEXT NOT NULL UNIQUE)")
            con.execute("INSERT INTO t (code) VALUES ('a')")
            log.append(_outcome(lambda: con.execute("INSERT INTO t (code) VALUES ('a')")))
            log.append(_outcome(lambda: con.execute("INSERT INTO t (code) VALUES (NULL)")))
            log.append(_outcome(lambda: con.execute("INSERT INTO t (id, code) VALUES (1, 'b')")))
            log.append(_outcome(lambda: con.execute("SELECT * FROM missing")))
            log.append(_outcome(lambda: con.execute("SELEC 1")))
            log.append(_outcome(lambda: con.execute("SELECT 1; SELECT 2")))
            log.append(con.execute("SELECT COUNT(*) FROM t").fetchone())
            cur = con.cursor()
            cur.close()
            log.append(_outcome(lambda: cur.execute("SELECT 1")))
            con.close()
            log.append(_outcome(lambda: con.execute("SELECT 1")))
            log.append(_outcome(lambda: con.commit()))
        self.both(scenario)

    # -- executescript, Row ---------------------------------------------------------------------
    def test_executescript_and_row_factory(self):
        def scenario(mod, path, log):
            con = mod.connect(path)
            con.executescript("""
                CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT);
                CREATE TABLE audit (msg TEXT);
                CREATE TRIGGER item_ins AFTER INSERT ON item BEGIN
                    INSERT INTO audit VALUES ('added');
                END;
                INSERT INTO item (name) VALUES ('alpha');
                INSERT INTO item (name) VALUES ('beta; with semicolon');
            """)
            log.append(con.in_transaction)
            log.append(con.execute("SELECT name FROM item ORDER BY id").fetchall())
            log.append(con.execute("SELECT COUNT(*) FROM audit").fetchone())
            con.row_factory = mod.Row
            row = con.execute("SELECT id, name FROM item WHERE id = 1").fetchone()
            log.append((row["name"], row["ID"], row[0], row.keys(), len(row), tuple(row)))
            con.close()
        self.both(scenario)

    # -- quoting, converters, threads --------------------------------------------------------
    def test_quoting_converters_threads(self):
        def scenario(mod, path, log):
            mod.register_converter("dec", lambda b: decimal.Decimal(b.decode()))
            con = mod.connect(path, detect_types=mod.PARSE_COLNAMES)
            con.execute('CREATE TABLE "Order Items" ("order" INTEGER, "Group" TEXT, data BLOB)')
            con.execute('INSERT INTO "Order Items" VALUES (?, ?, ?)', (1, "g", memoryview(b"ab")))
            cur = con.execute('SELECT "order" AS "the order", "Group" g, data, \'1.50\' AS "price [dec]" FROM "Order Items" AS oi')
            log.append(([d[0] for d in cur.description], cur.fetchall()))
            log.append(_outcome(lambda: con.execute("SELECT 1 2 FROM \"Order Items\"")))
            errors = []

            def worker():
                try:
                    con.execute("SELECT 1")
                except mod.Error as exc:
                    errors.append(type(exc).__name__)

            th = threading.Thread(target=worker)
            th.start()
            th.join()
            log.append(errors)
            con.commit()
            con.close()
        self.both(scenario)


class EngineIdentity(unittest.TestCase):
    def test_backed_by_leansql_not_system_sqlite(self):
        """In a fresh interpreter that only imports leansql, no SQLite C library is loaded."""
        code = (
            "import sys; sys.path.insert(0, %r)\n"
            "import leansql\n"
            "con = leansql.connect(':memory:'); con.execute('CREATE TABLE t (a)'); con.close()\n"
            "maps = open('/proc/self/maps').read()\n"
            "print(leansql._native.__file__)\n"
            "print('libsqlite3' in maps)\n" % ROOT
        )
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
        native_path, sqlite_loaded = out.stdout.split()
        self.assertTrue(native_path.endswith("_leansql.so"))
        self.assertEqual(sqlite_loaded, "False")

    def test_legacy_module_name_is_an_alias(self):
        import leansqlean_driver
        self.assertIs(leansqlean_driver, leansql)


class FileCompatibility(unittest.TestCase):
    def test_leansql_file_passes_sqlite_integrity_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "compat.db")
            con = leansql.connect(path)
            con.execute("CREATE TABLE doc (id INTEGER PRIMARY KEY, title TEXT UNIQUE, body BLOB)")
            con.execute("CREATE INDEX doc_body ON doc (body)")
            con.executemany(
                "INSERT INTO doc (title, body) VALUES (?, ?)",
                [(f"título {i}", bytes(range(i % 256)) * 3) for i in range(300)],
            )
            con.commit()
            con.close()
            ref = sqlite3.connect(path)
            self.assertEqual(ref.execute("PRAGMA integrity_check").fetchone(), ("ok",))
            self.assertEqual(ref.execute("SELECT COUNT(*) FROM doc").fetchone(), (300,))
            self.assertEqual(ref.execute("SELECT body FROM doc WHERE title = 'título 5'").fetchone(), (bytes(range(5)) * 3,))
            ref.close()


class SQLAlchemyORM(unittest.TestCase):
    def test_orm_crud(self):
        try:
            from sqlalchemy import Column, Integer, LargeBinary, String, create_engine, select
            from sqlalchemy.orm import Session, declarative_base
        except ImportError:
            self.skipTest("sqlalchemy not installed")
        Base = declarative_base()

        class UserAccount(Base):
            __tablename__ = "user_account"
            id = Column(Integer, primary_key=True)
            name = Column(String(50), nullable=False, unique=True)
            avatar = Column(LargeBinary)

        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "orm.db")
            engine = create_engine(f"sqlite:///{path}", module=leansql)
            Base.metadata.create_all(engine)
            Base.metadata.create_all(engine)  # second call must see the existing table
            with Session(engine) as session:
                session.add_all([
                    UserAccount(name="Alice", avatar=b"\x01\x02\x03"),
                    UserAccount(name="Bob"),
                    UserAccount(name="Ñandú"),
                ])
                session.commit()
                alice = session.scalars(select(UserAccount).where(UserAccount.name == "Alice")).one()
                self.assertEqual(alice.avatar, b"\x01\x02\x03")
                alice.name = "Alice B."
                session.delete(session.scalars(select(UserAccount).where(UserAccount.name == "Bob")).one())
                session.commit()
                names = session.scalars(select(UserAccount.name).order_by(UserAccount.id)).all()
                self.assertEqual(names, ["Alice B.", "Ñandú"])
                session.add(UserAccount(name="Ñandú"))
                with self.assertRaises(Exception) as ctx:
                    session.commit()
                self.assertIn("IntegrityError", type(ctx.exception).__name__)
                session.rollback()
            engine.dispose()
            ref = sqlite3.connect(path)
            self.assertEqual(ref.execute("PRAGMA integrity_check").fetchone(), ("ok",))
            self.assertEqual(ref.execute("SELECT name FROM user_account ORDER BY id").fetchall(), [("Alice B.",), ("Ñandú",)])
            ref.close()


if __name__ == "__main__":
    print("=======================================================")
    print("=== Suite 34: Python DB-API Driver (vs sqlite3)     ===")
    print("=======================================================")
    unittest.main(verbosity=2)
