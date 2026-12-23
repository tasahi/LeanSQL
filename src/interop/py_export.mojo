""" Native CPython extension module `_leansql` for LeanSQL.

Build:  mojo build --emit shared-lib -I . src/interop/py_export.mojo -o _leansql.so

This is the low-level engine binding. Applications use the DB-API 2.0 module `leansql.py`
(a drop-in for the standard `sqlite3` module), which is built on these functions:

    open(path) -> handle                    close(handle)
    execute(handle, sql, params, names) -> (column_names, rows, changes, lastrowid, in_transaction)
    split(sql) -> [statement, ...]          commit(handle) / rollback(handle)
    in_transaction(handle) -> bool          total_changes(handle) -> int
    load_extension(handle, path, entry)     version() -> str

`params` is a list of `(type_tag, value)` pairs (1 int, 2 float, 3 str, 4 bytes as hex str,
5 None) and `names` a list of parameter names for mapping-style binding (empty for positional).
Values are bound as literal tokens by the engine, never spliced into SQL text.
"""

from std.ffi import external_call
from std.memory import Pointer
from std.python import Python, PythonObject
from std.python.bindings import PythonModuleBuilder
from src.core.types import *
from src.engine.connection import connect, Connection
from src.engine.row import Value, Row
from src.ext.crypto import hex_encode
from src.sql.tokenizer import split_sql_statements

comptime LEANSQL_VERSION = "LeanSQL 0.2.0 (pure Mojo SQLite engine)"


def _handle(obj: PythonObject) raises -> Pointer[Connection, MutAnyOrigin]:
    var addr = Int(py=obj)
    if addr == 0:
        raise Error("Cannot operate on a closed database.")
    return Pointer[Connection, MutAnyOrigin](unsafe_from_address=addr)


def _hex_nibble(c: UInt8) raises -> UInt8:
    if c >= 48 and c <= 57:
        return c - 48
    if c >= 97 and c <= 102:
        return c - 87
    if c >= 65 and c <= 70:
        return c - 55
    raise Error("invalid hex digit in BLOB parameter")


def _hex_to_bytes(hex_str: String) raises -> List[UInt8]:
    var b = hex_str.as_bytes()
    var out = List[UInt8](capacity=len(b) // 2)
    var i = 0
    while i + 1 < len(b):
        out.append((_hex_nibble(b[i]) << 4) | _hex_nibble(b[i + 1]))
        i += 2
    return out^


def _to_values(params: PythonObject) raises -> List[Value]:
    var res = List[Value]()
    var n = Int(py=params.__len__())
    for i in range(n):
        var item = params[i]
        var tag = Int(py=item[0])
        if tag == SQLITE_INTEGER:
            res.append(Value.of_int(Int64(Int(py=item[1]))))
        elif tag == SQLITE_FLOAT:
            res.append(Value.of_float(Float64(py=item[1])))
        elif tag == SQLITE_TEXT:
            res.append(Value.of_text(String(item[1])))
        elif tag == SQLITE_BLOB:
            res.append(Value.of_blob(_hex_to_bytes(String(item[1]))))
        else:
            res.append(Value.of_null())
    return res^


def _to_strings(names: PythonObject) raises -> List[String]:
    var res = List[String]()
    var n = Int(py=names.__len__())
    for i in range(n):
        res.append(String(names[i]))
    return res^


def _to_python(v: Value, from_hex: PythonObject) raises -> PythonObject:
    if v.type_tag == SQLITE_INTEGER:
        return PythonObject(Int(v.int_val))
    if v.type_tag == SQLITE_FLOAT:
        return PythonObject(v.float_val)
    if v.type_tag == SQLITE_TEXT:
        return PythonObject(v.text_val)
    if v.type_tag == SQLITE_BLOB:
        return from_hex(hex_encode(v.blob_val))
    return Python.none()


def leansql_version() raises -> PythonObject:
    return PythonObject(LEANSQL_VERSION)


def leansql_open(path_obj: PythonObject) raises -> PythonObject:
    """ Opens a connection and returns its handle (heap address)."""
    var p = external_call["malloc", Pointer[Connection, MutAnyOrigin], Int](4096)
    var c = connect(String(path_obj))
    p.unsafe_write(c^)
    return PythonObject(Int(p))


def leansql_close(handle_obj: PythonObject) raises -> PythonObject:
    """ Closes a connection (an open transaction is rolled back) and frees it."""
    var addr = Int(py=handle_obj)
    if addr != 0:
        var p = Pointer[Connection, MutAnyOrigin](unsafe_from_address=addr)
        p[].close()
        p.unsafe_deinit_pointee()
        _ = external_call["free", NoneType, Pointer[Connection, MutAnyOrigin]](p)
    return Python.none()


def leansql_execute(handle_obj: PythonObject, sql_obj: PythonObject, params_obj: PythonObject, names_obj: PythonObject) raises -> PythonObject:
    """ Executes one statement with bound parameters.
    Returns (column_names, rows, changes, lastrowid, in_transaction)."""
    var p = _handle(handle_obj)
    var params = _to_values(params_obj)
    var names = _to_strings(names_obj)
    var cur = p[].cursor()
    cur.execute_params(String(sql_obj), params, names)
    var col_names = cur.column_names()
    var rows = cur.fetchall()

    var builtins = Python.import_module("builtins")
    var from_hex = builtins.bytes.fromhex
    var py_cols = Python.list()
    for c in range(len(col_names)):
        py_cols.append(PythonObject(col_names[c]))
    var py_rows = Python.list()
    for r in range(len(rows)):
        var py_row = Python.list()
        for c in range(len(rows[r].values)):
            py_row.append(_to_python(rows[r].values[c], from_hex))
        py_rows.append(builtins.tuple(py_row))
    return Python.tuple(
        py_cols,
        py_rows,
        PythonObject(p[].changes()),
        PythonObject(Int(p[].last_insert_rowid())),
        PythonObject(not p[].autocommit()),
    )


def leansql_split(sql_obj: PythonObject) raises -> PythonObject:
    """ Splits SQL text into statements (trigger bodies are kept whole)."""
    var parts = split_sql_statements(String(sql_obj))
    var res = Python.list()
    for i in range(len(parts)):
        res.append(PythonObject(parts[i]))
    return res


def leansql_commit(handle_obj: PythonObject) raises -> PythonObject:
    var p = _handle(handle_obj)
    p[].commit()
    return Python.none()


def leansql_rollback(handle_obj: PythonObject) raises -> PythonObject:
    var p = _handle(handle_obj)
    p[].rollback()
    return Python.none()


def leansql_in_transaction(handle_obj: PythonObject) raises -> PythonObject:
    var p = _handle(handle_obj)
    return PythonObject(not p[].autocommit())


def leansql_total_changes(handle_obj: PythonObject) raises -> PythonObject:
    var p = _handle(handle_obj)
    return PythonObject(p[].total_changes())


def leansql_load_extension(handle_obj: PythonObject, path_obj: PythonObject, entry_obj: PythonObject) raises -> PythonObject:
    var p = _handle(handle_obj)
    var entry = String(entry_obj)
    if entry == "" or entry == "None":
        entry = "sqlite3_extension_init"
    p[].load_extension(String(path_obj), entry)
    return Python.none()


@export
def PyInit__leansql() abi("C") -> PythonObject:
    """ Initializes the native module `_leansql`."""
    try:
        var mb = PythonModuleBuilder("_leansql")
        mb.def_function[leansql_version]("version", "LeanSQL engine version string")
        mb.def_function[leansql_open]("open", "Open a database; returns a connection handle")
        mb.def_function[leansql_close]("close", "Close a connection handle")
        mb.def_function[leansql_execute]("execute", "Execute one statement with bound parameters")
        mb.def_function[leansql_split]("split", "Split SQL text into statements")
        mb.def_function[leansql_commit]("commit", "Commit the open transaction")
        mb.def_function[leansql_rollback]("rollback", "Roll back the open transaction")
        mb.def_function[leansql_in_transaction]("in_transaction", "True while a transaction is open")
        mb.def_function[leansql_total_changes]("total_changes", "Rows changed since the connection opened")
        mb.def_function[leansql_load_extension]("load_extension", "Load a shared-library extension")
        return mb.finalize()
    except e:
        return PythonObject()
