""" SQLite SQL Parser and Abstract Syntax Tree (AST).

Corresponds to `sqlite/src/parse.y`, `sqlite/src/select.c`, `sqlite/src/insert.c`,
`sqlite/src/update.c`, and `sqlite/src/delete.c`.

Parses token streams into structured AST statement nodes with full expression trees.
"""

from src.core.types import *
from src.engine.row import Value
from src.engine.schema import ColumnDef, TableDef, IndexDef
from src.core.utf import nocase_compare
from src.sql.tokenizer import (
    Token,
    TK_SELECT,
    TK_INSERT,
    TK_INTO,
    TK_VALUES,
    TK_FROM,
    TK_WHERE,
    TK_CREATE,
    TK_TABLE,
    TK_UPDATE,
    TK_SET,
    TK_DELETE,
    TK_DEFAULT,
    TK_PRIMARY,
    TK_KEY,
    TK_ORDER,
    TK_BY,
    TK_ASC,
    TK_DESC,
    TK_LIMIT,
    TK_OFFSET,
    TK_NULL,
    TK_IS,
    TK_NOT,
    TK_LIKE,
    TK_IN,
    TK_BETWEEN,
    TK_CASE,
    TK_WHEN,
    TK_THEN,
    TK_ELSE,
    TK_END,
    TK_INDEX,
    TK_DROP,
    TK_AS,
    TK_DISTINCT,
    TK_GROUP,
    TK_HAVING,
    TK_BEGIN,
    TK_COMMIT,
    TK_ROLLBACK,
    TK_SAVEPOINT,
    TK_RELEASE,
    TK_TRANSACTION,
    TK_TO,
    TK_UNIQUE,
    TK_CAST,
    TK_ID,
    TK_INTEGER,
    TK_FLOAT,
    TK_STRING,
    TK_BLOB,
    TK_VARIABLE,
    TK_COMMA,
    TK_SEMI,
    TK_LP,
    TK_RP,
    TK_STAR,
    TK_EQ,
    TK_LT,
    TK_GT,
    TK_LE,
    TK_GE,
    TK_NE,
    TK_PLUS,
    TK_MINUS,
    TK_SLASH,
    TK_PERCENT,
    TK_CONCAT,
    TK_AND,
    TK_OR,
    TK_DOT,
    TK_JOIN,
    TK_INNER,
    TK_LEFT,
    TK_OUTER,
    TK_CROSS,
    TK_ON,
    TK_UNION,
    TK_ALL,
    TK_INTERSECT,
    TK_EXCEPT,
    TK_PRAGMA,
    TK_ALTER,
    TK_RENAME,
    TK_ADD,
    TK_COLUMN,
    TK_VIEW,
    TK_WITH,
    TK_RECURSIVE,
    TK_OVER,
    TK_PARTITION,
    TK_TRIGGER,
    TK_BEFORE,
    TK_AFTER,
    TK_FOR,
    TK_EACH,
    TK_ROW,
    TK_ARROW,
    TK_ARROW_TEXT,
    TK_VIRTUAL,
    TK_USING,
    TK_END,
    TK_EOF,
)

# === Expression Node Types ===
comptime EXPR_LITERAL = 1
comptime EXPR_COLUMN = 2
comptime EXPR_BINARY = 3
comptime EXPR_UNARY = 4
comptime EXPR_FUNC = 5
comptime EXPR_CASE = 6
comptime EXPR_BETWEEN = 7
comptime EXPR_IN = 8
comptime EXPR_CAST = 9
comptime EXPR_STAR = 10


struct Expr(ImplicitlyCopyable, Copyable, Movable):
    """ Represents an expression node in the AST."""
    var kind: Int
    var val: Value
    var col_name: String
    var op: String
    var func_name: String
    var args: List[Expr]
    var is_desc: Bool
    var is_window: Bool
    var window_partition: List[Expr]
    var window_order: List[Expr]

    def __init__(out self, kind: Int = EXPR_LITERAL):
        self.kind = kind
        self.val = Value.of_null()
        self.col_name = ""
        self.op = ""
        self.func_name = ""
        self.args = List[Expr]()
        self.is_desc = False
        self.is_window = False
        self.window_partition = List[Expr]()
        self.window_order = List[Expr]()

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.val = copy.val.copy()
        self.col_name = copy.col_name
        self.op = copy.op
        self.func_name = copy.func_name
        self.args = copy.args.copy()
        self.is_desc = copy.is_desc
        self.is_window = copy.is_window
        self.window_partition = copy.window_partition.copy()
        self.window_order = copy.window_order.copy()

    def __init__(out self, *, deinit move: Self):
        self.kind = move.kind
        self.val = move.val^
        self.col_name = move.col_name^
        self.op = move.op^
        self.func_name = move.func_name^
        self.args = move.args^
        self.is_desc = move.is_desc
        self.is_window = move.is_window
        self.window_partition = move.window_partition^
        self.window_order = move.window_order^

    def __deinit__(deinit self):
        pass

    def copy(self) -> Expr:
        var res = Expr(self.kind)
        res.val = self.val.copy()
        res.col_name = self.col_name
        res.op = self.op
        res.func_name = self.func_name
        res.args = self.args.copy()
        res.is_desc = self.is_desc
        res.is_window = self.is_window
        res.window_partition = self.window_partition.copy()
        res.window_order = self.window_order.copy()
        return res^

    @staticmethod
    def literal(v: Value) -> Expr:
        var e = Expr(EXPR_LITERAL)
        e.val = v.copy()
        return e^

    @staticmethod
    def column(name: String) -> Expr:
        var e = Expr(EXPR_COLUMN)
        e.col_name = name
        return e^

    @staticmethod
    def star() -> Expr:
        return Expr(EXPR_STAR)

    @staticmethod
    def binary(op: String, left: Expr, right: Expr) -> Expr:
        var e = Expr(EXPR_BINARY)
        e.op = op
        e.args.append(left.copy())
        e.args.append(right.copy())
        return e^

    @staticmethod
    def unary(op: String, child: Expr) -> Expr:
        var e = Expr(EXPR_UNARY)
        e.op = op
        e.args.append(child.copy())
        return e^

    @staticmethod
    def function(name: String, args: List[Expr]) -> Expr:
        var e = Expr(EXPR_FUNC)
        e.func_name = name
        e.args = args.copy()
        return e^


# === Statement Types ===
comptime STMT_SELECT = 1
comptime STMT_INSERT = 2
comptime STMT_UPDATE = 3
comptime STMT_DELETE = 4
comptime STMT_CREATE_TABLE = 5
comptime STMT_CREATE_INDEX = 6
comptime STMT_DROP_INDEX = 7
comptime STMT_DROP_TABLE = 8
comptime STMT_TRANS = 9


struct SelectColumn(ImplicitlyCopyable, Copyable, Movable):
    var expr: Expr
    var col_alias: String

    def __init__(out self, expr: Expr, col_alias: String = ""):
        self.expr = expr.copy()
        self.col_alias = col_alias

    def __init__(out self, *, copy: Self):
        self.expr = copy.expr.copy()
        self.col_alias = copy.col_alias

    def __init__(out self, *, deinit move: Self):
        self.expr = move.expr^
        self.col_alias = move.col_alias^


comptime JOIN_INNER = 1
comptime JOIN_LEFT = 2
comptime JOIN_CROSS = 3

comptime COMPOUND_NONE = 0
comptime COMPOUND_UNION = 1
comptime COMPOUND_UNION_ALL = 2
comptime COMPOUND_INTERSECT = 3
comptime COMPOUND_EXCEPT = 4


struct JoinClause(ImplicitlyCopyable, Copyable, Movable):
    var join_type: Int
    var table_name: String
    var table_alias: String
    var on_expr: List[Expr]

    def __init__(out self, join_type: Int, table_name: String, table_alias: String = ""):
        self.join_type = join_type
        self.table_name = table_name
        self.table_alias = table_alias
        self.on_expr = List[Expr]()

    def __init__(out self, *, copy: Self):
        self.join_type = copy.join_type
        self.table_name = copy.table_name
        self.table_alias = copy.table_alias
        self.on_expr = copy.on_expr.copy()

    def __init__(out self, *, deinit move: Self):
        self.join_type = move.join_type
        self.table_name = move.table_name^
        self.table_alias = move.table_alias^
        self.on_expr = move.on_expr^


struct CTETable(ImplicitlyCopyable, Copyable, Movable):
    var name: String
    var columns: List[String]
    var subquery: List[SelectStmt]

    def __init__(out self, name: String):
        self.name = name
        self.columns = List[String]()
        self.subquery = List[SelectStmt]()

    def __init__(out self, *, copy: Self):
        self.name = copy.name
        self.columns = copy.columns.copy()
        self.subquery = copy.subquery.copy()

    def __init__(out self, *, deinit move: Self):
        self.name = move.name^
        self.columns = move.columns^
        self.subquery = move.subquery^

    def __deinit__(deinit self):
        pass


struct SelectStmt(ImplicitlyCopyable, Copyable, Movable):
    var columns: List[SelectColumn]
    var is_star: Bool
    var is_distinct: Bool
    var table_name: String
    var table_alias: String
    var joins: List[JoinClause]
    var where_expr: List[Expr]
    var group_by: List[String]
    var having_expr: List[Expr]
    var order_by: List[Expr]
    var limit_val: Int
    var offset_val: Int
    var compound_op: Int
    var compound_next: List[SelectStmt]
    var from_subquery: List[SelectStmt]
    var ctes: List[CTETable]
    var is_recursive_cte: Bool

    def __init__(out self):
        self.columns = List[SelectColumn]()
        self.is_star = False
        self.is_distinct = False
        self.table_name = ""
        self.table_alias = ""
        self.joins = List[JoinClause]()
        self.where_expr = List[Expr]()
        self.group_by = List[String]()
        self.having_expr = List[Expr]()
        self.order_by = List[Expr]()
        self.limit_val = -1
        self.offset_val = 0
        self.compound_op = COMPOUND_NONE
        self.compound_next = List[SelectStmt]()
        self.from_subquery = List[SelectStmt]()
        self.ctes = List[CTETable]()
        self.is_recursive_cte = False

    def __init__(out self, *, copy: Self):
        self.columns = copy.columns.copy()
        self.is_star = copy.is_star
        self.is_distinct = copy.is_distinct
        self.table_name = copy.table_name
        self.table_alias = copy.table_alias
        self.joins = copy.joins.copy()
        self.where_expr = copy.where_expr.copy()
        self.group_by = copy.group_by.copy()
        self.having_expr = copy.having_expr.copy()
        self.order_by = copy.order_by.copy()
        self.limit_val = copy.limit_val
        self.offset_val = copy.offset_val
        self.compound_op = copy.compound_op
        self.compound_next = copy.compound_next.copy()
        self.from_subquery = copy.from_subquery.copy()
        self.ctes = copy.ctes.copy()
        self.is_recursive_cte = copy.is_recursive_cte

    def __init__(out self, *, deinit move: Self):
        self.columns = move.columns^
        self.is_star = move.is_star
        self.is_distinct = move.is_distinct
        self.table_name = move.table_name^
        self.table_alias = move.table_alias^
        self.joins = move.joins^
        self.where_expr = move.where_expr^
        self.group_by = move.group_by^
        self.having_expr = move.having_expr^
        self.order_by = move.order_by^
        self.limit_val = move.limit_val
        self.offset_val = move.offset_val
        self.compound_op = move.compound_op
        self.compound_next = move.compound_next^
        self.from_subquery = move.from_subquery^
        self.ctes = move.ctes^
        self.is_recursive_cte = move.is_recursive_cte

    def __deinit__(deinit self):
        pass


struct InsertStmt(ImplicitlyCopyable, Copyable, Movable):
    var table_name: String
    var columns: List[String]
    var values: List[Expr]  # first VALUES tuple
    var extra_rows: List[List[Expr]]  # further tuples of a multi-row VALUES clause
    var select_stmt: List[SelectStmt]

    def __init__(out self, table_name: String):
        self.table_name = table_name
        self.columns = List[String]()
        self.values = List[Expr]()
        self.extra_rows = List[List[Expr]]()
        self.select_stmt = List[SelectStmt]()

    def __init__(out self, *, copy: Self):
        self.table_name = copy.table_name
        self.columns = copy.columns.copy()
        self.values = copy.values.copy()
        self.extra_rows = copy.extra_rows.copy()
        self.select_stmt = copy.select_stmt.copy()

    def __init__(out self, *, deinit move: Self):
        self.table_name = move.table_name^
        self.columns = move.columns^
        self.values = move.values^
        self.extra_rows = move.extra_rows^
        self.select_stmt = move.select_stmt^

    def __deinit__(deinit self):
        pass


struct UpdateAssignment(ImplicitlyCopyable, Copyable, Movable):
    var col_name: String
    var expr: Expr

    def __init__(out self, col_name: String, expr: Expr):
        self.col_name = col_name
        self.expr = expr.copy()

    def __init__(out self, *, copy: Self):
        self.col_name = copy.col_name
        self.expr = copy.expr.copy()

    def __init__(out self, *, deinit move: Self):
        self.col_name = move.col_name^
        self.expr = move.expr^


struct UpdateStmt(ImplicitlyCopyable, Copyable, Movable):
    var table_name: String
    var assignments: List[UpdateAssignment]
    var where_expr: List[Expr]

    def __init__(out self, table_name: String):
        self.table_name = table_name
        self.assignments = List[UpdateAssignment]()
        self.where_expr = List[Expr]()

    def __init__(out self, *, copy: Self):
        self.table_name = copy.table_name
        self.assignments = copy.assignments.copy()
        self.where_expr = copy.where_expr.copy()

    def __init__(out self, *, deinit move: Self):
        self.table_name = move.table_name^
        self.assignments = move.assignments^
        self.where_expr = move.where_expr^

    def __deinit__(deinit self):
        pass


struct DeleteStmt(ImplicitlyCopyable, Copyable, Movable):
    var table_name: String
    var where_expr: List[Expr]

    def __init__(out self, table_name: String):
        self.table_name = table_name
        self.where_expr = List[Expr]()

    def __init__(out self, *, copy: Self):
        self.table_name = copy.table_name
        self.where_expr = copy.where_expr.copy()

    def __init__(out self, *, deinit move: Self):
        self.table_name = move.table_name^
        self.where_expr = move.where_expr^

    def __deinit__(deinit self):
        pass


struct CreateTableStmt(ImplicitlyCopyable, Copyable, Movable):
    var table_name: String
    var columns: List[ColumnDef]
    var if_not_exists: Bool
    var is_temp: Bool
    var without_rowid: Bool
    var has_generated: Bool
    var autoincrement: Bool
    var check_exprs: List[Expr]
    var auto_indexes: List[IndexDef]
    # Implicit-index candidates (column/table PRIMARY KEY and UNIQUE constraints), in textual order.
    var cand_cols: List[List[String]]
    var cand_colls: List[List[String]]
    var cand_is_pk: List[Bool]
    var pk_col_level_desc: Bool
    var pk_from_column: Bool

    def __init__(out self, table_name: String):
        self.table_name = table_name
        self.columns = List[ColumnDef]()
        self.if_not_exists = False
        self.is_temp = False
        self.without_rowid = False
        self.has_generated = False
        self.autoincrement = False
        self.check_exprs = List[Expr]()
        self.auto_indexes = List[IndexDef]()
        self.cand_cols = List[List[String]]()
        self.cand_colls = List[List[String]]()
        self.cand_is_pk = List[Bool]()
        self.pk_col_level_desc = False
        self.pk_from_column = False

    def __init__(out self, *, copy: Self):
        self.table_name = copy.table_name
        self.columns = copy.columns.copy()
        self.if_not_exists = copy.if_not_exists
        self.is_temp = copy.is_temp
        self.without_rowid = copy.without_rowid
        self.has_generated = copy.has_generated
        self.autoincrement = copy.autoincrement
        self.check_exprs = copy.check_exprs.copy()
        self.auto_indexes = copy.auto_indexes.copy()
        self.cand_cols = copy.cand_cols.copy()
        self.cand_colls = copy.cand_colls.copy()
        self.cand_is_pk = copy.cand_is_pk.copy()
        self.pk_col_level_desc = copy.pk_col_level_desc
        self.pk_from_column = copy.pk_from_column

    def __init__(out self, *, deinit move: Self):
        self.table_name = move.table_name^
        self.columns = move.columns^
        self.if_not_exists = move.if_not_exists
        self.is_temp = move.is_temp
        self.without_rowid = move.without_rowid
        self.has_generated = move.has_generated
        self.autoincrement = move.autoincrement
        self.check_exprs = move.check_exprs^
        self.auto_indexes = move.auto_indexes^
        self.cand_cols = move.cand_cols^
        self.cand_colls = move.cand_colls^
        self.cand_is_pk = move.cand_is_pk^
        self.pk_col_level_desc = move.pk_col_level_desc
        self.pk_from_column = move.pk_from_column

    def __deinit__(deinit self):
        pass


struct CreateIndexStmt(ImplicitlyCopyable, Copyable, Movable):
    var index_name: String
    var table_name: String
    var columns: List[String]  # "" for expression key columns
    var is_unique: Bool
    var if_not_exists: Bool
    var col_exprs: List[Expr]
    var collations: List[String]
    var descs: List[Bool]
    var where_expr: List[Expr]

    def __init__(out self, index_name: String, table_name: String, is_unique: Bool):
        self.index_name = index_name
        self.table_name = table_name
        self.columns = List[String]()
        self.is_unique = is_unique
        self.if_not_exists = False
        self.col_exprs = List[Expr]()
        self.collations = List[String]()
        self.descs = List[Bool]()
        self.where_expr = List[Expr]()

    def __init__(out self, *, copy: Self):
        self.index_name = copy.index_name
        self.table_name = copy.table_name
        self.columns = copy.columns.copy()
        self.is_unique = copy.is_unique
        self.if_not_exists = copy.if_not_exists
        self.col_exprs = copy.col_exprs.copy()
        self.collations = copy.collations.copy()
        self.descs = copy.descs.copy()
        self.where_expr = copy.where_expr.copy()

    def __init__(out self, *, deinit move: Self):
        self.index_name = move.index_name^
        self.table_name = move.table_name^
        self.columns = move.columns^
        self.is_unique = move.is_unique
        self.if_not_exists = move.if_not_exists
        self.col_exprs = move.col_exprs^
        self.collations = move.collations^
        self.descs = move.descs^
        self.where_expr = move.where_expr^

    def __deinit__(deinit self):
        pass


struct DropIndexStmt(ImplicitlyCopyable, Copyable, Movable):
    var index_name: String
    var if_exists: Bool

    def __init__(out self, index_name: String, if_exists: Bool = False):
        self.index_name = index_name
        self.if_exists = if_exists

    def __init__(out self, *, copy: Self):
        self.index_name = copy.index_name
        self.if_exists = copy.if_exists

    def __init__(out self, *, deinit move: Self):
        self.index_name = move.index_name^
        self.if_exists = move.if_exists

    def __deinit__(deinit self):
        pass


struct TransStmt(ImplicitlyCopyable, Copyable, Movable):
    var op_type: Int
    var name: String

    def __init__(out self, op_type: Int, name: String = ""):
        self.op_type = op_type
        self.name = name

    def __init__(out self, *, copy: Self):
        self.op_type = copy.op_type
        self.name = copy.name

    def __init__(out self, *, deinit move: Self):
        self.op_type = move.op_type
        self.name = move.name^

    def __deinit__(deinit self):
        pass


comptime STMT_PRAGMA = 10
comptime STMT_ALTER_TABLE = 11
comptime STMT_CREATE_VIEW = 12
comptime STMT_DROP_VIEW = 13

comptime ALTER_RENAME_TABLE = 1
comptime ALTER_ADD_COLUMN = 2
comptime ALTER_RENAME_COLUMN = 3


struct PragmaStmt(ImplicitlyCopyable, Copyable, Movable):
    var pragma_name: String
    var pragma_arg: String
    var pragma_val: String
    var has_val: Bool

    def __init__(out self, pragma_name: String, pragma_arg: String = "", pragma_val: String = "", has_val: Bool = False):
        self.pragma_name = pragma_name
        self.pragma_arg = pragma_arg
        self.pragma_val = pragma_val
        self.has_val = has_val

    def __init__(out self, *, copy: Self):
        self.pragma_name = copy.pragma_name
        self.pragma_arg = copy.pragma_arg
        self.pragma_val = copy.pragma_val
        self.has_val = copy.has_val

    def __init__(out self, *, deinit move: Self):
        self.pragma_name = move.pragma_name^
        self.pragma_arg = move.pragma_arg^
        self.pragma_val = move.pragma_val^
        self.has_val = move.has_val

    def __deinit__(deinit self):
        pass


struct AlterTableStmt(ImplicitlyCopyable, Copyable, Movable):
    var op_type: Int
    var table_name: String
    var new_name: String
    var column_def: List[ColumnDef]

    def __init__(out self, op_type: Int, table_name: String, new_name: String = ""):
        self.op_type = op_type
        self.table_name = table_name
        self.new_name = new_name
        self.column_def = List[ColumnDef]()

    def __init__(out self, *, copy: Self):
        self.op_type = copy.op_type
        self.table_name = copy.table_name
        self.new_name = copy.new_name
        self.column_def = copy.column_def.copy()

    def __init__(out self, *, deinit move: Self):
        self.op_type = move.op_type
        self.table_name = move.table_name^
        self.new_name = move.new_name^
        self.column_def = move.column_def^

    def __deinit__(deinit self):
        pass


struct CreateViewStmt(ImplicitlyCopyable, Copyable, Movable):
    var view_name: String
    var select_stmt: List[SelectStmt]
    var if_not_exists: Bool
    var column_names: List[String]  # optional CREATE VIEW v(a, b) column list

    def __init__(out self, view_name: String):
        self.view_name = view_name
        self.select_stmt = List[SelectStmt]()
        self.if_not_exists = False
        self.column_names = List[String]()

    def __init__(out self, *, copy: Self):
        self.view_name = copy.view_name
        self.select_stmt = copy.select_stmt.copy()
        self.if_not_exists = copy.if_not_exists
        self.column_names = copy.column_names.copy()

    def __init__(out self, *, deinit move: Self):
        self.view_name = move.view_name^
        self.select_stmt = move.select_stmt^
        self.if_not_exists = move.if_not_exists
        self.column_names = move.column_names^

    def __deinit__(deinit self):
        pass


struct DropViewStmt(ImplicitlyCopyable, Copyable, Movable):
    var view_name: String
    var if_exists: Bool

    def __init__(out self, view_name: String, if_exists: Bool = False):
        self.view_name = view_name
        self.if_exists = if_exists

    def __init__(out self, *, copy: Self):
        self.view_name = copy.view_name
        self.if_exists = copy.if_exists

    def __init__(out self, *, deinit move: Self):
        self.view_name = move.view_name^
        self.if_exists = move.if_exists

    def __deinit__(deinit self):
        pass


comptime STMT_CREATE_TRIGGER = 14
comptime STMT_DROP_TRIGGER = 15

comptime TRIGGER_BEFORE = 1
comptime TRIGGER_AFTER = 2
comptime TRIGGER_EVENT_INSERT = 1
comptime TRIGGER_EVENT_UPDATE = 2
comptime TRIGGER_EVENT_DELETE = 3


struct CreateTriggerStmt(ImplicitlyCopyable, Copyable, Movable):
    var name: String
    var timing: Int # TRIGGER_BEFORE or TRIGGER_AFTER
    var event_type: Int # INSERT/UPDATE/DELETE
    var table_name: String
    var action_sql: String
    var if_not_exists: Bool

    def __init__(out self, name: String, timing: Int, event_type: Int, table_name: String, action_sql: String, if_not_exists: Bool = False):
        self.name = name
        self.timing = timing
        self.event_type = event_type
        self.table_name = table_name
        self.action_sql = action_sql
        self.if_not_exists = if_not_exists

    def __init__(out self, *, copy: Self):
        self.name = copy.name
        self.timing = copy.timing
        self.event_type = copy.event_type
        self.table_name = copy.table_name
        self.action_sql = copy.action_sql
        self.if_not_exists = copy.if_not_exists

    def __init__(out self, *, deinit move: Self):
        self.name = move.name^
        self.timing = move.timing
        self.event_type = move.event_type
        self.table_name = move.table_name^
        self.action_sql = move.action_sql^
        self.if_not_exists = move.if_not_exists

    def __deinit__(deinit self):
        pass


comptime STMT_CREATE_VIRTUAL_TABLE = 16
comptime STMT_NOOP = 17


struct CreateVirtualTableStmt(ImplicitlyCopyable, Copyable, Movable):
    var table_name: String
    var module_name: String
    var arguments_str: String
    var columns: List[ColumnDef]

    def __init__(out self, table_name: String, module_name: String, arguments_str: String = ""):
        self.table_name = table_name
        self.module_name = module_name
        self.arguments_str = arguments_str
        self.columns = List[ColumnDef]()

    def __init__(out self, *, copy: Self):
        self.table_name = copy.table_name
        self.module_name = copy.module_name
        self.arguments_str = copy.arguments_str
        self.columns = copy.columns.copy()

    def __init__(out self, *, deinit move: Self):
        self.table_name = move.table_name^
        self.module_name = move.module_name^
        self.arguments_str = move.arguments_str^
        self.columns = move.columns^

    def __deinit__(deinit self):
        pass


struct DropTriggerStmt(ImplicitlyCopyable, Copyable, Movable):
    var name: String
    var if_exists: Bool

    def __init__(out self, name: String, if_exists: Bool = False):
        self.name = name
        self.if_exists = if_exists

    def __init__(out self, *, copy: Self):
        self.name = copy.name
        self.if_exists = copy.if_exists

    def __init__(out self, *, deinit move: Self):
        self.name = move.name^
        self.if_exists = move.if_exists

    def __deinit__(deinit self):
        pass


struct ASTStatement(ImplicitlyCopyable, Copyable, Movable):
    var stmt_type: Int
    var select_stmt: List[SelectStmt]
    var insert_stmt: List[InsertStmt]
    var update_stmt: List[UpdateStmt]
    var delete_stmt: List[DeleteStmt]
    var create_table_stmt: List[CreateTableStmt]
    var create_index_stmt: List[CreateIndexStmt]
    var drop_index_stmt: List[DropIndexStmt]
    var trans_stmt: List[TransStmt]
    var pragma_stmt: List[PragmaStmt]
    var alter_table_stmt: List[AlterTableStmt]
    var create_view_stmt: List[CreateViewStmt]
    var drop_view_stmt: List[DropViewStmt]
    var create_trigger_stmt: List[CreateTriggerStmt]
    var drop_trigger_stmt: List[DropTriggerStmt]
    var create_virtual_table_stmt: List[CreateVirtualTableStmt]

    def __init__(out self, stmt_type: Int):
        self.stmt_type = stmt_type
        self.select_stmt = List[SelectStmt]()
        self.insert_stmt = List[InsertStmt]()
        self.update_stmt = List[UpdateStmt]()
        self.delete_stmt = List[DeleteStmt]()
        self.create_table_stmt = List[CreateTableStmt]()
        self.create_index_stmt = List[CreateIndexStmt]()
        self.drop_index_stmt = List[DropIndexStmt]()
        self.trans_stmt = List[TransStmt]()
        self.pragma_stmt = List[PragmaStmt]()
        self.alter_table_stmt = List[AlterTableStmt]()
        self.create_view_stmt = List[CreateViewStmt]()
        self.drop_view_stmt = List[DropViewStmt]()
        self.create_trigger_stmt = List[CreateTriggerStmt]()
        self.drop_trigger_stmt = List[DropTriggerStmt]()
        self.create_virtual_table_stmt = List[CreateVirtualTableStmt]()

    def __init__(out self, *, copy: Self):
        self.stmt_type = copy.stmt_type
        self.select_stmt = copy.select_stmt.copy()
        self.insert_stmt = copy.insert_stmt.copy()
        self.update_stmt = copy.update_stmt.copy()
        self.delete_stmt = copy.delete_stmt.copy()
        self.create_table_stmt = copy.create_table_stmt.copy()
        self.create_index_stmt = copy.create_index_stmt.copy()
        self.drop_index_stmt = copy.drop_index_stmt.copy()
        self.trans_stmt = copy.trans_stmt.copy()
        self.pragma_stmt = copy.pragma_stmt.copy()
        self.alter_table_stmt = copy.alter_table_stmt.copy()
        self.create_view_stmt = copy.create_view_stmt.copy()
        self.drop_view_stmt = copy.drop_view_stmt.copy()
        self.create_trigger_stmt = copy.create_trigger_stmt.copy()
        self.drop_trigger_stmt = copy.drop_trigger_stmt.copy()
        self.create_virtual_table_stmt = copy.create_virtual_table_stmt.copy()

    def __init__(out self, *, deinit move: Self):
        self.stmt_type = move.stmt_type
        self.select_stmt = move.select_stmt^
        self.insert_stmt = move.insert_stmt^
        self.update_stmt = move.update_stmt^
        self.delete_stmt = move.delete_stmt^
        self.create_table_stmt = move.create_table_stmt^
        self.create_index_stmt = move.create_index_stmt^
        self.drop_index_stmt = move.drop_index_stmt^
        self.trans_stmt = move.trans_stmt^
        self.pragma_stmt = move.pragma_stmt^
        self.alter_table_stmt = move.alter_table_stmt^
        self.create_view_stmt = move.create_view_stmt^
        self.drop_view_stmt = move.drop_view_stmt^
        self.create_trigger_stmt = move.create_trigger_stmt^
        self.drop_trigger_stmt = move.drop_trigger_stmt^
        self.create_virtual_table_stmt = move.create_virtual_table_stmt^

    def __deinit__(deinit self):
        pass


# === Parser Functions ===

def parse_expr_atom(tokens: List[Token], mut pos: Int) raises -> Expr:
    if pos >= len(tokens):
        raise Error("Unexpected end of tokens in expression")

    var t = tokens[pos]

    # 1. NULL
    if t.token_type == TK_NULL:
        pos += 1
        return Expr.literal(Value.of_null())

    # 2. Integer
    if t.token_type == TK_INTEGER:
        pos += 1
        var ival = Int64(atol(t.text))
        return Expr.literal(Value.of_int(ival))

    # 3. Float
    if t.token_type == TK_FLOAT:
        pos += 1
        var fval = Float64(atof(t.text))
        return Expr.literal(Value.of_float(fval))

    # 4. String ('...'), or a double-quoted identifier ("...") that falls back to a string
    #    when no column of that name exists (SQLite's rule).
    if t.token_type == TK_STRING:
        pos += 1
        if t.double_quoted:
            var dq = Expr.column(t.text)
            dq.op = "dq"
            return dq^
        return Expr.literal(Value.of_text(t.text))

    # 4a. Unbound parameter (?, :name ...): NULL, as in SQLite when nothing is bound
    if t.token_type == TK_VARIABLE:
        pos += 1
        return Expr.literal(Value.of_null())

    # 4b. Hex Blob literal (X'...')
    if t.token_type == TK_BLOB:
        pos += 1
        var b = t.text.as_bytes()
        var blob_bytes = List[UInt8](capacity=len(b) // 2)
        var bi = 0
        while bi + 1 < len(b):
            var c_hi = b[bi]
            var c_lo = b[bi + 1]
            var hi = 0
            if c_hi >= 48 and c_hi <= 57:
                hi = Int(c_hi - 48)
            elif c_hi >= 97 and c_hi <= 102:
                hi = Int(c_hi - 97 + 10)
            elif c_hi >= 65 and c_hi <= 70:
                hi = Int(c_hi - 65 + 10)
            var lo = 0
            if c_lo >= 48 and c_lo <= 57:
                lo = Int(c_lo - 48)
            elif c_lo >= 97 and c_lo <= 102:
                lo = Int(c_lo - 97 + 10)
            elif c_lo >= 65 and c_lo <= 70:
                lo = Int(c_lo - 65 + 10)
            blob_bytes.append(UInt8((hi << 4) | lo))
            bi += 2
        return Expr.literal(Value.of_blob(blob_bytes))

    # 5. Star (*)
    if t.token_type == TK_STAR:
        pos += 1
        return Expr.star()

    # 6. Unary minus
    if t.token_type == TK_MINUS:
        pos += 1
        var child = parse_expr_atom(tokens, pos)
        if child.kind == EXPR_LITERAL:
            if child.val.type_tag == SQLITE_INTEGER:
                return Expr.literal(Value.of_int(-child.val.int_val))
            elif child.val.type_tag == SQLITE_FLOAT:
                return Expr.literal(Value.of_float(-child.val.float_val))
        return Expr.unary("-", child)

    # 7. Parenthesized expression: (expr) or (SELECT ...)
    if t.token_type == TK_LP:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_SELECT:
            var sub_tokens = List[Token]()
            var depth = 1
            while pos < len(tokens) and depth > 0:
                if tokens[pos].token_type == TK_LP:
                    depth += 1
                elif tokens[pos].token_type == TK_RP:
                    depth -= 1
                    if depth == 0:
                        pos += 1
                        break
                sub_tokens.append(tokens[pos].copy())
                pos += 1
            var sub_ast = parse_sql(sub_tokens)
            if len(sub_ast.select_stmt) > 0:
                var sub_e = Expr(EXPR_FUNC)
                sub_e.func_name = "SUBQUERY"
                var sub_sel = sub_ast.select_stmt[0].copy()
                sub_e.col_name = sub_sel.table_name
                if len(sub_sel.columns) > 0:
                    sub_e.args.append(sub_sel.columns[0].expr.copy())
                return sub_e^
        var e = parse_expr(tokens, pos)
        if pos < len(tokens) and tokens[pos].token_type == TK_RP:
            pos += 1
        return e^

    # 8. CASE ... WHEN ... THEN ... [ELSE ...] END
    if t.token_type == TK_CASE:
        pos += 1
        var case_expr = Expr(EXPR_CASE)
        while pos < len(tokens) and tokens[pos].token_type == TK_WHEN:
            pos += 1
            var cond = parse_expr(tokens, pos)
            case_expr.args.append(cond^)
            if pos < len(tokens) and tokens[pos].token_type == TK_THEN:
                pos += 1
            var res = parse_expr(tokens, pos)
            case_expr.args.append(res^)
        if pos < len(tokens) and tokens[pos].token_type == TK_ELSE:
            pos += 1
            var else_val = parse_expr(tokens, pos)
            case_expr.args.append(else_val^)
        if pos < len(tokens) and tokens[pos].token_type == TK_END:
            pos += 1
        return case_expr^

    # 9. CAST(expr AS type)
    if t.token_type == TK_CAST:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_LP:
            pos += 1
        var inner_expr = parse_expr(tokens, pos)
        var target_type = "INTEGER"
        if pos < len(tokens) and tokens[pos].token_type == TK_AS:
            pos += 1
        if pos < len(tokens):
            target_type = tokens[pos].text
            pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_RP:
            pos += 1
        var cast_e = Expr(EXPR_CAST)
        cast_e.col_name = target_type
        cast_e.args.append(inner_expr^)
        return cast_e^

    # 10. Function call, Table-qualified column (t.col or t.*), or Column identifier
    if t.token_type == TK_ID:
        var name = t.text
        pos += 1
        # Check if table qualification: tbl.col or alias.col or alias.*
        if pos < len(tokens) and tokens[pos].token_type == TK_DOT:
            pos += 1
            if pos < len(tokens) and (tokens[pos].token_type == TK_ID or tokens[pos].token_type == TK_STAR):
                var sub_part = tokens[pos].text
                pos += 1
                if sub_part == "*":
                    var star_e = Expr.star()
                    star_e.col_name = name + ".*"
                    return star_e^
                name = name + "." + sub_part
        if pos < len(tokens) and tokens[pos].token_type == TK_LP:
            pos += 1
            var fn_args = List[Expr]()
            var is_distinct_call = False
            if pos < len(tokens) and tokens[pos].token_type == TK_DISTINCT:
                is_distinct_call = True
                pos += 1
            if pos < len(tokens) and tokens[pos].token_type != TK_RP:
                fn_args.append(parse_expr(tokens, pos))
                while pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                    fn_args.append(parse_expr(tokens, pos))
            if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                pos += 1
            var fn_e = Expr.function(name, fn_args)
            if is_distinct_call:
                fn_e.op = "DISTINCT"

            # Check for Window function: OVER ( [PARTITION BY ...] [ORDER BY ...] )
            if pos < len(tokens) and tokens[pos].token_type == TK_OVER:
                pos += 1
                fn_e.is_window = True
                if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                    pos += 1
                    # Check PARTITION BY
                    if pos < len(tokens) and tokens[pos].token_type == TK_PARTITION:
                        pos += 1
                        if pos < len(tokens) and tokens[pos].token_type == TK_BY:
                            pos += 1
                        fn_e.window_partition.append(parse_expr(tokens, pos))
                        while pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                            pos += 1
                            fn_e.window_partition.append(parse_expr(tokens, pos))
                    # Check ORDER BY
                    if pos < len(tokens) and tokens[pos].token_type == TK_ORDER:
                        pos += 1
                        if pos < len(tokens) and tokens[pos].token_type == TK_BY:
                            pos += 1
                        var ord_e = parse_expr(tokens, pos)
                        if pos < len(tokens) and tokens[pos].token_type == TK_DESC:
                            ord_e.is_desc = True
                            pos += 1
                        elif pos < len(tokens) and tokens[pos].token_type == TK_ASC:
                            ord_e.is_desc = False
                            pos += 1
                        fn_e.window_order.append(ord_e^)
                        while pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                            pos += 1
                            var ord_next = parse_expr(tokens, pos)
                            if pos < len(tokens) and tokens[pos].token_type == TK_DESC:
                                ord_next.is_desc = True
                                pos += 1
                            elif pos < len(tokens) and tokens[pos].token_type == TK_ASC:
                                ord_next.is_desc = False
                                pos += 1
                            fn_e.window_order.append(ord_next^)
                    if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                        pos += 1

            return fn_e^
        return Expr.column(name)

    raise Error("Unrecognized expression token: " + t.text)


def parse_expr_mult(tokens: List[Token], mut pos: Int) raises -> Expr:
    var left = parse_expr_atom(tokens, pos)
    while pos < len(tokens):
        var tt = tokens[pos].token_type
        if tt == TK_STAR:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("*", left, right)
        elif tt == TK_SLASH:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("/", left, right)
        elif tt == TK_PERCENT:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("%", left, right)
        elif tt == TK_CONCAT:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("||", left, right)
        elif tt == TK_ARROW:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("->", left, right)
        elif tt == TK_ARROW_TEXT:
            pos += 1
            var right = parse_expr_atom(tokens, pos)
            left = Expr.binary("->>", left, right)
        else:
            break
    return left^


def parse_expr_add(tokens: List[Token], mut pos: Int) raises -> Expr:
    var left = parse_expr_mult(tokens, pos)
    while pos < len(tokens):
        var tt = tokens[pos].token_type
        if tt == TK_PLUS:
            pos += 1
            var right = parse_expr_mult(tokens, pos)
            left = Expr.binary("+", left, right)
        elif tt == TK_MINUS:
            pos += 1
            var right = parse_expr_mult(tokens, pos)
            left = Expr.binary("-", left, right)
        else:
            break
    return left^


def parse_expr_cmp(tokens: List[Token], mut pos: Int) raises -> Expr:
    var left = parse_expr_add(tokens, pos)
    while pos < len(tokens):
        var tt = tokens[pos].token_type
        if tt == TK_EQ:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary("=", left, right)
        elif tt == TK_NE:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary("!=", left, right)
        elif tt == TK_LT:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary("<", left, right)
        elif tt == TK_LE:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary("<=", left, right)
        elif tt == TK_GT:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary(">", left, right)
        elif tt == TK_GE:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary(">=", left, right)
        elif tt == TK_IS:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_NOT:
                pos += 1
                var right = parse_expr_add(tokens, pos)
                left = Expr.binary("IS NOT", left, right)
            else:
                var right = parse_expr_add(tokens, pos)
                left = Expr.binary("IS", left, right)
        elif tt == TK_LIKE:
            pos += 1
            var right = parse_expr_add(tokens, pos)
            left = Expr.binary("LIKE", left, right)
        elif tt == TK_BETWEEN:
            pos += 1
            var low = parse_expr_add(tokens, pos)
            if pos < len(tokens) and tokens[pos].token_type == TK_AND:
                pos += 1
            var high = parse_expr_add(tokens, pos)
            var b_expr = Expr(EXPR_BETWEEN)
            b_expr.args.append(left^)
            b_expr.args.append(low^)
            b_expr.args.append(high^)
            left = b_expr^
        elif tt == TK_IN:
            pos += 1
            var in_expr = Expr(EXPR_IN)
            in_expr.args.append(left^)
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
            while pos < len(tokens) and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                in_expr.args.append(parse_expr(tokens, pos))
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                else:
                    break
            if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                pos += 1
            left = in_expr^
        elif tt == TK_NOT:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_IN:
                pos += 1
                var in_expr = Expr(EXPR_IN)
                in_expr.op = "NOT IN"
                in_expr.args.append(left^)
                if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                    pos += 1
                while pos < len(tokens) and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                    in_expr.args.append(parse_expr(tokens, pos))
                    if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                        pos += 1
                    else:
                        break
                if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                    pos += 1
                left = in_expr^
            else:
                var right = parse_expr_add(tokens, pos)
                left = Expr.unary("NOT", right)
        else:
            break
    return left^


def parse_expr_and(tokens: List[Token], mut pos: Int) raises -> Expr:
    var left = parse_expr_cmp(tokens, pos)
    while pos < len(tokens) and tokens[pos].token_type == TK_AND:
        pos += 1
        var right = parse_expr_cmp(tokens, pos)
        left = Expr.binary("AND", left, right)
    return left^


def parse_expr_or(tokens: List[Token], mut pos: Int) raises -> Expr:
    var left = parse_expr_and(tokens, pos)
    while pos < len(tokens) and tokens[pos].token_type == TK_OR:
        pos += 1
        var right = parse_expr_and(tokens, pos)
        left = Expr.binary("OR", left, right)
    return left^


def parse_expr(tokens: List[Token], mut pos: Int) raises -> Expr:
    return parse_expr_or(tokens, pos)


# === DDL Parsing Helpers (CREATE TABLE / CREATE INDEX / DROP) ===


def _is_word(tokens: List[Token], pos: Int, word: String) -> Bool:
    """ True when tokens[pos] is the bare (unquoted) keyword or identifier `word`."""
    if pos >= len(tokens):
        return False
    var tt = tokens[pos].token_type
    if tt == TK_STRING or tt == TK_BLOB or tt == TK_EOF:
        return False
    return nocase_compare(tokens[pos].text, word) == 0


def _is_name_token(t: Token) -> Bool:
    """ True for identifiers, quoted identifiers and keywords usable as names (e.g. `key`)."""
    if t.token_type == TK_ID or t.token_type == TK_STRING:
        return True
    if t.token_type == TK_EOF or t.token_type == TK_BLOB:
        return False
    var b = t.text.as_bytes()
    if len(b) == 0:
        return False
    var c = b[0]
    return (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c >= 128


def _syntax_error(tokens: List[Token], pos: Int) -> Error:
    if pos < len(tokens) and tokens[pos].token_type != TK_EOF:
        return Error("near \"" + tokens[pos].text + "\": syntax error")
    return Error("incomplete input")


def _parse_object_name(tokens: List[Token], mut pos: Int) raises -> String:
    """ Parses `name` or `schema.name` (the schema prefix is dropped)."""
    if pos >= len(tokens) or not _is_name_token(tokens[pos]):
        raise _syntax_error(tokens, pos)
    var name = tokens[pos].text
    pos += 1
    if pos + 1 < len(tokens) and tokens[pos].token_type == TK_DOT and _is_name_token(tokens[pos + 1]):
        name = tokens[pos + 1].text
        pos += 2
    return name


def _skip_if_not_exists(tokens: List[Token], mut pos: Int) -> Bool:
    if _is_word(tokens, pos, "IF") and pos + 2 < len(tokens) and tokens[pos + 1].token_type == TK_NOT and _is_word(tokens, pos + 2, "EXISTS"):
        pos += 3
        return True
    return False


def _skip_if_exists(tokens: List[Token], mut pos: Int) -> Bool:
    if _is_word(tokens, pos, "IF") and _is_word(tokens, pos + 1, "EXISTS"):
        pos += 2
        return True
    return False


def _skip_balanced(tokens: List[Token], mut pos: Int) raises:
    """ Skips a parenthesized group starting at tokens[pos] == '('."""
    var depth = 0
    while pos < len(tokens) and tokens[pos].token_type != TK_EOF:
        if tokens[pos].token_type == TK_LP:
            depth += 1
        elif tokens[pos].token_type == TK_RP:
            depth -= 1
            if depth == 0:
                pos += 1
                return
        pos += 1
    raise Error("incomplete input: unbalanced parentheses")


def tokens_to_sql(tokens: List[Token], start: Int, end: Int) -> String:
    """ Re-serializes tokens[start:end] as SQL text (string literals re-quoted)."""
    var res = String()
    for i in range(start, end):
        var t = tokens[i]
        var piece = t.text
        if t.token_type == TK_STRING and t.double_quoted:
            piece = "\"" + piece.replace("\"", "\"\"") + "\""
        elif t.token_type == TK_STRING:
            piece = "'" + piece.replace("'", "''") + "'"
        elif t.token_type == TK_BLOB:
            piece = "X'" + piece + "'"
        if i > start:
            var prev = tokens[i - 1].token_type
            if not (prev == TK_LP or prev == TK_DOT or t.token_type == TK_RP or t.token_type == TK_COMMA or t.token_type == TK_DOT or t.token_type == TK_LP):
                res += " "
        res += piece
    return res^


def _sub_tokens(tokens: List[Token], start: Int, end: Int) -> List[Token]:
    var sub = List[Token]()
    for i in range(start, end):
        sub.append(tokens[i].copy())
    sub.append(Token(TK_EOF, ""))
    return sub^


def _parse_expr_range(tokens: List[Token], start: Int, end: Int) raises -> Expr:
    """ Parses tokens[start:end] as one complete expression."""
    var sub = _sub_tokens(tokens, start, end)
    var p = 0
    var e = parse_expr(sub, p)
    if p < len(sub) and sub[p].token_type != TK_EOF:
        raise _syntax_error(sub, p)
    return e^


def type_affinity_of(decl_type: String) -> Int:
    """ SQLite column affinity rules (NUMERIC and untyped columns map to TEXT here)."""
    var up = decl_type.upper()
    if "INT" in up:
        return SQLITE_INTEGER
    if "CHAR" in up or "CLOB" in up or "TEXT" in up:
        return SQLITE_TEXT
    if "BLOB" in up:
        return SQLITE_BLOB
    if "REAL" in up or "FLOA" in up or "DOUB" in up:
        return SQLITE_FLOAT
    return SQLITE_TEXT


def is_known_collation(name: String) -> Bool:
    return nocase_compare(name, "BINARY") == 0 or nocase_compare(name, "NOCASE") == 0 or nocase_compare(name, "RTRIM") == 0


def _parse_collation(tokens: List[Token], mut pos: Int) raises -> String:
    """ Parses the name after COLLATE (tokens[pos] is the name)."""
    if pos >= len(tokens) or not _is_name_token(tokens[pos]):
        raise _syntax_error(tokens, pos)
    var c = tokens[pos].text
    pos += 1
    if not is_known_collation(c):
        raise Error("no such collation sequence: " + c)
    return c.upper()


def _skip_conflict_clause(tokens: List[Token], mut pos: Int):
    if tokens[pos].token_type == TK_ON and _is_word(tokens, pos + 1, "CONFLICT"):
        pos += 3


def _is_column_constraint_start(tokens: List[Token], pos: Int) -> Bool:
    var tt = tokens[pos].token_type
    if tt == TK_PRIMARY or tt == TK_NOT or tt == TK_NULL or tt == TK_UNIQUE or tt == TK_DEFAULT or tt == TK_AS:
        return True
    return (
        _is_word(tokens, pos, "CONSTRAINT") or _is_word(tokens, pos, "CHECK") or _is_word(tokens, pos, "COLLATE")
        or _is_word(tokens, pos, "REFERENCES") or _is_word(tokens, pos, "GENERATED")
    )


def _skip_foreign_key_clause(tokens: List[Token], mut pos: Int) raises:
    """ Skips `REFERENCES tbl [(cols)] [ON DELETE|UPDATE action] [MATCH x] [[NOT] DEFERRABLE ...]`."""
    pos += 1  # REFERENCES
    _ = _parse_object_name(tokens, pos)
    if pos < len(tokens) and tokens[pos].token_type == TK_LP:
        _skip_balanced(tokens, pos)
    while pos < len(tokens):
        if tokens[pos].token_type == TK_ON and (tokens[pos + 1].token_type == TK_DELETE or tokens[pos + 1].token_type == TK_UPDATE):
            pos += 2
            if tokens[pos].token_type == TK_SET:
                pos += 2  # SET NULL | SET DEFAULT
            elif _is_word(tokens, pos, "NO"):
                pos += 2  # NO ACTION
            else:
                pos += 1  # CASCADE | RESTRICT
        elif _is_word(tokens, pos, "MATCH"):
            pos += 2
        elif tokens[pos].token_type == TK_NOT and _is_word(tokens, pos + 1, "DEFERRABLE"):
            pos += 2
            if _is_word(tokens, pos, "INITIALLY"):
                pos += 2
        elif _is_word(tokens, pos, "DEFERRABLE"):
            pos += 1
            if _is_word(tokens, pos, "INITIALLY"):
                pos += 2
        else:
            return


def _parse_check(tokens: List[Token], mut pos: Int, mut ct: CreateTableStmt) raises:
    """ Parses `CHECK ( expr )` with tokens[pos] at CHECK."""
    pos += 1
    if pos >= len(tokens) or tokens[pos].token_type != TK_LP:
        raise _syntax_error(tokens, pos)
    var start = pos
    _skip_balanced(tokens, pos)
    ct.check_exprs.append(_parse_expr_range(tokens, start + 1, pos - 1))


def _parse_indexed_names(tokens: List[Token], mut pos: Int, mut cols: List[String], mut colls: List[String]) raises:
    """ Parses `( name [COLLATE c] [ASC|DESC], ... )` used by PRIMARY KEY / UNIQUE table constraints."""
    if pos >= len(tokens) or tokens[pos].token_type != TK_LP:
        raise _syntax_error(tokens, pos)
    pos += 1
    while True:
        if pos >= len(tokens) or not _is_name_token(tokens[pos]):
            raise _syntax_error(tokens, pos)
        cols.append(tokens[pos].text)
        pos += 1
        var coll = String()
        if _is_word(tokens, pos, "COLLATE"):
            pos += 1
            coll = _parse_collation(tokens, pos)
        colls.append(coll)
        if tokens[pos].token_type == TK_ASC or tokens[pos].token_type == TK_DESC:
            pos += 1
        if _is_word(tokens, pos, "AUTOINCREMENT"):
            pos += 1
        if tokens[pos].token_type == TK_COMMA:
            pos += 1
            continue
        if tokens[pos].token_type == TK_RP:
            pos += 1
            return
        raise _syntax_error(tokens, pos)


def _parse_default(tokens: List[Token], mut pos: Int, mut col: ColumnDef) raises:
    """ Parses the value after DEFAULT (tokens[pos] is the first token of the value)."""
    col.has_default = True
    var t = tokens[pos]
    if t.token_type == TK_STRING:
        col.default_value = Value.of_text(t.text)
        pos += 1
    elif t.token_type == TK_INTEGER:
        col.default_value = Value.of_int(Int64(atol(t.text)))
        pos += 1
    elif t.token_type == TK_FLOAT:
        col.default_value = Value.of_float(Float64(atof(t.text)))
        pos += 1
    elif t.token_type == TK_NULL:
        col.default_value = Value.of_null()
        pos += 1
    elif (t.token_type == TK_PLUS or t.token_type == TK_MINUS) and pos + 1 < len(tokens) and (tokens[pos + 1].token_type == TK_INTEGER or tokens[pos + 1].token_type == TK_FLOAT):
        var num = tokens[pos + 1].text
        if t.token_type == TK_MINUS:
            var neg = "-" + num
            num = neg^
        if tokens[pos + 1].token_type == TK_INTEGER:
            col.default_value = Value.of_int(Int64(atol(num)))
        else:
            col.default_value = Value.of_float(Float64(atof(num)))
        pos += 2
    elif t.token_type == TK_LP:
        var start = pos
        _skip_balanced(tokens, pos)
        col.default_expr_sql = tokens_to_sql(tokens, start, pos)
    elif _is_word(tokens, pos, "TRUE"):
        col.default_value = Value.of_int(1)
        pos += 1
    elif _is_word(tokens, pos, "FALSE"):
        col.default_value = Value.of_int(0)
        pos += 1
    elif t.token_type == TK_BLOB or _is_name_token(t):
        # CURRENT_TIMESTAMP / CURRENT_DATE / CURRENT_TIME / X'..' / bare identifier
        col.default_expr_sql = tokens_to_sql(tokens, pos, pos + 1)
        pos += 1
    else:
        raise _syntax_error(tokens, pos)


def _parse_column_def(tokens: List[Token], mut pos: Int, mut ct: CreateTableStmt) raises -> ColumnDef:
    """ Parses one column definition (name, optional type name, column constraints)."""
    if not _is_name_token(tokens[pos]):
        raise _syntax_error(tokens, pos)
    var col = ColumnDef(tokens[pos].text, SQLITE_TEXT)
    pos += 1

    # Type name: one or more words, optionally followed by (n) or (n, m)
    var decl = String()
    while pos < len(tokens) and tokens[pos].token_type != TK_COMMA and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_LP and tokens[pos].token_type != TK_EOF and not _is_column_constraint_start(tokens, pos):
        if not _is_name_token(tokens[pos]):
            raise _syntax_error(tokens, pos)
        if decl != "":
            decl += " "
        decl += tokens[pos].text
        pos += 1
    if decl != "" and tokens[pos].token_type == TK_LP:
        var start = pos
        _skip_balanced(tokens, pos)
        decl += tokens_to_sql(tokens, start, pos)
    col.decl_type = decl
    col.type_affinity = type_affinity_of(decl)

    # Column constraints
    while pos < len(tokens) and tokens[pos].token_type != TK_COMMA and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_EOF:
        if _is_word(tokens, pos, "CONSTRAINT"):
            pos += 2
        elif tokens[pos].token_type == TK_PRIMARY:
            if tokens[pos + 1].token_type != TK_KEY:
                raise _syntax_error(tokens, pos + 1)
            pos += 2
            for c in range(len(ct.columns)):
                if ct.columns[c].is_primary_key:
                    raise Error("table \"" + ct.table_name + "\" has more than one primary key")
            col.is_primary_key = True
            ct.pk_from_column = True
            if tokens[pos].token_type == TK_DESC:
                ct.pk_col_level_desc = True
                pos += 1
            elif tokens[pos].token_type == TK_ASC:
                pos += 1
            _skip_conflict_clause(tokens, pos)
            if _is_word(tokens, pos, "AUTOINCREMENT"):
                ct.autoincrement = True
                pos += 1
            var pk_cols = List[String]()
            pk_cols.append(col.name)
            var pk_colls = List[String]()
            pk_colls.append(String())
            ct.cand_cols.append(pk_cols^)
            ct.cand_colls.append(pk_colls^)
            ct.cand_is_pk.append(True)
        elif tokens[pos].token_type == TK_NOT:
            if tokens[pos + 1].token_type != TK_NULL:
                raise _syntax_error(tokens, pos + 1)
            col.not_null = True
            pos += 2
            _skip_conflict_clause(tokens, pos)
        elif tokens[pos].token_type == TK_NULL:
            pos += 1
            _skip_conflict_clause(tokens, pos)
        elif tokens[pos].token_type == TK_UNIQUE:
            pos += 1
            _skip_conflict_clause(tokens, pos)
            var u_cols = List[String]()
            u_cols.append(col.name)
            var u_colls = List[String]()
            u_colls.append(String())
            ct.cand_cols.append(u_cols^)
            ct.cand_colls.append(u_colls^)
            ct.cand_is_pk.append(False)
        elif _is_word(tokens, pos, "CHECK"):
            _parse_check(tokens, pos, ct)
        elif tokens[pos].token_type == TK_DEFAULT:
            pos += 1
            _parse_default(tokens, pos, col)
        elif _is_word(tokens, pos, "COLLATE"):
            pos += 1
            col.collation = _parse_collation(tokens, pos)
        elif _is_word(tokens, pos, "REFERENCES"):
            _skip_foreign_key_clause(tokens, pos)
        elif _is_word(tokens, pos, "GENERATED") or tokens[pos].token_type == TK_AS:
            ct.has_generated = True
            if _is_word(tokens, pos, "GENERATED"):
                pos += 2  # GENERATED ALWAYS
            pos += 1  # AS
            if tokens[pos].token_type != TK_LP:
                raise _syntax_error(tokens, pos)
            _skip_balanced(tokens, pos)
            if _is_word(tokens, pos, "STORED") or _is_word(tokens, pos, "VIRTUAL"):
                pos += 1
        else:
            raise _syntax_error(tokens, pos)
    return col^


def _finalize_create_table(mut ct: CreateTableStmt) raises:
    """ Resolves the rowid alias column and derives sqlite_autoindex_* indexes like SQLite does."""
    if len(ct.columns) == 0:
        raise Error("table " + ct.table_name + " has no columns")
    var pk_count = 0
    var pk_idx = -1
    for c in range(len(ct.columns)):
        if ct.columns[c].is_primary_key:
            pk_count += 1
            pk_idx = c
    var alias_idx = -1
    if not ct.without_rowid and pk_count == 1:
        if ct.columns[pk_idx].decl_type.upper() == "INTEGER" and not (ct.pk_from_column and ct.pk_col_level_desc):
            alias_idx = pk_idx
            ct.columns[pk_idx].is_rowid_alias = True
    if ct.autoincrement and alias_idx < 0:
        raise Error("AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY")

    var n_auto = 0
    for k in range(len(ct.cand_cols)):
        if ct.cand_is_pk[k] and alias_idx >= 0:
            continue
        var cols = ct.cand_cols[k].copy()
        var colls = ct.cand_colls[k].copy()
        for i in range(len(colls)):
            if colls[i] == "":
                for c in range(len(ct.columns)):
                    if nocase_compare(ct.columns[c].name, cols[i]) == 0:
                        colls[i] = ct.columns[c].collation
        # SQLite skips a constraint index identical to one already created for this table
        var dup = False
        for a in range(len(ct.auto_indexes)):
            var other = ct.auto_indexes[a]
            if len(other.columns) != len(cols):
                continue
            var same = True
            for i in range(len(cols)):
                if nocase_compare(other.columns[i], cols[i]) != 0 or nocase_compare(other.collations[i], colls[i]) != 0:
                    same = False
                    break
            if same:
                dup = True
                break
        if dup:
            continue
        n_auto += 1
        var idx = IndexDef("sqlite_autoindex_" + ct.table_name + "_" + String(n_auto), ct.table_name, True, -1)
        idx.columns = cols^
        idx.collations = colls^
        idx.is_auto = True
        ct.auto_indexes.append(idx^)


def _parse_create_table_body(tokens: List[Token], mut pos: Int, mut ct: CreateTableStmt) raises:
    """ Parses `( column-def | table-constraint , ... ) [table-options]`."""
    if pos >= len(tokens) or tokens[pos].token_type != TK_LP:
        if tokens[pos].token_type == TK_AS:
            raise Error("CREATE TABLE ... AS SELECT is not supported")
        raise _syntax_error(tokens, pos)
    pos += 1
    var seen_table_constraint = False
    while True:
        if pos >= len(tokens) or tokens[pos].token_type == TK_EOF:
            raise Error("incomplete input")
        if _is_word(tokens, pos, "CONSTRAINT"):
            pos += 2
        var tt = tokens[pos].token_type
        if tt == TK_PRIMARY:
            seen_table_constraint = True
            if tokens[pos + 1].token_type != TK_KEY:
                raise _syntax_error(tokens, pos + 1)
            pos += 2
            for c in range(len(ct.columns)):
                if ct.columns[c].is_primary_key:
                    raise Error("table \"" + ct.table_name + "\" has more than one primary key")
            var cols = List[String]()
            var colls = List[String]()
            _parse_indexed_names(tokens, pos, cols, colls)
            _skip_conflict_clause(tokens, pos)
            for i in range(len(cols)):
                var found = False
                for c in range(len(ct.columns)):
                    if nocase_compare(ct.columns[c].name, cols[i]) == 0:
                        ct.columns[c].is_primary_key = True
                        found = True
                if not found:
                    raise Error("no such column: " + cols[i])
            ct.cand_cols.append(cols^)
            ct.cand_colls.append(colls^)
            ct.cand_is_pk.append(True)
        elif tt == TK_UNIQUE:
            seen_table_constraint = True
            pos += 1
            var cols = List[String]()
            var colls = List[String]()
            _parse_indexed_names(tokens, pos, cols, colls)
            _skip_conflict_clause(tokens, pos)
            ct.cand_cols.append(cols^)
            ct.cand_colls.append(colls^)
            ct.cand_is_pk.append(False)
        elif _is_word(tokens, pos, "CHECK"):
            seen_table_constraint = True
            _parse_check(tokens, pos, ct)
        elif _is_word(tokens, pos, "FOREIGN"):
            seen_table_constraint = True
            pos += 2  # FOREIGN KEY
            if tokens[pos].token_type != TK_LP:
                raise _syntax_error(tokens, pos)
            _skip_balanced(tokens, pos)
            if not _is_word(tokens, pos, "REFERENCES"):
                raise _syntax_error(tokens, pos)
            _skip_foreign_key_clause(tokens, pos)
        else:
            if seen_table_constraint:
                raise _syntax_error(tokens, pos)
            ct.columns.append(_parse_column_def(tokens, pos, ct))

        if tokens[pos].token_type == TK_COMMA:
            pos += 1
            continue
        if tokens[pos].token_type == TK_RP:
            pos += 1
            break
        raise _syntax_error(tokens, pos)

    # Table options: WITHOUT ROWID, STRICT
    while pos < len(tokens) and tokens[pos].token_type != TK_EOF and tokens[pos].token_type != TK_SEMI:
        if _is_word(tokens, pos, "WITHOUT") and _is_word(tokens, pos + 1, "ROWID"):
            ct.without_rowid = True
            pos += 2
        elif _is_word(tokens, pos, "STRICT"):
            pos += 1
        elif tokens[pos].token_type == TK_COMMA:
            pos += 1
        else:
            raise _syntax_error(tokens, pos)
    _finalize_create_table(ct)


def _parse_create_index_body(tokens: List[Token], mut pos: Int, mut ci: CreateIndexStmt) raises:
    """ Parses `( indexed-column, ... ) [WHERE expr]`; indexed columns may be expressions."""
    if pos >= len(tokens) or tokens[pos].token_type != TK_LP:
        raise _syntax_error(tokens, pos)
    pos += 1
    while True:
        # Find the end of this item at depth 0
        var start = pos
        var depth = 0
        while pos < len(tokens) and tokens[pos].token_type != TK_EOF:
            var tt = tokens[pos].token_type
            if tt == TK_LP:
                depth += 1
            elif tt == TK_RP:
                if depth == 0:
                    break
                depth -= 1
            elif tt == TK_COMMA and depth == 0:
                break
            pos += 1
        if pos >= len(tokens) or tokens[pos].token_type == TK_EOF:
            raise Error("incomplete input")
        var end = pos
        var is_desc = False
        if end - 1 > start and (tokens[end - 1].token_type == TK_ASC or tokens[end - 1].token_type == TK_DESC):
            is_desc = tokens[end - 1].token_type == TK_DESC
            end -= 1
        var coll = String()
        if end - 2 > start and _is_word(tokens, end - 2, "COLLATE"):
            var cp = end - 1
            coll = _parse_collation(tokens, cp)
            end -= 2
        if end <= start:
            raise _syntax_error(tokens, start)
        var e = _parse_expr_range(tokens, start, end)
        if e.kind == EXPR_COLUMN:
            var cname = e.col_name
            var cb = cname.as_bytes()
            for k in range(len(cb) - 1, -1, -1):
                if cb[k] == 46:  # strip `tbl.` qualifier
                    var tail = String(StringSlice(unsafe_from_utf8=cb[k + 1:len(cb)]))
                    cname = tail
                    break
            ci.columns.append(cname)
        else:
            ci.columns.append("")
        ci.col_exprs.append(e^)
        ci.collations.append(coll)
        ci.descs.append(is_desc)
        if tokens[pos].token_type == TK_COMMA:
            pos += 1
            continue
        pos += 1  # ')'
        break
    if pos < len(tokens) and tokens[pos].token_type == TK_WHERE:
        pos += 1
        var w_start = pos
        while pos < len(tokens) and tokens[pos].token_type != TK_EOF and tokens[pos].token_type != TK_SEMI:
            pos += 1
        ci.where_expr.append(_parse_expr_range(tokens, w_start, pos))


def parse_sql(tokens: List[Token]) raises -> ASTStatement:
    """ Parses a complete tokenized SQL statement into an ASTStatement."""
    if len(tokens) == 0 or tokens[0].token_type == TK_EOF:
        raise Error("Empty SQL statement")

    var pos = 0
    var first_type = tokens[0].token_type
    # 0. WITH [RECURSIVE] name [(col, ...)] AS (subquery) ... SELECT ...
    var ctes_parsed = List[CTETable]()
    var is_recursive = False
    if first_type == TK_WITH:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_RECURSIVE:
            is_recursive = True
            pos += 1
        while pos < len(tokens) and tokens[pos].token_type == TK_ID:
            var cte_name = tokens[pos].text
            pos += 1
            var cte_obj = CTETable(cte_name)
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
                while pos < len(tokens) and tokens[pos].token_type == TK_ID:
                    cte_obj.columns.append(tokens[pos].text)
                    pos += 1
                    if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                        pos += 1
                    else:
                        break
                if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                    pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
                var sub_tokens = List[Token]()
                var depth = 1
                while pos < len(tokens) and depth > 0:
                    if tokens[pos].token_type == TK_LP:
                        depth += 1
                    elif tokens[pos].token_type == TK_RP:
                        depth -= 1
                        if depth == 0:
                            pos += 1
                            break
                    sub_tokens.append(tokens[pos].copy())
                    pos += 1
                var sub_ast = parse_sql(sub_tokens)
                if len(sub_ast.select_stmt) > 0:
                    cte_obj.subquery.append(sub_ast.select_stmt[0].copy())
            ctes_parsed.append(cte_obj^)
            if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                pos += 1
            else:
                break
        if pos < len(tokens):
            first_type = tokens[pos].token_type

    # 1. SELECT
    if first_type == TK_SELECT:
        var select = SelectStmt()
        select.ctes = ctes_parsed.copy()
        select.is_recursive_cte = is_recursive
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_DISTINCT:
            select.is_distinct = True
            pos += 1

        # Columns
        if pos < len(tokens) and tokens[pos].token_type == TK_STAR:
            select.is_star = True
            select.columns.append(SelectColumn(Expr.star()))
            pos += 1
        else:
            while pos < len(tokens) and tokens[pos].token_type != TK_FROM and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                var col_expr = parse_expr(tokens, pos)
                var alias_name = String()
                if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                    pos += 1
                    if pos < len(tokens) and (tokens[pos].token_type == TK_ID or tokens[pos].token_type == TK_STRING):
                        alias_name = tokens[pos].text
                        pos += 1
                    else:
                        raise _syntax_error(tokens, pos)
                elif pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)):
                    alias_name = tokens[pos].text
                    pos += 1
                select.columns.append(SelectColumn(col_expr, alias_name))
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                else:
                    break
            # Anything other than the next clause here means the column list did not parse;
            # fail loudly instead of silently dropping the rest of the query (e.g. FROM).
            if pos < len(tokens):
                var nt = tokens[pos].token_type
                if not (nt == TK_FROM or nt == TK_WHERE or nt == TK_GROUP or nt == TK_HAVING or nt == TK_ORDER
                        or nt == TK_LIMIT or nt == TK_UNION or nt == TK_INTERSECT or nt == TK_EXCEPT
                        or nt == TK_SEMI or nt == TK_EOF or nt == TK_RP):
                    raise _syntax_error(tokens, pos)

        # FROM table [AS alias] or FROM (SELECT ...) [AS alias]
        if pos < len(tokens) and tokens[pos].token_type == TK_FROM:
            pos += 1
            # Subquery in FROM: FROM (SELECT ...)
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
                var sub_tokens = List[Token]()
                var depth = 1
                while pos < len(tokens) and depth > 0:
                    if tokens[pos].token_type == TK_LP:
                        depth += 1
                    elif tokens[pos].token_type == TK_RP:
                        depth -= 1
                        if depth == 0:
                            pos += 1
                            break
                    sub_tokens.append(tokens[pos].copy())
                    pos += 1
                var sub_ast = parse_sql(sub_tokens)
                if len(sub_ast.select_stmt) > 0:
                    select.from_subquery.append(sub_ast.select_stmt[0].copy())
                if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                    pos += 1
                    if pos < len(tokens) and (tokens[pos].token_type == TK_ID or tokens[pos].token_type == TK_STRING):
                        select.table_alias = tokens[pos].text
                        pos += 1
                elif pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)) and tokens[pos].token_type != TK_WHERE and tokens[pos].token_type != TK_JOIN and tokens[pos].token_type != TK_INNER and tokens[pos].token_type != TK_LEFT and tokens[pos].token_type != TK_CROSS and tokens[pos].token_type != TK_ORDER and tokens[pos].token_type != TK_GROUP and tokens[pos].token_type != TK_LIMIT and tokens[pos].token_type != TK_UNION and tokens[pos].token_type != TK_INTERSECT and tokens[pos].token_type != TK_EXCEPT and tokens[pos].token_type != TK_SEMI:
                    select.table_alias = tokens[pos].text
                    pos += 1
            elif pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)):
                select.table_name = _parse_object_name(tokens, pos)
                if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                    pos += 1
                    if pos < len(tokens) and (tokens[pos].token_type == TK_ID or tokens[pos].token_type == TK_STRING):
                        select.table_alias = tokens[pos].text
                        pos += 1
                elif pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)) and tokens[pos].token_type != TK_WHERE and tokens[pos].token_type != TK_JOIN and tokens[pos].token_type != TK_INNER and tokens[pos].token_type != TK_LEFT and tokens[pos].token_type != TK_CROSS and tokens[pos].token_type != TK_ORDER and tokens[pos].token_type != TK_GROUP and tokens[pos].token_type != TK_LIMIT and tokens[pos].token_type != TK_UNION and tokens[pos].token_type != TK_INTERSECT and tokens[pos].token_type != TK_EXCEPT and tokens[pos].token_type != TK_SEMI:
                    select.table_alias = tokens[pos].text
                    pos += 1

        # JOIN clauses: [INNER | LEFT [OUTER] | CROSS] JOIN table [AS alias] ON expr
        while pos < len(tokens) and (tokens[pos].token_type == TK_JOIN or tokens[pos].token_type == TK_INNER or tokens[pos].token_type == TK_LEFT or tokens[pos].token_type == TK_CROSS):
            var j_type = JOIN_INNER
            if tokens[pos].token_type == TK_INNER:
                j_type = JOIN_INNER
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_JOIN:
                    pos += 1
            elif tokens[pos].token_type == TK_LEFT:
                j_type = JOIN_LEFT
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_OUTER:
                    pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_JOIN:
                    pos += 1
            elif tokens[pos].token_type == TK_CROSS:
                j_type = JOIN_CROSS
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_JOIN:
                    pos += 1
            elif tokens[pos].token_type == TK_JOIN:
                j_type = JOIN_INNER
                pos += 1

            var j_tbl = String()
            var j_alias = String()
            if pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)):
                j_tbl = _parse_object_name(tokens, pos)
                if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                    pos += 1
                    if pos < len(tokens) and (tokens[pos].token_type == TK_ID or tokens[pos].token_type == TK_STRING):
                        j_alias = tokens[pos].text
                        pos += 1
                elif pos < len(tokens) and (tokens[pos].token_type == TK_ID or (tokens[pos].token_type == TK_STRING and tokens[pos].double_quoted)) and tokens[pos].token_type != TK_ON and tokens[pos].token_type != TK_WHERE and tokens[pos].token_type != TK_JOIN and tokens[pos].token_type != TK_INNER and tokens[pos].token_type != TK_LEFT and tokens[pos].token_type != TK_CROSS:
                    j_alias = tokens[pos].text
                    pos += 1

            var join_cl = JoinClause(j_type, j_tbl, j_alias)
            if pos < len(tokens) and tokens[pos].token_type == TK_ON:
                pos += 1
                join_cl.on_expr.append(parse_expr(tokens, pos))
            select.joins.append(join_cl^)

        # WHERE clause
        if pos < len(tokens) and tokens[pos].token_type == TK_WHERE:
            pos += 1
            select.where_expr.append(parse_expr(tokens, pos))

        # GROUP BY
        if pos < len(tokens) and tokens[pos].token_type == TK_GROUP:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_BY:
                pos += 1
            while pos < len(tokens) and tokens[pos].token_type == TK_ID:
                var col_n = tokens[pos].text
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_DOT:
                    pos += 1
                    if pos < len(tokens) and tokens[pos].token_type == TK_ID:
                        col_n = tokens[pos].text
                        pos += 1
                select.group_by.append(col_n)
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                else:
                    break

        # HAVING
        if pos < len(tokens) and tokens[pos].token_type == TK_HAVING:
            pos += 1
            select.having_expr.append(parse_expr(tokens, pos))

        # ORDER BY
        if pos < len(tokens) and tokens[pos].token_type == TK_ORDER:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_BY:
                pos += 1
            while pos < len(tokens) and tokens[pos].token_type != TK_LIMIT and tokens[pos].token_type != TK_UNION and tokens[pos].token_type != TK_INTERSECT and tokens[pos].token_type != TK_EXCEPT and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                var order_e = parse_expr(tokens, pos)
                if pos < len(tokens) and tokens[pos].token_type == TK_DESC:
                    order_e.is_desc = True
                    pos += 1
                elif pos < len(tokens) and tokens[pos].token_type == TK_ASC:
                    order_e.is_desc = False
                    pos += 1
                select.order_by.append(order_e^)
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                else:
                    break

        # LIMIT & OFFSET
        if pos < len(tokens) and tokens[pos].token_type == TK_LIMIT:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_INTEGER:
                select.limit_val = Int(atol(tokens[pos].text))
                pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_OFFSET:
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_INTEGER:
                    select.offset_val = Int(atol(tokens[pos].text))
                    pos += 1

        # Compound operators (UNION, UNION ALL, INTERSECT, EXCEPT)
        if pos < len(tokens) and (tokens[pos].token_type == TK_UNION or tokens[pos].token_type == TK_INTERSECT or tokens[pos].token_type == TK_EXCEPT):
            var c_op = COMPOUND_UNION
            if tokens[pos].token_type == TK_UNION:
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_ALL:
                    c_op = COMPOUND_UNION_ALL
                    pos += 1
                else:
                    c_op = COMPOUND_UNION
            elif tokens[pos].token_type == TK_INTERSECT:
                c_op = COMPOUND_INTERSECT
                pos += 1
            elif tokens[pos].token_type == TK_EXCEPT:
                c_op = COMPOUND_EXCEPT
                pos += 1

            select.compound_op = c_op
            var next_tokens = List[Token]()
            for s in range(pos, len(tokens)):
                next_tokens.append(tokens[s].copy())
            var next_ast = parse_sql(next_tokens)
            if len(next_ast.select_stmt) > 0:
                select.compound_next.append(next_ast.select_stmt[0].copy())

        var res_stmt = ASTStatement(STMT_SELECT)
        res_stmt.select_stmt.append(select^)
        return res_stmt^

    # 2. INSERT
    if first_type == TK_INSERT:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_INTO:
            pos += 1
        var tbl_name = _parse_object_name(tokens, pos)
        var insert = InsertStmt(tbl_name)

        if pos < len(tokens) and tokens[pos].token_type == TK_LP:
            pos += 1
            while True:
                if pos >= len(tokens) or not _is_name_token(tokens[pos]):
                    raise _syntax_error(tokens, pos)
                insert.columns.append(tokens[pos].text)
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                elif pos < len(tokens) and tokens[pos].token_type == TK_RP:
                    pos += 1
                    break
                else:
                    raise _syntax_error(tokens, pos)

        if pos < len(tokens) and tokens[pos].token_type == TK_VALUES:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
            while pos < len(tokens) and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                insert.values.append(parse_expr(tokens, pos))
                if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                    pos += 1
                else:
                    break
            if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                pos += 1
            # Multi-row VALUES: (...), (...), ...
            while pos + 1 < len(tokens) and tokens[pos].token_type == TK_COMMA and tokens[pos + 1].token_type == TK_LP:
                pos += 2
                var row = List[Expr]()
                while pos < len(tokens) and tokens[pos].token_type != TK_RP and tokens[pos].token_type != TK_EOF:
                    row.append(parse_expr(tokens, pos))
                    if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                        pos += 1
                    else:
                        break
                if pos >= len(tokens) or tokens[pos].token_type != TK_RP:
                    raise _syntax_error(tokens, pos)
                pos += 1
                if len(row) != len(insert.values):
                    raise Error("all VALUES must have the same number of terms")
                insert.extra_rows.append(row^)

        elif pos < len(tokens) and tokens[pos].token_type == TK_SELECT:
            var sub_tokens = List[Token]()
            for s in range(pos, len(tokens)):
                sub_tokens.append(tokens[s].copy())
            var sel_sub = parse_sql(sub_tokens)
            if len(sel_sub.select_stmt) > 0:
                insert.select_stmt.append(sel_sub.select_stmt[0].copy())

        var res_stmt = ASTStatement(STMT_INSERT)
        res_stmt.insert_stmt.append(insert^)
        return res_stmt^

    # 3. UPDATE
    if first_type == TK_UPDATE:
        pos += 1
        var tbl_name = _parse_object_name(tokens, pos)
        var update = UpdateStmt(tbl_name)
        if pos < len(tokens) and tokens[pos].token_type == TK_SET:
            pos += 1
        else:
            raise _syntax_error(tokens, pos)
        while pos < len(tokens) and _is_name_token(tokens[pos]):
            var col_name = tokens[pos].text
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_EQ:
                pos += 1
            else:
                raise _syntax_error(tokens, pos)
            var val_expr = parse_expr(tokens, pos)
            update.assignments.append(UpdateAssignment(col_name, val_expr))
            if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                pos += 1
            else:
                break

        if pos < len(tokens) and tokens[pos].token_type == TK_WHERE:
            pos += 1
            update.where_expr.append(parse_expr(tokens, pos))

        var res_stmt = ASTStatement(STMT_UPDATE)
        res_stmt.update_stmt.append(update^)
        return res_stmt^

    # 4. DELETE
    if first_type == TK_DELETE:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_FROM:
            pos += 1
        var tbl_name = String()
        if pos < len(tokens) and tokens[pos].token_type == TK_ID:
            tbl_name = tokens[pos].text
            pos += 1
        var del_stmt = DeleteStmt(tbl_name)
        if pos < len(tokens) and tokens[pos].token_type == TK_WHERE:
            pos += 1
            del_stmt.where_expr.append(parse_expr(tokens, pos))

        var res_stmt = ASTStatement(STMT_DELETE)
        res_stmt.delete_stmt.append(del_stmt^)
        return res_stmt^

    # 5. CREATE
    if first_type == TK_CREATE:
        pos += 1
        var is_temp = False
        if _is_word(tokens, pos, "TEMP") or _is_word(tokens, pos, "TEMPORARY"):
            is_temp = True
            pos += 1
        var is_unique_idx = False
        if pos < len(tokens) and tokens[pos].token_type == TK_UNIQUE:
            is_unique_idx = True
            pos += 1

        if pos < len(tokens) and tokens[pos].token_type == TK_VIRTUAL:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_TABLE:
                pos += 1
            var tbl_name = String()
            if pos < len(tokens) and tokens[pos].token_type == TK_ID:
                tbl_name = tokens[pos].text
                pos += 1
            var mod_name = String()
            if pos < len(tokens) and tokens[pos].token_type == TK_USING:
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_ID:
                    mod_name = tokens[pos].text
                    pos += 1
            var raw_args = String()
            var v_stmt = CreateVirtualTableStmt(tbl_name, mod_name)
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                pos += 1
                var depth = 1
                while pos < len(tokens) and depth > 0 and tokens[pos].token_type != TK_SEMI and tokens[pos].token_type != TK_EOF:
                    if tokens[pos].token_type == TK_LP:
                        depth += 1
                    elif tokens[pos].token_type == TK_RP:
                        depth -= 1
                        if depth == 0:
                            pos += 1
                            break
                    var t_text = tokens[pos].text
                    if tokens[pos].token_type == TK_STRING:
                        t_text = "'" + t_text + "'"
                    if raw_args != "" and t_text != "," and t_text != ")" and t_text != "(":
                        raw_args += " "
                    raw_args += t_text
                    pos += 1
            v_stmt.arguments_str = raw_args
            var res_stmt = ASTStatement(STMT_CREATE_VIRTUAL_TABLE)
            res_stmt.create_virtual_table_stmt.append(v_stmt^)
            return res_stmt^

        if pos < len(tokens) and tokens[pos].token_type == TK_TABLE:
            pos += 1
            var if_not_exists = _skip_if_not_exists(tokens, pos)
            var tbl_name = _parse_object_name(tokens, pos)
            var create_tbl = CreateTableStmt(tbl_name)
            create_tbl.if_not_exists = if_not_exists
            create_tbl.is_temp = is_temp
            _parse_create_table_body(tokens, pos, create_tbl)
            var res_stmt = ASTStatement(STMT_CREATE_TABLE)
            res_stmt.create_table_stmt.append(create_tbl^)
            return res_stmt^

        elif pos < len(tokens) and tokens[pos].token_type == TK_INDEX:
            pos += 1
            var if_not_exists = _skip_if_not_exists(tokens, pos)
            var idx_name = _parse_object_name(tokens, pos)
            if pos >= len(tokens) or tokens[pos].token_type != TK_ON:
                raise _syntax_error(tokens, pos)
            pos += 1
            var tbl_name = _parse_object_name(tokens, pos)
            var create_idx = CreateIndexStmt(idx_name, tbl_name, is_unique_idx)
            create_idx.if_not_exists = if_not_exists
            _parse_create_index_body(tokens, pos, create_idx)
            var res_stmt = ASTStatement(STMT_CREATE_INDEX)
            res_stmt.create_index_stmt.append(create_idx^)
            return res_stmt^

        elif pos < len(tokens) and tokens[pos].token_type == TK_VIEW:
            pos += 1
            var if_not_exists = _skip_if_not_exists(tokens, pos)
            var v_name = _parse_object_name(tokens, pos)
            var v_cols = List[String]()
            if pos < len(tokens) and tokens[pos].token_type == TK_LP:
                var v_colls = List[String]()
                _parse_indexed_names(tokens, pos, v_cols, v_colls)  # optional column-name list
            if pos < len(tokens) and tokens[pos].token_type == TK_AS:
                pos += 1
            else:
                raise _syntax_error(tokens, pos)
            var view_tokens = List[Token]()
            for s in range(pos, len(tokens)):
                view_tokens.append(tokens[s].copy())
            var sub_ast = parse_sql(view_tokens)
            var res_stmt = ASTStatement(STMT_CREATE_VIEW)
            var cv = CreateViewStmt(v_name)
            cv.if_not_exists = if_not_exists
            cv.column_names = v_cols^
            if len(sub_ast.select_stmt) > 0:
                cv.select_stmt.append(sub_ast.select_stmt[0].copy())
            res_stmt.create_view_stmt.append(cv^)
            return res_stmt^

        elif pos < len(tokens) and tokens[pos].token_type == TK_TRIGGER:
            pos += 1
            var if_not_exists = _skip_if_not_exists(tokens, pos)
            var trg_name = _parse_object_name(tokens, pos)
            var timing = TRIGGER_AFTER
            if pos < len(tokens) and tokens[pos].token_type == TK_BEFORE:
                timing = TRIGGER_BEFORE
                pos += 1
            elif pos < len(tokens) and tokens[pos].token_type == TK_AFTER:
                timing = TRIGGER_AFTER
                pos += 1
            elif _is_word(tokens, pos, "INSTEAD"):
                raise Error("INSTEAD OF triggers are not supported")
            var ev_type: Int
            if pos < len(tokens) and tokens[pos].token_type == TK_INSERT:
                ev_type = TRIGGER_EVENT_INSERT
                pos += 1
            elif pos < len(tokens) and tokens[pos].token_type == TK_UPDATE:
                ev_type = TRIGGER_EVENT_UPDATE
                pos += 1
                if _is_word(tokens, pos, "OF"):  # UPDATE OF col, ...
                    pos += 1
                    while pos < len(tokens) and _is_name_token(tokens[pos]):
                        pos += 1
                        if pos < len(tokens) and tokens[pos].token_type == TK_COMMA:
                            pos += 1
                        else:
                            break
            elif pos < len(tokens) and tokens[pos].token_type == TK_DELETE:
                ev_type = TRIGGER_EVENT_DELETE
                pos += 1
            else:
                raise _syntax_error(tokens, pos)
            if pos >= len(tokens) or tokens[pos].token_type != TK_ON:
                raise _syntax_error(tokens, pos)
            pos += 1
            var target_tbl = _parse_object_name(tokens, pos)
            if pos < len(tokens) and tokens[pos].token_type == TK_FOR:
                pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_EACH:
                    pos += 1
                if pos < len(tokens) and tokens[pos].token_type == TK_ROW:
                    pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_WHEN:
                pos += 1
                while pos < len(tokens) and tokens[pos].token_type != TK_BEGIN and tokens[pos].token_type != TK_EOF:
                    pos += 1
            if pos >= len(tokens) or tokens[pos].token_type != TK_BEGIN:
                raise _syntax_error(tokens, pos)
            pos += 1
            # The body runs from the statements' own source text (see Connection._fire_triggers);
            # action_sql is kept as a readable summary.
            var action_str = String()
            var last_end = -1
            while pos < len(tokens) and tokens[pos].token_type != TK_EOF:
                if tokens[pos].token_type == TK_END:
                    last_end = pos
                if action_str != "":
                    action_str += " "
                action_str += tokens[pos].text
                pos += 1
            if last_end < 0:
                raise Error("incomplete input: CREATE TRIGGER without END")
            var res_stmt = ASTStatement(STMT_CREATE_TRIGGER)
            res_stmt.create_trigger_stmt.append(CreateTriggerStmt(trg_name, timing, ev_type, target_tbl, action_str, if_not_exists))
            return res_stmt^
        raise _syntax_error(tokens, pos)

    # 6. DROP
    if first_type == TK_DROP:
        pos += 1
        var kind: Int
        if pos < len(tokens) and tokens[pos].token_type == TK_TABLE:
            kind = STMT_DROP_TABLE
        elif pos < len(tokens) and tokens[pos].token_type == TK_INDEX:
            kind = STMT_DROP_INDEX
        elif pos < len(tokens) and tokens[pos].token_type == TK_VIEW:
            kind = STMT_DROP_VIEW
        elif pos < len(tokens) and tokens[pos].token_type == TK_TRIGGER:
            kind = STMT_DROP_TRIGGER
        else:
            raise _syntax_error(tokens, pos)
        pos += 1
        var if_exists = _skip_if_exists(tokens, pos)
        var obj_name = _parse_object_name(tokens, pos)
        var res_stmt = ASTStatement(kind)
        if kind == STMT_DROP_TABLE or kind == STMT_DROP_INDEX:
            res_stmt.drop_index_stmt.append(DropIndexStmt(obj_name, if_exists))
        elif kind == STMT_DROP_VIEW:
            res_stmt.drop_view_stmt.append(DropViewStmt(obj_name, if_exists))
        else:
            res_stmt.drop_trigger_stmt.append(DropTriggerStmt(obj_name, if_exists))
        return res_stmt^

    # 7. Transactions
    if first_type == TK_BEGIN:
        var res_stmt = ASTStatement(STMT_TRANS)
        res_stmt.trans_stmt.append(TransStmt(TK_BEGIN))
        return res_stmt^
    elif first_type == TK_COMMIT:
        var res_stmt = ASTStatement(STMT_TRANS)
        res_stmt.trans_stmt.append(TransStmt(TK_COMMIT))
        return res_stmt^
    elif first_type == TK_ROLLBACK:
        pos += 1
        var name = String()
        if pos < len(tokens) and tokens[pos].token_type == TK_TO:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_SAVEPOINT:
                pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_ID:
                name = tokens[pos].text
        var res_stmt = ASTStatement(STMT_TRANS)
        res_stmt.trans_stmt.append(TransStmt(TK_ROLLBACK, name))
        return res_stmt^
    elif first_type == TK_SAVEPOINT:
        pos += 1
        var name = String()
        if pos < len(tokens) and tokens[pos].token_type == TK_ID:
            name = tokens[pos].text
        var res_stmt = ASTStatement(STMT_TRANS)
        res_stmt.trans_stmt.append(TransStmt(TK_SAVEPOINT, name))
        return res_stmt^
    elif first_type == TK_RELEASE:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_SAVEPOINT:
            pos += 1
        var name = String()
        if pos < len(tokens) and tokens[pos].token_type == TK_ID:
            name = tokens[pos].text
        var res_stmt = ASTStatement(STMT_TRANS)
        res_stmt.trans_stmt.append(TransStmt(TK_RELEASE, name))
        return res_stmt^

    # 8. PRAGMA
    if first_type == TK_PRAGMA:
        pos += 1
        var p_name = _parse_object_name(tokens, pos)  # `PRAGMA main.table_info(...)` -> table_info
        var p_arg = String()
        if pos < len(tokens) and tokens[pos].token_type == TK_LP:
            pos += 1
            if pos < len(tokens) and (_is_name_token(tokens[pos]) or tokens[pos].token_type == TK_INTEGER):
                p_arg = tokens[pos].text
                pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_RP:
                pos += 1
            else:
                raise _syntax_error(tokens, pos)
        var p_val = String()
        var has_val = False
        if pos < len(tokens) and tokens[pos].token_type == TK_EQ:
            pos += 1
            if pos < len(tokens):
                p_val = tokens[pos].text
                has_val = True
                pos += 1
        var res_stmt = ASTStatement(STMT_PRAGMA)
        res_stmt.pragma_stmt.append(PragmaStmt(p_name, p_arg, p_val, has_val))
        return res_stmt^

    # 9. ALTER TABLE
    if first_type == TK_ALTER:
        pos += 1
        if pos < len(tokens) and tokens[pos].token_type == TK_TABLE:
            pos += 1
        var tbl_name = _parse_object_name(tokens, pos)

        if pos < len(tokens) and tokens[pos].token_type == TK_RENAME:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_TO:
                pos += 1
                var new_tbl = _parse_object_name(tokens, pos)
                var res_stmt = ASTStatement(STMT_ALTER_TABLE)
                res_stmt.alter_table_stmt.append(AlterTableStmt(ALTER_RENAME_TABLE, tbl_name, new_tbl))
                return res_stmt^
            elif pos < len(tokens) and (tokens[pos].token_type == TK_COLUMN or tokens[pos].token_type == TK_ID):
                if tokens[pos].token_type == TK_COLUMN:
                    pos += 1
                var old_col = _parse_object_name(tokens, pos)
                if pos < len(tokens) and tokens[pos].token_type == TK_TO:
                    pos += 1
                else:
                    raise _syntax_error(tokens, pos)
                var new_col = _parse_object_name(tokens, pos)
                var res_stmt = ASTStatement(STMT_ALTER_TABLE)
                var alt = AlterTableStmt(ALTER_RENAME_COLUMN, tbl_name, old_col + ":" + new_col)
                res_stmt.alter_table_stmt.append(alt^)
                return res_stmt^

        elif pos < len(tokens) and tokens[pos].token_type == TK_ADD:
            pos += 1
            if pos < len(tokens) and tokens[pos].token_type == TK_COLUMN:
                pos += 1
            var scratch = CreateTableStmt(tbl_name)
            var col = _parse_column_def(tokens, pos, scratch)
            if pos < len(tokens) and tokens[pos].token_type != TK_EOF and tokens[pos].token_type != TK_SEMI:
                raise _syntax_error(tokens, pos)
            if col.is_primary_key:
                raise Error("Cannot add a PRIMARY KEY column")
            if len(scratch.cand_cols) > 0:
                raise Error("Cannot add a UNIQUE column")
            if scratch.has_generated:
                raise Error("cannot add a generated column")
            if col.not_null and (not col.has_default or (col.default_value.is_null() and col.default_expr_sql == "")):
                raise Error("Cannot add a NOT NULL column with default value NULL")
            if len(scratch.check_exprs) > 0:
                raise Error("ALTER TABLE ADD COLUMN with a CHECK constraint is not supported")
            var res_stmt = ASTStatement(STMT_ALTER_TABLE)
            var alt = AlterTableStmt(ALTER_ADD_COLUMN, tbl_name)
            alt.column_def.append(col^)
            res_stmt.alter_table_stmt.append(alt^)
            return res_stmt^

    # VACUUM / ANALYZE / REINDEX: LeanSQL rewrites the file compactly and rebuilds every index
    # on each commit, so these maintenance statements have nothing left to do.
    if _is_word(tokens, 0, "VACUUM") or _is_word(tokens, 0, "ANALYZE") or _is_word(tokens, 0, "REINDEX"):
        return ASTStatement(STMT_NOOP)

    raise _syntax_error(tokens, 0)


# Backward compatibility helper for Stage 6/7 tests
def parse_select(tokens: List[Token]) raises -> SelectStmt:
    var parsed = parse_sql(tokens)
    if len(parsed.select_stmt) > 0:
        return parsed.select_stmt[0].copy()
    return SelectStmt()
