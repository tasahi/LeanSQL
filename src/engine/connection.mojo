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
from src.storage.record import encode_record, decode_record
from src.storage.page_header import DbHeader, SQLITE_FILE_HEADER_MAGIC
from src.storage.btree_cell import (
    TableLeafCell,
    TableInteriorCell,
    decode_table_leaf_cell_with_overflow,
    encode_table_leaf_cell_with_overflow,
)
from src.sql.tokenizer import tokenize_sql, Token, TK_EOF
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
    TRIGGER_BEFORE,
    TRIGGER_AFTER,
    TRIGGER_EVENT_INSERT,
    TRIGGER_EVENT_UPDATE,
    TRIGGER_EVENT_DELETE,
)
from src.sql.compiler import eval_expr_row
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
    read_wal_frames,
)


struct SavepointSnapshot(ImplicitlyCopyable, Copyable, Movable):
    var name: String
    var tables: List[MemBTree]

    def __init__(out self, name: String, tables: List[MemBTree]):
        self.name = name
        self.tables = tables.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name
        self.tables = copy.tables.copy()

    def __init__(out self, *, deinit move: Self):
        self.name = move.name^
        self.tables = move.tables^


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

    def execute_params(mut self, sql: String, params: List[Value]) raises:
        """ Prepares SQL with ? parameters and executes."""
        var conn = self._get_conn()
        var bound_sql = conn[]._substitute_params(sql, params)
        self.execute(bound_sql)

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
        if self.database != ":memory:" and self.database != "":
            try:
                self._load_from_disk()
            except:
                pass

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

    def _save_to_disk(mut self) raises:
        """ Persists schema and all B-tree table records to disk in standard SQLite 3 binary page format."""
        if (
            self.database == ":memory:"
            or self.database == ""
            or self.database.startswith("CREATE ")
            or self.database.startswith("INSERT ")
            or self.database.startswith("UPDATE ")
            or self.database.startswith("DELETE ")
            or self.database.startswith("SELECT ")
            or self.database.startswith("DROP ")
        ):
            return
        var vfs = VFS()
        var f = vfs.open_disk(self.database, read_only=False, create=True)

        var page_size = 4096
        var usable_size = page_size
        var n_tables = len(self.schema.tables)

        var pages = List[List[UInt8]]()
        # Reserve Page 1 (index 0)
        var page1 = List[UInt8](capacity=page_size)
        for _ in range(page_size):
            page1.append(0)
        pages.append(page1^)

        # --- Write User Tables (multi-page B-trees + overflow pages) ---
        var root_pages = List[Int](capacity=n_tables)
        for t in range(n_tables):
            var tbl = self.schema.tables[t]
            var btree_idx = tbl.btree_idx
            var row_cells = List[TableLeafCell]()
            if btree_idx >= 0 and btree_idx < len(self.tables):
                var n_rows = self.tables[btree_idx].cell_count()
                for r in range(n_rows):
                    var cell = self.tables[btree_idx].get_cell(r)
                    row_cells.append(TableLeafCell(cell.rowid, cell.payload))
            var rp = self._write_table_btree(pages, page_size, usable_size, row_cells, 0)
            root_pages.append(rp)

        # --- Build sqlite_master cells on Page 1 ---
        var master_cells = List[TableLeafCell]()
        for t in range(n_tables):
            var tbl = self.schema.tables[t]
            var vals = List[Value]()
            vals.append(Value.of_text("table"))
            vals.append(Value.of_text(tbl.name))
            vals.append(Value.of_text(tbl.name))
            vals.append(Value.of_int(Int64(root_pages[t])))
            vals.append(Value.of_text(tbl.to_sql()))
            var rec = encode_record(vals)
            master_cells.append(TableLeafCell(Int64(t + 1), rec))

        _ = self._write_table_btree(pages, page_size, usable_size, master_cells, 1)

        # --- Write 100-byte Database Header into Page 1 ---
        var disk_cc = self._read_disk_change_counter()
        var next_cc = (self.file_change_counter if self.file_change_counter > disk_cc else disk_cc) + 1
        self.file_change_counter = next_cc

        var db_hdr = DbHeader()
        db_hdr.page_size = UInt32(page_size)
        db_hdr.db_size_pages = UInt32(len(pages))
        db_hdr.schema_cookie = 1
        db_hdr.schema_format = 4
        db_hdr.file_change_counter = next_cc
        db_hdr.version_valid_for = next_cc
        var hdr_bytes = db_hdr.encode()
        for i in range(100):
            pages[0][i] = hdr_bytes[i]

        # --- Flush all pages to disk sequentially ---
        for p_idx in range(len(pages)):
            var page_file_offset = Int64(p_idx) * Int64(page_size)
            _ = f.write(page_file_offset, page_size, pages[p_idx].unsafe_ptr())

        f.close()

        if self.journal_mode == JOURNAL_MODE_WAL:
            var wal_frames = List[WalFrame](capacity=len(pages))
            var db_sz = UInt32(len(pages))
            for p_idx in range(len(pages)):
                wal_frames.append(WalFrame(UInt32(p_idx + 1), db_sz, pages[p_idx]))
            write_wal_file(self.database, page_size, wal_frames)

    def _load_from_disk(mut self) raises:
        """ Reloads schema and tables from disk in standard SQLite 3 binary page format."""
        if self.database == ":memory:" or self.database == "":
            return
        var vfs = VFS()
        if not vfs.file_exists(self.database):
            return
        var f = vfs.open_disk(self.database, read_only=True, create=False)
        var sz = f.file_size()
        if sz < 100:
            f.close()
            return

        var buf = List[UInt8]()
        for _ in range(Int(sz)):
            buf.append(0)
        _ = f.read(0, Int(sz), buf.unsafe_ptr())
        f.close()

        if len(buf) < 100:
            return

        # 1. Check for standard SQLite 3 header ("SQLite format 3\000")
        var sqlite_magic = SQLITE_FILE_HEADER_MAGIC.as_bytes()
        var is_sqlite3 = True
        for i in range(16):
            if buf[i] != sqlite_magic[i]:
                is_sqlite3 = False
                break

        if is_sqlite3:
            var page_size = 4096
            if len(buf) >= 18:
                var ps_raw = (Int(buf[16]) << 8) | Int(buf[17])
                if ps_raw == 1:
                    page_size = 65536
                elif ps_raw > 0:
                    page_size = ps_raw

            var reserved_space = Int(buf[20])
            var usable_size = page_size - reserved_space
            if len(buf) >= 28:
                self.file_change_counter = (
                    (UInt32(buf[24]) << 24)
                    | (UInt32(buf[25]) << 16)
                    | (UInt32(buf[26]) << 8)
                    | UInt32(buf[27])
                )

            # Overlay committed WAL frames if <database>-wal exists
            var wal_frames = read_wal_frames(self.database, page_size)
            for wf_i in range(len(wal_frames)):
                var wf = wal_frames[wf_i]
                if wf.pgno >= 1:
                    var p_off = (Int(wf.pgno) - 1) * page_size
                    if p_off + page_size <= len(buf):
                        for b in range(page_size):
                            buf[p_off + b] = wf.data[b]

            self.schema = SchemaCatalog()
            self.tables = List[MemBTree]()

            # Read Page 1 sqlite_master B-tree cells (supports interior + overflow)
            var master_cells = List[TableLeafCell]()
            self._read_table_btree_cells(buf, page_size, usable_size, 1, master_cells)

            for c_i in range(len(master_cells)):
                var rec_vals = decode_record(master_cells[c_i].payload)
                if len(rec_vals) >= 5:
                    var tbl_type = rec_vals[0].to_string()
                    var rootpage = Int(rec_vals[3].to_int())
                    var sql_ddl = rec_vals[4].to_string()

                    if nocase_compare(tbl_type, "table") == 0 and sql_ddl.byte_length() > 0 and rootpage > 0:
                        var ast = parse_sql(tokenize_sql(sql_ddl))
                        if ast.stmt_type == STMT_CREATE_TABLE and len(ast.create_table_stmt) > 0:
                            var ct = ast.create_table_stmt[0].copy()
                            var btree_idx = len(self.tables)
                            self.tables.append(MemBTree())
                            var tbl_def = TableDef(ct.table_name, btree_idx)
                            for col_i in range(len(ct.columns)):
                                tbl_def.add_column(ct.columns[col_i])

                            var table_cells = List[TableLeafCell]()
                            self._read_table_btree_cells(
                                buf, page_size, usable_size, rootpage, table_cells
                            )
                            var max_rid: Int64 = 0
                            for u_i in range(len(table_cells)):
                                var u_cell = table_cells[u_i].copy()
                                if u_cell.rowid > max_rid:
                                    max_rid = u_cell.rowid
                                self.tables[btree_idx].insert(u_cell.rowid, u_cell.payload)
                            tbl_def.auto_rowid = max_rid + 1
                            self.schema.add_table(tbl_def^)
            return

    def _substitute_params(self, sql: String, params: List[Value]) -> String:
        var bytes = sql.as_bytes()
        var n = len(bytes)
        var res = String()
        var p_idx = 0
        for i in range(n):
            if bytes[i] == 63: # '?'
                if p_idx < len(params):
                    var p = params[p_idx]
                    p_idx += 1
                    if p.type_tag == SQLITE_TEXT:
                        var escaped = String()
                        var tb = p.text_val.as_bytes()
                        for ti in range(len(tb)):
                            if tb[ti] == 39:  # '\''
                                escaped += "''"
                            else:
                                escaped += chr(Int(tb[ti]))
                        res += "'" + escaped + "'"
                    elif p.type_tag == SQLITE_BLOB:
                        res += p.repr_string()
                    elif p.type_tag == SQLITE_INTEGER:
                        res += String(p.int_val)
                    elif p.type_tag == SQLITE_FLOAT:
                        res += String(p.float_val)
                    else:
                        res += "NULL"
                else:
                    res += "?"
            else:
                res += chr(Int(bytes[i]))
        return res^

    def execute_params(mut self, sql: String, params: List[Value]) raises -> Cursor:
        var bound_sql = self._substitute_params(sql, params)
        return self.execute(bound_sql)

    def execute(mut self, sql: String) raises -> Cursor:
        """ Compiles and executes an SQL statement in pure Mojo."""
        var cur = self.cursor()
        cur.execute(sql)
        return cur^

    def _execute_insert_internal(mut self, ins: InsertStmt) raises:
        """ Executes an INSERT statement, including INSERT...SELECT, virtual tables, and AFTER INSERT triggers."""
        self._sync_if_stale()
        var tbl_opt = self.schema.find_table(ins.table_name)
        if not tbl_opt:
            raise Error("no such table: " + ins.table_name)
        var tbl_def = tbl_opt.value()
        var btree_idx = tbl_def.btree_idx
        var empty_row = Row(List[Value](), List[String]())
        var pk_idx = tbl_def.primary_key_col_index()

        # Check if INSERT INTO ... SELECT
        if len(ins.select_stmt) > 0:
            var sel_rows = List[Row]()
            var sel_cols = List[String]()
            self._execute_select_internal(ins.select_stmt[0].copy(), sel_rows, sel_cols)
            var rows_inserted = 0
            for r_idx in range(len(sel_rows)):
                var s_row = sel_rows[r_idx]
                var row_vals = List[Value]()
                for c in range(len(tbl_def.columns)):
                    if c < len(s_row):
                        row_vals.append(s_row[c].copy())
                    else:
                        row_vals.append(Value.of_null())
                var rowid = tbl_def.auto_rowid
                tbl_def.auto_rowid += 1
                if pk_idx >= 0 and pk_idx < len(row_vals):
                    if row_vals[pk_idx].is_null():
                        row_vals[pk_idx] = Value.of_int(rowid)
                var payload = encode_record(row_vals)
                self.tables[btree_idx].insert(rowid, payload)
                rows_inserted += 1
                self.last_rowid = rowid
            self.change_count = rows_inserted
            self.total_change_count += rows_inserted
            self._save_to_disk()
            return

        var row_vals = List[Value]()
        var explicit_rowid: Optional[Int64] = None

        var fn_reg = Optional(self.fn_registry.copy())
        if len(ins.columns) > 0:
            for c in range(len(tbl_def.columns)):
                var col_name = tbl_def.columns[c].name
                var found_idx = -1
                for k in range(len(ins.columns)):
                    if nocase_compare(ins.columns[k], col_name) == 0:
                        found_idx = k
                        break
                if found_idx >= 0 and found_idx < len(ins.values):
                    var v = eval_expr_row(ins.values[found_idx], empty_row, List[String](), fn_registry=fn_reg)
                    if c == pk_idx and not v.is_null():
                        explicit_rowid = Optional(v.to_int())
                    row_vals.append(v^)
                elif tbl_def.columns[c].has_default:
                    row_vals.append(tbl_def.columns[c].default_value.copy())
                else:
                    row_vals.append(Value.of_null())
        else:
            for v_idx in range(len(ins.values)):
                var v = eval_expr_row(ins.values[v_idx], empty_row, List[String](), fn_registry=fn_reg)
                if v_idx == pk_idx and not v.is_null():
                    explicit_rowid = Optional(v.to_int())
                row_vals.append(v^)

        if tbl_def.is_virtual:
            var mod_idx = -1
            for i in range(len(self.vtab_modules)):
                if nocase_compare(self.vtab_modules[i].module_name, tbl_def.virtual_module) == 0:
                    mod_idx = i
                    break
            if mod_idx >= 0:
                var rowid = self.vtab_modules[mod_idx].update_insert(ins.table_name, row_vals)
                self.last_rowid = rowid
                self.change_count = 1
                self.total_change_count += 1
                return
            else:
                raise Error("Virtual table module not found: " + tbl_def.virtual_module)

        var rowid = tbl_def.auto_rowid
        if explicit_rowid:
            rowid = explicit_rowid.value()
            if rowid >= tbl_def.auto_rowid:
                tbl_def.auto_rowid = rowid + 1
        else:
            tbl_def.auto_rowid += 1

        if pk_idx >= 0 and pk_idx < len(row_vals):
            if row_vals[pk_idx].is_null():
                row_vals[pk_idx] = Value.of_int(rowid)

        var t_idx = self.schema.find_table_index(tbl_def.name)
        if t_idx >= 0:
            self.schema.tables[t_idx].auto_rowid = tbl_def.auto_rowid

        var payload = encode_record(row_vals)
        self.tables[btree_idx].insert(rowid, payload)
        self.last_rowid = rowid
        self.change_count = 1
        self.total_change_count += 1
        self._save_to_disk()

        # Fire AFTER INSERT triggers
        var trgs = self.schema.find_triggers_for_table(tbl_def.name, TRIGGER_AFTER, TRIGGER_EVENT_INSERT)
        for t_i in range(len(trgs)):
            var trg_sql = trgs[t_i].action_sql
            if trg_sql != "":
                # Substitute NEW.column references
                for c in range(len(tbl_def.columns)):
                    var col_name = tbl_def.columns[c].name
                    var val_str = row_vals[c].to_string() if c < len(row_vals) else "NULL"
                    if row_vals[c].type_tag == SQLITE_TEXT:
                        val_str = "'" + row_vals[c].text_val + "'"
                    # Replace NEW.col_name
                    var target_tag = "NEW." + col_name
                    # Simple replacement
                    var new_sql = String()
                    var sql_bytes = trg_sql.as_bytes()
                    var tag_bytes = target_tag.as_bytes()
                    var b_pos = 0
                    while b_pos < len(sql_bytes):
                        var matched = True
                        if b_pos + len(tag_bytes) <= len(sql_bytes):
                            for k in range(len(tag_bytes)):
                                if sql_bytes[b_pos + k] != tag_bytes[k]:
                                    matched = False
                                    break
                        else:
                            matched = False
                        if matched:
                            new_sql += val_str
                            b_pos += len(tag_bytes)
                        else:
                            new_sql += chr(Int(sql_bytes[b_pos]))
                            b_pos += 1
                    trg_sql = new_sql
                var d_rows = List[Row]()
                var d_cols = List[String]()
                self._execute_internal(trg_sql, d_rows, d_cols)

    def _execute_internal(mut self, sql: String, mut out_rows: List[Row], mut out_cols: List[String]) raises:
        var tokens = tokenize_sql(sql)
        var ast = parse_sql(tokens)
        var st = ast.stmt_type

        # 1. CREATE TABLE
        if st == STMT_CREATE_TABLE:
            var ct = ast.create_table_stmt[0].copy()
            var btree_idx = len(self.tables)
            self.tables.append(MemBTree())
            var tbl_def = TableDef(ct.table_name, btree_idx)
            for i in range(len(ct.columns)):
                tbl_def.add_column(ct.columns[i])
            self.schema.add_table(tbl_def^)
            self.change_count = 0
            self._save_to_disk()

        # 2. CREATE INDEX
        elif st == STMT_CREATE_INDEX:
            var ci = ast.create_index_stmt[0].copy()
            var idx_btree_idx = len(self.tables)
            self.tables.append(MemBTree())
            var idx_def = IndexDef(ci.index_name, ci.table_name, ci.is_unique, idx_btree_idx)
            for i in range(len(ci.columns)):
                idx_def.columns.append(ci.columns[i])
            self.schema.add_index(idx_def^)
            self.change_count = 0
            self._save_to_disk()

        # 3. DROP INDEX
        elif st == STMT_DROP_INDEX:
            var di = ast.drop_index_stmt[0].copy()
            _ = self.schema.drop_index(di.index_name)
            self.change_count = 0
            self._save_to_disk()

        # 4. TRANSACTIONS
        elif st == STMT_TRANS:
            var tr = ast.trans_stmt[0].copy()
            if tr.op_type == TK_BEGIN:
                self.autocommit_mode = False
                self.tx_snapshot = self.tables.copy()
            elif tr.op_type == TK_COMMIT:
                self.autocommit_mode = True
                self.tx_snapshot = List[MemBTree]()
                self._save_to_disk()
            elif tr.op_type == TK_ROLLBACK:
                if tr.name != "":
                    for i in range(len(self.savepoints)):
                        if nocase_compare(self.savepoints[i].name, tr.name) == 0:
                            self.tables = self.savepoints[i].tables.copy()
                            break
                else:
                    if len(self.tx_snapshot) > 0:
                        self.tables = self.tx_snapshot.copy()
                    self.autocommit_mode = True
            elif tr.op_type == TK_SAVEPOINT:
                self.savepoints.append(SavepointSnapshot(tr.name, self.tables))
            elif tr.op_type == TK_RELEASE:
                var new_sp = List[SavepointSnapshot]()
                for i in range(len(self.savepoints)):
                    if nocase_compare(self.savepoints[i].name, tr.name) != 0:
                        new_sp.append(self.savepoints[i].copy())
                self.savepoints = new_sp^
            self.change_count = 0

        # 5. INSERT
        elif st == STMT_INSERT:
            self._execute_insert_internal(ast.insert_stmt[0].copy())

        # 6. UPDATE
        elif st == STMT_UPDATE:
            self._sync_if_stale()
            var fn_reg = Optional(self.fn_registry.copy())
            var upd = ast.update_stmt[0].copy()
            var tbl_opt = self.schema.find_table(upd.table_name)
            if not tbl_opt:
                raise Error("no such table: " + upd.table_name)
            var tbl_def = tbl_opt.value()
            var btree_idx = tbl_def.btree_idx
            var n_cells = self.tables[btree_idx].cell_count()

            var col_names = List[String]()
            for c in range(len(tbl_def.columns)):
                col_names.append(tbl_def.columns[c].name)

            var rows_updated = 0
            for i in range(n_cells):
                var cell = self.tables[btree_idx].get_cell(i)
                var row_vals = decode_record(cell.payload)
                var row = Row(row_vals, col_names)

                var matches = True
                if len(upd.where_expr) > 0:
                    var w_res = eval_expr_row(upd.where_expr[0], row, col_names, fn_registry=fn_reg)
                    if w_res.is_null() or w_res.to_int() == 0:
                        matches = False

                if matches:
                    var new_vals = List[Value]()
                    for c in range(len(row_vals)):
                        new_vals.append(row_vals[c].copy())

                    for s in range(len(upd.assignments)):
                        var col_name = upd.assignments[s].col_name
                        var expr = upd.assignments[s].expr
                        var val = eval_expr_row(expr, row, col_names, fn_registry=fn_reg)
                        for c in range(len(col_names)):
                            if nocase_compare(col_names[c], col_name) == 0:
                                new_vals[c] = val^
                                break

                    var new_payload = encode_record(new_vals)
                    _ = self.tables[btree_idx].delete(cell.rowid)
                    self.tables[btree_idx].insert(cell.rowid, new_payload)
                    rows_updated += 1

            self.change_count = rows_updated
            self.total_change_count += rows_updated
            self._save_to_disk()

            # Fire AFTER UPDATE triggers
            if rows_updated > 0:
                var trgs = self.schema.find_triggers_for_table(tbl_def.name, TRIGGER_AFTER, TRIGGER_EVENT_UPDATE)
                for t_i in range(len(trgs)):
                    var trg_sql = trgs[t_i].action_sql
                    if trg_sql != "":
                        var d_rows = List[Row]()
                        var d_cols = List[String]()
                        self._execute_internal(trg_sql, d_rows, d_cols)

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
            var n_cells = self.tables[btree_idx].cell_count()

            for i in range(n_cells):
                var cell = self.tables[btree_idx].get_cell(i)
                var row_vals = decode_record(cell.payload)
                var row = Row(row_vals, col_names)

                var matches = True
                if len(del_stmt.where_expr) > 0:
                    var w_res = eval_expr_row(del_stmt.where_expr[0], row, col_names, fn_registry=fn_reg)
                    if w_res.is_null() or w_res.to_int() == 0:
                        matches = False

                if matches:
                    to_delete.append(cell.rowid)

            for i in range(len(to_delete)):
                _ = self.tables[btree_idx].delete(to_delete[i])

            var rows_deleted = len(to_delete)
            self.change_count = rows_deleted
            self.total_change_count += rows_deleted
            self._save_to_disk()

            # Fire AFTER DELETE triggers
            if rows_deleted > 0:
                var trgs = self.schema.find_triggers_for_table(tbl_def.name, TRIGGER_AFTER, TRIGGER_EVENT_DELETE)
                for t_i in range(len(trgs)):
                    var trg_sql = trgs[t_i].action_sql
                    if trg_sql != "":
                        var d_rows = List[Row]()
                        var d_cols = List[String]()
                        self._execute_internal(trg_sql, d_rows, d_cols)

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
                        out_rows.append(Row(vals^, out_cols.copy()))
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
                        out_rows.append(Row(vals^, out_cols.copy()))
                        seq += 1
            elif nocase_compare(prg.pragma_name, "user_version") == 0:
                out_cols.append("user_version")
                if prg.has_val:
                    self.schema.user_version = Int64(atol(prg.pragma_val))
                    self._save_to_disk()
                else:
                    var vals = List[Value]()
                    vals.append(Value.of_int(self.schema.user_version))
                    out_rows.append(Row(vals^, out_cols.copy()))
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
                out_rows.append(Row(vals^, out_cols.copy()))
            elif nocase_compare(prg.pragma_name, "wal_checkpoint") == 0:
                out_cols.append("busy")
                out_cols.append("log")
                out_cols.append("checkpointed")
                self._save_to_disk()
                var vals = List[Value]()
                vals.append(Value.of_int(0))
                vals.append(Value.of_int(0))
                vals.append(Value.of_int(0))
                out_rows.append(Row(vals^, out_cols.copy()))

        # 10. ALTER TABLE
        elif st == STMT_ALTER_TABLE:
            var alt = ast.alter_table_stmt[0].copy()
            if alt.op_type == ALTER_RENAME_TABLE:
                _ = self.schema.rename_table(alt.table_name, alt.new_name)
            elif alt.op_type == ALTER_ADD_COLUMN:
                if len(alt.column_def) > 0:
                    _ = self.schema.add_column_to_table(alt.table_name, alt.column_def[0])
            elif alt.op_type == ALTER_RENAME_COLUMN:
                var colon_pos = -1
                var n_bytes = alt.new_name.as_bytes()
                for b in range(len(n_bytes)):
                    if n_bytes[b] == 58: # ':'
                        colon_pos = b
                        break
                if colon_pos >= 0:
                    var old_c = String()
                    for b in range(colon_pos):
                        old_c += chr(Int(n_bytes[b]))
                    var new_c = String()
                    for b in range(colon_pos + 1, len(n_bytes)):
                        new_c += chr(Int(n_bytes[b]))
                    _ = self.schema.rename_column(alt.table_name, old_c, new_c)
            self.change_count = 0
            self._save_to_disk()

        # 11. CREATE VIEW
        elif st == STMT_CREATE_VIEW:
            var cv = ast.create_view_stmt[0].copy()
            self.schema.add_view(ViewDef(cv.view_name, ""))
            self.change_count = 0

        # 12. DROP VIEW
        elif st == STMT_DROP_VIEW:
            var dv = ast.drop_view_stmt[0].copy()
            _ = self.schema.drop_view(dv.view_name)
            self.change_count = 0

        # 13. CREATE TRIGGER
        elif st == STMT_CREATE_TRIGGER:
            var ct = ast.create_trigger_stmt[0].copy()
            self.schema.add_trigger(TriggerDef(ct.name, ct.timing, ct.event_type, ct.table_name, ct.action_sql))
            self.change_count = 0

        # 14. DROP TRIGGER
        elif st == STMT_DROP_TRIGGER:
            var dt = ast.drop_trigger_stmt[0].copy()
            _ = self.schema.drop_trigger(dt.name)
            self.change_count = 0

        # 15. CREATE VIRTUAL TABLE
        elif st == STMT_CREATE_VIRTUAL_TABLE:
            var cv = ast.create_virtual_table_stmt[0].copy()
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
            self.schema.add_table(tbl_def^)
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
                self._execute_select_internal(sub_sel^, sub_rows, sub_cols)
                if len(sub_rows) > 0 and len(sub_rows[0]) > 0:
                    var scalar_val = sub_rows[0][0].copy()
                    expr = Expr.literal(scalar_val^)
                    return
        for i in range(len(expr.args)):
            self._resolve_subqueries(expr.args[i])

    def _execute_select_internal(mut self, sel: SelectStmt, mut out_rows: List[Row], mut out_col_names: List[String]) raises:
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
                        self._execute_select_internal(anchor_sub^, cte_rows, cte_cols)

                        # Create temporary table for CTE in schema
                        var temp_t = TableDef(cte.name, len(self.tables))
                        if len(cte.columns) > 0:
                            for c in range(len(cte.columns)):
                                temp_t.add_column(ColumnDef(cte.columns[c], SQLITE_INTEGER, False))
                        else:
                            for c in range(len(cte_cols)):
                                temp_t.add_column(ColumnDef(cte_cols[c], SQLITE_INTEGER, False))
                        self.schema.add_table(temp_t^)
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
                        self._execute_select_internal(cte_sub^, cte_rows, cte_cols)
                        var temp_t = TableDef(cte.name, len(self.tables))
                        if len(cte.columns) > 0:
                            for c in range(len(cte.columns)):
                                temp_t.add_column(ColumnDef(cte.columns[c], SQLITE_TEXT, False))
                        else:
                            for c in range(len(cte_cols)):
                                temp_t.add_column(ColumnDef(cte_cols[c], SQLITE_TEXT, False))
                        self.schema.add_table(temp_t^)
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
                vals.append(Value.of_text("CREATE TABLE " + tbl.name))
                candidate_rows.append(Row(vals^, table_col_names.copy()))
            for i in range(len(self.schema.indices)):
                var idx = self.schema.indices[i]
                var vals = List[Value]()
                vals.append(Value.of_text("index"))
                vals.append(Value.of_text(idx.name))
                vals.append(Value.of_text(idx.table_name))
                vals.append(Value.of_int(Int64(idx.btree_idx + 1)))
                vals.append(Value.of_text("CREATE INDEX " + idx.name + " ON " + idx.table_name))
                candidate_rows.append(Row(vals^, table_col_names.copy()))
            for v in range(len(self.schema.views)):
                var view = self.schema.views[v]
                var vals = List[Value]()
                vals.append(Value.of_text("view"))
                vals.append(Value.of_text(view.name))
                vals.append(Value.of_text(view.name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text("CREATE VIEW " + view.name))
                candidate_rows.append(Row(vals^, table_col_names.copy()))
            for tr in range(len(self.schema.triggers)):
                var trg = self.schema.triggers[tr]
                var vals = List[Value]()
                vals.append(Value.of_text("trigger"))
                vals.append(Value.of_text(trg.name))
                vals.append(Value.of_text(trg.table_name))
                vals.append(Value.of_int(0))
                vals.append(Value.of_text("CREATE TRIGGER " + trg.name + " " + trg.action_sql))
                candidate_rows.append(Row(vals^, table_col_names.copy()))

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
            # Check if table is a View
            var view_opt = self.schema.find_view(sel.table_name)
            if view_opt:
                var v_tokens = tokenize_sql(view_opt.value().sql if view_opt.value().sql != "" else "SELECT * FROM " + sel.table_name)
                # If sql was not stored directly, execute view
            # B. Query over a Table (with optional JOINs)
            var tbl_opt = self.schema.find_table(sel.table_name)
            if not tbl_opt:
                raise Error("no such table: " + sel.table_name)
            var tbl_def = tbl_opt.value()
            if tbl_def.is_virtual:
                var mod_idx = -1
                for i in range(len(self.vtab_modules)):
                    if nocase_compare(self.vtab_modules[i].module_name, tbl_def.virtual_module) == 0:
                        mod_idx = i
                        break
                if mod_idx >= 0:
                    var vtab_opt = self.vtab_modules[mod_idx].get_table(sel.table_name)
                    if vtab_opt:
                        var vt = vtab_opt.value()
                        var prefix = sel.table_alias if sel.table_alias != "" else sel.table_name
                        for c in range(len(vt.column_names)):
                            var cname = vt.column_names[c]
                            if len(sel.joins) > 0:
                                table_col_names.append(prefix + "." + cname)
                            else:
                                table_col_names.append(cname)
                        for r_idx in range(len(vt.rows)):
                            var r = vt.rows[r_idx]
                            var row_v = List[Value]()
                            for c in range(len(r)):
                                row_v.append(r[c].copy())
                            candidate_rows.append(Row(row_v^, table_col_names.copy()))
                else:
                    raise Error("Virtual table module not found: " + tbl_def.virtual_module)
            else:
                var btree_idx = tbl_def.btree_idx
                var prefix = sel.table_alias if sel.table_alias != "" else sel.table_name
                for c in range(len(tbl_def.columns)):
                    var cname = tbl_def.columns[c].name
                    if len(sel.joins) > 0:
                        table_col_names.append(prefix + "." + cname)
                    else:
                        table_col_names.append(cname)

                var n_cells = self.tables[btree_idx].cell_count()

                for i in range(n_cells):
                    var cell = self.tables[btree_idx].get_cell(i)
                    var raw_vals = decode_record(cell.payload)
                    while len(raw_vals) < len(tbl_def.columns):
                        var c_idx = len(raw_vals)
                        if tbl_def.columns[c_idx].has_default:
                            raw_vals.append(tbl_def.columns[c_idx].default_value.copy())
                        else:
                            raw_vals.append(Value.of_null())
                    var row = Row(raw_vals, table_col_names)
                    candidate_rows.append(row^)

        # Process multi-table JOINs
        for j_idx in range(len(sel.joins)):
            var join_cl = sel.joins[j_idx]
            var j_tbl_opt = self.schema.find_table(join_cl.table_name)
            if not j_tbl_opt:
                raise Error("no such table: " + join_cl.table_name)
            var j_tbl_def = j_tbl_opt.value()
            var j_btree_idx = j_tbl_def.btree_idx

            var j_col_names = List[String]()
            var j_prefix = join_cl.table_alias if join_cl.table_alias != "" else join_cl.table_name
            for c in range(len(j_tbl_def.columns)):
                j_col_names.append(j_prefix + "." + j_tbl_def.columns[c].name)

            var new_table_col_names = table_col_names.copy()
            for c in range(len(j_col_names)):
                new_table_col_names.append(j_col_names[c])

            var j_rows = List[List[Value]]()
            var j_n_cells = self.tables[j_btree_idx].cell_count()
            for i in range(j_n_cells):
                var cell = self.tables[j_btree_idx].get_cell(i)
                var raw_vals = decode_record(cell.payload)
                while len(raw_vals) < len(j_tbl_def.columns):
                    var c_idx = len(raw_vals)
                    if j_tbl_def.columns[c_idx].has_default:
                        raw_vals.append(j_tbl_def.columns[c_idx].default_value.copy())
                    else:
                        raw_vals.append(Value.of_null())
                j_rows.append(raw_vals^)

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
                    var comb_row = Row(comb_vals^, new_table_col_names.copy())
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
                    var comb_row = Row(comb_vals^, new_table_col_names.copy())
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
            out_col_names = table_col_names.copy()
        else:
            for c in range(len(sel.columns)):
                var col = sel.columns[c]
                if col.col_alias != "":
                    out_col_names.append(col.col_alias)
                elif col.expr.kind == EXPR_COLUMN:
                    out_col_names.append(col.expr.col_name)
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

            out_rows.append(Row(agg_vals^, out_col_names.copy()))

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
                
                var out_row = Row(row_vals^, out_col_names.copy())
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
                        else:
                            var v = eval_expr_row(col.expr, row, table_col_names, fn_registry=fn_reg)
                            row_vals.append(v^)
                out_rows.append(Row(row_vals^, out_col_names.copy()))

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

    def commit(mut self) raises:
        self.autocommit_mode = True
        self.tx_snapshot = List[MemBTree]()
        self._save_to_disk()

    def rollback(mut self) raises:
        if len(self.tx_snapshot) > 0:
            self.tables = self.tx_snapshot.copy()
        self.autocommit_mode = True

    def changes(self) -> Int:
        return self.change_count

    def total_changes(self) -> Int:
        return self.total_change_count

    def last_insert_rowid(self) -> Int64:
        return self.last_rowid

    def autocommit(self) -> Bool:
        return self.autocommit_mode

    def close(mut self):
        try:
            self._save_to_disk()
        except:
            pass
        self.tables = List[MemBTree]()
        self.savepoints = List[SavepointSnapshot]()
        self.tx_snapshot = List[MemBTree]()


def connect(database: String = ":memory:") raises -> Connection:
    return Connection(database)
