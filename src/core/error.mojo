"""SQLite Error Validation and Exception Helpers."""

from src.core.types import *


def sqlite_errstr(rc: Int) -> String:
    """Returns a human-readable message for a SQLite result code."""
    if rc == SQLITE_OK:
        return "not an error"
    elif rc == SQLITE_ERROR:
        return "SQL logic error"
    elif rc == SQLITE_BUSY:
        return "database is locked"
    elif rc == SQLITE_CONSTRAINT:
        return "constraint failed"
    elif rc == SQLITE_MISMATCH:
        return "datatype mismatch"
    elif rc == SQLITE_MISUSE:
        return "bad parameter or other API misuse"
    elif rc == SQLITE_CANTOPEN:
        return "unable to open database file"
    elif rc == SQLITE_IOERR:
        return "disk I/O error"
    elif rc == SQLITE_CORRUPT:
        return "database disk image is malformed"
    elif rc == SQLITE_SCHEMA:
        return "database schema changed"
    elif rc == SQLITE_NOMEM:
        return "out of memory"
    elif rc == SQLITE_READONLY:
        return "attempt to write a readonly database"
    elif rc == SQLITE_NOTFOUND:
        return "unknown operation"
    return "SQLite error code " + String(rc)


def check_rc(rc: Int, db: C_Db) raises:
    """Verifies a return code. Raises an Error if rc is not OK, ROW, or DONE."""
    if rc != SQLITE_OK and rc != SQLITE_ROW and rc != SQLITE_DONE:
        var msg = sqlite_errstr(rc)
        raise Error("SQLite error (" + String(rc) + "): " + msg)


def check_rc_stmt(rc: Int, db: C_Db, sql: String) raises:
    """Verifies a statement preparation return code."""
    if rc != SQLITE_OK:
        var msg = sqlite_errstr(rc)
        raise Error("SQLite prepare error for [" + sql + "] (" + String(rc) + "): " + msg)
