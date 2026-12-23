""" Phase 4 Verification: DB-API 2.0 & SQLAlchemy Compatibility."""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
import leansql


class TestPhase4DBAPI(unittest.TestCase):
    def setUp(self):
        self.db_path = "phase4_dbapi_test.db"
        if os.path.exists(self.db_path):
            os.remove(self.db_path)
        self.con = leansql.connect(self.db_path)
        self.cur = self.con.cursor()

    def tearDown(self):
        self.cur.close()
        self.con.close()
        if os.path.exists(self.db_path):
            os.remove(self.db_path)

    def test_dbapi_module_attributes(self):
        self.assertEqual(leansql.apilevel, "2.0")
        self.assertEqual(leansql.paramstyle, "qmark")
        # Advertised SQLite dialect level: below 3.35 (no RETURNING) and 3.31 (no table_xinfo),
        # so clients such as SQLAlchemy only use features the engine implements.
        self.assertEqual(leansql.sqlite_version_info, (3, 30, 0))
        self.assertEqual(leansql.sqlite_version, "3.30.0")

    def test_native_bind_and_description(self):
        self.cur.execute("CREATE TABLE items (id INT, name TEXT, data BLOB, note TEXT)")
        raw = b"\x00\x89PNG\xff"
        self.cur.execute("INSERT INTO items VALUES (?, ?, ?, ?)", (1, "O'Reilly", raw, None))
        self.cur.execute("SELECT id, name, data, note FROM items WHERE id = ?", (1,))
        self.assertIsNotNone(self.cur.description)
        self.assertEqual([d[0] for d in self.cur.description], ["id", "name", "data", "note"])
        row = self.cur.fetchone()
        self.assertEqual(row, (1, "O'Reilly", raw, None))

    def test_sqlalchemy_crud_if_available(self):
        try:
            from sqlalchemy import create_engine, Column, Integer, String, LargeBinary
            from sqlalchemy.orm import declarative_base, Session
        except ImportError:
            self.skipTest("sqlalchemy not installed in environment")
            return

        Base = declarative_base()

        class UserAccount(Base):
            __tablename__ = "user_account"
            id = Column(Integer, primary_key=True)
            name = Column(String)
            avatar = Column(LargeBinary)

        engine = create_engine(f"sqlite:///{self.db_path}", module=leansql)
        Base.metadata.create_all(engine)
        with Session(engine) as session:
            u = UserAccount(id=1, name="Alice", avatar=b"\x01\x02\x03")
            session.add(u)
            session.commit()
            got = session.query(UserAccount).filter_by(id=1).first()
            self.assertIsNotNone(got)
            self.assertEqual(got.name, "Alice")
            self.assertEqual(got.avatar, b"\x01\x02\x03")


if __name__ == "__main__":
    unittest.main()
