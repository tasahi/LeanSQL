"""LeanSQL Complete C-ABI Interface & Diagnostics Contexts.
Corresponds to SQLite3 C ABI data structures and entrypoints.
"""

from std.ffi import c_char, c_int, c_double
from std.memory import Pointer
from src.core.types import *
from src.engine.connection import connect, Connection, Cursor
from src.engine.row import Row, Value
from src.engine.vtab import VirtualTableModule


comptime VERSION_CSTR = "3.45.0 (LeanSQL Pure-Mojo Engine)"
comptime SOURCEID_CSTR = "2026-08-20 pure-mojo-leansql"


struct CStatementContext(Copyable, Movable):
    var sql: String
    var rows: List[Row]
    var col_names: List[String]
    var cur_row_idx: Int
    var is_done: Bool
    var last_err: String
    var bound_params: List[Value]

    def __init__(out self, sql: String):
        self.sql = sql
        self.rows = List[Row]()
        self.col_names = List[String]()
        self.cur_row_idx = -1
        self.is_done = False
        self.last_err = ""
        self.bound_params = List[Value]()

    def __init__(out self, *, deinit move: Self):
        self.sql = move.sql^
        self.rows = move.rows^
        self.col_names = move.col_names^
        self.cur_row_idx = move.cur_row_idx
        self.is_done = move.is_done
        self.last_err = move.last_err^
        self.bound_params = move.bound_params^

    def __init__(out self, *, copy: Self):
        self.sql = copy.sql
        self.rows = copy.rows.copy()
        self.col_names = copy.col_names.copy()
        self.cur_row_idx = copy.cur_row_idx
        self.is_done = copy.is_done
        self.last_err = copy.last_err
        self.bound_params = copy.bound_params.copy()

    def step(mut self) -> Int:
        if self.is_done:
            return SQLITE_DONE
        self.cur_row_idx += 1
        if self.cur_row_idx < len(self.rows):
            return SQLITE_ROW
        else:
            self.is_done = True
            return SQLITE_DONE

    def reset(mut self):
        self.cur_row_idx = -1
        self.is_done = False

    def column_count(self) -> Int:
        if self.cur_row_idx >= 0 and self.cur_row_idx < len(self.rows):
            return len(self.rows[self.cur_row_idx].values)
        return len(self.col_names)

    def column_type(self, col: Int) -> Int:
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return SQLITE_NULL
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return SQLITE_NULL
        return self.rows[self.cur_row_idx].values[col].type_tag

    def column_int64(self, col: Int) -> Int64:
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return 0
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return 0
        return self.rows[self.cur_row_idx].values[col].to_int()

    def column_double(self, col: Int) -> Float64:
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return 0.0
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return 0.0
        return self.rows[self.cur_row_idx].values[col].to_float()

    def column_text(self, col: Int) -> String:
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return ""
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return ""
        return self.rows[self.cur_row_idx].values[col].to_string()

    def column_blob(self, col: Int) -> List[UInt8]:
        """ Returns the raw byte buffer for a BLOB or TEXT column."""
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return List[UInt8]()
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return List[UInt8]()
        return self.rows[self.cur_row_idx].values[col].to_blob()

    def column_bytes(self, col: Int) -> Int:
        """ Returns the byte length of a BLOB or TEXT column."""
        if self.cur_row_idx < 0 or self.cur_row_idx >= len(self.rows):
            return 0
        if col < 0 or col >= len(self.rows[self.cur_row_idx].values):
            return 0
        var val = self.rows[self.cur_row_idx].values[col]
        if val.type_tag == SQLITE_BLOB:
            return len(val.blob_val)
        elif val.type_tag == SQLITE_TEXT:
            return val.text_val.byte_length()
        return 0

    def bind_blob(mut self, param_idx: Int, data: List[UInt8]) -> Int:
        """ Binds a binary BLOB parameter at 1-based `param_idx`."""
        if param_idx < 1:
            return SQLITE_RANGE
        while len(self.bound_params) < param_idx:
            self.bound_params.append(Value.of_null())
        self.bound_params[param_idx - 1] = Value.of_blob(data)
        return SQLITE_OK

    def bind_null(mut self, param_idx: Int) -> Int:
        """ Binds NULL at 1-based `param_idx`."""
        if param_idx < 1:
            return SQLITE_RANGE
        while len(self.bound_params) < param_idx:
            self.bound_params.append(Value.of_null())
        self.bound_params[param_idx - 1] = Value.of_null()
        return SQLITE_OK

    def bind_int64(mut self, param_idx: Int, val: Int64) -> Int:
        """ Binds a 64-bit integer at 1-based `param_idx`."""
        if param_idx < 1:
            return SQLITE_RANGE
        while len(self.bound_params) < param_idx:
            self.bound_params.append(Value.of_null())
        self.bound_params[param_idx - 1] = Value.of_int(val)
        return SQLITE_OK

    def bind_double(mut self, param_idx: Int, val: Float64) -> Int:
        """ Binds a 64-bit float at 1-based `param_idx`."""
        if param_idx < 1:
            return SQLITE_RANGE
        while len(self.bound_params) < param_idx:
            self.bound_params.append(Value.of_null())
        self.bound_params[param_idx - 1] = Value.of_float(val)
        return SQLITE_OK

    def bind_text(mut self, param_idx: Int, val: String) -> Int:
        """ Binds a UTF-8 text string at 1-based `param_idx`."""
        if param_idx < 1:
            return SQLITE_RANGE
        while len(self.bound_params) < param_idx:
            self.bound_params.append(Value.of_null())
        self.bound_params[param_idx - 1] = Value.of_text(val)
        return SQLITE_OK

    def clear_bindings(mut self) -> Int:
        """ Clears all bound parameters on this statement."""
        self.bound_params = List[Value]()
        return SQLITE_OK

    def column_name(self, col: Int) -> String:
        """ Returns the column name at 0-based `col`."""
        if col >= 0 and col < len(self.col_names):
            return self.col_names[col]
        return ""


struct CDatabaseContext(Copyable, Movable):
    var con: Connection
    var last_err: String
    var err_code: Int

    def __init__(out self, db_path: String) raises:
        self.con = connect(db_path)
        self.last_err = "not an error"
        self.err_code = SQLITE_OK

    def __init__(out self, *, deinit move: Self):
        self.con = move.con^
        self.last_err = move.last_err^
        self.err_code = move.err_code

    def __init__(out self, *, copy: Self):
        self.con = copy.con.copy()
        self.last_err = copy.last_err
        self.err_code = copy.err_code

    def prepare(mut self, sql: String) raises -> CStatementContext:
        var stmt = CStatementContext(sql)
        var cur = self.con.cursor()
        cur.execute(sql)
        stmt.rows = cur.fetchall()
        if len(stmt.rows) > 0:
            for c in range(len(stmt.rows[0].col_names)):
                stmt.col_names.append(stmt.rows[0].col_names[c])
        return stmt^

    def execute_bound(mut self, mut stmt: CStatementContext) raises -> Int:
        """ Executes `stmt` using its `bound_params` and populates `rows` and `col_names`."""
        var cur = self.con.execute_params(stmt.sql, stmt.bound_params)
        stmt.rows = cur.fetchall()
        stmt.col_names = List[String]()
        if len(stmt.rows) > 0:
            for c in range(len(stmt.rows[0].col_names)):
                stmt.col_names.append(stmt.rows[0].col_names[c])
        stmt.reset()
        return SQLITE_OK

    def changes(self) -> Int:
        return self.con.changes()

    def total_changes(self) -> Int:
        return self.con.total_changes()

    def last_insert_rowid(self) -> Int64:
        return self.con.last_insert_rowid()

    def load_extension(mut self, path: String, entrypoint: String = "sqlite3_extension_init") -> Int:
        try:
            self.con.load_extension(path, entrypoint)
            self.err_code = SQLITE_OK
            self.last_err = "not an error"
            return SQLITE_OK
        except e:
            self.err_code = SQLITE_ERROR
            self.last_err = String(e)
            return SQLITE_ERROR

    def register_function(mut self, name: String, f: def(List[Value]) thin -> Value) -> Int:
        self.con.register_function(name, f)
        self.err_code = SQLITE_OK
        return SQLITE_OK

    def register_vtab_module(mut self, name: String, mod: VirtualTableModule) -> Int:
        self.con.register_module(name, mod)
        self.err_code = SQLITE_OK
        return SQLITE_OK


def sqlite3_libversion() -> String:
    return VERSION_CSTR


def sqlite3_sourceid() -> String:
    return SOURCEID_CSTR


def sqlite3_libversion_number() -> Int:
    return 3045000


def sqlite3_column_blob(stmt: CStatementContext, col: Int) -> List[UInt8]:
    """ Returns the raw byte buffer for column `col` of `stmt`."""
    return stmt.column_blob(col)


def sqlite3_column_bytes(stmt: CStatementContext, col: Int) -> Int:
    """ Returns the byte length for column `col` of `stmt`."""
    return stmt.column_bytes(col)


def sqlite3_bind_blob(mut stmt: CStatementContext, param_idx: Int, data: List[UInt8]) -> Int:
    """ Binds a binary BLOB parameter to `stmt` at 1-based `param_idx`."""
    return stmt.bind_blob(param_idx, data)


def sqlite3_bind_null(mut stmt: CStatementContext, param_idx: Int) -> Int:
    """ Binds NULL to `stmt` at 1-based `param_idx`."""
    return stmt.bind_null(param_idx)


def sqlite3_bind_int64(mut stmt: CStatementContext, param_idx: Int, val: Int64) -> Int:
    """ Binds an Int64 to `stmt` at 1-based `param_idx`."""
    return stmt.bind_int64(param_idx, val)


def sqlite3_bind_double(mut stmt: CStatementContext, param_idx: Int, val: Float64) -> Int:
    """ Binds a Float64 to `stmt` at 1-based `param_idx`."""
    return stmt.bind_double(param_idx, val)


def sqlite3_bind_text(mut stmt: CStatementContext, param_idx: Int, val: String) -> Int:
    """ Binds a String to `stmt` at 1-based `param_idx`."""
    return stmt.bind_text(param_idx, val)


def sqlite3_column_name(stmt: CStatementContext, col: Int) -> String:
    """ Returns the column name at 0-based `col`."""
    return stmt.column_name(col)
