""" SQLite Database Connection and Cursor Management - Pure Mojo Engine.

Provides `Connection`, `Cursor`, and factory function `connect()` conforming to
Python's `sqlite3` interface, backed 100% by native Mojo subsystems without C FFI.
Supports multi-table JOINs, Compound queries (UNION/INTERSECT/EXCEPT), and On-Disk persistence.
"""

from std.memory import Pointer
from src.core.types import *
from src.engine.row import Value, Row
from src.engine.schema import SchemaCatalog, TableDef, IndexDef, ColumnDef
from src.storage.btree import MemBTree, BTreeCursor
from src.storage.index_btree import (
    IndexEntry,
    sort_index_entries,
    find_duplicate_key,
    encode_index_payload,
    write_index_btree,
)
from src.storage.record import encode_record, decode_record
from src.storage.page_header import DbHeader, SQLITE_FILE_HEADER_MAGIC
from src.storage.btree_cell import (
    TableLeafCell,
    TableInteriorCell,
    decode_table_leaf_cell_with_overflow,
    encode_table_leaf_cell_with_overflow,
)
from src.sql.tokenizer import tokenize_sql, Token, TK_EOF, TK_VARIABLE, TK_INTEGER, TK_FLOAT, TK_STRING, TK_BLOB, TK_NULL, split_sql_statements
from src.sql.tokenizer import TK_ON as TK_ON_KW, TK_UPDATE as TK_UPDATE_KW, TK_COMMA as TK_COMMA_KW, TK_WHEN as TK_WHEN_KW, TK_BEGIN as TK_BEGIN_KW, TK_END as TK_END_KW, TK_DOT as TK_DOT_KW, TK_ID as TK_ID_KW
from src.sql.parser import (
    parse_sql,
    ASTStatement,
    SelectStmt,
    SelectColumn,
    InsertStmt,
    UpdateStmt,
    DeleteStmt,
    CreateTableStmt,
    CreateIndexStmt,
    DropIndexStmt,
    TransStmt,
    JoinClause,
    JOIN_INNER,
    JOIN_LEFT,
    JOIN_CROSS,
    COMPOUND_NONE,
    COMPOUND_UNION,
    COMPOUND_UNION_ALL,
    COMPOUND_INTERSECT,
    COMPOUND_EXCEPT,
    Expr,
    EXPR_LITERAL,
    EXPR_COLUMN,
    EXPR_BINARY,
    EXPR_UNARY,
    EXPR_FUNC,
    EXPR_STAR,
    PragmaStmt,
    AlterTableStmt,
    CreateViewStmt,
    DropViewStmt,
    CreateTriggerStmt,
    DropTriggerStmt,
    CTETable,
    STMT_SELECT,
    STMT_INSERT,
    STMT_UPDATE,
    STMT_DELETE,
    STMT_CREATE_TABLE,
    STMT_CREATE_INDEX,
    STMT_DROP_INDEX,
    STMT_TRANS,
    STMT_PRAGMA,
    STMT_ALTER_TABLE,
    STMT_CREATE_VIEW,
    STMT_DROP_VIEW,
    STMT_CREATE_TRIGGER,
    STMT_DROP_TRIGGER,
    STMT_CREATE_VIRTUAL_TABLE,
    CreateVirtualTableStmt,
    STMT_DROP_TABLE,
    parse_expr,
    ALTER_RENAME_TABLE,
    ALTER_ADD_COLUMN,
    ALTER_RENAME_COLUMN,
    TK_BEGIN,
    TK_COMMIT,
    TK_ROLLBACK,
    TK_SAVEPOINT,
    TK_RELEASE,
)
from src.engine.schema import (
    SchemaCatalog,
    TableDef,
    IndexDef,
    ColumnDef,
    ViewDef,
    TriggerDef,
    RawMasterRow,
    quote_identifier,
    TRIGGER_BEFORE,
    TRIGGER_AFTER,
    TRIGGER_EVENT_INSERT,
    TRIGGER_EVENT_UPDATE,
    TRIGGER_EVENT_DELETE,
)
from src.sql.compiler import eval_expr_row
from src.ext.crypto import hex_encode
from src.sql.ddl_text import (
    canonical_create_sql,
    replace_create_name,
    rename_identifier_in_sql,
    add_column_to_create_sql,
    alter_add_column_text,
)
from src.engine.functions import evaluate_scalar_func, FunctionRegistry, CustomScalarFunc
from src.engine.vtab import (
    DynamicLibrary,
    VirtualTableModule,
    VirtualTable,
    VirtualTableCursor,
    IndexConstraint,
)
from src.core.utf import nocase_compare
from src.vfs.vfs_os import VFS, DiskFile
from src.vfs.journal import (
    JOURNAL_MODE_DELETE,
    JOURNAL_MODE_PERSIST,
    JOURNAL_MODE_OFF,
    JOURNAL_MODE_TRUNCATE,
    JOURNAL_MODE_MEMORY,
    JOURNAL_MODE_WAL,
    WalFrame,
    write_wal_file,
    write_empty_shm,
    read_wal_frames,
    write_rollback_journal,
    journal_is_nonempty,
    playback_hot_journal,
)
from std.ffi import external_call


struct SavepointSnapshot(ImplicitlyCopyable, Copyable, Movable):
    var name: String
    var tables: List[MemBTree]
    var schema: SchemaCatalog

    def __init__(out self, name: String, tables: List[MemBTree], schema: SchemaCatalog = SchemaCatalog()):
        self.name = name
        self.tables = tables.copy()
        self.schema = schema.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name
        self.tables = copy.tables.copy()
        self.schema = copy.schema.copy()

    def __init__(out self, *, deinit move: Self):
        self.name = move.name^
        self.tables = move.tables^
        self.schema = move.schema^


struct Cursor(ImplicitlyCopyable, Copyable, Movable):
    """ Manages iteration over SQL query results and statement execution."""
    var _conn_addr: Int
    var _rows: List[Row]
    var _idx: Int
    var _col_names: List[String]
    var rowcount: Int
    var lastrowid: Int64

    def __init__(out self, conn_addr: Int):
        self._conn_addr = conn_addr
        self._rows = List[Row]()
        self._idx = 0
        self._col_names = List[String]()
        self.rowcount = -1
        self.lastrowid = 0

    def __init__(out self, *, copy: Self):
        self._conn_addr = copy._conn_addr
        self._rows = copy._rows.copy()
        self._idx = copy._idx
        self._col_names = copy._col_names.copy()
        self.rowcount = copy.rowcount
        self.lastrowid = copy.lastrowid

    def __init__(out self, *, deinit move: Self):
        self._conn_addr = move._conn_addr
        self._rows = move._rows^
        self._idx = move._idx
        self._col_names = move._col_names^
        self.rowcount = move.rowcount
        self.lastrowid = move.lastrowid

    def _get_conn(self) -> Pointer[Connection, MutAnyOrigin]:
        return Pointer[Connection, MutAnyOrigin](unsafe_from_address=self._conn_addr)

    def execute(mut self, sql: String) raises:
        """ Prepares and executes SQL through the parent Connection."""
        var res_rows = List[Row]()
        var res_cols = List[String]()
        var conn = self._get_conn()
        conn[]._execute_internal(sql, res_rows, res_cols)
        self._rows = res_rows^
        self._idx = 0
        self._col_names = res_cols^
        self.rowcount = conn[].change_count
        self.lastrowid = conn[].last_rowid

    def execute_params(mut self, sql: String, params: List[Value], names: List[String] = List[String]()) raises:
        """ Executes SQL with bound parameters (values are bound as literal tokens, never re-quoted)."""
        var res_rows = List[Row]()
        var res_cols = List[String]()
        var conn = self._get_conn()
        var tokens = bind_parameters(tokenize_sql(sql), params, names)
        conn[]._execute_tokens(tokens, sql, res_rows, res_cols)
        self._rows = res_rows^
        self._idx = 0
        self._col_names = res_cols^
        self.rowcount = conn[].change_count
        self.lastrowid = conn[].last_rowid

    def fetchone(mut self) -> Optional[Row]:
        """ Fetches the next row in the result set, or None if exhausted."""
        if self._idx >= 0 and self._idx < len(self._rows):
            var row = self._rows[self._idx].copy()
            self._idx += 1
            return Optional(row^)
        return None

    def fetchall(mut self) -> List[Row]:
        """ Fetches all remaining rows in the result set."""
        var res = List[Row]()
        while self._idx < len(self._rows):
            res.append(self._rows[self._idx].copy())
            self._idx += 1
        return res^

    def column_names(self) -> List[String]:
        """ Returns the projected column names of the query."""
        return self._col_names.copy()

    def close(mut self):
        """ Releases cursor buffered rows."""
        self._rows = List[Row]()
        self._idx = 0


struct Connection(ImplicitlyCopyable, Copyable, Movable):
    """ Represents an open SQLite database connection in pure Mojo."""
    var database: String
    var schema: SchemaCatalog
    var tables: List[MemBTree]
    var savepoints: List[SavepointSnapshot]
    var tx_snapshot: List[MemBTree]
    var autocommit_mode: Bool
    var last_rowid: Int64
    var change_count: Int
    var total_change_count: Int
    var fn_registry: FunctionRegistry
    var vtab_modules: List[VirtualTableModule]
    var loaded_extensions: List[DynamicLibrary]
    var file_change_counter: UInt32
    var journal_mode: Int
    var tx_schema: SchemaCatalog  # schema snapshot taken at BEGIN
    var tx_from_savepoint: Bool  # transaction was opened implicitly by SAVEPOINT
    var dirty: Bool  # changes made inside a transaction, not yet written to disk
    var open_error: String  # set when the file could not be opened; every statement fails with it
    var read_only_reason: String  # set when the file uses features LeanSQL cannot write back faithfully
    var schema_cookie: UInt32
    var app_id: UInt32
    var _stmt_depth: Int  # nesting of statements (trigger bodies run nested)
    var _view_depth: Int  # nesting of view expansion (detects circular views)
    var _active_triggers: List[String]  # triggers currently firing (no recursive re-entry)

    def __init__(out self, database: String = ":memory:"):
        self.database = database
        self.schema = SchemaCatalog()
        self.tables = List[MemBTree]()
        self.savepoints = List[SavepointSnapshot]()
        self.tx_snapshot = List[MemBTree]()
        self.autocommit_mode = True
        self.last_rowid = 0
        self.change_count = 0
        self.total_change_count = 0
        self.fn_registry = FunctionRegistry()
        self.vtab_modules = List[VirtualTableModule]()
        self.loaded_extensions = List[DynamicLibrary]()
        self.file_change_counter = 0
        self.journal_mode = JOURNAL_MODE_DELETE
        self.tx_schema = SchemaCatalog()
        self.tx_from_savepoint = False
        self.dirty = False
        self.open_error = ""
        self.read_only_reason = ""
        self.schema_cookie = 0
        self.app_id = 0
        self._stmt_depth = 0
        self._view_depth = 0
        self._active_triggers = List[String]()
        if self.database != ":memory:" and self.database != "":
            try:
                self._load_from_disk()
            except e:
                # Never fall back to an empty database: a later write would overwrite the file.
                self.open_error = String(e)

    def __init__(out self, *, copy: Self):
        self.database = copy.database
        self.schema = copy.schema.copy()
        self.tables = copy.tables.copy()
        self.savepoints = copy.savepoints.copy()
        self.tx_snapshot = copy.tx_snapshot.copy()
        self.autocommit_mode = copy.autocommit_mode
        self.last_rowid = copy.last_rowid
        self.change_count = copy.change_count
        self.total_change_count = copy.total_change_count
        self.fn_registry = copy.fn_registry.copy()
        self.vtab_modules = copy.vtab_modules.copy()
        self.loaded_extensions = copy.loaded_extensions.copy()
        self.file_change_counter = copy.file_change_counter
        self.journal_mode = copy.journal_mode
        self.tx_schema = copy.tx_schema.copy()
        self.tx_from_savepoint = copy.tx_from_savepoint
        self.dirty = copy.dirty
        self.open_error = copy.open_error
        self.read_only_reason = copy.read_only_reason
        self.schema_cookie = copy.schema_cookie
        self.app_id = copy.app_id
        self._stmt_depth = copy._stmt_depth
        self._view_depth = copy._view_depth
        self._active_triggers = copy._active_triggers.copy()

    def __init__(out self, *, deinit move: Self):
        self.database = move.database^
        self.schema = move.schema^
        self.tables = move.tables^
        self.savepoints = move.savepoints^
        self.tx_snapshot = move.tx_snapshot^
        self.autocommit_mode = move.autocommit_mode
        self.last_rowid = move.last_rowid
        self.change_count = move.change_count
        self.total_change_count = move.total_change_count
        self.fn_registry = move.fn_registry^
        self.vtab_modules = move.vtab_modules^
        self.loaded_extensions = move.loaded_extensions^
        self.file_change_counter = move.file_change_counter
        self.journal_mode = move.journal_mode
        self.tx_schema = move.tx_schema^
        self.tx_from_savepoint = move.tx_from_savepoint
        self.dirty = move.dirty
        self.open_error = move.open_error^
        self.read_only_reason = move.read_only_reason^
        self.schema_cookie = move.schema_cookie
        self.app_id = move.app_id
        self._stmt_depth = move._stmt_depth
        self._view_depth = move._view_depth
        self._active_triggers = move._active_triggers^

    def register_function(mut self, name: String, f: def(List[Value]) thin -> Value):
        """ Registers a custom scalar SQL function for execution."""
        self.fn_registry.register(name, f)

    def register_module(mut self, name: String, mod: VirtualTableModule):
        """ Registers a Virtual Table module with the connection."""
        for i in range(len(self.vtab_modules)):
            if nocase_compare(self.vtab_modules[i].module_name, name) == 0:
                self.vtab_modules[i] = mod.copy()
                return
        self.vtab_modules.append(mod.copy())

    def load_extension(mut self, path: String, entrypoint: String = "sqlite3_extension_init") raises:
        """ Dynamically loads an external shared library extension via dlopen/dlsym."""
        var lib = DynamicLibrary(path)
        try:
            var _ = lib.get_symbol_addr(entrypoint)
        except:
            pass
        self.loaded_extensions.append(lib^)

    def cursor(mut self) -> Cursor:
        """ Creates a new Cursor attached to this Connection."""
        var ptr = Pointer(to=self)
        return Cursor(Int(ptr))

    def _read_table_btree_cells( self,
            buf: List[UInt8],
            page_size: Int,
            usable_size: Int,
            pgno: Int,
            mut out_cells: List[TableLeafCell],
        ):
        """ Recursively reads all TableLeafCells from a multi-level Table B-Tree."""
        if pgno < 1:
            return
        var page_offset = (pgno - 1) * page_size
        var hdr_offset = 100 if pgno == 1 else 0
        if page_offset + hdr_offset + 8 > len(buf):
            return

        var page_type = buf[page_offset + hdr_offset]
        var cell_count = (Int(buf[page_offset + hdr_offset + 3]) << 8) | Int(buf[page_offset + hdr_offset + 4])

        if page_type == 0x0D:
            var ptr_base = page_offset + hdr_offset + 8
            for i in range(cell_count):
                var ptr_off = ptr_base + i * 2
                if ptr_off + 1 < len(buf):
                    var cell_ptr = (Int(buf[ptr_off]) << 8) | Int(buf[ptr_off + 1])
                    var abs_ptr = page_offset + cell_ptr
                    if abs_ptr < len(buf):
                        var cell = decode_table_leaf_cell_with_overflow(
                            buf, abs_ptr, page_size, usable_size
                        )
                        out_cells.append(cell^)
        elif page_type == 0x05:
            if page_offset + hdr_offset + 12 > len(buf):
                return
            var ptr_base = page_offset + hdr_offset + 12
            for i in range(cell_count):
                var ptr_off = ptr_base + i * 2
                if ptr_off + 1 < len(buf):
                    var cell_ptr = (Int(buf[ptr_off]) << 8) | Int(buf[ptr_off + 1])
                    var abs_ptr = page_offset + cell_ptr
                    if abs_ptr + 4 <= len(buf):
                        var left_child = (
                            (Int(buf[abs_ptr]) << 24)
                            | (Int(buf[abs_ptr + 1]) << 16)
                            | (Int(buf[abs_ptr + 2]) << 8)
                            | Int(buf[abs_ptr + 3])
                        )
                        self._read_table_btree_cells(
                            buf, page_size, usable_size, left_child, out_cells
                        )
            var right_child = (
                (Int(buf[page_offset + hdr_offset + 8]) << 24)
                | (Int(buf[page_offset + hdr_offset + 9]) << 16)
                | (Int(buf[page_offset + hdr_offset + 10]) << 8)
                | Int(buf[page_offset + hdr_offset + 11])
            )
            self._read_table_btree_cells(
                buf, page_size, usable_size, right_child, out_cells
            )

    def _write_leaf_page( self,
            mut page: List[UInt8],
            page_size: Int,
            hdr_offset: Int,
            encoded_cells: List[List[UInt8]],
            start_idx: Int,
            end_idx: Int,
        ):
        """ Packs a slice of encoded leaf cells into `page` at `hdr_offset`."""
        var count = end_idx - start_idx
        var content_offset = page_size
        var ptrs = List[Int](capacity=count)
        for i in range(start_idx, end_idx):
            var c_len = len(encoded_cells[i])
            content_offset -= c_len
            ptrs.append(content_offset)
            for b in range(c_len):
                page[content_offset + b] = encoded_cells[i][b]

        page[hdr_offset] = 0x0D
        page[hdr_offset + 1] = 0x00
        page[hdr_offset + 2] = 0x00
        page[hdr_offset + 3] = UInt8((count >> 8) & 0xFF)
        page[hdr_offset + 4] = UInt8(count & 0xFF)
        page[hdr_offset + 5] = UInt8((content_offset >> 8) & 0xFF)
        page[hdr_offset + 6] = UInt8(content_offset & 0xFF)
        page[hdr_offset + 7] = 0x00
        for i in range(count):
            var ptr = ptrs[i]
            page[hdr_offset + 8 + i * 2] = UInt8((ptr >> 8) & 0xFF)
            page[hdr_offset + 8 + i * 2 + 1] = UInt8(ptr & 0xFF)

    def _write_interior_page( self,
            mut page: List[UInt8],
            page_size: Int,
            hdr_offset: Int,
            encoded_cells: List[List[UInt8]],
            start_idx: Int,
            end_idx: Int,
            right_child_pgno: Int,
        ):
        """ Packs a slice of encoded interior cells and right_child_pgno into `page`."""
        var count = end_idx - start_idx
        var content_offset = page_size
        var ptrs = List[Int](capacity=count)
        for i in range(start_idx, end_idx):
            var c_len = len(encoded_cells[i])
            content_offset -= c_len
            ptrs.append(content_offset)
            for b in range(c_len):
                page[content_offset + b] = encoded_cells[i][b]

        page[hdr_offset] = 0x05
        page[hdr_offset + 1] = 0x00
        page[hdr_offset + 2] = 0x00
        page[hdr_offset + 3] = UInt8((count >> 8) & 0xFF)
        page[hdr_offset + 4] = UInt8(count & 0xFF)
        page[hdr_offset + 5] = UInt8((content_offset >> 8) & 0xFF)
        page[hdr_offset + 6] = UInt8(content_offset & 0xFF)
        page[hdr_offset + 7] = 0x00
        page[hdr_offset + 8] = UInt8((right_child_pgno >> 24) & 0xFF)
        page[hdr_offset + 9] = UInt8((right_child_pgno >> 16) & 0xFF)
        page[hdr_offset + 10] = UInt8((right_child_pgno >> 8) & 0xFF)
        page[hdr_offset + 11] = UInt8(right_child_pgno & 0xFF)
        for i in range(count):
            var ptr = ptrs[i]
            page[hdr_offset + 12 + i * 2] = UInt8((ptr >> 8) & 0xFF)
            page[hdr_offset + 12 + i * 2 + 1] = UInt8(ptr & 0xFF)

    def _write_table_btree( self,
            mut pages: List[List[UInt8]],
            page_size: Int,
            usable_size: Int,
            cells: List[TableLeafCell],
            target_root_pgno: Int,
        ) -> Int:
        """ Writes a Table B-Tree (with overflow & interior splits) into `pages` and returns root pgno."""
        var n_cells = len(cells)
        var encoded_cells = List[List[UInt8]](capacity=n_cells)
        for i in range(n_cells):
            encoded_cells.append(
                encode_table_leaf_cell_with_overflow(
                    cells[i].rowid, cells[i].payload, page_size, usable_size, pages
                )
            )

        # Check if all cells fit on a single leaf page at target_root_pgno
        var root_hdr_off = 100 if target_root_pgno == 1 else 0
        var total_single_bytes = root_hdr_off + 8 + n_cells * 2
        for i in range(n_cells):
            total_single_bytes += len(encoded_cells[i])

        if total_single_bytes <= page_size:
            var root_pgno = target_root_pgno
            if root_pgno == 0:
                var new_p = List[UInt8](capacity=page_size)
                for _ in range(page_size):
                    new_p.append(0)
                pages.append(new_p^)
                root_pgno = len(pages)
            self._write_leaf_page(
                pages[root_pgno - 1], page_size, root_hdr_off, encoded_cells, 0, n_cells
            )
            return root_pgno

        # Multi-page split: pack into leaf pages (hdr_offset = 0)
        var child_pgnos = List[Int]()
        var child_max_rowids = List[Int64]()
        var idx = 0
        while idx < n_cells:
            var start = idx
            var used = 8
            while idx < n_cells:
                var needed = 2 + len(encoded_cells[idx])
                if idx > start and used + needed > page_size:
                    break
                used += needed
                idx += 1
            var leaf_p = List[UInt8](capacity=page_size)
            for _ in range(page_size):
                leaf_p.append(0)
            self._write_leaf_page(leaf_p, page_size, 0, encoded_cells, start, idx)
            pages.append(leaf_p^)
            child_pgnos.append(len(pages))
            child_max_rowids.append(cells[idx - 1].rowid)

        # Build interior levels bottom-up until 1 root page remains
        while len(child_pgnos) > 1:
            var n_children = len(child_pgnos)
            var int_cells = List[List[UInt8]](capacity=n_children - 1)
            for i in range(n_children - 1):
                var ic = TableInteriorCell(UInt32(child_pgnos[i]), child_max_rowids[i])
                int_cells.append(ic.encode())

            # Check if all interior cells fit in a single root page
            var root_int_bytes = root_hdr_off + 12 + (n_children - 1) * 2
            for i in range(len(int_cells)):
                root_int_bytes += len(int_cells[i])

            if root_int_bytes <= page_size:
                var root_pgno = target_root_pgno
                if root_pgno == 0:
                    var new_p = List[UInt8](capacity=page_size)
                    for _ in range(page_size):
                        new_p.append(0)
                    pages.append(new_p^)
                    root_pgno = len(pages)
                self._write_interior_page(
                    pages[root_pgno - 1],
                    page_size,
                    root_hdr_off,
                    int_cells,
                    0,
                    n_children - 1,
                    child_pgnos[n_children - 1],
                )
                return root_pgno

            # Split interior level into multiple interior pages
            var next_pgnos = List[Int]()
            var next_max_rowids = List[Int64]()
            var i_idx = 0
            while i_idx < n_children:
                var start = i_idx
                var used = 12
                # At least 1 child becomes right_child; cells are for start..end-1
                while i_idx < n_children - 1:
                    var needed = 2 + len(int_cells[i_idx])
                    if i_idx > start and used + needed > page_size:
                        break
                    used += needed
                    i_idx += 1
                var right_c = child_pgnos[i_idx]
                var max_r = child_max_rowids[i_idx]
                var int_p = List[UInt8](capacity=page_size)
                for _ in range(page_size):
                    int_p.append(0)
                self._write_interior_page(
                    int_p, page_size, 0, int_cells, start, i_idx, right_c
                )
                pages.append(int_p^)
                next_pgnos.append(len(pages))
                next_max_rowids.append(max_r)
                i_idx += 1

            child_pgnos = next_pgnos^
            child_max_rowids = next_max_rowids^

        return child_pgnos[0]

    def _read_disk_change_counter(self) -> UInt32:
        """ Reads the 4-byte file_change_counter at offset 24 of the database header."""
        if self.database == ":memory:" or self.database == "":
            return 0
        try:
            var vfs = VFS()
            if not vfs.file_exists(self.database):
                return 0
            var f = vfs.open_disk(self.database, read_only=True, create=False)
            if f.file_size() < 28:
                f.close()
                return 0
            var hdr = List[UInt8](capacity=28)
            for _ in range(28):
                hdr.append(0)
            _ = f.read(0, 28, hdr.unsafe_ptr())
            f.close()
            return (
                (UInt32(hdr[24]) << 24)
                | (UInt32(hdr[25]) << 16)
                | (UInt32(hdr[26]) << 8)
                | UInt32(hdr[27])
            )
        except:
            return 0

    def _sync_if_stale(mut self) raises:
        """ Reloads from disk if another connection updated file_change_counter."""
        if self.database == ":memory:" or self.database == "" or not self.autocommit_mode:
            return
        var disk_cc = self._read_disk_change_counter()
        if disk_cc != 0 and disk_cc != self.file_change_counter:
            self._load_from_disk()

    def _is_file_db(self) -> Bool:
        return not (
            self.database == ":memory:"
            or self.database == ""
            or self.database.startswith("CREATE ")
            or self.database.startswith("INSERT ")
            or self.database.startswith("UPDATE ")
            or self.database.startswith("DELETE ")
            or self.database.startswith("SELECT ")
            or self.database.startswith("DROP ")
        )

    def _check_open(self) raises:
        if self.open_error != "":
            raise Error(self.open_error)

    def _check_writable(self) raises:
        self._check_open()
        if self.read_only_reason != "":
            raise Error("attempt to write a readonly database: " + self.read_only_reason)

    def _persist(mut self) raises:
        """ Writes changes now in autocommit mode; inside a transaction defers them to COMMIT.
        Statements nested in a trigger leave writing to the outer statement."""
        if self._stmt_depth > 1:
            return
        if not self.autocommit_mode:
            self.dirty = True
            return
        try:
            self._save_to_disk()
        except e:
            # Keep memory consistent with disk: drop the change that could not be written.
            if self._is_file_db():
                try:
                    self._load_from_disk()
                except:
                    pass
            raise e^

    # --- Row helpers -------------------------------------------------------------------

    def _column_default(self, col: ColumnDef) raises -> Value:
        """ Evaluates a column's DEFAULT (constant or expression)."""
        if col.default_expr_sql == "":
            return col.default_value.copy()
        var up = col.default_expr_sql.upper()
        if up == "CURRENT_TIMESTAMP" or up == "CURRENT_DATE" or up == "CURRENT_TIME":
            return Value.of_text(_utc_now_text(up))
        var toks = tokenize_sql(col.default_expr_sql)
        var p = 0
        var e = parse_expr(toks, p)
        var empty_row = Row(List[Value](), List[String]())
        return eval_expr_row(e, empty_row, List[String](), fn_registry=Optional(self.fn_registry.copy()))

    def _full_row_values(self, tbl: TableDef, rowid: Int64, payload: List[UInt8]) raises -> List[Value]:
        """ Decodes a record, padding columns added later by ALTER TABLE with their defaults and
        filling the rowid alias (stored as NULL on disk) with the rowid."""
        var vals = decode_record(payload)
        while len(vals) < len(tbl.columns):
            vals.append(self._column_default(tbl.columns[len(vals)]))
        var alias = tbl.rowid_alias_index()
        if alias >= 0:
            vals[alias] = Value.of_int(rowid)
        return vals^

    def _col_names(self, tbl: TableDef) -> List[String]:
        var names = List[String]()
        for c in range(len(tbl.columns)):
            names.append(tbl.columns[c].name)
        return names^

    def _coerce_rowid(self, v: Value, tbl: TableDef, col_idx: Int) raises -> Int64:
        """ INTEGER PRIMARY KEY values must be integers (SQLite: 'datatype mismatch')."""
        if v.type_tag == SQLITE_INTEGER:
            return v.int_val
        if v.type_tag == SQLITE_FLOAT:
            var i = Int64(v.float_val)
            if Float64(i) == v.float_val:
                return i
        if v.type_tag == SQLITE_TEXT:
            var t = v.text_val.strip()
            var b = t.as_bytes()
            var ok = len(b) > 0
            for k in range(len(b)):
                if not ((b[k] >= 48 and b[k] <= 57) or (k == 0 and (b[k] == 45 or b[k] == 43))):
                    ok = False
                    break
            if ok and not (len(b) == 1 and (b[0] == 45 or b[0] == 43)):
                return Int64(atol(t))
        raise Error("datatype mismatch: " + tbl.name + "." + tbl.columns[col_idx].name + " must be an integer")

    def _next_rowid(self, t_idx: Int) -> Int64:
        var tbl = self.schema.tables[t_idx]
        var r = tbl.auto_rowid
        var mx = self.tables[tbl.btree_idx].max_rowid()
        if mx + 1 > r:
            r = mx + 1
        return r

    def _assign_rowid(mut self, t_idx: Int, mut row_vals: List[Value]) raises -> Int64:
        """ Applies rowid / INTEGER PRIMARY KEY semantics and returns the rowid for a new row."""
        var tbl = self.schema.tables[t_idx]
        while len(row_vals) < len(tbl.columns):
            row_vals.append(Value.of_null())
        var alias = tbl.rowid_alias_index()
        var rowid: Int64
        if alias >= 0 and not row_vals[alias].is_null():
            rowid = self._coerce_rowid(row_vals[alias], tbl, alias)
            row_vals[alias] = Value.of_int(rowid)
            if self.tables[tbl.btree_idx].contains(rowid):
                raise Error("UNIQUE constraint failed: " + tbl.name + "." + tbl.columns[alias].name)
        else:
            rowid = self._next_rowid(t_idx)
            if alias >= 0:
                row_vals[alias] = Value.of_int(rowid)
        if rowid >= self.schema.tables[t_idx].auto_rowid:
            self.schema.tables[t_idx].auto_rowid = rowid + 1
        return rowid

    # --- Index keys & constraint validation ----------------------------------------------

    def _index_entries(
            self,
            tbl: TableDef,
            idx: IndexDef,
            mut entries: List[IndexEntry],
            mut collations: List[String],
            mut descs: List[Bool],
        ) raises:
        """ Computes the sorted index entries of `idx` over every row of `tbl`."""
        var col_names = self._col_names(tbl)
        var exprs = List[Expr]()
        var col_pos = List[Int]()
        var where_expr = List[Expr]()
        var key_cols = idx.columns.copy()
        var key_colls = idx.collations.copy()
        if idx.sql != "":
            var ast = parse_sql(tokenize_sql(idx.sql))
            if len(ast.create_index_stmt) == 0:
                raise Error("malformed index definition: " + idx.name)
            var ci = ast.create_index_stmt[0].copy()
            key_cols = ci.columns.copy()
            key_colls = ci.collations.copy()
            exprs = ci.col_exprs.copy()
            for k in range(len(ci.descs)):
                descs.append(ci.descs[k])
            if len(ci.where_expr) > 0:
                where_expr.append(ci.where_expr[0].copy())
        else:
            for _ in range(len(key_cols)):
                descs.append(False)
        for k in range(len(key_cols)):
            var pos = -1
            if key_cols[k] != "":
                pos = tbl.find_column_index(key_cols[k])
                if pos < 0:
                    raise Error("no such column: " + key_cols[k])
            col_pos.append(pos)
            var coll = key_colls[k] if k < len(key_colls) else String()
            if coll == "" and pos >= 0:
                coll = tbl.columns[pos].collation
            collations.append(coll)

        var fn_reg = Optional(self.fn_registry.copy())
        var bt = self.tables[tbl.btree_idx].copy()
        for r in range(bt.cell_count()):
            var cell = bt.get_cell(r)
            var vals = self._full_row_values(tbl, cell.rowid, cell.payload)
            var row = Row(vals, col_names)
            if len(where_expr) > 0:
                if not _is_true(eval_expr_row(where_expr[0], row, col_names, fn_registry=fn_reg)):
                    continue
            var keys = List[Value]()
            for k in range(len(col_pos)):
                if col_pos[k] >= 0:
                    keys.append(vals[col_pos[k]].copy())
                else:
                    keys.append(eval_expr_row(exprs[k], row, col_names, fn_registry=fn_reg))
            entries.append(IndexEntry(keys, cell.rowid))
        sort_index_entries(entries, collations, descs)

    def _unique_error(self, tbl: TableDef, idx: IndexDef) -> Error:
        var msg = String("UNIQUE constraint failed: ")
        for k in range(len(idx.columns)):
            if idx.columns[k] == "":
                return Error("UNIQUE constraint failed: index '" + idx.name + "'")
            if k > 0:
                msg += ", "
            msg += tbl.name + "." + idx.columns[k]
        return Error(msg)

    def _check_unique_index(self, tbl: TableDef, idx: IndexDef) raises:
        var entries = List[IndexEntry]()
        var colls = List[String]()
        var descs = List[Bool]()
        self._index_entries(tbl, idx, entries, colls, descs)
        if find_duplicate_key(entries, colls, descs) >= 0:
            raise self._unique_error(tbl, idx)

    def _validate_table(self, t_idx: Int, changed_rowids: List[Int64]) raises:
        """ Enforces NOT NULL, CHECK and UNIQUE constraints after a modification.
        SQLite's PRAGMA integrity_check reports violations of all three as corruption."""
        var tbl = self.schema.tables[t_idx]
        var col_names = self._col_names(tbl)
        var check_exprs = List[Expr]()
        if tbl.has_check:
            var ast = parse_sql(tokenize_sql(tbl.to_sql()))
            if len(ast.create_table_stmt) > 0:
                check_exprs = ast.create_table_stmt[0].check_exprs.copy()
        var fn_reg = Optional(self.fn_registry.copy())
        for r in range(len(changed_rowids)):
            var cell_opt = self.tables[tbl.btree_idx].find(changed_rowids[r])
            if not cell_opt:
                continue
            var cell = cell_opt.value()
            var vals = self._full_row_values(tbl, cell.rowid, cell.payload)
            for c in range(len(tbl.columns)):
                if tbl.columns[c].not_null and vals[c].is_null():
                    raise Error("NOT NULL constraint failed: " + tbl.name + "." + tbl.columns[c].name)
            if len(check_exprs) > 0:
                var row = Row(vals, col_names)
                for k in range(len(check_exprs)):
                    var res = eval_expr_row(check_exprs[k], row, col_names, fn_registry=fn_reg)
                    if not res.is_null() and not _is_true(res):
                        raise Error("CHECK constraint failed: " + tbl.name)
        if len(changed_rowids) == 0:
            return
        for a in range(len(tbl.auto_indexes)):
            self._check_unique_index(tbl, tbl.auto_indexes[a])
        for i in range(len(self.schema.indices)):
            var idx = self.schema.indices[i]
            if idx.is_unique and nocase_compare(idx.table_name, tbl.name) == 0:
                self._check_unique_index(tbl, idx)

    def _update_sqlite_sequence(mut self) raises:
        """ Keeps sqlite_sequence (the AUTOINCREMENT high-water marks) in step with the tables."""
        var seq_idx = self.schema.find_table_index("sqlite_sequence")
        if seq_idx < 0:
            return
        var seq_bt_idx = self.schema.tables[seq_idx].btree_idx
        var old = self.tables[seq_bt_idx].copy()
        var new_bt = MemBTree()
        var rid: Int64 = 1
        for t in range(len(self.schema.tables)):
            var tbl = self.schema.tables[t]
            if not tbl.autoincrement:
                continue
            var seq = self.tables[tbl.btree_idx].max_rowid()
            for r in range(old.cell_count()):
                var vals = decode_record(old.get_cell(r).payload)
                if len(vals) >= 2 and nocase_compare(vals[0].to_string(), tbl.name) == 0 and vals[1].to_int() > seq:
                    seq = vals[1].to_int()
            if seq <= 0 and self.tables[tbl.btree_idx].cell_count() == 0:
                continue
            var rec = List[Value]()
            rec.append(Value.of_text(tbl.name))
            rec.append(Value.of_int(seq))
            new_bt.insert(rid, encode_record(rec))
            rid += 1
        self.tables[seq_bt_idx] = new_bt^

    def _ensure_sqlite_sequence(mut self) raises:
        if self.schema.find_table_index("sqlite_sequence") >= 0:
            return
        var ast = parse_sql(tokenize_sql("CREATE TABLE sqlite_sequence(name,seq)"))
        var ct = ast.create_table_stmt[0].copy()
        var btree_idx = len(self.tables)
        self.tables.append(MemBTree())
        self.schema.add_table(_table_def_from_ast(ct, btree_idx, "CREATE TABLE sqlite_sequence(name,seq)"))

    # --- Writing the database file --------------------------------------------------------

    def _write_index_tree(self, mut pages: List[List[UInt8]], page_size: Int, usable_size: Int, tbl: TableDef, idx: IndexDef) raises -> Int:
        var entries = List[IndexEntry]()
        var colls = List[String]()
        var descs = List[Bool]()
        self._index_entries(tbl, idx, entries, colls, descs)
        var payloads = List[List[UInt8]](capacity=len(entries))
        for e in range(len(entries)):
            payloads.append(encode_index_payload(entries[e]))
        return write_index_btree(pages, page_size, usable_size, payloads)

    def _save_to_disk(mut self) raises:
        """ Persists the whole database as a standard SQLite 3 file.

        Every schema object is written: tables (original DDL), their implicit
        sqlite_autoindex_* indexes, explicit indexes (rebuilt b-trees), views, triggers and
        sqlite_master rows LeanSQL does not interpret. The file is replaced atomically
        (temp file + fsync + rename) so a crash never leaves a half-written database."""
        if not self._is_file_db():
            self.dirty = False
            return
        self._check_writable()
        self._update_sqlite_sequence()

        var page_size = 4096
        var usable_size = page_size
        var pages = List[List[UInt8]]()
        var page1 = List[UInt8](capacity=page_size)
        for _ in range(page_size):
            page1.append(0)
        pages.append(page1^)

        var m_type = List[String]()
        var m_name = List[String]()
        var m_tbl = List[String]()
        var m_root = List[Int]()
        var m_sql = List[String]()
        var m_has_sql = List[Bool]()

        for t in range(len(self.schema.tables)):
            var tbl = self.schema.tables[t]
            if tbl.is_virtual:
                continue  # in-memory virtual table modules are not persisted
            var alias = tbl.rowid_alias_index()
            var row_cells = List[TableLeafCell]()
            if tbl.btree_idx >= 0 and tbl.btree_idx < len(self.tables):
                var n_rows = self.tables[tbl.btree_idx].cell_count()
                for r in range(n_rows):
                    var cell = self.tables[tbl.btree_idx].get_cell(r)
                    if alias >= 0:
                        # SQLite stores the INTEGER PRIMARY KEY as NULL in the record: it is the rowid.
                        var vals = decode_record(cell.payload)
                        if alias < len(vals):
                            vals[alias] = Value.of_null()
                        row_cells.append(TableLeafCell(cell.rowid, encode_record(vals)))
                    else:
                        row_cells.append(TableLeafCell(cell.rowid, cell.payload))
            var rp = self._write_table_btree(pages, page_size, usable_size, row_cells, 0)
            m_type.append("table")
            m_name.append(tbl.name)
            m_tbl.append(tbl.name)
            m_root.append(rp)
            m_sql.append(tbl.to_sql())
            m_has_sql.append(True)
            for a in range(len(tbl.auto_indexes)):
                var aidx = tbl.auto_indexes[a]
                var arp = self._write_index_tree(pages, page_size, usable_size, tbl, aidx)
                m_type.append("index")
                m_name.append(aidx.name)
                m_tbl.append(tbl.name)
                m_root.append(arp)
                m_sql.append("")
                m_has_sql.append(False)

        for r in range(len(self.schema.extra_master_rows)):
            var raw = self.schema.extra_master_rows[r]
            m_type.append(raw.type_name)
            m_name.append(raw.name)
            m_tbl.append(raw.tbl_name)
            m_root.append(0)
            m_sql.append(raw.sql)
            m_has_sql.append(True)

        for i in range(len(self.schema.indices)):
            var idx = self.schema.indices[i]
            var tbl_opt = self.schema.find_table(idx.table_name)
            if not tbl_opt:
                continue
            var irp = self._write_index_tree(pages, page_size, usable_size, tbl_opt.value(), idx)
            m_type.append("index")
            m_name.append(idx.name)
            m_tbl.append(tbl_opt.value().name)
            m_root.append(irp)
            m_sql.append(idx.sql)
            m_has_sql.append(True)

        for v in range(len(self.schema.views)):
            var view = self.schema.views[v]
            m_type.append("view")
            m_name.append(view.name)
            m_tbl.append(view.name)
            m_root.append(0)
            m_sql.append(view.sql)
            m_has_sql.append(True)

        for tr in range(len(self.schema.triggers)):
            var trg = self.schema.triggers[tr]
            m_type.append("trigger")
            m_name.append(trg.name)
            m_tbl.append(trg.table_name)
            m_root.append(0)
            m_sql.append(trg.sql)
            m_has_sql.append(True)

        var master_cells = List[TableLeafCell]()
        for m in range(len(m_type)):
            var vals = List[Value]()
            vals.append(Value.of_text(m_type[m]))
            vals.append(Value.of_text(m_name[m]))
            vals.append(Value.of_text(m_tbl[m]))
            vals.append(Value.of_int(Int64(m_root[m])))
            if m_has_sql[m]:
                vals.append(Value.of_text(m_sql[m]))
            else:
                vals.append(Value.of_null())
            master_cells.append(TableLeafCell(Int64(m + 1), encode_record(vals)))
        _ = self._write_table_btree(pages, page_size, usable_size, master_cells, 1)

        # --- Write the file
        var vfs = VFS()
        var wal_path = self.database + "-wal"
        var shm_path = self.database + "-shm"
        var journal_path = self.database + "-journal"
        var use_wal = self.journal_mode == JOURNAL_MODE_WAL
        var next_cc: UInt32
        if not vfs.file_exists(self.database):
            # New file: no other connection can have it open, so write a temp file and rename it.
            next_cc = self.file_change_counter + 1
            self._write_header(pages, page_size, next_cc)
            for stale in [journal_path, wal_path, shm_path]:
                if vfs.file_exists(stale):
                    vfs.delete_file(stale)
            var tmp_path = self.database + "-leansql-tmp"
            if vfs.file_exists(tmp_path):
                vfs.delete_file(tmp_path)
            var tf = vfs.open_disk(tmp_path, read_only=False, create=True)
            for p_idx in range(len(pages)):
                tf.write_all(Int64(p_idx) * Int64(page_size), page_size, pages[p_idx].unsafe_ptr())
            tf.sync()
            tf.close()
            vfs.rename_file(tmp_path, self.database)
            if use_wal:
                self._write_wal_copy(pages, page_size, next_cc)
        else:
            # Existing file: update it in place under SQLite's locking protocol with a rollback
            # journal, so SQLite processes holding the file open see the change (same inode) and a
            # crash at any point is rolled back by SQLite or LeanSQL on the next open.
            var f = vfs.open_disk(self.database, read_only=False, create=False)
            if not f.os_lock_exclusive():
                f.os_unlock()
                f.close()
                raise Error("database is locked")
            try:
                if journal_is_nonempty(self.database):
                    playback_hot_journal(self.database, f)
                var cur_size = Int(f.file_size())
                var image = List[UInt8](capacity=cur_size)
                for _ in range(cur_size):
                    image.append(0)
                if cur_size > 0:
                    f.read_all(0, cur_size, image.unsafe_ptr())
                var cur_cc: UInt32 = _u32_at(image, 24) if cur_size >= 28 else UInt32(0)
                # Lost-update protection: refuse to overwrite a commit made by another connection
                # after we last read the file.
                if cur_size >= 28 and cur_cc != self.file_change_counter:
                    raise Error("database is locked: the file was modified by another connection")
                var old_ps = page_size
                if cur_size >= 100:
                    var ps_raw = (Int(image[16]) << 8) | Int(image[17])
                    old_ps = 65536 if ps_raw == 1 else ps_raw
                    if old_ps < 512 or old_ps > 65536:
                        old_ps = page_size
                    # Journal the *logical* old state: main file plus committed WAL frames, because
                    # the WAL is removed below.
                    var frames = read_wal_frames(self.database, old_ps)
                    if len(frames) > 0:
                        var want = Int(frames[len(frames) - 1].db_size_after_commit) * old_ps
                        while len(image) < want:
                            image.append(0)
                        for fr in range(len(frames)):
                            var p_off = (Int(frames[fr].pgno) - 1) * old_ps
                            if p_off + old_ps <= len(image):
                                for k in range(old_ps):
                                    image[p_off + k] = frames[fr].data[k]
                while len(image) % old_ps != 0:
                    image.append(0)
                next_cc = (self.file_change_counter if self.file_change_counter > cur_cc else cur_cc) + 1
                self._write_header(pages, page_size, next_cc)
                if len(image) > 0:
                    write_rollback_journal(self.database, image, old_ps, next_cc * 2654435761 + 1)
                if vfs.file_exists(shm_path):
                    vfs.delete_file(shm_path)
                if vfs.file_exists(wal_path):
                    vfs.delete_file(wal_path)
                for p_idx in range(len(pages)):
                    f.write_all(Int64(p_idx) * Int64(page_size), page_size, pages[p_idx].unsafe_ptr())
                f.truncate(Int64(len(pages)) * Int64(page_size))
                f.sync()
                if vfs.file_exists(journal_path):
                    vfs.delete_file(journal_path)  # commit point
                if use_wal:
                    self._write_wal_copy(pages, page_size, next_cc)
            except e:
                f.os_unlock()
                f.close()
                raise e^
            f.os_unlock()
            f.close()

        self.file_change_counter = next_cc
        self.schema_cookie = self.schema_cookie + 1
        self.dirty = False

    def _write_header(self, mut pages: List[List[UInt8]], page_size: Int, cc: UInt32):
        """ Fills the 100-byte database header on page 1."""
        var db_hdr = DbHeader()
        db_hdr.page_size = UInt32(page_size)
        db_hdr.db_size_pages = UInt32(len(pages))
        db_hdr.file_change_counter = cc
        db_hdr.version_valid_for = cc
        # Root pages move on every rewrite, so the schema cookie must change too: SQLite
        # connections re-read the schema only when the cookie differs from their cached copy.
        db_hdr.schema_cookie = self.schema_cookie + 1
        db_hdr.schema_format = 4
        db_hdr.text_encoding = 1
        db_hdr.user_version = UInt32(Int(self.schema.user_version) & 0xFFFFFFFF)
        db_hdr.app_id = self.app_id
        var hdr_bytes = db_hdr.encode()
        for i in range(100):
            pages[0][i] = hdr_bytes[i]

    def _write_wal_copy(self, pages: List[List[UInt8]], page_size: Int, cc: UInt32) raises:
        """ journal_mode=WAL: also emit a valid single-commit WAL mirroring the new content."""
        var wal_frames = List[WalFrame](capacity=len(pages))
        var db_sz = UInt32(len(pages))
        for p_idx in range(len(pages)):
            wal_frames.append(WalFrame(UInt32(p_idx + 1), db_sz, pages[p_idx]))
        write_wal_file(self.database, page_size, wal_frames, cc)
        write_empty_shm(self.database)

    # --- Reading the database file --------------------------------------------------------

    def _load_from_disk(mut self) raises:
        """ Loads schema and tables from a standard SQLite 3 file (plus committed WAL frames).

        Raises for files that are not SQLite databases. Schema objects LeanSQL cannot represent
        faithfully make the connection read-only instead of being dropped on the next write."""
        if self.database == ":memory:" or self.database == "":
            return
        var vfs = VFS()
        if not vfs.file_exists(self.database):
            return
        var writable = True
        var f: DiskFile
        try:
            f = vfs.open_disk(self.database, read_only=False, create=False)
        except:
            writable = False
            f = vfs.open_disk(self.database, read_only=True, create=False)
        var buf = List[UInt8]()
        var sz: Int
        if not f.os_lock_shared():
            f.os_unlock()
            f.close()
            raise Error("database is locked")
        try:
            # A journal left by a crashed writer (no live writer holds RESERVED) is hot: roll it back.
            if writable and journal_is_nonempty(self.database) and not f.os_reserved_lock_held_elsewhere():
                if not f.os_lock_exclusive():
                    raise Error("database is locked")
                playback_hot_journal(self.database, f)
            sz = Int(f.file_size())
            for _ in range(sz):
                buf.append(0)
            if sz > 0:
                f.read_all(0, sz, buf.unsafe_ptr())
        except e:
            f.os_unlock()
            f.close()
            raise e^
        f.os_unlock()
        f.close()
        if sz == 0:
            return
        if sz < 100:
            raise Error("file is not a database: " + self.database)

        var sqlite_magic = SQLITE_FILE_HEADER_MAGIC.as_bytes()
        for i in range(16):
            if buf[i] != sqlite_magic[i]:
                raise Error("file is not a database: " + self.database)

        var ps_raw = (Int(buf[16]) << 8) | Int(buf[17])
        var page_size = 65536 if ps_raw == 1 else ps_raw
        if page_size < 512 or page_size > 65536 or (page_size & (page_size - 1)) != 0:
            raise Error("file is not a database (invalid page size): " + self.database)
        var usable_size = page_size - Int(buf[20])
        var disk_cc = _u32_at(buf, 24)

        # Overlay committed WAL frames (validated salts + checksums) onto the page image.
        var wal_frames = read_wal_frames(self.database, page_size)
        if len(wal_frames) > 0:
            var db_pages = Int(wal_frames[len(wal_frames) - 1].db_size_after_commit)
            var want = db_pages * page_size
            while len(buf) < want:
                buf.append(0)
            if len(buf) > want and want > 0:
                buf.resize(want, 0)
            for wf_i in range(len(wal_frames)):
                var p_off = (Int(wal_frames[wf_i].pgno) - 1) * page_size
                if p_off + page_size <= len(buf):
                    for b in range(page_size):
                        buf[p_off + b] = wal_frames[wf_i].data[b]

        var enc = _u32_at(buf, 56)
        if enc != 0 and enc != 1:
            raise Error("UTF-16 databases are not supported: " + self.database)

        var new_schema = SchemaCatalog()
        var new_tables = List[MemBTree]()
        var read_only = String()
        var uv = Int64(_u32_at(buf, 60))
        if uv >= 2147483648:
            uv -= 4294967296
        new_schema.user_version = uv

        var master_cells = List[TableLeafCell]()
        self._read_table_btree_cells(buf, page_size, usable_size, 1, master_cells)
        var rows = List[List[Value]]()
        for c_i in range(len(master_cells)):
            var rec = decode_record(master_cells[c_i].payload)
            while len(rec) < 5:
                rec.append(Value.of_null())
            rows.append(rec^)

        # Pass 1: tables (indexes and triggers refer to them)
        for r in range(len(rows)):
            var obj_type = rows[r][0].to_string()
            var name = rows[r][1].to_string()
            var sql_ddl = rows[r][4].to_string() if not rows[r][4].is_null() else String()
            var rootpage = Int(rows[r][3].to_int())
            if nocase_compare(obj_type, "table") != 0:
                continue
            if rootpage <= 0:
                # e.g. CREATE VIRTUAL TABLE: no b-tree of its own; keep the entry verbatim.
                new_schema.extra_master_rows.append(RawMasterRow(obj_type, name, rows[r][2].to_string(), sql_ddl))
                continue
            var ct = CreateTableStmt(name)
            var parse_err = String()
            try:
                var ast = parse_sql(tokenize_sql(sql_ddl))
                if len(ast.create_table_stmt) == 0:
                    parse_err = "not a CREATE TABLE statement"
                else:
                    ct = ast.create_table_stmt[0].copy()
            except e:
                parse_err = String(e)
            if parse_err != "":
                read_only = "cannot parse the schema of table " + name + " (" + parse_err + ")"
                continue
            if ct.without_rowid:
                read_only = "WITHOUT ROWID table " + name + " is not supported"
                continue
            if ct.has_generated:
                read_only = "table " + name + " has generated columns, which are not supported"
                continue
            var btree_idx = len(new_tables)
            new_tables.append(MemBTree())
            var tbl_def = _table_def_from_ast(ct, btree_idx, sql_ddl)
            var table_cells = List[TableLeafCell]()
            self._read_table_btree_cells(buf, page_size, usable_size, rootpage, table_cells)
            var alias = tbl_def.rowid_alias_index()
            var max_rid: Int64 = 0
            for u_i in range(len(table_cells)):
                var rid = table_cells[u_i].rowid
                if rid > max_rid:
                    max_rid = rid
                var vals = decode_record(table_cells[u_i].payload)
                if alias >= 0 or len(vals) < len(tbl_def.columns):
                    var full = self._full_row_values(tbl_def, rid, table_cells[u_i].payload)
                    new_tables[btree_idx].insert(rid, encode_record(full))
                else:
                    new_tables[btree_idx].insert(rid, table_cells[u_i].payload)
            tbl_def.auto_rowid = max_rid + 1
            new_schema.add_table(tbl_def)

        # Pass 2: indexes, views, triggers and anything else
        for r in range(len(rows)):
            var obj_type = rows[r][0].to_string()
            var name = rows[r][1].to_string()
            var tbl_name = rows[r][2].to_string()
            var has_sql = not rows[r][4].is_null()
            var sql_ddl = rows[r][4].to_string() if has_sql else String()
            if nocase_compare(obj_type, "table") == 0:
                continue
            if nocase_compare(obj_type, "index") == 0:
                if not has_sql:
                    continue  # sqlite_autoindex_*: re-derived from the table definition
                try:
                    var ast = parse_sql(tokenize_sql(sql_ddl))
                    if len(ast.create_index_stmt) == 0:
                        raise Error("not a CREATE INDEX statement")
                    var ci = ast.create_index_stmt[0].copy()
                    var idx_def = IndexDef(name, tbl_name, ci.is_unique, -1)
                    idx_def.columns = ci.columns.copy()
                    idx_def.collations = ci.collations.copy()
                    idx_def.sql = sql_ddl
                    new_schema.add_index(idx_def)
                except e:
                    read_only = "cannot parse index " + name + " (" + String(e) + ")"
            elif nocase_compare(obj_type, "view") == 0:
                new_schema.add_view(ViewDef(name, sql_ddl))
            elif nocase_compare(obj_type, "trigger") == 0:
                try:
                    var ast = parse_sql(tokenize_sql(sql_ddl))
                    if len(ast.create_trigger_stmt) == 0:
                        raise Error("not a CREATE TRIGGER statement")
                    var ctr = ast.create_trigger_stmt[0].copy()
                    new_schema.add_trigger(TriggerDef(ctr.name, ctr.timing, ctr.event_type, ctr.table_name, ctr.action_sql, sql_ddl))
                except:
                    new_schema.extra_master_rows.append(RawMasterRow(obj_type, name, tbl_name, sql_ddl))
            else:
                new_schema.extra_master_rows.append(RawMasterRow(obj_type, name, tbl_name, sql_ddl))

        # AUTOINCREMENT: never reuse a rowid recorded in sqlite_sequence
        var seq_idx = new_schema.find_table_index("sqlite_sequence")
        if seq_idx >= 0:
            var seq_bt = new_tables[new_schema.tables[seq_idx].btree_idx].copy()
            for r in range(seq_bt.cell_count()):
                var vals = decode_record(seq_bt.get_cell(r).payload)
                if len(vals) >= 2:
                    var t_i = new_schema.find_table_index(vals[0].to_string())
                    if t_i >= 0 and new_schema.tables[t_i].autoincrement and vals[1].to_int() + 1 > new_schema.tables[t_i].auto_rowid:
                        new_schema.tables[t_i].auto_rowid = vals[1].to_int() + 1

        # Keep this connection's in-memory virtual tables across reloads
        var carried = self._virtual_table_defs()
        for c in range(len(carried)):
            if new_schema.find_table_index(carried[c].name) < 0:
                new_schema.add_table(carried[c])

        self.schema = new_schema^
        self.tables = new_tables^
        self.file_change_counter = disk_cc
        self.schema_cookie = _u32_at(buf, 40)
        self.app_id = _u32_at(buf, 68)
        self.read_only_reason = read_only

    def _virtual_table_defs(self) -> List[TableDef]:
        var res = List[TableDef]()
        for t in range(len(self.schema.tables)):
            var tbl = self.schema.tables[t].copy()
            if tbl.is_virtual:
                res.append(tbl^)
        return res^

    def execute_params(mut self, sql: String, params: List[Value], names: List[String] = List[String]()) raises -> Cursor:
        """ Executes `sql` with bound parameters (positional `?`/`?NNN`, or named `:x`/`@x`/`$x`
        when `names` lists the parameter names in the order of `params`)."""
        var cur = self.cursor()
        cur.execute_params(sql, params, names)
        return cur^

    def execute(mut self, sql: String) raises -> Cursor:
        """ Compiles and executes an SQL statement in pure Mojo."""
        var cur = self.cursor()
        cur.execute(sql)
        return cur^

    def _execute_insert_internal(mut self, ins: InsertStmt) raises:
        """ Executes an INSERT statement, including INSERT...SELECT, virtual tables, and AFTER INSERT triggers.

        The statement is atomic: if any row violates a constraint, no row is inserted."""
        var t_idx = self.schema.find_table_index(ins.table_name)
        if t_idx < 0:
            raise Error("no such table: " + ins.table_name)
        var tbl_def = self.schema.tables[t_idx].copy()
        var btree_idx = tbl_def.btree_idx
        var empty_row = Row(List[Value](), List[String]())
        var fn_reg = Optional(self.fn_registry.copy())

        # Build the rows to insert
        var new_rows = List[List[Value]]()
        if len(ins.select_stmt) > 0:
            var sel_rows = List[Row]()
            var sel_cols = List[String]()
            self._execute_select_internal(ins.select_stmt[0].copy(), sel_rows, sel_cols)
            for r_idx in range(len(sel_rows)):
                var s_row = sel_rows[r_idx]
                var row_vals = List[Value]()
                if len(ins.columns) > 0:
                    for c in range(len(tbl_def.columns)):
                        var found_idx = -1
                        for k in range(len(ins.columns)):
                            if nocase_compare(ins.columns[k], tbl_def.columns[c].name) == 0:
                                found_idx = k
                                break
                        if found_idx >= 0 and found_idx < len(s_row):
                            row_vals.append(s_row[found_idx].copy())
                        elif tbl_def.columns[c].has_default:
                            row_vals.append(self._column_default(tbl_def.columns[c]))
                        else:
                            row_vals.append(Value.of_null())
                else:
                    for c in range(len(tbl_def.columns)):
                        if c < len(s_row):
                            row_vals.append(s_row[c].copy())
                        else:
                            row_vals.append(Value.of_null())
                new_rows.append(row_vals^)
        else:
            if len(ins.columns) > 0:
                for k in range(len(ins.columns)):
                    if tbl_def.find_column_index(ins.columns[k]) < 0 and not tbl_def.is_virtual:
                        raise Error("table " + tbl_def.name + " has no column named " + ins.columns[k])
            var tuples = List[List[Expr]]()
            tuples.append(ins.values.copy())
            for t in range(len(ins.extra_rows)):
                tuples.append(ins.extra_rows[t].copy())
            for t in range(len(tuples)):
                var exprs = tuples[t].copy()
                var row_vals = List[Value]()
                if len(ins.columns) > 0:
                    for c in range(len(tbl_def.columns)):
                        var col_name = tbl_def.columns[c].name
                        var found_idx = -1
                        for k in range(len(ins.columns)):
                            if nocase_compare(ins.columns[k], col_name) == 0:
                                found_idx = k
                                break
                        if found_idx >= 0 and found_idx < len(exprs):
                            row_vals.append(eval_expr_row(exprs[found_idx], empty_row, List[String](), fn_registry=fn_reg))
                        elif tbl_def.columns[c].has_default:
                            row_vals.append(self._column_default(tbl_def.columns[c]))
                        else:
                            row_vals.append(Value.of_null())
                else:
                    for v_idx in range(len(exprs)):
                        row_vals.append(eval_expr_row(exprs[v_idx], empty_row, List[String](), fn_registry=fn_reg))
                    for c in range(len(row_vals), len(tbl_def.columns)):
                        if tbl_def.columns[c].has_default:
                            row_vals.append(self._column_default(tbl_def.columns[c]))
                        else:
                            row_vals.append(Value.of_null())
                new_rows.append(row_vals^)

        if tbl_def.is_virtual:
            var mod_idx = -1
            for i in range(len(self.vtab_modules)):
                if nocase_compare(self.vtab_modules[i].module_name, tbl_def.virtual_module) == 0:
                    mod_idx = i
                    break
            if mod_idx < 0:
                raise Error("Virtual table module not found: " + tbl_def.virtual_module)
            for r in range(len(new_rows)):
                self.last_rowid = self.vtab_modules[mod_idx].update_insert(ins.table_name, new_rows[r])
            self.change_count = len(new_rows)
            self.total_change_count += len(new_rows)
            return

        # Insert atomically: restore the table and its rowid counter on any constraint failure
        var bt_snapshot = self.tables[btree_idx].copy()
        var auto_snapshot = self.schema.tables[t_idx].auto_rowid
        var inserted = List[Int64]()
        try:
            for r in range(len(new_rows)):
                var no_old = List[Value]()
                self._fire_triggers(tbl_def, TRIGGER_BEFORE, TRIGGER_EVENT_INSERT, no_old, new_rows[r], -1, List[String]())
                var row_vals = new_rows[r].copy()
                var rowid = self._assign_rowid(t_idx, row_vals)
                self.tables[btree_idx].insert(rowid, encode_record(row_vals))
                new_rows[r] = row_vals^
                inserted.append(rowid)
            self._validate_table(t_idx, inserted)
        except e:
            self.tables[btree_idx] = bt_snapshot^
            self.schema.tables[t_idx].auto_rowid = auto_snapshot
            raise e^

        # Fire AFTER INSERT triggers (per row), then write the statement and its effects once
        for r in range(len(new_rows)):
            var no_old = List[Value]()
            self._fire_triggers(tbl_def, TRIGGER_AFTER, TRIGGER_EVENT_INSERT, no_old, new_rows[r], inserted[r], List[String]())
        if len(inserted) > 0:
            self.last_rowid = inserted[len(inserted) - 1]
        self.change_count = len(inserted)
        self.total_change_count += len(inserted)
        self._persist()

    def _trigger_parts(self, trg: TriggerDef, mut when_sql: String, mut update_of: List[String], mut body: List[String]) raises:
        """ Splits a stored CREATE TRIGGER into its WHEN expression, UPDATE OF columns and body
        statements, using token source spans so the body text is executed exactly as written."""
        var sql = trg.sql
        var toks = tokenize_sql(sql)
        var b = sql.as_bytes()
        var i = 0
        while i < len(toks) and toks[i].token_type != TK_ON_KW:
            if toks[i].token_type == TK_UPDATE_KW and i + 1 < len(toks) and nocase_compare(toks[i + 1].text, "OF") == 0:
                var k = i + 2
                while k < len(toks) and toks[k].token_type != TK_ON_KW:
                    if toks[k].token_type != TK_COMMA_KW:
                        update_of.append(toks[k].text)
                    k += 1
                i = k
                break
            i += 1
        var begin_idx = -1
        var when_idx = -1
        while i < len(toks):
            if toks[i].token_type == TK_WHEN_KW and when_idx < 0:
                when_idx = i
            if toks[i].token_type == TK_BEGIN_KW:
                begin_idx = i
                break
            i += 1
        var end_idx = -1
        var j = len(toks) - 1
        while j > begin_idx:
            if toks[j].token_type == TK_END_KW:
                end_idx = j
                break
            j -= 1
        if begin_idx < 0 or end_idx < 0:
            raise Error("malformed trigger definition: " + trg.name)
        if when_idx >= 0 and when_idx + 1 < begin_idx:
            when_sql = String(StringSlice(unsafe_from_utf8=b[toks[when_idx + 1].start:toks[begin_idx - 1].end]))
        if end_idx > begin_idx + 1:
            var body_sql = String(StringSlice(unsafe_from_utf8=b[toks[begin_idx + 1].start:toks[end_idx - 1].end]))
            body = split_sql_statements(body_sql)

    def _fire_triggers(
            mut self,
            tbl: TableDef,
            timing: Int,
            event: Int,
            old_vals: List[Value],
            new_vals: List[Value],
            rowid: Int64,
            assigned: List[String],
        ) raises:
        """ Runs the FOR EACH ROW triggers of `tbl` for one row, with OLD./NEW. bound as values.
        A trigger does not fire recursively from its own body (SQLite's default)."""
        for t in range(len(self.schema.triggers)):
            var trg = self.schema.triggers[t].copy()
            if nocase_compare(trg.table_name, tbl.name) != 0 or trg.timing != timing or trg.event_type != event:
                continue
            var active = False
            for a in range(len(self._active_triggers)):
                if nocase_compare(self._active_triggers[a], trg.name) == 0:
                    active = True
            if active:
                continue
            var when_sql = String()
            var update_of = List[String]()
            var body = List[String]()
            self._trigger_parts(trg, when_sql, update_of, body)
            if len(update_of) > 0:
                var hit = False
                for u in range(len(update_of)):
                    for a in range(len(assigned)):
                        if nocase_compare(update_of[u], assigned[a]) == 0:
                            hit = True
                if not hit:
                    continue
            if when_sql != "":
                var w_toks = _bind_old_new(tokenize_sql(when_sql), tbl, old_vals, new_vals, rowid)
                var p = 0
                var w_expr = parse_expr(w_toks, p)
                var empty_row = Row(List[Value](), List[String]())
                if not _is_true(eval_expr_row(w_expr, empty_row, List[String](), fn_registry=Optional(self.fn_registry.copy()))):
                    continue
            self._active_triggers.append(trg.name)
            try:
                for k in range(len(body)):
                    var toks = _bind_old_new(tokenize_sql(body[k]), tbl, old_vals, new_vals, rowid)
                    var d_rows = List[Row]()
                    var d_cols = List[String]()
                    self._execute_tokens(toks, body[k], d_rows, d_cols)
            except e:
                _ = self._active_triggers.pop()
                raise e^
            _ = self._active_triggers.pop()

    def _execute_internal(mut self, sql: String, mut out_rows: List[Row], mut out_cols: List[String]) raises:
        self._execute_tokens(tokenize_sql(sql), sql, out_rows, out_cols)

    def _execute_tokens(mut self, tokens: List[Token], sql: String, mut out_rows: List[Row], mut out_cols: List[String]) raises:
        """ Executes one tokenized statement; `sql` is its source text (kept for schema DDL)."""
        self._check_open()
        var ast = parse_sql(tokens)
        var st = ast.stmt_type
        if st == STMT_CREATE_TABLE or st == STMT_CREATE_INDEX or st == STMT_CREATE_VIEW or st == STMT_CREATE_TRIGGER:
            for k in range(len(tokens)):
                if tokens[k].token_type == TK_VARIABLE:
                    raise Error("parameters are not allowed in schema definitions")

        var is_write = (
            st == STMT_CREATE_TABLE or st == STMT_CREATE_INDEX or st == STMT_DROP_INDEX
            or st == STMT_DROP_TABLE or st == STMT_INSERT or st == STMT_UPDATE or st == STMT_DELETE
            or st == STMT_ALTER_TABLE or st == STMT_CREATE_VIEW or st == STMT_DROP_VIEW
            or st == STMT_CREATE_TRIGGER or st == STMT_DROP_TRIGGER
        )
        if is_write:
            self._check_writable()
        if self._stmt_depth == 0:
            # Pick up changes committed by other connections before reading or writing.
            self._sync_if_stale()

        # A top-level DML statement on a table with triggers is undone as a whole (including
        # everything its triggers did) if any part fails.
        var full_snapshot = False
        var snap_tables = List[MemBTree]()
        var snap_schema = SchemaCatalog()
        if self._stmt_depth == 0 and (st == STMT_INSERT or st == STMT_UPDATE or st == STMT_DELETE):
            var target: String
            if st == STMT_INSERT:
                target = ast.insert_stmt[0].table_name
            elif st == STMT_UPDATE:
                target = ast.update_stmt[0].table_name
            else:
                target = ast.delete_stmt[0].table_name
            if self._table_has_triggers(target):
                full_snapshot = True
                snap_tables = self.tables.copy()
                snap_schema = self.schema.copy()

        self._stmt_depth += 1
        try:
            self._dispatch_statement(ast, sql, out_rows, out_cols)
        except e:
            self._stmt_depth -= 1
            if full_snapshot:
                self.tables = snap_tables^
                self.schema = snap_schema^
            raise e^
        self._stmt_depth -= 1

    def _table_has_triggers(self, table_name: String) -> Bool:
        for i in range(len(self.schema.triggers)):
            if nocase_compare(self.schema.triggers[i].table_name, table_name) == 0:
                return True
        return False

    def _dispatch_statement(mut self, ast: ASTStatement, sql: String, mut out_rows: List[Row], mut out_cols: List[String]) raises:
        var st = ast.stmt_type

        # 1. CREATE TABLE
        if st == STMT_CREATE_TABLE:
            var ct = ast.create_table_stmt[0].copy()
            if ct.is_temp:
                raise Error("TEMP tables are not supported")
            if ct.without_rowid:
                raise Error("WITHOUT ROWID tables are not supported")
            if ct.has_generated:
                raise Error("generated columns are not supported")
            var in_use = self.schema.name_in_use(ct.table_name)
            if in_use == "table" or in_use == "view":
                if ct.if_not_exists:
                    self.change_count = 0
                    return
                raise Error(in_use + " " + ct.table_name + " already exists")
            if in_use != "":
                raise Error("there is already an " + in_use + " named " + ct.table_name)
            if ct.table_name.lower().startswith("sqlite_"):
                raise Error("object name reserved for internal use: " + ct.table_name)
            var btree_idx = len(self.tables)
            self.tables.append(MemBTree())
            self.schema.add_table(_table_def_from_ast(ct, btree_idx, canonical_create_sql(sql)))
            if ct.autoincrement:
                self._ensure_sqlite_sequence()
            self.change_count = 0
            self._persist()

        # 2. CREATE INDEX
        elif st == STMT_CREATE_INDEX:
            var ci = ast.create_index_stmt[0].copy()
            var in_use = self.schema.name_in_use(ci.index_name)
            if in_use == "index" and ci.if_not_exists:
                self.change_count = 0
                return
            if in_use != "":
                raise Error(("index " if in_use == "index" else "there is already a " + in_use + " named ") + ci.index_name + (" already exists" if in_use == "index" else ""))
            if ci.index_name.lower().startswith("sqlite_"):
                raise Error("object name reserved for internal use: " + ci.index_name)
            var t_idx = self.schema.find_table_index(ci.table_name)
            if t_idx < 0:
                raise Error("no such table: " + ci.table_name)
            var tbl = self.schema.tables[t_idx].copy()
            if tbl.is_virtual:
                raise Error("virtual tables may not be indexed")
            for k in range(len(ci.columns)):
                if ci.columns[k] != "" and tbl.find_column_index(ci.columns[k]) < 0:
                    raise Error("no such column: " + ci.columns[k])
            var idx_def = IndexDef(ci.index_name, tbl.name, ci.is_unique, -1)
            idx_def.columns = ci.columns.copy()
            idx_def.collations = ci.collations.copy()
            idx_def.sql = canonical_create_sql(sql)
            # Build the entries now: validates expressions / partial WHERE and uniqueness.
            var entries = List[IndexEntry]()
            var colls = List[String]()
            var descs = List[Bool]()
            self._index_entries(tbl, idx_def, entries, colls, descs)
            if ci.is_unique and find_duplicate_key(entries, colls, descs) >= 0:
                raise self._unique_error(tbl, idx_def)
            self.schema.add_index(idx_def)
            self.change_count = 0
            self._persist()

        # 3. DROP INDEX
        elif st == STMT_DROP_INDEX:
            var di = ast.drop_index_stmt[0].copy()
            if not self.schema.find_index(di.index_name):
                if self.schema.name_in_use(di.index_name) == "index":
                    raise Error("index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped")
                if di.if_exists:
                    self.change_count = 0
                    return
                raise Error("no such index: " + di.index_name)
            _ = self.schema.drop_index(di.index_name)
            self.change_count = 0
            self._persist()

        # 3b. DROP TABLE
        elif st == STMT_DROP_TABLE:
            var dt = ast.drop_index_stmt[0].copy()
            var t_idx = self.schema.find_table_index(dt.index_name)
            if t_idx < 0:
                if dt.if_exists:
                    self.change_count = 0
                    return
                raise Error("no such table: " + dt.index_name)
            var tbl = self.schema.tables[t_idx].copy()
            if tbl.name.lower().startswith("sqlite_"):
                raise Error("table " + tbl.name + " may not be dropped")
            if tbl.btree_idx >= 0 and tbl.btree_idx < len(self.tables):
                self.tables[tbl.btree_idx] = MemBTree()
            var keep_idx = List[IndexDef]()
            for i in range(len(self.schema.indices)):
                if nocase_compare(self.schema.indices[i].table_name, tbl.name) != 0:
                    keep_idx.append(self.schema.indices[i].copy())
            self.schema.indices = keep_idx^
            var keep_trg = List[TriggerDef]()
            for i in range(len(self.schema.triggers)):
                if nocase_compare(self.schema.triggers[i].table_name, tbl.name) != 0:
                    keep_trg.append(self.schema.triggers[i].copy())
            self.schema.triggers = keep_trg^
            _ = self.schema.drop_table(tbl.name)
            self.change_count = 0
            self._persist()

        # 4. TRANSACTIONS
        elif st == STMT_TRANS:
            var tr = ast.trans_stmt[0].copy()
            if tr.op_type == TK_BEGIN:
                if not self.autocommit_mode:
                    raise Error("cannot start a transaction within a transaction")
                self._begin_tx(False)
            elif tr.op_type == TK_COMMIT:
                if not self.autocommit_mode:
                    self._commit_tx()
            elif tr.op_type == TK_ROLLBACK:
                if tr.name != "":
                    var found = -1
                    for i in range(len(self.savepoints)):
                        if nocase_compare(self.savepoints[i].name, tr.name) == 0:
                            found = i
                    if found < 0:
                        raise Error("no such savepoint: " + tr.name)
                    self.tables = self.savepoints[found].tables.copy()
                    self.schema = self.savepoints[found].schema.copy()
                    var kept = List[SavepointSnapshot]()
                    for i in range(found + 1):
                        kept.append(self.savepoints[i].copy())
                    self.savepoints = kept^
                else:
                    self._rollback_tx()
            elif tr.op_type == TK_SAVEPOINT:
                if self.autocommit_mode:
                    self._begin_tx(True)
                self.savepoints.append(SavepointSnapshot(tr.name, self.tables, self.schema))
            elif tr.op_type == TK_RELEASE:
                var found = -1
                for i in range(len(self.savepoints)):
                    if nocase_compare(self.savepoints[i].name, tr.name) == 0:
                        found = i
                if found < 0:
                    raise Error("no such savepoint: " + tr.name)
                var kept = List[SavepointSnapshot]()
                for i in range(found):
                    kept.append(self.savepoints[i].copy())
                self.savepoints = kept^
                if len(self.savepoints) == 0 and self.tx_from_savepoint:
                    self._commit_tx()
            self.change_count = 0

        # 5. INSERT
        elif st == STMT_INSERT:
            self._execute_insert_internal(ast.insert_stmt[0].copy())

        # 6. UPDATE
        elif st == STMT_UPDATE:
            var fn_reg = Optional(self.fn_registry.copy())
            var upd = ast.update_stmt[0].copy()
            var t_idx = self.schema.find_table_index(upd.table_name)
            if t_idx < 0:
                raise Error("no such table: " + upd.table_name)
            var tbl_def = self.schema.tables[t_idx].copy()
            var btree_idx = tbl_def.btree_idx
            var col_names = self._col_names(tbl_def)
            var alias = tbl_def.rowid_alias_index()
            for s in range(len(upd.assignments)):
                if tbl_def.find_column_index(upd.assignments[s].col_name) < 0:
                    raise Error("no such column: " + upd.assignments[s].col_name)

            # Compute every new row first, then apply them atomically.
            var old_rowids = List[Int64]()
            var old_values = List[List[Value]]()
            var new_values = List[List[Value]]()
            var eval_names = col_names.copy()
            eval_names.append("rowid")
            var n_cells = self.tables[btree_idx].cell_count()
            for i in range(n_cells):
                var cell = self.tables[btree_idx].get_cell(i)
                var row_vals = self._full_row_values(tbl_def, cell.rowid, cell.payload)
                var eval_vals = row_vals.copy()
                eval_vals.append(Value.of_int(cell.rowid))
                var row = Row(eval_vals, eval_names)
                if len(upd.where_expr) > 0:
                    if not _is_true(eval_expr_row(upd.where_expr[0], row, eval_names, fn_registry=fn_reg)):
                        continue
                var new_vals = row_vals.copy()
                for s in range(len(upd.assignments)):
                    var c = tbl_def.find_column_index(upd.assignments[s].col_name)
                    new_vals[c] = eval_expr_row(upd.assignments[s].expr, row, eval_names, fn_registry=fn_reg)
                old_rowids.append(cell.rowid)
                old_values.append(row_vals^)
                new_values.append(new_vals^)

            var assigned = List[String]()
            for s in range(len(upd.assignments)):
                assigned.append(upd.assignments[s].col_name)
            for i in range(len(old_rowids)):
                self._fire_triggers(tbl_def, TRIGGER_BEFORE, TRIGGER_EVENT_UPDATE, old_values[i], new_values[i], old_rowids[i], assigned)
            var bt_snapshot = self.tables[btree_idx].copy()
            var changed = List[Int64]()
            try:
                for i in range(len(old_rowids)):
                    _ = self.tables[btree_idx].delete(old_rowids[i])
                for i in range(len(old_rowids)):
                    var new_rowid = old_rowids[i]
                    if alias >= 0:
                        if new_values[i][alias].is_null():
                            raise Error("datatype mismatch: " + tbl_def.name + "." + tbl_def.columns[alias].name + " must be an integer")
                        new_rowid = self._coerce_rowid(new_values[i][alias], tbl_def, alias)
                        new_values[i][alias] = Value.of_int(new_rowid)
                        if self.tables[btree_idx].contains(new_rowid):
                            raise Error("UNIQUE constraint failed: " + tbl_def.name + "." + tbl_def.columns[alias].name)
                    self.tables[btree_idx].insert(new_rowid, encode_record(new_values[i]))
                    changed.append(new_rowid)
                self._validate_table(t_idx, changed)
            except e:
                self.tables[btree_idx] = bt_snapshot^
                raise e^
            for i in range(len(changed)):
                if changed[i] >= self.schema.tables[t_idx].auto_rowid:
                    self.schema.tables[t_idx].auto_rowid = changed[i] + 1

            for i in range(len(changed)):
                self._fire_triggers(tbl_def, TRIGGER_AFTER, TRIGGER_EVENT_UPDATE, old_values[i], new_values[i], changed[i], assigned)
            var rows_updated = len(changed)
            self.change_count = rows_updated
            self.total_change_count += rows_updated
            self._persist()

        # 7. DELETE
        elif st == STMT_DELETE:
            var fn_reg = Optional(self.fn_registry.copy())
            var del_stmt = ast.delete_stmt[0].copy()
            var tbl_opt = self.schema.find_table(del_stmt.table_name)
            if not tbl_opt:
                raise Error("no such table: " + del_stmt.table_name)
            var tbl_def = tbl_opt.value()
            var btree_idx = tbl_def.btree_idx

            var col_names = List[String]()
            for c in range(len(tbl_def.columns)):
                col_names.append(tbl_def.columns[c].name)

            if tbl_def.is_virtual:
                var mod_idx = -1
                for i in range(len(self.vtab_modules)):
                    if nocase_compare(self.vtab_modules[i].module_name, tbl_def.virtual_module) == 0:
                        mod_idx = i
                        break
                if mod_idx >= 0:
                    var vtab_opt = self.vtab_modules[mod_idx].get_table(del_stmt.table_name)
                    if vtab_opt:
                        var vt = vtab_opt.value()
                        var to_del = List[Int64]()
                        for r_idx in range(len(vt.rows)):
                            var r = vt.rows[r_idx]
                            var matches = True
                            if len(del_stmt.where_expr) > 0:
                                var w_res = eval_expr_row(del_stmt.where_expr[0], r, col_names, fn_registry=fn_reg)
                                if w_res.is_null() or w_res.to_int() == 0:
                                    matches = False
                            if matches:
                                to_del.append(Int64(r_idx + 1))
                        for d_i in range(len(to_del)):
                            _ = self.vtab_modules[mod_idx].update_delete(del_stmt.table_name, to_del[d_i])
                        self.change_count = len(to_del)
                        self.total_change_count += len(to_del)
                        return
                else:
                    raise Error("Virtual table module not found: " + tbl_def.virtual_module)

            var to_delete = List[Int64]()
            var deleted_values = List[List[Value]]()
            var del_eval_names = col_names.copy()
            del_eval_names.append("rowid")
            var n_cells = self.tables[btree_idx].cell_count()

            for i in range(n_cells):
                var cell = self.tables[btree_idx].get_cell(i)
                var row_vals = self._full_row_values(tbl_def, cell.rowid, cell.payload)
                var eval_vals = row_vals.copy()
                eval_vals.append(Value.of_int(cell.rowid))
                var row = Row(eval_vals, del_eval_names)

                var matches = True
                if len(del_stmt.where_expr) > 0:
                    var w_res = eval_expr_row(del_stmt.where_expr[0], row, del_eval_names, fn_registry=fn_reg)
                    if not _is_true(w_res):
                        matches = False

                if matches:
                    to_delete.append(cell.rowid)
                    deleted_values.append(row_vals^)

            var no_new = List[Value]()
            for i in range(len(to_delete)):
                self._fire_triggers(tbl_def, TRIGGER_BEFORE, TRIGGER_EVENT_DELETE, deleted_values[i], no_new, to_delete[i], List[String]())
            for i in range(len(to_delete)):
                _ = self.tables[btree_idx].delete(to_delete[i])
            for i in range(len(to_delete)):
                self._fire_triggers(tbl_def, TRIGGER_AFTER, TRIGGER_EVENT_DELETE, deleted_values[i], no_new, to_delete[i], List[String]())

            var rows_deleted = len(to_delete)
            self.change_count = rows_deleted
            self.total_change_count += rows_deleted
            self._persist()

        # 8. SELECT
        elif st == STMT_SELECT:
            self._sync_if_stale()
            self.change_count = -1
            self._execute_select_internal(ast.select_stmt[0].copy(), out_rows, out_cols)

        # 9. PRAGMA
        elif st == STMT_PRAGMA:
            var prg = ast.pragma_stmt[0].copy()
            self.change_count = -1
            if nocase_compare(prg.pragma_name, "table_info") == 0:
                out_cols.append("cid")
                out_cols.append("name")
                out_cols.append("type")
                out_cols.append("notnull")
                out_cols.append("dfl_value")
                out_cols.append("pk")
                var tbl_opt = self.schema.find_table(prg.pragma_arg)
                if tbl_opt:
                    var tbl = tbl_opt.value()
                    for c in range(len(tbl.columns)):
                        var col = tbl.columns[c]
                        var type_str = "TEXT"
                        if col.type_affinity == SQLITE_INTEGER:
                            type_str = "INTEGER"
                        elif col.type_affinity == SQLITE_FLOAT:
                            type_str = "REAL"
                        elif col.type_affinity == SQLITE_BLOB:
                            type_str = "BLOB"
                        var vals = List[Value]()
                        vals.append(Value.of_int(Int64(c)))
                        vals.append(Value.of_text(col.name))
                        vals.append(Value.of_text(type_str))
                        vals.append(Value.of_int(Int64(1 if col.not_null else 0)))
                        vals.append(col.default_value.copy())
                        vals.append(Value.of_int(Int64(1 if col.is_primary_key else 0)))
                        out_rows.append(Row(vals, out_cols.copy()))
            elif nocase_compare(prg.pragma_name, "index_list") == 0:
                out_cols.append("seq")
                out_cols.append("name")
                out_cols.append("unique")
                out_cols.append("origin")
                out_cols.append("partial")
                var seq = 0
                for i in range(len(self.schema.indices)):
                    var idx = self.schema.indices[i]
                    if nocase_compare(idx.table_name, prg.pragma_arg) == 0:
                        var vals = List[Value]()
                        vals.append(Value.of_int(Int64(seq)))
                        vals.append(Value.of_text(idx.name))
                        vals.append(Value.of_int(Int64(1 if idx.is_unique else 0)))
                        vals.append(Value.of_text("c"))
                        vals.append(Value.of_int(Int64(0)))
                        out_rows.append(Row(vals, out_cols.copy()))
                        seq += 1
            elif nocase_compare(prg.pragma_name, "user_version") == 0:
                out_cols.append("user_version")
                if prg.has_val:
                    self._check_writable()
                    self.schema.user_version = Int64(atol(prg.pragma_val))
                    self._persist()
                else:
                    var vals = List[Value]()
                    vals.append(Value.of_int(self.schema.user_version))
                    out_rows.append(Row(vals, out_cols.copy()))
            elif nocase_compare(prg.pragma_name, "journal_mode") == 0:
                out_cols.append("journal_mode")
                if prg.has_val:
                    var m = prg.pragma_val
                    if nocase_compare(m, "WAL") == 0:
                        self.journal_mode = JOURNAL_MODE_WAL
                    elif nocase_compare(m, "PERSIST") == 0:
                        self.journal_mode = JOURNAL_MODE_PERSIST
                    elif nocase_compare(m, "TRUNCATE") == 0:
                        self.journal_mode = JOURNAL_MODE_TRUNCATE
                    elif nocase_compare(m, "MEMORY") == 0:
                        self.journal_mode = JOURNAL_MODE_MEMORY
                    elif nocase_compare(m, "OFF") == 0:
                        self.journal_mode = JOURNAL_MODE_OFF
                    else:
                        self.journal_mode = JOURNAL_MODE_DELETE
                var mode_str = "delete"
                if self.journal_mode == JOURNAL_MODE_WAL:
                    mode_str = "wal"
                elif self.journal_mode == JOURNAL_MODE_PERSIST:
                    mode_str = "persist"
                elif self.journal_mode == JOURNAL_MODE_TRUNCATE:
                    mode_str = "truncate"
                elif self.journal_mode == JOURNAL_MODE_MEMORY:
                    mode_str = "memory"
                elif self.journal_mode == JOURNAL_MODE_OFF:
                    mode_str = "off"
                var vals = List[Value]()
                vals.append(Value.of_text(mode_str))
                out_rows.append(Row(vals, out_cols.copy()))
            elif nocase_compare(prg.pragma_name, "wal_checkpoint") == 0:
                out_cols.append("busy")
                out_cols.append("log")
                out_cols.append("checkpointed")
                if self.autocommit_mode and self.read_only_reason == "":
                    self._save_to_disk()
                var vals = List[Value]()
                vals.append(Value.of_int(0))
                vals.append(Value.of_int(0))
                vals.append(Value.of_int(0))
                out_rows.append(Row(vals, out_cols.copy()))

        # 10. ALTER TABLE
        elif st == STMT_ALTER_TABLE:
            var alt = ast.alter_table_stmt[0].copy()
            var t_idx = self.schema.find_table_index(alt.table_name)
            if t_idx < 0:
                raise Error("no such table: " + alt.table_name)
            var tbl = self.schema.tables[t_idx].copy()
            if tbl.is_virtual:
                raise Error("virtual tables may not be altered")
            if tbl.name.lower().startswith("sqlite_"):
                raise Error("table " + tbl.name + " may not be altered")
            if alt.op_type == ALTER_RENAME_TABLE:
                var new_name = alt.new_name
                var in_use = self.schema.name_in_use(new_name)
                if in_use != "" and nocase_compare(new_name, tbl.name) != 0:
                    raise Error("there is already another table or index with this name: " + new_name)
                if new_name.lower().startswith("sqlite_"):
                    raise Error("object name reserved for internal use: " + new_name)
                var old_name = tbl.name
                self.schema.tables[t_idx].name = new_name
                self.schema.tables[t_idx].sql = replace_create_name(tbl.to_sql(), new_name)
                for a in range(len(self.schema.tables[t_idx].auto_indexes)):
                    var a_name = self.schema.tables[t_idx].auto_indexes[a].name
                    var suffix = a_name.split("_")[len(a_name.split("_")) - 1]
                    self.schema.tables[t_idx].auto_indexes[a].name = "sqlite_autoindex_" + new_name + "_" + String(suffix)
                    self.schema.tables[t_idx].auto_indexes[a].table_name = new_name
                for i in range(len(self.schema.indices)):
                    if nocase_compare(self.schema.indices[i].table_name, old_name) == 0:
                        self.schema.indices[i].table_name = new_name
                        self.schema.indices[i].sql = rename_identifier_in_sql(self.schema.indices[i].sql, old_name, new_name, False)
                for i in range(len(self.schema.triggers)):
                    if nocase_compare(self.schema.triggers[i].table_name, old_name) == 0:
                        self.schema.triggers[i].table_name = new_name
                    self.schema.triggers[i].sql = rename_identifier_in_sql(self.schema.triggers[i].sql, old_name, new_name, False)
                    self.schema.triggers[i].action_sql = rename_identifier_in_sql(self.schema.triggers[i].action_sql, old_name, new_name, False)
                for v in range(len(self.schema.views)):
                    self.schema.views[v].sql = rename_identifier_in_sql(self.schema.views[v].sql, old_name, new_name, True)
            elif alt.op_type == ALTER_ADD_COLUMN:
                var col = alt.column_def[0].copy()
                if tbl.find_column_index(col.name) >= 0:
                    raise Error("duplicate column name: " + col.name)
                var up = col.default_expr_sql.upper()
                if up == "CURRENT_TIMESTAMP" or up == "CURRENT_DATE" or up == "CURRENT_TIME":
                    raise Error("Cannot add a column with non-constant default")
                var def_val = self._column_default(col)
                # Existing rows get the default (SQLite reads short records the same way).
                var bt = self.tables[tbl.btree_idx].copy()
                var new_bt = MemBTree()
                for r in range(bt.cell_count()):
                    var cell = bt.get_cell(r)
                    var vals = self._full_row_values(tbl, cell.rowid, cell.payload)
                    vals.append(def_val.copy())
                    new_bt.insert(cell.rowid, encode_record(vals))
                self.tables[tbl.btree_idx] = new_bt^
                self.schema.tables[t_idx].add_column(col)
                self.schema.tables[t_idx].sql = add_column_to_create_sql(tbl.to_sql(), alter_add_column_text(sql))
            elif alt.op_type == ALTER_RENAME_COLUMN:
                var nb = alt.new_name.as_bytes()
                var colon_pos = -1
                for b in range(len(nb)):
                    if nb[b] == 58:  # ':'
                        colon_pos = b
                        break
                if colon_pos < 0:
                    raise Error("malformed RENAME COLUMN")
                var old_c = String(StringSlice(unsafe_from_utf8=nb[0:colon_pos]))
                var new_c = String(StringSlice(unsafe_from_utf8=nb[colon_pos + 1:len(nb)]))
                var c_idx = tbl.find_column_index(old_c)
                if c_idx < 0:
                    raise Error("no such column: \"" + old_c + "\"")
                if tbl.find_column_index(new_c) >= 0 and nocase_compare(old_c, new_c) != 0:
                    raise Error("duplicate column name: " + new_c)
                self.schema.tables[t_idx].columns[c_idx].name = new_c
                self.schema.tables[t_idx].sql = rename_identifier_in_sql(tbl.to_sql(), old_c, new_c, True)
                for a in range(len(self.schema.tables[t_idx].auto_indexes)):
                    for k in range(len(self.schema.tables[t_idx].auto_indexes[a].columns)):
                        if nocase_compare(self.schema.tables[t_idx].auto_indexes[a].columns[k], old_c) == 0:
                            self.schema.tables[t_idx].auto_indexes[a].columns[k] = new_c
                # Triggers on the table, and triggers/views that reference it, use the new name too.
                for i in range(len(self.schema.triggers)):
                    if nocase_compare(self.schema.triggers[i].table_name, tbl.name) == 0 or _sql_mentions(self.schema.triggers[i].sql, tbl.name):
                        self.schema.triggers[i].sql = rename_identifier_in_sql(self.schema.triggers[i].sql, old_c, new_c, False)
                for v in range(len(self.schema.views)):
                    if _sql_mentions(self.schema.views[v].sql, tbl.name):
                        self.schema.views[v].sql = rename_identifier_in_sql(self.schema.views[v].sql, old_c, new_c, False)
                for i in range(len(self.schema.indices)):
                    if nocase_compare(self.schema.indices[i].table_name, tbl.name) == 0:
                        self.schema.indices[i].sql = rename_identifier_in_sql(self.schema.indices[i].sql, old_c, new_c, True)
                        for k in range(len(self.schema.indices[i].columns)):
                            if nocase_compare(self.schema.indices[i].columns[k], old_c) == 0:
                                self.schema.indices[i].columns[k] = new_c
            self.change_count = 0
            self._persist()

        # 11. CREATE VIEW
        elif st == STMT_CREATE_VIEW:
            var cv = ast.create_view_stmt[0].copy()
            var in_use = self.schema.name_in_use(cv.view_name)
            if in_use != "":
                if cv.if_not_exists and (in_use == "view" or in_use == "table"):
                    self.change_count = 0
                    return
                raise Error(in_use + " " + cv.view_name + " already exists")
            self.schema.add_view(ViewDef(cv.view_name, canonical_create_sql(sql)))
            self.change_count = 0
            self._persist()

        # 12. DROP VIEW
        elif st == STMT_DROP_VIEW:
            var dv = ast.drop_view_stmt[0].copy()
            if not self.schema.drop_view(dv.view_name):
                if not dv.if_exists:
                    raise Error("no such view: " + dv.view_name)
                self.change_count = 0
                return
            self.change_count = 0
            self._persist()

        # 13. CREATE TRIGGER
        elif st == STMT_CREATE_TRIGGER:
            var ct = ast.create_trigger_stmt[0].copy()
            if self.schema.find_trigger(ct.name):
                if ct.if_not_exists:
                    self.change_count = 0
                    return
                raise Error("trigger " + ct.name + " already exists")
            var tt_idx = self.schema.find_table_index(ct.table_name)
            if tt_idx < 0:
                if self.schema.find_view(ct.table_name):
                    raise Error("cannot create trigger on view: " + ct.table_name)
                raise Error("no such table: main." + ct.table_name)
            var new_trg = TriggerDef(ct.name, ct.timing, ct.event_type, ct.table_name, ct.action_sql, canonical_create_sql(sql))
            # Validate the body now (SQLite rejects a malformed trigger at CREATE time).
            var when_sql = String()
            var update_of = List[String]()
            var body = List[String]()
            self._trigger_parts(new_trg, when_sql, update_of, body)
            if len(body) == 0:
                raise Error("trigger " + ct.name + " has an empty body")
            var t_tbl = self.schema.tables[tt_idx].copy()
            var nulls = List[Value]()
            for _ in range(len(t_tbl.columns)):
                nulls.append(Value.of_null())
            for k in range(len(body)):
                _ = parse_sql(_bind_old_new(tokenize_sql(body[k]), t_tbl, nulls, nulls, 0))
            if when_sql != "":
                var p = 0
                _ = parse_expr(_bind_old_new(tokenize_sql(when_sql), t_tbl, nulls, nulls, 0), p)
            self.schema.add_trigger(new_trg)
            self.change_count = 0
            self._persist()

        # 14. DROP TRIGGER
        elif st == STMT_DROP_TRIGGER:
            var dt = ast.drop_trigger_stmt[0].copy()
            if not self.schema.drop_trigger(dt.name):
                if not dt.if_exists:
                    raise Error("no such trigger: " + dt.name)
                self.change_count = 0
                return
            self.change_count = 0
            self._persist()

        # 15. CREATE VIRTUAL TABLE
        elif st == STMT_CREATE_VIRTUAL_TABLE:
            var cv = ast.create_virtual_table_stmt[0].copy()
            if self.schema.name_in_use(cv.table_name) != "":
                raise Error("table " + cv.table_name + " already exists")
            var mod_idx = -1
            for i in range(len(self.vtab_modules)):
                if nocase_compare(self.vtab_modules[i].module_name, cv.module_name) == 0:
                    mod_idx = i
                    break
            if mod_idx < 0:
                self.vtab_modules.append(VirtualTableModule(cv.module_name))
                mod_idx = len(self.vtab_modules) - 1
            
            var vtab = self.vtab_modules[mod_idx].create(cv.table_name, cv.arguments_str)
            var tbl_def = TableDef(cv.table_name, -1, True, cv.module_name, cv.arguments_str)
            for col_i in range(len(vtab.column_names)):
                tbl_def.add_column(ColumnDef(vtab.column_names[col_i], SQLITE_TEXT))
            self.schema.add_table(tbl_def)
            self.change_count = 0

    def _resolve_subqueries(mut self, mut expr: Expr) raises:
        """ Pre-evaluates any scalar subqueries inside an expression tree."""
        if expr.kind == EXPR_FUNC and expr.func_name == "SUBQUERY":
            var target_tbl = expr.col_name
            if target_tbl != "" and len(expr.args) > 0:
                var sub_sel = SelectStmt()
                sub_sel.table_name = target_tbl
                sub_sel.columns.append(SelectColumn(expr.args[0].copy()))
                var sub_rows = List[Row]()
                var sub_cols = List[String]()
                self._execute_select_internal(sub_sel, sub_rows, sub_cols)
                if len(sub_rows) > 0 and len(sub_rows[0]) > 0:
                    var scalar_val = sub_rows[0][0].copy()
                    expr = Expr.literal(scalar_val)
                    return
        for i in range(len(expr.args)):
            self._resolve_subqueries(expr.args[i])

    def _execute_select_internal(mut self, sel: SelectStmt, mut out_rows: List[Row], mut out_col_names: List[String]) raises:
        """ Executes a SELECT. CTE tables it materializes exist only while it runs."""
        var n_schema_tables = len(self.schema.tables)
        var n_btrees = len(self.tables)
        try:
            self._execute_select_core(sel, out_rows, out_col_names)
        except e:
            self._drop_temp_relations(n_schema_tables, n_btrees)
            raise e^
        self._drop_temp_relations(n_schema_tables, n_btrees)

    def _drop_temp_relations(mut self, n_schema_tables: Int, n_btrees: Int):
        while len(self.schema.tables) > n_schema_tables:
            _ = self.schema.tables.pop()
        while len(self.tables) > n_btrees:
            _ = self.tables.pop()

    def _load_relation(
            mut self,
            name: String,
            prefix: String,
            qualify: Bool,
            mut col_names: List[String],
            mut hidden: List[Bool],
            mut rows: List[List[Value]],
        ) raises:
        """ Appends the columns and rows of a table, CTE, virtual table or view.

        Tables get a trailing hidden `rowid` column (also reachable as oid / _rowid_), which
        `SELECT *` leaves out. With `qualify`, names are prefixed `alias.` (used by JOINs)."""
        var q = prefix + "." if qualify else String()
        var t_idx = self.schema.find_table_index(name)
        if t_idx >= 0:
            var tbl = self.schema.tables[t_idx].copy()
            if tbl.is_virtual:
                var mod_idx = -1
                for i in range(len(self.vtab_modules)):
                    if nocase_compare(self.vtab_modules[i].module_name, tbl.virtual_module) == 0:
                        mod_idx = i
                        break
                if mod_idx < 0:
                    raise Error("Virtual table module not found: " + tbl.virtual_module)
                var vtab_opt = self.vtab_modules[mod_idx].get_table(name)
                if not vtab_opt:
                    return
                var vt = vtab_opt.value()
                for c in range(len(vt.column_names)):
                    col_names.append(q + vt.column_names[c])
                    hidden.append(False)
                col_names.append(q + "rowid")
                hidden.append(True)
                for r_idx in range(len(vt.rows)):
                    var vals = List[Value]()
                    for c in range(len(vt.rows[r_idx])):
                        vals.append(vt.rows[r_idx][c].copy())
                    while len(vals) < len(vt.column_names):
                        vals.append(Value.of_null())
                    vals.append(Value.of_int(Int64(r_idx + 1)))
                    rows.append(vals^)
                return
            for c in range(len(tbl.columns)):
                col_names.append(q + tbl.columns[c].name)
                hidden.append(False)
            col_names.append(q + "rowid")
            hidden.append(True)
            var bt = self.tables[tbl.btree_idx].copy()
            for i in range(bt.cell_count()):
                var cell = bt.get_cell(i)
                var vals = self._full_row_values(tbl, cell.rowid, cell.payload)
                vals.append(Value.of_int(cell.rowid))
                rows.append(vals^)
            return

        var view_opt = self.schema.find_view(name)
        if view_opt:
            if self._view_depth >= 64:
                raise Error("view " + name + " is circularly defined")
            var ast = parse_sql(tokenize_sql(view_opt.value().sql))
            if len(ast.create_view_stmt) == 0 or len(ast.create_view_stmt[0].select_stmt) == 0:
                raise Error("malformed view definition: " + name)
            var cv = ast.create_view_stmt[0].copy()
            var v_rows = List[Row]()
            var v_cols = List[String]()
            self._view_depth += 1
            try:
                self._execute_select_internal(cv.select_stmt[0].copy(), v_rows, v_cols)
            except e:
                self._view_depth -= 1
                raise e^
            self._view_depth -= 1
            if len(cv.column_names) > 0:
                if len(cv.column_names) != len(v_cols):
                    raise Error("expected " + String(len(cv.column_names)) + " columns for '" + name + "' but got " + String(len(v_cols)))
                v_cols = cv.column_names.copy()
            for c in range(len(v_cols)):
                col_names.append(q + v_cols[c])
                hidden.append(False)
            for r in range(len(v_rows)):
                var vals = List[Value]()
                for c in range(len(v_rows[r].values)):
                    vals.append(v_rows[r].values[c].copy())
                rows.append(vals^)
            return
        raise Error("no such table: " + name)

    def _execute_select_core(mut self, sel: SelectStmt, mut out_rows: List[Row], mut out_col_names: List[String]) raises:
        """ Executes a SELECT query AST directly in pure Mojo."""
        var empty_row = Row(List[Value](), List[String]())
        var fn_reg = Optional(self.fn_registry.copy())

        # Pre-resolve subqueries in WHERE clause if present
        var local_where = sel.where_expr.copy()
        if len(local_where) > 0:
            self._resolve_subqueries(local_where[0])

        # Process CTE definitions (WITH name AS (subquery) / WITH RECURSIVE)
        if len(sel.ctes) > 0:
            for cte_idx in range(len(sel.ctes)):
                var cte = sel.ctes[cte_idx].copy()
                if len(cte.subquery) > 0:
                    var cte_sub = cte.subquery[0].copy()
                    var cte_rows = List[Row]()
                    var cte_cols = List[String]()

                    if sel.is_recursive_cte and cte_sub.compound_op == COMPOUND_UNION_ALL and len(cte_sub.compound_next) > 0:
                        # Recursive CTE: evaluate anchor step first
                        var anchor_sub = cte_sub.copy()
                        anchor_sub.compound_op = COMPOUND_NONE
                        anchor_sub.compound_next = List[SelectStmt]()
                        self._execute_select_internal(anchor_sub, cte_rows, cte_cols)

                        # Create temporary table for CTE in schema
                        var temp_t = TableDef(cte.name, len(self.tables))
                        if len(cte.columns) > 0:
                            for c in range(len(cte.columns)):
                                temp_t.add_column(ColumnDef(cte.columns[c], SQLITE_INTEGER, False))
                        else:
                            for c in range(len(cte_cols)):
                                temp_t.add_column(ColumnDef(cte_cols[c], SQLITE_INTEGER, False))
                        self.schema.add_table(temp_t)
                        var temp_btree = MemBTree()
                        for r in range(len(cte_rows)):
                            var vals = List[Value]()
                            for c in range(len(cte_rows[r])):
                                vals.append(cte_rows[r][c].copy())
                            temp_btree.insert(Int64(r + 1), encode_record(vals))
                        self.tables.append(temp_btree^)

                        var cur_idx = self.schema.find_table_index(cte.name)
                        var bt_idx = self.schema.tables[cur_idx].btree_idx
                        var all_accumulated = List[Row]()
                        for r in range(len(cte_rows)):
                            all_accumulated.append(cte_rows[r].copy())

                        var working_rows = List[Row]()
                        for r in range(len(cte_rows)):
                            working_rows.append(cte_rows[r].copy())

                        # Iterative recursive step (up to 1000 iterations limit)
                        var iter_count = 0
                        var rec_sub = cte_sub.compound_next[0].copy()
                        while iter_count < 1000:
                            # Populate temp table with only current working rows
                            self.tables[bt_idx] = MemBTree()
                            for r in range(len(working_rows)):
                                var vals = List[Value]()
                                for c in range(len(working_rows[r])):
                                    vals.append(working_rows[r][c].copy())
                                self.tables[bt_idx].insert(Int64(r + 1), encode_record(vals))

                            var step_rows = List[Row]()
                            var step_cols = List[String]()
                            self._execute_select_internal(rec_sub.copy(), step_rows, step_cols)
                            if len(step_rows) == 0:
                                break

                            working_rows = List[Row]()
                            for r in range(len(step_rows)):
                                all_accumulated.append(step_rows[r].copy())
                                working_rows.append(step_rows[r].copy())
                            iter_count += 1

                        # Store all accumulated rows into final CTE table
                        self.tables[bt_idx] = MemBTree()
                        for r in range(len(all_accumulated)):
                            var vals = List[Value]()
                            for c in range(len(all_accumulated[r])):
                                vals.append(all_accumulated[r][c].copy())
                            self.tables[bt_idx].insert(Int64(r + 1), encode_record(vals))
                    else:
                        self._execute_select_internal(cte_sub, cte_rows, cte_cols)
                        var temp_t = TableDef(cte.name, len(self.tables))
                        if len(cte.columns) > 0:
                            for c in range(len(cte.columns)):
                                temp_t.add_column(ColumnDef(cte.columns[c], SQLITE_TEXT, False))
                        else:
                            for c in range(len(cte_cols)):
                                temp_t.add_column(ColumnDef(cte_cols[c], SQLITE_TEXT, False))
                        self.schema.add_table(temp_t)
                        var temp_btree = MemBTree()
                        for r in range(len(cte_rows)):
                            var vals = List[Value]()
                            for c in range(len(cte_rows[r])):
                                vals.append(cte_rows[r][c].copy())
                            temp_btree.insert(Int64(r + 1), encode_record(vals))
                        self.tables.append(temp_btree^)

        # A. Constant Query without FROM table and without subquery in FROM
        if sel.table_name == "" and len(sel.from_subquery) == 0:
            var res_vals = List[Value]()
            for c in range(len(sel.columns)):
                var col = sel.columns[c]
                var v = eval_expr_row(col.expr, empty_row, List[String](), fn_registry=fn_reg)
                res_vals.append(v^)
                if col.col_alias != "":
                    out_col_names.append(col.col_alias)
                elif col.expr.kind == EXPR_COLUMN:
                    out_col_names.append(col.expr.col_name)
                elif col.expr.kind == EXPR_FUNC:
                    out_col_names.append(col.expr.func_name)
                else:
                    out_col_names.append("col_" + String(c))
            var row = Row(res_vals, out_col_names.copy())
            out_rows.append(row^)
            return

        # Check virtual sqlite_master / sqlite_schema
        var is_master = nocase_compare(sel.table_name, "sqlite_master") == 0 or nocase_compare(sel.table_name, "sqlite_schema") == 0
        var table_col_names = List[String]()
        var hidden_cols = List[Bool]()  # parallel to table_col_names: hidden rowid columns
        var candidate_rows = List[Row]()

        if is_master:
            table_col_names.append("type")
            table_col_names.append("name")
            table_col_names.append("tbl_name")
            table_col_names.append("rootpage")
            table_col_names.append("sql")
            for t in range(len(self.schema.tables)):
                var tbl = self.schema.tables[t]
                var vals = List[Value]()
                vals.append(Value.of_text("table"))
                vals.append(Value.of_text(tbl.name))
                vals.append(Value.of_text(tbl.name))
                vals.append(Value.of_int(Int64(tbl.btree_idx + 1)))
                if tbl.is_virtual:
                    vals.append(Value.of_text("CREATE VIRTUAL TABLE " + tbl.name + " USING " + tbl.virtual_module + "(" + tbl.virtual_args + ")"))
                else:
                    vals.append(Value.of_text(tbl.to_sql()))
                candidate_rows.append(Row(vals, table_col_names.copy()))
                for a in range(len(tbl.auto_indexes)):
                    var a_vals = List[Value]()
                    a_vals.append(Value.of_text("index"))
                    a_vals.append(Value.of_text(tbl.auto_indexes[a].name))
                    a_vals.append(Value.of_text(tbl.name))
                    a_vals.append(Value.of_int(0))
                    a_vals.append(Value.of_null())
                    candidate_rows.append(Row(a_vals, table_col_names.copy()))
            for r in range(len(self.schema.extra_master_rows)):
                var raw = self.schema.extra_master_rows[r]
                var vals = List[Value]()
                vals.append(Value.of_text(raw.type_name))
                vals.append(Value.of_text(raw.name))
                vals.append(Value.of_text(raw.tbl_name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text(raw.sql))
                candidate_rows.append(Row(vals, table_col_names.copy()))
            for i in range(len(self.schema.indices)):
                var idx = self.schema.indices[i]
                var vals = List[Value]()
                vals.append(Value.of_text("index"))
                vals.append(Value.of_text(idx.name))
                vals.append(Value.of_text(idx.table_name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text(idx.sql if idx.sql != "" else "CREATE INDEX " + idx.name + " ON " + idx.table_name))
                candidate_rows.append(Row(vals, table_col_names.copy()))
            for v in range(len(self.schema.views)):
                var view = self.schema.views[v]
                var vals = List[Value]()
                vals.append(Value.of_text("view"))
                vals.append(Value.of_text(view.name))
                vals.append(Value.of_text(view.name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text(view.sql))
                candidate_rows.append(Row(vals, table_col_names.copy()))
            for tr in range(len(self.schema.triggers)):
                var trg = self.schema.triggers[tr]
                var vals = List[Value]()
                vals.append(Value.of_text("trigger"))
                vals.append(Value.of_text(trg.name))
                vals.append(Value.of_text(trg.table_name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text(trg.sql if trg.sql != "" else "CREATE TRIGGER " + trg.name + " " + trg.action_sql))
                candidate_rows.append(Row(vals, table_col_names.copy()))

        elif len(sel.from_subquery) > 0:
            # Derived table in FROM: FROM (SELECT ...) [AS alias]
            var sub_res_rows = List[Row]()
            var sub_res_cols = List[String]()
            self._execute_select_internal(sel.from_subquery[0].copy(), sub_res_rows, sub_res_cols)
            for c in range(len(sub_res_cols)):
                table_col_names.append(sub_res_cols[c])
            for r in range(len(sub_res_rows)):
                candidate_rows.append(sub_res_rows[r].copy())

        else:
            # B. Query over a table, CTE, view or virtual table (with optional JOINs)
            var prefix = sel.table_alias if sel.table_alias != "" else sel.table_name
            var rel_rows = List[List[Value]]()
            self._load_relation(sel.table_name, prefix, len(sel.joins) > 0, table_col_names, hidden_cols, rel_rows)
            for r in range(len(rel_rows)):
                candidate_rows.append(Row(rel_rows[r], table_col_names))

        while len(hidden_cols) < len(table_col_names):
            hidden_cols.append(False)

        # Process multi-table JOINs
        for j_idx in range(len(sel.joins)):
            var join_cl = sel.joins[j_idx]
            var j_col_names = List[String]()
            var j_hidden = List[Bool]()
            var j_rows = List[List[Value]]()
            var j_prefix = join_cl.table_alias if join_cl.table_alias != "" else join_cl.table_name
            self._load_relation(join_cl.table_name, j_prefix, True, j_col_names, j_hidden, j_rows)

            var new_table_col_names = table_col_names.copy()
            for c in range(len(j_col_names)):
                new_table_col_names.append(j_col_names[c])
                hidden_cols.append(j_hidden[c])

            var next_candidates = List[Row]()
            for r1 in range(len(candidate_rows)):
                var row1 = candidate_rows[r1]
                var matched_any = False
                for r2 in range(len(j_rows)):
                    var row2_vals = j_rows[r2].copy()
                    var comb_vals = List[Value]()
                    for c in range(len(row1)):
                        comb_vals.append(row1[c].copy())
                    for c in range(len(row2_vals)):
                        comb_vals.append(row2_vals[c].copy())
                    var comb_row = Row(comb_vals, new_table_col_names.copy())
                    var on_match = True
                    if len(join_cl.on_expr) > 0:
                        var on_res = eval_expr_row(join_cl.on_expr[0], comb_row, new_table_col_names, fn_registry=fn_reg)
                        if on_res.is_null() or on_res.to_int() == 0:
                            on_match = False
                    if on_match:
                        next_candidates.append(comb_row^)
                        matched_any = True
                if join_cl.join_type == JOIN_LEFT and not matched_any:
                    var comb_vals = List[Value]()
                    for c in range(len(row1)):
                        comb_vals.append(row1[c].copy())
                    for _ in range(len(j_col_names)):
                        comb_vals.append(Value.of_null())
                    var comb_row = Row(comb_vals, new_table_col_names.copy())
                    next_candidates.append(comb_row^)

            candidate_rows = next_candidates^
            table_col_names = new_table_col_names^

        var alias_col_names = List[String]()
        var alias_exprs = List[Expr]()
        for c in range(len(sel.columns)):
            if sel.columns[c].col_alias != "":
                alias_col_names.append(sel.columns[c].col_alias)
                alias_exprs.append(sel.columns[c].expr.copy())

        # 1. Apply WHERE filter
        if len(local_where) > 0:
            var filtered_rows = List[Row]()
            for r in range(len(candidate_rows)):
                var row = candidate_rows[r]
                var w_res = eval_expr_row(local_where[0], row, table_col_names, alias_col_names, alias_exprs, fn_registry=fn_reg)
                if not w_res.is_null() and w_res.to_int() != 0:
                    filtered_rows.append(row^)
            candidate_rows = filtered_rows^

        # 2. Check for Aggregates
        var has_aggregate = False
        for c in range(len(sel.columns)):
            if sel.columns[c].expr.kind == EXPR_FUNC:
                var fn_name = sel.columns[c].expr.func_name
                if (
                    nocase_compare(fn_name, "COUNT") == 0
                    or nocase_compare(fn_name, "SUM") == 0
                    or nocase_compare(fn_name, "TOTAL") == 0
                    or nocase_compare(fn_name, "AVG") == 0
                    or nocase_compare(fn_name, "MIN") == 0
                    or nocase_compare(fn_name, "MAX") == 0
                    or nocase_compare(fn_name, "GROUP_CONCAT") == 0
                ):
                    has_aggregate = True
                    break

        if sel.is_star:
            for c in range(len(table_col_names)):
                if not hidden_cols[c]:
                    out_col_names.append(table_col_names[c])
        else:
            for c in range(len(sel.columns)):
                var col = sel.columns[c]
                if col.expr.kind == EXPR_STAR:
                    # `*` or `t.*` mixed with other columns: expand to the visible columns
                    var star_pos = _star_positions(col.expr, table_col_names, hidden_cols, sel)
                    for k in range(len(star_pos)):
                        var full = table_col_names[star_pos[k]]
                        var dot = _find_dot(full)
                        out_col_names.append(String(full[byte=dot + 1:]) if dot >= 0 else full)
                elif col.col_alias != "":
                    out_col_names.append(col.col_alias)
                elif col.expr.kind == EXPR_COLUMN:
                    # SQLite labels `t.col` as `col`
                    var cn = col.expr.col_name
                    var cdot = _find_dot(cn)
                    out_col_names.append(String(cn[byte=cdot + 1:]) if cdot >= 0 else cn)
                elif col.expr.kind == EXPR_FUNC:
                    out_col_names.append(col.expr.func_name)
                else:
                    out_col_names.append("col_" + String(c))

        if has_aggregate and len(sel.group_by) == 0:
            var agg_vals = List[Value]()
            for c in range(len(sel.columns)):
                var expr = sel.columns[c].expr
                if expr.kind == EXPR_FUNC:
                    var fn_name = expr.func_name
                    if nocase_compare(fn_name, "COUNT") == 0:
                        if len(expr.args) > 0 and expr.args[0].kind == EXPR_STAR:
                            agg_vals.append(Value.of_int(Int64(len(candidate_rows))))
                        elif len(expr.args) > 0:
                            if expr.op == "DISTINCT":
                                var dist_vals = List[String]()
                                for r in range(len(candidate_rows)):
                                    var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        var s_val = v.to_string()
                                        var exists = False
                                        for d in range(len(dist_vals)):
                                            if dist_vals[d] == s_val:
                                                exists = True
                                                break
                                        if not exists:
                                            dist_vals.append(s_val)
                                agg_vals.append(Value.of_int(Int64(len(dist_vals))))
                            else:
                                var cnt = 0
                                for r in range(len(candidate_rows)):
                                    var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        cnt += 1
                                agg_vals.append(Value.of_int(Int64(cnt)))
                        else:
                            agg_vals.append(Value.of_int(Int64(len(candidate_rows))))
                    elif nocase_compare(fn_name, "SUM") == 0:
                        if len(candidate_rows) == 0:
                            agg_vals.append(Value.of_null())
                        else:
                            var sum_f: Float64 = 0.0
                            for r in range(len(candidate_rows)):
                                var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                                if not v.is_null():
                                    sum_f += v.to_float()
                            agg_vals.append(Value.of_float(sum_f))
                    elif nocase_compare(fn_name, "TOTAL") == 0:
                        var tot_f: Float64 = 0.0
                        for r in range(len(candidate_rows)):
                            var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                            if not v.is_null():
                                tot_f += v.to_float()
                        agg_vals.append(Value.of_float(tot_f))
                    elif nocase_compare(fn_name, "AVG") == 0:
                        var sum_f: Float64 = 0.0
                        var count_non_null = 0
                        for r in range(len(candidate_rows)):
                            var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                            if not v.is_null():
                                sum_f += v.to_float()
                                count_non_null += 1
                        if count_non_null > 0:
                            agg_vals.append(Value.of_float(sum_f / Float64(count_non_null)))
                        else:
                            agg_vals.append(Value.of_null())
                    elif nocase_compare(fn_name, "MIN") == 0:
                        var min_f: Optional[Float64] = None
                        for r in range(len(candidate_rows)):
                            var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                            if not v.is_null():
                                var f = v.to_float()
                                if not min_f or f < min_f.value():
                                    min_f = Optional(f)
                        if min_f:
                            agg_vals.append(Value.of_float(min_f.value()))
                        else:
                            agg_vals.append(Value.of_null())
                    elif nocase_compare(fn_name, "MAX") == 0:
                        var max_f: Optional[Float64] = None
                        for r in range(len(candidate_rows)):
                            var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                            if not v.is_null():
                                var f = v.to_float()
                                if not max_f or f > max_f.value():
                                    max_f = Optional(f)
                        if max_f:
                            agg_vals.append(Value.of_float(max_f.value()))
                        else:
                            agg_vals.append(Value.of_null())
                    elif nocase_compare(fn_name, "GROUP_CONCAT") == 0:
                        var sep = ","
                        if len(expr.args) >= 2:
                            sep = eval_expr_row(expr.args[1], empty_row, List[String](), fn_registry=fn_reg).to_string()
                        var g_str = String()
                        var first = True
                        for r in range(len(candidate_rows)):
                            var v = eval_expr_row(expr.args[0], candidate_rows[r], table_col_names, fn_registry=fn_reg)
                            if not v.is_null():
                                if not first:
                                    g_str += sep
                                g_str += v.to_string()
                                first = False
                        agg_vals.append(Value.of_text(g_str))
                else:
                    var v = eval_expr_row(expr, candidate_rows[0] if len(candidate_rows) > 0 else empty_row, table_col_names, fn_registry=fn_reg)
                    agg_vals.append(v^)

            out_rows.append(Row(agg_vals, out_col_names.copy()))

        # 3. GROUP BY Processing
        elif len(sel.group_by) > 0:
            var groups = List[String]()
            var group_rows = List[List[Row]]()

            for r in range(len(candidate_rows)):
                var row = candidate_rows[r]
                var grp_key = String()
                for g in range(len(sel.group_by)):
                    var target_g = sel.group_by[g]
                    var col_idx = -1
                    for tc in range(len(table_col_names)):
                        if (
                            nocase_compare(table_col_names[tc], target_g) == 0
                            or table_col_names[tc].endswith("." + target_g)
                            or target_g.endswith("." + table_col_names[tc])
                        ):
                            col_idx = tc
                            break
                    if col_idx >= 0 and col_idx < len(row):
                        grp_key += row[col_idx].to_string()
                    grp_key += "§"
                var grp_idx = -1
                for g in range(len(groups)):
                    if groups[g] == grp_key:
                        grp_idx = g
                        break
                if grp_idx >= 0:
                    group_rows[grp_idx].append(row)
                else:
                    groups.append(grp_key)
                    var new_g = List[Row]()
                    new_g.append(row)
                    group_rows.append(new_g^)

            for g in range(len(group_rows)):
                var g_sub = group_rows[g].copy()
                var row_vals = List[Value]()
                for c in range(len(sel.columns)):
                    var expr = sel.columns[c].expr
                    if expr.kind == EXPR_FUNC:
                        var fn_name = expr.func_name
                        if nocase_compare(fn_name, "SUM") == 0 or nocase_compare(fn_name, "TOTAL") == 0:
                            var sum_f: Float64 = 0.0
                            for r in range(len(g_sub)):
                                if len(expr.args) > 0:
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        sum_f += v.to_float()
                            row_vals.append(Value.of_float(sum_f))
                        elif nocase_compare(fn_name, "COUNT") == 0:
                            if len(expr.args) > 0 and expr.args[0].kind != EXPR_STAR:
                                var cnt = 0
                                for r in range(len(g_sub)):
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        cnt += 1
                                row_vals.append(Value.of_int(Int64(cnt)))
                            else:
                                row_vals.append(Value.of_int(Int64(len(g_sub))))
                        elif nocase_compare(fn_name, "AVG") == 0:
                            var sum_f: Float64 = 0.0
                            var cnt = 0
                            for r in range(len(g_sub)):
                                if len(expr.args) > 0:
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        sum_f += v.to_float()
                                        cnt += 1
                            if cnt > 0:
                                row_vals.append(Value.of_float(sum_f / Float64(cnt)))
                            else:
                                row_vals.append(Value.of_null())
                        elif nocase_compare(fn_name, "MIN") == 0:
                            var min_f: Optional[Float64] = None
                            for r in range(len(g_sub)):
                                if len(expr.args) > 0:
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        var f = v.to_float()
                                        if not min_f or f < min_f.value():
                                            min_f = Optional(f)
                            if min_f:
                                row_vals.append(Value.of_float(min_f.value()))
                            else:
                                row_vals.append(Value.of_null())
                        elif nocase_compare(fn_name, "MAX") == 0:
                            var max_f: Optional[Float64] = None
                            for r in range(len(g_sub)):
                                if len(expr.args) > 0:
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        var f = v.to_float()
                                        if not max_f or f > max_f.value():
                                            max_f = Optional(f)
                            if max_f:
                                row_vals.append(Value.of_float(max_f.value()))
                            else:
                                row_vals.append(Value.of_null())
                        elif nocase_compare(fn_name, "GROUP_CONCAT") == 0:
                            var sep = ","
                            if len(expr.args) >= 2:
                                sep = eval_expr_row(expr.args[1], empty_row, List[String](), fn_registry=fn_reg).to_string()
                            var g_str = String()
                            var first = True
                            for r in range(len(g_sub)):
                                if len(expr.args) > 0:
                                    var v = eval_expr_row(expr.args[0], g_sub[r], table_col_names, fn_registry=fn_reg)
                                    if not v.is_null():
                                        if not first:
                                            g_str += sep
                                        g_str += v.to_string()
                                        first = False
                            row_vals.append(Value.of_text(g_str))
                    else:
                        var v = eval_expr_row(expr, g_sub[0], table_col_names, fn_registry=fn_reg)
                        row_vals.append(v^)
                
                var out_row = Row(row_vals, out_col_names.copy())
                var pass_having = True
                if len(sel.having_expr) > 0:
                    var h_res = eval_expr_row(sel.having_expr[0], out_row, out_col_names, fn_registry=fn_reg)
                    if h_res.is_null() or h_res.to_int() == 0:
                        pass_having = False
                if pass_having:
                    out_rows.append(out_row^)

            # Sort aggregated groups if ORDER BY is present
            if len(sel.order_by) > 0 and len(out_rows) > 1:
                var order_expr = sel.order_by[0]
                var is_desc = order_expr.is_desc
                var n = len(out_rows)
                for i in range(n):
                    for j in range(0, n - i - 1):
                        var v1 = eval_expr_row(order_expr, out_rows[j], out_col_names, fn_registry=fn_reg)
                        var v2 = eval_expr_row(order_expr, out_rows[j + 1], out_col_names, fn_registry=fn_reg)
                        var swap = False
                        if v1.is_null() and not v2.is_null():
                            swap = is_desc
                        elif not v1.is_null() and v2.is_null():
                            swap = not is_desc
                        elif not v1.is_null() and not v2.is_null():
                            if is_desc:
                                if v1.type_tag == SQLITE_TEXT and v2.type_tag == SQLITE_TEXT:
                                    swap = v1.text_val < v2.text_val
                                else:
                                    swap = v1.to_float() < v2.to_float()
                            else:
                                if v1.type_tag == SQLITE_TEXT and v2.type_tag == SQLITE_TEXT:
                                    swap = v1.text_val > v2.text_val
                                else:
                                    swap = v1.to_float() > v2.to_float()
                        if swap:
                            var tmp = out_rows[j].copy()
                            out_rows[j] = out_rows[j + 1].copy()
                            out_rows[j + 1] = tmp^

        # 4. Standard Row-by-Row Projection (with ORDER BY sorting beforehand)
        else:
            # Sort candidate rows before projection
            if len(sel.order_by) > 0 and len(candidate_rows) > 1:
                var n = len(candidate_rows)
                for i in range(n):
                    for j in range(0, n - i - 1):
                        var swap = False
                        for o in range(len(sel.order_by)):
                            var order_expr = sel.order_by[o]
                            var is_desc = order_expr.is_desc
                            var v1 = eval_expr_row(order_expr, candidate_rows[j], table_col_names, alias_col_names, alias_exprs, fn_registry=fn_reg)
                            var v2 = eval_expr_row(order_expr, candidate_rows[j + 1], table_col_names, alias_col_names, alias_exprs, fn_registry=fn_reg)
                            if v1.is_null() and not v2.is_null():
                                swap = is_desc
                                break
                            elif not v1.is_null() and v2.is_null():
                                swap = not is_desc
                                break
                            elif not v1.is_null() and not v2.is_null():
                                if v1.type_tag == SQLITE_TEXT and v2.type_tag == SQLITE_TEXT:
                                    if v1.text_val != v2.text_val:
                                        swap = (v1.text_val < v2.text_val) if is_desc else (v1.text_val > v2.text_val)
                                        break
                                else:
                                    if v1.to_float() != v2.to_float():
                                        swap = (v1.to_float() < v2.to_float()) if is_desc else (v1.to_float() > v2.to_float())
                                        break
                        if swap:
                            var tmp = candidate_rows[j].copy()
                            candidate_rows[j] = candidate_rows[j + 1].copy()
                            candidate_rows[j + 1] = tmp^

            for r in range(len(candidate_rows)):
                var row = candidate_rows[r]
                var row_vals = List[Value]()
                if sel.is_star:
                    for c in range(len(row)):
                        if c >= len(hidden_cols) or not hidden_cols[c]:
                            row_vals.append(row[c].copy())
                else:
                    for c in range(len(sel.columns)):
                        var col = sel.columns[c]
                        if col.expr.is_window:
                            var fn_name = col.expr.func_name
                            
                            # Determine partition boundaries for candidate_rows[r]
                            var p_start = 0
                            var p_end = len(candidate_rows)
                            if len(col.expr.window_partition) > 0:
                                var p_expr = col.expr.window_partition[0]
                                var cur_p_val = eval_expr_row(p_expr, row, table_col_names, fn_registry=fn_reg)
                                while p_start < r:
                                    var v_start = eval_expr_row(p_expr, candidate_rows[p_start], table_col_names, fn_registry=fn_reg)
                                    if v_start.to_string() == cur_p_val.to_string():
                                        break
                                    p_start += 1
                                p_end = p_start
                                while p_end < len(candidate_rows):
                                    var v_end = eval_expr_row(p_expr, candidate_rows[p_end], table_col_names, fn_registry=fn_reg)
                                    if v_end.to_string() != cur_p_val.to_string():
                                        break
                                    p_end += 1

                            var row_offset_in_p = r - p_start
                            if nocase_compare(fn_name, "ROW_NUMBER") == 0:
                                row_vals.append(Value.of_int(Int64(row_offset_in_p + 1)))
                            elif nocase_compare(fn_name, "RANK") == 0 or nocase_compare(fn_name, "DENSE_RANK") == 0:
                                row_vals.append(Value.of_int(Int64(row_offset_in_p + 1)))
                            elif nocase_compare(fn_name, "LEAD") == 0:
                                var lead_offset = 1
                                if len(col.expr.args) > 1:
                                    var off_v = eval_expr_row(col.expr.args[1], row, table_col_names, fn_registry=fn_reg)
                                    lead_offset = Int(off_v.to_int())
                                var target_r = r + lead_offset
                                if target_r < p_end and len(col.expr.args) > 0:
                                    var lv = eval_expr_row(col.expr.args[0], candidate_rows[target_r], table_col_names, fn_registry=fn_reg)
                                    row_vals.append(lv^)
                                else:
                                    row_vals.append(Value.of_null())
                            elif nocase_compare(fn_name, "LAG") == 0:
                                var lag_offset = 1
                                if len(col.expr.args) > 1:
                                    var off_v = eval_expr_row(col.expr.args[1], row, table_col_names, fn_registry=fn_reg)
                                    lag_offset = Int(off_v.to_int())
                                var target_r = r - lag_offset
                                if target_r >= p_start and len(col.expr.args) > 0:
                                    var lv = eval_expr_row(col.expr.args[0], candidate_rows[target_r], table_col_names, fn_registry=fn_reg)
                                    row_vals.append(lv^)
                                else:
                                    row_vals.append(Value.of_null())
                            else:
                                row_vals.append(Value.of_int(Int64(row_offset_in_p + 1)))
                        elif col.expr.kind == EXPR_STAR:
                            var star_pos = _star_positions(col.expr, table_col_names, hidden_cols, sel)
                            for k in range(len(star_pos)):
                                row_vals.append(row[star_pos[k]].copy())
                        else:
                            var v = eval_expr_row(col.expr, row, table_col_names, fn_registry=fn_reg)
                            row_vals.append(v^)
                out_rows.append(Row(row_vals, out_col_names.copy()))

        # 5. DISTINCT
        if sel.is_distinct and len(out_rows) > 1:
            var distinct_rows = List[Row]()
            for i in range(len(out_rows)):
                var exists = False
                for j in range(len(distinct_rows)):
                    var match_r = True
                    if len(out_rows[i]) != len(distinct_rows[j]):
                        match_r = False
                    else:
                        for k in range(len(out_rows[i])):
                            if out_rows[i][k].to_string() != distinct_rows[j][k].to_string():
                                match_r = False
                                break
                    if match_r:
                        exists = True
                        break
                if not exists:
                    distinct_rows.append(out_rows[i].copy())
            out_rows = distinct_rows^

        # 6. LIMIT and OFFSET
        if sel.limit_val >= 0 or sel.offset_val > 0:
            var sliced_rows = List[Row]()
            var start = sel.offset_val
            var count = sel.limit_val
            var n = len(out_rows)
            for i in range(start, n):
                if count >= 0 and len(sliced_rows) >= count:
                    break
                sliced_rows.append(out_rows[i].copy())
            out_rows = sliced_rows^

        # 7. Compound Operations (UNION, UNION ALL, INTERSECT, EXCEPT)
        if sel.compound_op != COMPOUND_NONE and len(sel.compound_next) > 0:
            var next_rows = List[Row]()
            var next_cols = List[String]()
            self._execute_select_internal(sel.compound_next[0].copy(), next_rows, next_cols)

            if sel.compound_op == COMPOUND_UNION:
                for r in range(len(next_rows)):
                    out_rows.append(next_rows[r].copy())
                # Deduplicate
                var dist_rows = List[Row]()
                for i in range(len(out_rows)):
                    var exists = False
                    for j in range(len(dist_rows)):
                        var match_r = True
                        if len(out_rows[i]) != len(dist_rows[j]):
                            match_r = False
                        else:
                            for k in range(len(out_rows[i])):
                                if out_rows[i][k].to_string() != dist_rows[j][k].to_string():
                                    match_r = False
                                    break
                        if match_r:
                            exists = True
                            break
                    if not exists:
                        dist_rows.append(out_rows[i].copy())
                out_rows = dist_rows^

            elif sel.compound_op == COMPOUND_UNION_ALL:
                for r in range(len(next_rows)):
                    out_rows.append(next_rows[r].copy())

            elif sel.compound_op == COMPOUND_INTERSECT:
                var inter_rows = List[Row]()
                for i in range(len(out_rows)):
                    var in_next = False
                    for j in range(len(next_rows)):
                        var match_r = True
                        if len(out_rows[i]) != len(next_rows[j]):
                            match_r = False
                        else:
                            for k in range(len(out_rows[i])):
                                if out_rows[i][k].to_string() != next_rows[j][k].to_string():
                                    match_r = False
                                    break
                        if match_r:
                            in_next = True
                            break
                    if in_next:
                        var exists = False
                        for k in range(len(inter_rows)):
                            if inter_rows[k][0].to_string() == out_rows[i][0].to_string():
                                exists = True
                                break
                        if not exists:
                            inter_rows.append(out_rows[i].copy())
                out_rows = inter_rows^

            elif sel.compound_op == COMPOUND_EXCEPT:
                var except_rows = List[Row]()
                for i in range(len(out_rows)):
                    var in_next = False
                    for j in range(len(next_rows)):
                        var match_r = True
                        if len(out_rows[i]) != len(next_rows[j]):
                            match_r = False
                        else:
                            for k in range(len(out_rows[i])):
                                if out_rows[i][k].to_string() != next_rows[j][k].to_string():
                                    match_r = False
                                    break
                        if match_r:
                            in_next = True
                            break
                    if not in_next:
                        except_rows.append(out_rows[i].copy())
                out_rows = except_rows^

    def _begin_tx(mut self, from_savepoint: Bool):
        self.autocommit_mode = False
        self.tx_from_savepoint = from_savepoint
        self.tx_snapshot = self.tables.copy()
        self.tx_schema = self.schema.copy()
        self.savepoints = List[SavepointSnapshot]()
        self.dirty = False

    def _end_tx(mut self):
        self.autocommit_mode = True
        self.tx_from_savepoint = False
        self.tx_snapshot = List[MemBTree]()
        self.tx_schema = SchemaCatalog()
        self.savepoints = List[SavepointSnapshot]()
        self.dirty = False

    def _commit_tx(mut self) raises:
        """ Writes the transaction's changes. On failure the transaction is rolled back."""
        if self.autocommit_mode:
            return
        if self.dirty:
            self.autocommit_mode = True
            try:
                self._save_to_disk()
            except e:
                self.autocommit_mode = False
                self._rollback_tx()
                raise e^
        self._end_tx()

    def _rollback_tx(mut self):
        if self.autocommit_mode:
            return
        self.tables = self.tx_snapshot.copy()
        self.schema = self.tx_schema.copy()
        self._end_tx()

    def commit(mut self) raises:
        """ Commits the open transaction, if any (autocommit statements are already on disk)."""
        self._check_open()
        self._commit_tx()

    def rollback(mut self) raises:
        """ Discards the open transaction, if any."""
        self._rollback_tx()

    def changes(self) -> Int:
        return self.change_count

    def total_changes(self) -> Int:
        return self.total_change_count

    def last_insert_rowid(self) -> Int64:
        return self.last_rowid

    def autocommit(self) -> Bool:
        return self.autocommit_mode

    def close(mut self):
        """ Closes the connection. Like SQLite, an uncommitted transaction is rolled back;
        nothing is written (autocommit statements were persisted when they ran)."""
        self._rollback_tx()
        self.tables = List[MemBTree]()
        self.savepoints = List[SavepointSnapshot]()
        self.tx_snapshot = List[MemBTree]()


def connect(database: String = ":memory:") raises -> Connection:
    return Connection(database)


# === Module helpers ===


def _u32_at(buf: List[UInt8], off: Int) -> UInt32:
    return (UInt32(buf[off]) << 24) | (UInt32(buf[off + 1]) << 16) | (UInt32(buf[off + 2]) << 8) | UInt32(buf[off + 3])


def _is_true(v: Value) -> Bool:
    """ SQL truth value: NULL is not true; numbers are true when non-zero."""
    if v.is_null():
        return False
    if v.type_tag == SQLITE_INTEGER:
        return v.int_val != 0
    if v.type_tag == SQLITE_FLOAT:
        return v.float_val != 0.0
    return v.to_float() != 0.0


def _sql_literal(v: Value) -> String:
    """ Renders a bound parameter as an SQL literal."""
    if v.type_tag == SQLITE_TEXT:
        return "'" + v.text_val.replace("'", "''") + "'"
    if v.type_tag == SQLITE_BLOB:
        return v.repr_string()
    if v.type_tag == SQLITE_INTEGER:
        return String(v.int_val)
    if v.type_tag == SQLITE_FLOAT:
        return String(v.float_val)
    return "NULL"


def _pad2(v: Int) -> String:
    return ("0" if v < 10 else "") + String(v)


def _utc_now_text(kind: String) -> String:
    """ CURRENT_TIMESTAMP ('YYYY-MM-DD HH:MM:SS'), CURRENT_DATE or CURRENT_TIME in UTC."""
    var t = Int(external_call["time", Int64, Int](0))
    var days = t // 86400
    var secs = t - days * 86400
    # Civil-from-days (Howard Hinnant)
    var z = days + 719468
    var era = (z if z >= 0 else z - 146096) // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var d = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3 if mp < 10 else mp - 9
    if m <= 2:
        y += 1
    var date = String(y) + "-" + _pad2(m) + "-" + _pad2(d)
    var time = _pad2(secs // 3600) + ":" + _pad2((secs // 60) % 60) + ":" + _pad2(secs % 60)
    if kind == "CURRENT_DATE":
        return date
    if kind == "CURRENT_TIME":
        return time
    return date + " " + time


def _table_def_from_ast(ct: CreateTableStmt, btree_idx: Int, sql: String) -> TableDef:
    """ Builds a TableDef (with its original DDL text) from a parsed CREATE TABLE."""
    var tbl_def = TableDef(ct.table_name, btree_idx)
    for i in range(len(ct.columns)):
        tbl_def.add_column(ct.columns[i])
    tbl_def.sql = sql
    tbl_def.has_check = len(ct.check_exprs) > 0
    tbl_def.autoincrement = ct.autoincrement
    tbl_def.auto_indexes = ct.auto_indexes.copy()
    return tbl_def^


def _replace_qualified_ref(sql: String, tag: String, replacement: String) -> String:
    """ Replaces occurrences of `tag` (e.g. `NEW.col`) outside string literals, matching whole
    identifiers only, copying the remaining text as UTF-8 byte ranges."""
    var b = sql.as_bytes()
    var t = tag.as_bytes()
    var n = len(b)
    var res = String()
    var seg = 0
    var i = 0
    while i < n:
        if b[i] == 39:  # skip '...'
            i += 1
            while i < n:
                if b[i] == 39:
                    if i + 1 < n and b[i + 1] == 39:
                        i += 2
                        continue
                    break
                i += 1
            i += 1
            continue
        var matched = i + len(t) <= n
        if matched:
            for k in range(len(t)):
                var x = b[i + k]
                var y = t[k]
                if x >= 97 and x <= 122:
                    x -= 32
                if y >= 97 and y <= 122:
                    y -= 32
                if x != y:
                    matched = False
                    break
        if matched and i > 0:
            var p = b[i - 1]
            if (p >= 65 and p <= 90) or (p >= 97 and p <= 122) or (p >= 48 and p <= 57) or p == 95 or p == 46:
                matched = False
        if matched and i + len(t) < n:
            var q = b[i + len(t)]
            if (q >= 65 and q <= 90) or (q >= 97 and q <= 122) or (q >= 48 and q <= 57) or q == 95:
                matched = False
        if matched:
            res += String(StringSlice(unsafe_from_utf8=b[seg:i])) + replacement
            i += len(t)
            seg = i
        else:
            i += 1
    if seg < n:
        res += String(StringSlice(unsafe_from_utf8=b[seg:n]))
    return res^


def _literal_token(v: Value) -> Token:
    """ A bound value as a literal token, carrying the exact value (no SQL quoting involved)."""
    if v.type_tag == SQLITE_INTEGER:
        return Token(TK_INTEGER, String(v.int_val))
    if v.type_tag == SQLITE_FLOAT:
        var f = v.float_val
        if f != f:
            return Token(TK_NULL, "NULL")  # NaN binds as NULL in SQLite
        if f > 1.7976931348623157e308:
            return Token(TK_FLOAT, "1e999")
        if f < -1.7976931348623157e308:
            return Token(TK_FLOAT, "-1e999")
        return Token(TK_FLOAT, String(f))
    if v.type_tag == SQLITE_TEXT:
        return Token(TK_STRING, v.text_val)
    if v.type_tag == SQLITE_BLOB:
        return Token(TK_BLOB, hex_encode(v.blob_val))
    return Token(TK_NULL, "NULL")


def bind_parameters(tokens: List[Token], params: List[Value], names: List[String]) raises -> List[Token]:
    """ Replaces parameter tokens with literal tokens holding the bound values.

    Positional: `?` takes the next index after the largest seen so far, `?NNN` an explicit one.
    Named (`:x`, `@x`, `$x`): looked up in `names` when given (mapping binding); otherwise each
    distinct name gets the next positional index, as SQLite numbers them."""
    var res = List[Token](capacity=len(tokens))
    var max_idx = 0
    var seen_names = List[String]()
    var seen_idx = List[Int]()
    for k in range(len(tokens)):
        if tokens[k].token_type != TK_VARIABLE:
            res.append(tokens[k].copy())
            continue
        var text = tokens[k].text
        var tb = text.as_bytes()
        if tb[0] == 63 and len(tb) == 1:  # ?
            max_idx += 1
            if len(names) > 0:
                raise Error("Binding " + String(max_idx) + " has no name, but you supplied a dictionary (which has only names).")
            if max_idx > len(params):
                raise Error("Incorrect number of bindings supplied. The current statement uses at least " + String(max_idx) + ", and there are " + String(len(params)) + " supplied.")
            res.append(_literal_token(params[max_idx - 1]))
        elif tb[0] == 63:  # ?NNN
            var idx = Int(atol(String(StringSlice(unsafe_from_utf8=tb[1:len(tb)]))))
            if idx < 1:
                raise Error("variable number must be between ?1 and ?32766")
            if idx > max_idx:
                max_idx = idx
            if idx > len(params):
                raise Error("Incorrect number of bindings supplied. The current statement uses at least " + String(idx) + ", and there are " + String(len(params)) + " supplied.")
            res.append(_literal_token(params[idx - 1]))
        else:
            var name = String(StringSlice(unsafe_from_utf8=tb[1:len(tb)]))
            if len(names) > 0:
                var found = -1
                for n in range(len(names)):
                    if names[n] == name:
                        found = n
                        break
                if found < 0:
                    raise Error("You did not supply a value for binding parameter " + text + ".")
                res.append(_literal_token(params[found]))
            else:
                var idx = -1
                for n in range(len(seen_names)):
                    if seen_names[n] == name:
                        idx = seen_idx[n]
                if idx < 0:
                    max_idx += 1
                    idx = max_idx
                    seen_names.append(name)
                    seen_idx.append(idx)
                if idx > len(params):
                    raise Error("Incorrect number of bindings supplied. The current statement uses at least " + String(idx) + ", and there are " + String(len(params)) + " supplied.")
                res.append(_literal_token(params[idx - 1]))
    if len(names) == 0 and len(params) != max_idx:
        raise Error("Incorrect number of bindings supplied. The current statement uses " + String(max_idx) + ", and there are " + String(len(params)) + " supplied.")
    return res^


def _bind_old_new(tokens: List[Token], tbl: TableDef, old_vals: List[Value], new_vals: List[Value], rowid: Int64) raises -> List[Token]:
    """ Replaces OLD.col / NEW.col (and .rowid) with literal tokens holding the row's values."""
    var res = List[Token](capacity=len(tokens))
    var i = 0
    while i < len(tokens):
        var t = tokens[i]
        if (
            i + 2 < len(tokens)
            and tokens[i + 1].token_type == TK_DOT_KW
            and (nocase_compare(t.text, "NEW") == 0 or nocase_compare(t.text, "OLD") == 0)
            and (t.token_type == TK_ID_KW)
        ):
            var is_new = nocase_compare(t.text, "NEW") == 0
            var vals = new_vals.copy() if is_new else old_vals.copy()
            var col = tokens[i + 2].text
            if len(vals) == 0:
                raise Error("no such column: " + t.text + "." + col)
            var lc = col.lower()
            if lc == "rowid" or lc == "oid" or lc == "_rowid_":
                res.append(_literal_token(Value.of_int(rowid)))
            else:
                var c = tbl.find_column_index(col)
                if c < 0:
                    raise Error("no such column: " + t.text + "." + col)
                res.append(_literal_token(vals[c] if c < len(vals) else Value.of_null()))
            i += 3
            continue
        res.append(t.copy())
        i += 1
    return res^


def _sql_mentions(sql: String, name: String) raises -> Bool:
    """ True if `name` appears as an identifier token in `sql`."""
    var toks = tokenize_sql(sql)
    for i in range(len(toks)):
        if (toks[i].token_type == TK_ID_KW or (toks[i].token_type == TK_STRING and toks[i].double_quoted)) and nocase_compare(toks[i].text, name) == 0:
            return True
    return False


def _star_positions(star: Expr, col_names: List[String], hidden: List[Bool], sel: SelectStmt) -> List[Int]:
    """ Column positions selected by `*` (all visible columns) or `t.*` (those of table/alias t)."""
    var res = List[Int]()
    var qual = String()
    if star.col_name.endswith(".*"):
        qual = String(star.col_name[byte=0:star.col_name.byte_length() - 2])
    for c in range(len(col_names)):
        if c < len(hidden) and hidden[c]:
            continue
        if qual != "":
            var name = col_names[c]
            var dot = _find_dot(name)
            if dot >= 0:
                if nocase_compare(String(name[byte=0:dot]), qual) != 0:
                    continue
            else:
                # unqualified names: single-table query; t.* must name that table or its alias
                var base = sel.table_alias if sel.table_alias != "" else sel.table_name
                if nocase_compare(base, qual) != 0:
                    continue
        res.append(c)
    return res^


def _find_dot(s: String) -> Int:
    """ Returns the byte index of the first '.' in `s`, or -1 if absent."""
    var b = s.as_bytes()
    for i in range(len(b)):
        if b[i] == 46:
            return i
    return -1
