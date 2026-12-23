"""Low-level checks of the native module `_leansql` (the engine binding under leansql.py)."""

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, ROOT)


def main():
    print("=======================================================")
    print("=== Testing Python Native Extension: _leansql.so    ===")
    print("=======================================================")
    import leansql  # loads _leansql from the repo root or dist/
    native = leansql._native

    ver = native.version()
    print(f"  [PASS] _leansql.version() -> {ver}")
    assert "LeanSQL" in ver

    test_db = "leansql_py_test.db"
    if os.path.exists(test_db):
        os.remove(test_db)
    h = native.open(test_db)
    try:
        native.execute(h, "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT, score REAL)", [], [])
        for name, score in (("Alice", 95.5), ("Bob", 88.0), ("Charlie", 72.5)):
            cols, rows, changes, lastrowid, in_tx = native.execute(
                h, "INSERT INTO users (name, score) VALUES (?, ?)", [(3, name), (2, score)], []
            )
            assert changes == 1 and rows == [] and in_tx is False
        print(f"  [PASS] parameterized inserts -> lastrowid {lastrowid}")
        assert lastrowid == 3

        cols, rows, *_ = native.execute(h, "SELECT name, score FROM users ORDER BY score DESC", [], [])
        print(f"  [PASS] query -> {cols} {rows}")
        assert cols == ["name", "score"]
        assert rows == [("Alice", 95.5), ("Bob", 88.0), ("Charlie", 72.5)]

        parts = native.split("SELECT 1; SELECT ';'; ")
        assert parts == ["SELECT 1", "SELECT ';'"], parts
        print(f"  [PASS] split -> {parts}")
    finally:
        native.close(h)
        if os.path.exists(test_db):
            os.remove(test_db)

    print("\n--- Python Native Interoperability Tests: ALL PASSED ---")


if __name__ == "__main__":
    main()
