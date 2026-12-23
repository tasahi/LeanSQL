"""LeanSQL DB-API 2.0 driver: a drop-in replacement for the standard `sqlite3` module.

Backed by the pure-Mojo LeanSQL engine through the native extension `_leansql.so`
(build it with `bash scripts/build_package.sh --shared-lib`). There is no fallback to the
system SQLite library: if the native module is missing, importing this module fails.

    import leansql as sqlite3
    con = sqlite3.connect("app.db")
    con.execute("INSERT INTO t VALUES (?, ?)", (1, "x"))
    con.commit()

Behaviour follows `sqlite3` with its default (legacy) transaction control: an implicit
BEGIN is issued before INSERT/UPDATE/DELETE/REPLACE, `commit()`/`rollback()` end it,
`with con:` commits or rolls back (without closing), and `isolation_level = None` means
autocommit. Parameters are bound natively by the engine (never spliced into SQL text).

Not supported: user-defined SQL functions/aggregates/collations written in Python
(`create_function` is accepted for compatibility but the function is not callable from
SQL), `detect_types=PARSE_DECLTYPES`, `backup()`, `blobopen()` and `iterdump()`.
"""

import datetime
import importlib.util
import os
import re
import threading
import time
from collections.abc import Mapping

__all__ = [
    "connect", "Connection", "Cursor", "Row",
    "Warning", "Error", "InterfaceError", "DatabaseError", "DataError", "OperationalError",
    "IntegrityError", "InternalError", "ProgrammingError", "NotSupportedError",
    "register_adapter", "register_converter", "complete_statement",
    "apilevel", "threadsafety", "paramstyle", "sqlite_version", "sqlite_version_info",
    "PARSE_DECLTYPES", "PARSE_COLNAMES", "Binary", "Date", "Time", "Timestamp",
    "DateFromTicks", "TimeFromTicks", "TimestampFromTicks", "LEGACY_TRANSACTION_CONTROL",
]


def _load_native():
    try:
        import _leansql  # type: ignore[import-not-found]
        return _leansql
    except ImportError:
        pass
    here = os.path.dirname(os.path.abspath(__file__))
    for candidate in (os.path.join(here, "_leansql.so"), os.path.join(here, "dist", "_leansql.so")):
        if os.path.exists(candidate):
            spec = importlib.util.spec_from_file_location("_leansql", candidate)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            return module
    raise ImportError(
        "LeanSQL native module '_leansql' not found. Build it with "
        "'bash scripts/build_package.sh --shared-lib' or "
        "'mojo build --emit shared-lib -I . src/interop/py_export.mojo -o _leansql.so'."
    )


_native = _load_native()

# --- DB-API module globals -------------------------------------------------------------
apilevel = "2.0"
threadsafety = 1  # threads may share the module, not connections
paramstyle = "qmark"
# The SQLite dialect level LeanSQL implements. Kept below 3.35 / 3.31 because the engine does
# not support RETURNING or PRAGMA table_xinfo, which clients (e.g. SQLAlchemy) enable by version.
sqlite_version = "3.30.0"
sqlite_version_info = (3, 30, 0)
version = "2.6.0"
version_info = (2, 6, 0)
leansql_version = _native.version()

PARSE_DECLTYPES = 1
PARSE_COLNAMES = 2
LEGACY_TRANSACTION_CONTROL = -1

SQLITE_OK = 0
SQLITE_ERROR = 1
SQLITE_BUSY = 5
SQLITE_READONLY = 8
SQLITE_CONSTRAINT = 19
SQLITE_MISMATCH = 20
SQLITE_MISUSE = 21
SQLITE_NOTADB = 26

Binary = memoryview
Date = datetime.date
Time = datetime.time
Timestamp = datetime.datetime


def DateFromTicks(ticks):
    return Date(*time.localtime(ticks)[:3])


def TimeFromTicks(ticks):
    return Time(*time.localtime(ticks)[3:6])


def TimestampFromTicks(ticks):
    return Timestamp(*time.localtime(ticks)[:6])


# --- Exceptions (same hierarchy as sqlite3) ---------------------------------------------
class Warning(Exception):  # noqa: A001 - DB-API name
    pass


class Error(Exception):
    sqlite_errorcode = SQLITE_ERROR
    sqlite_errorname = "SQLITE_ERROR"


class InterfaceError(Error):
    pass


class DatabaseError(Error):
    pass


class DataError(DatabaseError):
    pass


class OperationalError(DatabaseError):
    pass


class IntegrityError(DatabaseError):
    pass


class InternalError(DatabaseError):
    pass


class ProgrammingError(DatabaseError):
    pass


class NotSupportedError(DatabaseError):
    pass


def _translate(exc):
    """Maps an engine error message to the sqlite3 exception class and error code."""
    msg = str(exc)
    if msg.startswith(("Incorrect number of bindings", "You did not supply a value", "Binding ")) or \
            msg.startswith("Cannot operate on a closed database"):
        cls, code, name = ProgrammingError, SQLITE_MISUSE, "SQLITE_MISUSE"
    elif "constraint failed" in msg:
        cls, code, name = IntegrityError, SQLITE_CONSTRAINT, "SQLITE_CONSTRAINT"
    elif msg.startswith("datatype mismatch"):
        cls, code, name = IntegrityError, SQLITE_MISMATCH, "SQLITE_MISMATCH"
    elif msg.startswith("file is not a database"):
        cls, code, name = DatabaseError, SQLITE_NOTADB, "SQLITE_NOTADB"
    elif msg.startswith("database is locked"):
        cls, code, name = OperationalError, SQLITE_BUSY, "SQLITE_BUSY"
    elif msg.startswith("attempt to write a readonly database"):
        cls, code, name = OperationalError, SQLITE_READONLY, "SQLITE_READONLY"
    else:
        cls, code, name = OperationalError, SQLITE_ERROR, "SQLITE_ERROR"
    err = cls(msg)
    err.sqlite_errorcode = code
    err.sqlite_errorname = name
    return err


# --- Adapters / converters --------------------------------------------------------------
adapters = {}
converters = {}


def register_adapter(type_, adapter):
    adapters[type_] = adapter


def register_converter(typename, converter):
    converters[typename.upper()] = converter


register_adapter(datetime.date, lambda d: d.isoformat())
register_adapter(datetime.datetime, lambda d: d.isoformat(" "))

_INT64_MIN = -(2 ** 63)
_INT64_MAX = 2 ** 63 - 1


def _encode_param(index, value):
    """(type_tag, value) pair understood by the native module."""
    if value is not None and type(value) not in (int, float, str, bytes, bool) and type(value) in adapters:
        value = adapters[type(value)](value)
    if value is None:
        return (5, None)
    if isinstance(value, bool) or isinstance(value, int):
        v = int(value)
        if v < _INT64_MIN or v > _INT64_MAX:
            raise OverflowError("Python int too large to convert to SQLite INTEGER")
        return (1, v)
    if isinstance(value, float):
        return (2, value)
    if isinstance(value, str):
        return (3, value)
    if isinstance(value, (bytes, bytearray, memoryview)):
        return (4, bytes(value).hex())
    raise ProgrammingError(
        f"Error binding parameter {index}: type '{type(value).__name__}' is not supported"
    )


def _encode_params(parameters):
    if parameters is None:
        return [], []
    if isinstance(parameters, Mapping):
        names = list(parameters.keys())
        return [_encode_param(n, parameters[n]) for n in names], [str(n) for n in names]
    if isinstance(parameters, (str, bytes)):
        raise ProgrammingError("parameters are of unsupported type")
    try:
        seq = list(parameters)
    except TypeError:
        raise ProgrammingError("parameters are of unsupported type") from None
    return [_encode_param(i + 1, v) for i, v in enumerate(seq)], []


_LEADING = re.compile(r"\A(?:\s+|--[^\n]*(?:\n|\Z)|/\*.*?\*/)*", re.S)
_KEYWORD = re.compile(r"[A-Za-z]+")


def _first_keyword(sql):
    m = _KEYWORD.match(sql, _LEADING.match(sql).end())
    return m.group(0).upper() if m else ""


_DML = ("INSERT", "UPDATE", "DELETE", "REPLACE")


def complete_statement(statement):
    """True if `statement` holds at least one complete SQL statement (ends with ';')."""
    try:
        parts = _native.split(statement)
    except Exception:
        return False
    return bool(parts) and statement.rstrip().endswith(";")


# --- Row ----------------------------------------------------------------------------------
class Row:
    """sqlite3.Row: access columns by index or (case-insensitive) name."""

    __slots__ = ("_names", "_values")

    def __init__(self, cursor, values):
        self._names = [d[0] for d in (cursor.description or ())]
        self._values = tuple(values)

    def keys(self):
        return list(self._names)

    def __getitem__(self, key):
        if isinstance(key, str):
            lk = key.lower()
            for i, n in enumerate(self._names):
                if n.lower() == lk:
                    return self._values[i]
            raise IndexError("No item with that key")
        return self._values[key]

    def __len__(self):
        return len(self._values)

    def __iter__(self):
        return iter(self._values)

    def __eq__(self, other):
        if not isinstance(other, Row):
            return NotImplemented
        return self._names == other._names and self._values == other._values

    def __hash__(self):
        return hash((tuple(self._names), self._values))

    def __repr__(self):
        return f"<leansql.Row {dict(zip(self._names, self._values))!r}>"


# --- Cursor -------------------------------------------------------------------------------
class Cursor:
    def __init__(self, connection):
        if not isinstance(connection, Connection):
            raise TypeError("Cursor needs a Connection")
        self.connection = connection
        self.description = None
        self.rowcount = -1
        self.lastrowid = None
        self.arraysize = 1
        self.row_factory = connection.row_factory
        self._rows = []
        self._pos = 0
        self._closed = False

    def _check(self):
        if self._closed:
            raise ProgrammingError("Cannot operate on a closed cursor.")
        self.connection._check()

    def _run(self, sql, parameters, *, implicit_begin=True):
        """Executes one statement; returns (rows, changes, lastrowid) and sets description."""
        con = self.connection
        keyword = _first_keyword(sql)
        if implicit_begin and keyword in _DML and con.isolation_level is not None and not con.in_transaction:
            level = con.isolation_level.upper() if con.isolation_level else ""
            con._raw("BEGIN " + level if level else "BEGIN")
        params, names = _encode_params(parameters)
        try:
            cols, rows, changes, lastrowid, _ = _native.execute(con._handle, sql, params, names)
        except Error:
            raise
        except Exception as exc:
            raise _translate(exc) from None
        if cols:
            colnames = list(cols)
            if con.detect_types & PARSE_COLNAMES:
                rows, colnames = _convert_colnames(rows, colnames)
            self.description = tuple((c, None, None, None, None, None, None) for c in colnames)
        else:
            self.description = None
        return rows, changes, lastrowid, keyword

    def execute(self, sql, parameters=()):
        self._check()
        if not isinstance(sql, str):
            raise TypeError("execute() argument 1 must be str")
        try:
            statements = _native.split(sql)
        except Exception as exc:
            raise _translate(exc) from None
        if len(statements) > 1:
            raise ProgrammingError("You can only execute one statement at a time.")
        self._rows, self._pos = [], 0
        self.rowcount = -1
        if not statements:
            self.description = None
            return self
        rows, changes, lastrowid, keyword = self._run(statements[0], parameters)
        self._rows = rows
        if keyword in _DML:
            self.rowcount = changes
        if keyword in ("INSERT", "REPLACE"):
            self.lastrowid = lastrowid
        return self

    def executemany(self, sql, seq_of_parameters):
        self._check()
        statements = _native.split(sql)
        if len(statements) > 1:
            raise ProgrammingError("You can only execute one statement at a time.")
        self._rows, self._pos = [], 0
        self.rowcount = -1
        if not statements:
            return self
        total = 0
        is_dml = _first_keyword(statements[0]) in _DML
        for params in seq_of_parameters:
            rows, changes, lastrowid, keyword = self._run(statements[0], params)
            if rows:
                raise ProgrammingError("executemany() can only execute DML statements.")
            total += changes if is_dml else 0
            if keyword in ("INSERT", "REPLACE"):
                self.lastrowid = lastrowid
        self.rowcount = total if is_dml else -1
        return self

    def executescript(self, sql_script):
        self._check()
        con = self.connection
        if con.in_transaction:
            con.commit()
        try:
            statements = _native.split(sql_script)
        except Exception as exc:
            raise _translate(exc) from None
        for stmt in statements:
            self._run(stmt, None, implicit_begin=False)
        self._rows, self._pos = [], 0
        self.description = None
        return self

    def _make_row(self, values):
        factory = self.row_factory
        if factory is None:
            return values
        return factory(self, values)

    def fetchone(self):
        self._check()
        if self._pos >= len(self._rows):
            return None
        values = self._rows[self._pos]
        self._pos += 1
        return self._make_row(values)

    def fetchmany(self, size=None):
        n = self.arraysize if size is None else size
        out = []
        for _ in range(n):
            row = self.fetchone()
            if row is None:
                break
            out.append(row)
        return out

    def fetchall(self):
        self._check()
        out = [self._make_row(v) for v in self._rows[self._pos:]]
        self._pos = len(self._rows)
        return out

    def __iter__(self):
        return self

    def __next__(self):
        row = self.fetchone()
        if row is None:
            raise StopIteration
        return row

    def setinputsizes(self, sizes):
        pass

    def setoutputsize(self, size, column=None):
        pass

    def close(self):
        self._closed = True
        self._rows = []


def _convert_colnames(rows, colnames):
    """PARSE_COLNAMES: a column named 'x [type]' is converted with the 'type' converter."""
    names, convs = [], []
    for name in colnames:
        m = re.match(r"^(.*?)\s*\[([^\]]+)\]\s*$", name)
        if m:
            names.append(m.group(1))
            convs.append(converters.get(m.group(2).upper()))
        else:
            names.append(name)
            convs.append(None)
    if not any(convs):
        return rows, names
    out = []
    for row in rows:
        vals = list(row)
        for i, conv in enumerate(convs):
            if conv is not None and vals[i] is not None:
                raw = vals[i]
                if isinstance(raw, str):
                    raw = raw.encode("utf-8")
                elif not isinstance(raw, bytes):
                    raw = str(raw).encode("utf-8")
                vals[i] = conv(raw)
        out.append(tuple(vals))
    return out, names


# --- Connection ---------------------------------------------------------------------------
class Connection:
    Warning = Warning
    Error = Error
    InterfaceError = InterfaceError
    DatabaseError = DatabaseError
    DataError = DataError
    OperationalError = OperationalError
    IntegrityError = IntegrityError
    InternalError = InternalError
    ProgrammingError = ProgrammingError
    NotSupportedError = NotSupportedError

    def __init__(self, database, timeout=5.0, detect_types=0, isolation_level="",
                 check_same_thread=True, factory=None, cached_statements=128, uri=False,
                 autocommit=LEGACY_TRANSACTION_CONTROL):
        if detect_types & PARSE_DECLTYPES:
            raise NotSupportedError("detect_types=PARSE_DECLTYPES is not supported by LeanSQL")
        if autocommit is not LEGACY_TRANSACTION_CONTROL and autocommit != LEGACY_TRANSACTION_CONTROL:
            raise NotSupportedError("only legacy transaction control (isolation_level) is supported")
        path = os.fspath(database)
        if isinstance(path, bytes):
            path = path.decode("utf-8")
        if uri:
            path = _path_from_uri(path)
        self.database = path
        self.detect_types = detect_types
        self.row_factory = None
        self.text_factory = str
        self._isolation_level = None
        self.isolation_level = isolation_level
        self._check_same_thread = check_same_thread
        self._thread = threading.get_ident()
        self._functions = {}
        try:
            self._handle = _native.open(path)
        except Exception as exc:
            raise _translate(exc) from None

    # -- state
    def _check(self):
        if not self._handle:
            raise ProgrammingError("Cannot operate on a closed database.")
        if self._check_same_thread and threading.get_ident() != self._thread:
            raise ProgrammingError(
                "SQLite objects created in a thread can only be used in that same thread."
            )

    def _raw(self, sql):
        try:
            _native.execute(self._handle, sql, [], [])
        except Exception as exc:
            raise _translate(exc) from None

    @property
    def isolation_level(self):
        return self._isolation_level

    @isolation_level.setter
    def isolation_level(self, value):
        if value is not None:
            if not isinstance(value, str):
                raise TypeError("isolation_level must be str or None")
            if value.upper() not in ("", "DEFERRED", "IMMEDIATE", "EXCLUSIVE"):
                raise ValueError("isolation_level string must be '', 'DEFERRED', 'IMMEDIATE', or 'EXCLUSIVE'")
        if value is None and getattr(self, "_handle", None) and self.in_transaction:
            self.commit()  # switching to autocommit ends the open transaction
        self._isolation_level = value

    @property
    def in_transaction(self):
        self._check()
        return bool(_native.in_transaction(self._handle))

    @property
    def total_changes(self):
        self._check()
        return int(_native.total_changes(self._handle))

    # -- statements
    def cursor(self, factory=None):
        self._check()
        cur = (factory or Cursor)(self)
        return cur

    def execute(self, sql, parameters=()):
        return self.cursor().execute(sql, parameters)

    def executemany(self, sql, seq_of_parameters):
        return self.cursor().executemany(sql, seq_of_parameters)

    def executescript(self, sql_script):
        return self.cursor().executescript(sql_script)

    def commit(self):
        self._check()
        try:
            _native.commit(self._handle)
        except Exception as exc:
            raise _translate(exc) from None

    def rollback(self):
        self._check()
        try:
            _native.rollback(self._handle)
        except Exception as exc:
            raise _translate(exc) from None

    def close(self):
        """Closes the connection; an uncommitted transaction is rolled back (as in sqlite3)."""
        handle = getattr(self, "_handle", 0)
        if handle:
            self._handle = 0
            try:
                _native.close(handle)
            except Exception as exc:
                raise _translate(exc) from None

    def __del__(self):
        try:
            self.close()
        except Exception:
            pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        if exc_type is None:
            self.commit()
        else:
            self.rollback()
        return False

    # -- extension points
    def create_function(self, name, narg, func, *, deterministic=False):
        """Accepted for compatibility (e.g. SQLAlchemy registers helpers on connect), but the
        LeanSQL engine cannot call Python functions from SQL yet: using it raises 'no such function'."""
        self._check()
        self._functions[(name.lower(), narg)] = func

    def create_aggregate(self, name, n_arg, aggregate_class):
        raise NotSupportedError("user-defined aggregates are not supported by LeanSQL")

    def create_collation(self, name, callable_):
        raise NotSupportedError("user-defined collations are not supported by LeanSQL")

    def enable_load_extension(self, enabled):
        self._load_extension_enabled = bool(enabled)

    def load_extension(self, path, *, entrypoint=None):
        self._check()
        if not getattr(self, "_load_extension_enabled", False):
            raise OperationalError("not authorized")
        try:
            _native.load_extension(self._handle, os.fspath(path), entrypoint or "")
        except Exception as exc:
            raise _translate(exc) from None

    def interrupt(self):
        pass

    def set_trace_callback(self, trace_callback):
        pass


def _path_from_uri(uri):
    if not uri.startswith("file:"):
        raise OperationalError("URI must start with 'file:'")
    rest = uri[5:]
    path, _, query = rest.partition("?")
    path = path.split("#", 1)[0]
    if path.startswith("//"):
        path = path[2:]
        if not path.startswith("/"):
            path = path.split("/", 1)[1] if "/" in path else ""
            path = "/" + path
    options = dict(p.partition("=")[::2] for p in query.split("&") if p)
    mode = options.get("mode")
    if mode == "memory":
        return ":memory:"
    if mode in ("ro",):
        raise NotSupportedError("read-only URIs (mode=ro) are not supported by LeanSQL")
    from urllib.parse import unquote
    return unquote(path) or ":memory:"


def connect(database, timeout=5.0, detect_types=0, isolation_level="", check_same_thread=True,
            factory=None, cached_statements=128, uri=False, autocommit=LEGACY_TRANSACTION_CONTROL):
    """Opens a LeanSQL database connection (same signature as sqlite3.connect)."""
    cls = factory or Connection
    return cls(database, timeout=timeout, detect_types=detect_types, isolation_level=isolation_level,
               check_same_thread=check_same_thread, cached_statements=cached_statements, uri=uri,
               autocommit=autocommit)
