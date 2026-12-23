""" SQLite SQL Tokenizer.

Corresponds to `sqlite/src/tokenize.c` and aligns token tag symbols with Unimo AST tags.

Splits raw SQL strings into discrete token symbols (Keywords, Identifiers, Numbers, Strings, Punctuation, Operators).
"""

from src.core.types import *
from src.core.utf import nocase_compare
from src.sql.uast import UAST_NAME, UAST_LITERAL_NUM, UAST_LITERAL_STR, UAST_SQL_SELECT, UAST_SQL_INSERT, UAST_SQL_WHERE, UAST_SQL_FROM, UAST_SQL_CREATE_TABLE, UAST_SQL_VALUES, UAST_SQL_STAR

# === Token Types ===
comptime TK_SELECT = UAST_SQL_SELECT
comptime TK_INSERT = UAST_SQL_INSERT
comptime TK_INTO = 120
comptime TK_VALUES = UAST_SQL_VALUES
comptime TK_FROM = UAST_SQL_FROM
comptime TK_WHERE = UAST_SQL_WHERE
comptime TK_CREATE = 121
comptime TK_TABLE = 122
comptime TK_UPDATE = 123
comptime TK_SET = 124
comptime TK_DELETE = 125
comptime TK_DEFAULT = 126
comptime TK_PRIMARY = 127
comptime TK_KEY = 128
comptime TK_ORDER = 129
comptime TK_BY = 140
comptime TK_ASC = 141
comptime TK_DESC = 142
comptime TK_LIMIT = 143
comptime TK_OFFSET = 144
comptime TK_NULL = 145
comptime TK_IS = 146
comptime TK_NOT = 147
comptime TK_LIKE = 148
comptime TK_IN = 149
comptime TK_BETWEEN = 150
comptime TK_CASE = 151
comptime TK_WHEN = 152
comptime TK_THEN = 153
comptime TK_ELSE = 154
comptime TK_END = 155
comptime TK_INDEX = 156
comptime TK_DROP = 157
comptime TK_AS = 158
comptime TK_DISTINCT = 159
comptime TK_GROUP = 160
comptime TK_HAVING = 161
comptime TK_BEGIN = 162
comptime TK_COMMIT = 163
comptime TK_ROLLBACK = 164
comptime TK_SAVEPOINT = 165
comptime TK_RELEASE = 166
comptime TK_TRANSACTION = 167
comptime TK_TO = 168
comptime TK_UNIQUE = 169
comptime TK_CAST = 170

comptime TK_ID = UAST_NAME
comptime TK_INTEGER = UAST_LITERAL_NUM
comptime TK_FLOAT = 180
comptime TK_STRING = UAST_LITERAL_STR
comptime TK_COMMA = 130
comptime TK_SEMI = 131
comptime TK_LP = 132
comptime TK_RP = 133
comptime TK_STAR = UAST_SQL_STAR
comptime TK_EQ = 135
comptime TK_LT = 136
comptime TK_GT = 137
comptime TK_LE = 181
comptime TK_GE = 182
comptime TK_NE = 183
comptime TK_PLUS = 138
comptime TK_MINUS = 139
comptime TK_SLASH = 184
comptime TK_PERCENT = 185
comptime TK_CONCAT = 186
comptime TK_AND = 187
comptime TK_OR = 188
comptime TK_DOT = 189
comptime TK_JOIN = 200
comptime TK_INNER = 201
comptime TK_LEFT = 202
comptime TK_OUTER = 203
comptime TK_CROSS = 204
comptime TK_ON = 205
comptime TK_UNION = 206
comptime TK_ALL = 207
comptime TK_INTERSECT = 208
comptime TK_EXCEPT = 209
comptime TK_PRAGMA = 210
comptime TK_ALTER = 211
comptime TK_RENAME = 212
comptime TK_ADD = 213
comptime TK_COLUMN = 214
comptime TK_VIEW = 215
comptime TK_WITH = 216
comptime TK_RECURSIVE = 217
comptime TK_OVER = 218
comptime TK_PARTITION = 219
comptime TK_TRIGGER = 220
comptime TK_BEFORE = 221
comptime TK_AFTER = 222
comptime TK_FOR = 223
comptime TK_EACH = 224
comptime TK_ROW = 225
comptime TK_ARROW = 226
comptime TK_ARROW_TEXT = 227
comptime TK_VIRTUAL = 228
comptime TK_USING = 229
comptime TK_BLOB = 230
comptime TK_VARIABLE = 231  # bound parameter: ?, ?NNN, :name, @name, $name
comptime TK_EOF = 199


struct Token(ImplicitlyCopyable, Copyable, Movable):
    """ Represents an SQL lexer token with type tag and string slice value."""
    var token_type: Int
    var text: String
    var double_quoted: Bool  # "..." token: an identifier if such a column exists, else a string
    var start: Int  # byte offsets of the token in the source SQL (-1 when synthesized)
    var end: Int

    def __init__(out self, token_type: Int, text: String, double_quoted: Bool = False):
        self.token_type = token_type
        self.text = text
        self.double_quoted = double_quoted
        self.start = -1
        self.end = -1

    def __init__(out self, *, copy: Self):
        self.token_type = copy.token_type
        self.text = copy.text
        self.double_quoted = copy.double_quoted
        self.start = copy.start
        self.end = copy.end

    def __init__(out self, *, deinit move: Self):
        self.token_type = move.token_type
        self.text = move.text^
        self.double_quoted = move.double_quoted
        self.start = move.start
        self.end = move.end


def is_digit(c: UInt8) -> Bool:
    """ Checks if ASCII byte is 0-9."""
    return c >= 48 and c <= 57


def is_alpha(c: UInt8) -> Bool:
    """ Checks if byte can start an identifier: a-z, A-Z, underscore, or a UTF-8 multibyte byte."""
    return (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c >= 128


def _slice_str(bytes: Span[UInt8, _], start: Int, end: Int) -> String:
    """ Builds a String from a UTF-8 byte range without re-encoding each byte."""
    if end <= start:
        return String()
    return String(StringSlice(unsafe_from_utf8=bytes[start:end]))


def tokenize_sql(sql: String) raises -> List[Token]:
    """ Scans raw SQL text and produces a list of `Token`s."""
    var tokens = List[Token]()
    var bytes = sql.as_bytes()
    var n = len(bytes)
    var i = 0
    var n_done = 0  # tokens whose source span has been recorded
    var iter_start = 0

    while i < n:
        # Record the source span of the token produced by the previous iteration, if any.
        if len(tokens) > n_done:
            tokens[len(tokens) - 1].start = iter_start
            tokens[len(tokens) - 1].end = i
            n_done = len(tokens)
        iter_start = i
        var c = bytes[i]

        # 1. Skip whitespace and comments
        if c == 32 or c == 9 or c == 10 or c == 13 or c == 12 or c == 11:
            i += 1
            continue
        if c == 45 and i + 1 < n and bytes[i + 1] == 45:  # '--' line comment
            while i < n and bytes[i] != 10:
                i += 1
            continue
        if c == 47 and i + 1 < n and bytes[i + 1] == 42:  # '/* ... */' block comment
            i += 2
            while i + 1 < n and not (bytes[i] == 42 and bytes[i + 1] == 47):
                i += 1
            i += 2
            continue

        # 2. Multi-character operators
        if c == 124 and i + 1 < n and bytes[i + 1] == 124:  # '||'
            tokens.append(Token(TK_CONCAT, "||"))
            i += 2
            continue
        if c == 33 and i + 1 < n and bytes[i + 1] == 61:  # '!='
            tokens.append(Token(TK_NE, "!="))
            i += 2
            continue
        if c == 60 and i + 1 < n and bytes[i + 1] == 62:  # '<>'
            tokens.append(Token(TK_NE, "<>"))
            i += 2
            continue
        if c == 60 and i + 1 < n and bytes[i + 1] == 61:  # '<='
            tokens.append(Token(TK_LE, "<="))
            i += 2
            continue
        if c == 62 and i + 1 < n and bytes[i + 1] == 61:  # '>='
            tokens.append(Token(TK_GE, ">="))
            i += 2
            continue
        if c == 45 and i + 1 < n and bytes[i + 1] == 62:  # '->' or '->>'
            if i + 2 < n and bytes[i + 2] == 62:  # '->>'
                tokens.append(Token(TK_ARROW_TEXT, "->>"))
                i += 3
            else:
                tokens.append(Token(TK_ARROW, "->"))
                i += 2
            continue

        # 3. Single-character punctuation / operators
        if c == 44:  # ','
            tokens.append(Token(TK_COMMA, ","))
            i += 1
            continue
        if c == 59:  # ';'
            tokens.append(Token(TK_SEMI, ";"))
            i += 1
            continue
        if c == 40:  # '('
            tokens.append(Token(TK_LP, "("))
            i += 1
            continue
        if c == 41:  # ')'
            tokens.append(Token(TK_RP, ")"))
            i += 1
            continue
        if c == 42:  # '*'
            tokens.append(Token(TK_STAR, "*"))
            i += 1
            continue
        if c == 61:  # '='
            tokens.append(Token(TK_EQ, "="))
            i += 1
            continue
        if c == 60:  # '<'
            tokens.append(Token(TK_LT, "<"))
            i += 1
            continue
        if c == 62:  # '>'
            tokens.append(Token(TK_GT, ">"))
            i += 1
            continue
        if c == 43:  # '+'
            tokens.append(Token(TK_PLUS, "+"))
            i += 1
            continue
        if c == 45:  # '-'
            tokens.append(Token(TK_MINUS, "-"))
            i += 1
            continue
        if c == 47:  # '/'
            tokens.append(Token(TK_SLASH, "/"))
            i += 1
            continue
        if c == 37:  # '%'
            tokens.append(Token(TK_PERCENT, "%"))
            i += 1
            continue
        if c == 46:  # '.'
            tokens.append(Token(TK_DOT, "."))
            i += 1
            continue

        # 4. String literals ('...' or "...")
        if c == 39 or c == 34:  # '\'' or '"'
            var quote_char = c
            var s = String()
            i += 1
            var seg_start = i
            while i < n:
                if bytes[i] == quote_char:
                    s += _slice_str(bytes, seg_start, i)
                    if i + 1 < n and bytes[i + 1] == quote_char:
                        s += chr(Int(quote_char))
                        i += 2
                        seg_start = i
                        continue
                    i += 1
                    seg_start = -1
                    break
                i += 1
            if seg_start >= 0:
                s += _slice_str(bytes, seg_start, n)
            tokens.append(Token(TK_STRING, s, quote_char == 34))
            continue

        # 4b. Quoted identifiers: `name` and [name]
        if c == 96 or c == 91:  # '`' or '['
            var close_char: UInt8 = 96 if c == 96 else 93
            var ident = String()
            i += 1
            var id_start = i
            while i < n:
                if bytes[i] == close_char:
                    ident += _slice_str(bytes, id_start, i)
                    if c == 96 and i + 1 < n and bytes[i + 1] == 96:
                        ident += "`"
                        i += 2
                        id_start = i
                        continue
                    i += 1
                    id_start = -1
                    break
                i += 1
            if id_start >= 0:
                ident += _slice_str(bytes, id_start, n)
            tokens.append(Token(TK_ID, ident))
            continue

        # 5. Numeric literals (Integers or Floats)
        if is_digit(c) or (c == 45 and i + 1 < n and is_digit(bytes[i + 1])): # optional leading negative
            var num_str = String()
            if c == 45:
                num_str += "-"
                i += 1
            var has_dot = False
            while i < n and (is_digit(bytes[i]) or (bytes[i] == 46 and not has_dot)):
                if bytes[i] == 46:
                    has_dot = True
                num_str += chr(Int(bytes[i]))
                i += 1
            if has_dot:
                tokens.append(Token(TK_FLOAT, num_str))
            else:
                tokens.append(Token(TK_INTEGER, num_str))
            continue

        # 5b. Hex blob literals: X'...' or x'...'
        if (c == 88 or c == 120) and i + 1 < n and bytes[i + 1] == 39:
            i += 2
            var hex_start = i
            while i < n and bytes[i] != 39:
                i += 1
            var hex_str = _slice_str(bytes, hex_start, i)
            if i < n and bytes[i] == 39:
                i += 1
            tokens.append(Token(TK_BLOB, hex_str))
            continue

        # 5c. Bound parameters: ?, ?NNN, :name, @name, $name
        if c == 63:  # '?'
            var v_start = i
            i += 1
            while i < n and is_digit(bytes[i]):
                i += 1
            tokens.append(Token(TK_VARIABLE, _slice_str(bytes, v_start, i)))
            continue
        if (c == 58 or c == 64 or c == 36) and i + 1 < n and (is_alpha(bytes[i + 1]) or is_digit(bytes[i + 1])):
            var v_start = i
            i += 1
            while i < n and (is_alpha(bytes[i]) or is_digit(bytes[i]) or bytes[i] == 36):
                i += 1
            tokens.append(Token(TK_VARIABLE, _slice_str(bytes, v_start, i)))
            continue

        # 6. Keywords & Identifiers
        if is_alpha(c):
            var word_start = i
            while i < n and (is_alpha(bytes[i]) or is_digit(bytes[i]) or bytes[i] == 36):
                i += 1
            var word = _slice_str(bytes, word_start, i)

            if nocase_compare(word, "SELECT") == 0:
                tokens.append(Token(TK_SELECT, word))
            elif nocase_compare(word, "INSERT") == 0:
                tokens.append(Token(TK_INSERT, word))
            elif nocase_compare(word, "INTO") == 0:
                tokens.append(Token(TK_INTO, word))
            elif nocase_compare(word, "VALUES") == 0:
                tokens.append(Token(TK_VALUES, word))
            elif nocase_compare(word, "FROM") == 0:
                tokens.append(Token(TK_FROM, word))
            elif nocase_compare(word, "WHERE") == 0:
                tokens.append(Token(TK_WHERE, word))
            elif nocase_compare(word, "CREATE") == 0:
                tokens.append(Token(TK_CREATE, word))
            elif nocase_compare(word, "TABLE") == 0:
                tokens.append(Token(TK_TABLE, word))
            elif nocase_compare(word, "UPDATE") == 0:
                tokens.append(Token(TK_UPDATE, word))
            elif nocase_compare(word, "SET") == 0:
                tokens.append(Token(TK_SET, word))
            elif nocase_compare(word, "DELETE") == 0:
                tokens.append(Token(TK_DELETE, word))
            elif nocase_compare(word, "DEFAULT") == 0:
                tokens.append(Token(TK_DEFAULT, word))
            elif nocase_compare(word, "PRIMARY") == 0:
                tokens.append(Token(TK_PRIMARY, word))
            elif nocase_compare(word, "KEY") == 0:
                tokens.append(Token(TK_KEY, word))
            elif nocase_compare(word, "ORDER") == 0:
                tokens.append(Token(TK_ORDER, word))
            elif nocase_compare(word, "BY") == 0:
                tokens.append(Token(TK_BY, word))
            elif nocase_compare(word, "ASC") == 0:
                tokens.append(Token(TK_ASC, word))
            elif nocase_compare(word, "DESC") == 0:
                tokens.append(Token(TK_DESC, word))
            elif nocase_compare(word, "LIMIT") == 0:
                tokens.append(Token(TK_LIMIT, word))
            elif nocase_compare(word, "OFFSET") == 0:
                tokens.append(Token(TK_OFFSET, word))
            elif nocase_compare(word, "NULL") == 0:
                tokens.append(Token(TK_NULL, word))
            elif nocase_compare(word, "IS") == 0:
                tokens.append(Token(TK_IS, word))
            elif nocase_compare(word, "NOT") == 0:
                tokens.append(Token(TK_NOT, word))
            elif nocase_compare(word, "LIKE") == 0:
                tokens.append(Token(TK_LIKE, word))
            elif nocase_compare(word, "IN") == 0:
                tokens.append(Token(TK_IN, word))
            elif nocase_compare(word, "BETWEEN") == 0:
                tokens.append(Token(TK_BETWEEN, word))
            elif nocase_compare(word, "CASE") == 0:
                tokens.append(Token(TK_CASE, word))
            elif nocase_compare(word, "WHEN") == 0:
                tokens.append(Token(TK_WHEN, word))
            elif nocase_compare(word, "THEN") == 0:
                tokens.append(Token(TK_THEN, word))
            elif nocase_compare(word, "ELSE") == 0:
                tokens.append(Token(TK_ELSE, word))
            elif nocase_compare(word, "END") == 0:
                tokens.append(Token(TK_END, word))
            elif nocase_compare(word, "INDEX") == 0:
                tokens.append(Token(TK_INDEX, word))
            elif nocase_compare(word, "DROP") == 0:
                tokens.append(Token(TK_DROP, word))
            elif nocase_compare(word, "AS") == 0:
                tokens.append(Token(TK_AS, word))
            elif nocase_compare(word, "DISTINCT") == 0:
                tokens.append(Token(TK_DISTINCT, word))
            elif nocase_compare(word, "GROUP") == 0:
                tokens.append(Token(TK_GROUP, word))
            elif nocase_compare(word, "HAVING") == 0:
                tokens.append(Token(TK_HAVING, word))
            elif nocase_compare(word, "BEGIN") == 0:
                tokens.append(Token(TK_BEGIN, word))
            elif nocase_compare(word, "COMMIT") == 0:
                tokens.append(Token(TK_COMMIT, word))
            elif nocase_compare(word, "ROLLBACK") == 0:
                tokens.append(Token(TK_ROLLBACK, word))
            elif nocase_compare(word, "SAVEPOINT") == 0:
                tokens.append(Token(TK_SAVEPOINT, word))
            elif nocase_compare(word, "RELEASE") == 0:
                tokens.append(Token(TK_RELEASE, word))
            elif nocase_compare(word, "TRANSACTION") == 0:
                tokens.append(Token(TK_TRANSACTION, word))
            elif nocase_compare(word, "TO") == 0:
                tokens.append(Token(TK_TO, word))
            elif nocase_compare(word, "UNIQUE") == 0:
                tokens.append(Token(TK_UNIQUE, word))
            elif nocase_compare(word, "CAST") == 0:
                tokens.append(Token(TK_CAST, word))
            elif nocase_compare(word, "AND") == 0:
                tokens.append(Token(TK_AND, word))
            elif nocase_compare(word, "OR") == 0:
                tokens.append(Token(TK_OR, word))
            elif nocase_compare(word, "JOIN") == 0:
                tokens.append(Token(TK_JOIN, word))
            elif nocase_compare(word, "INNER") == 0:
                tokens.append(Token(TK_INNER, word))
            elif nocase_compare(word, "LEFT") == 0:
                tokens.append(Token(TK_LEFT, word))
            elif nocase_compare(word, "OUTER") == 0:
                tokens.append(Token(TK_OUTER, word))
            elif nocase_compare(word, "CROSS") == 0:
                tokens.append(Token(TK_CROSS, word))
            elif nocase_compare(word, "ON") == 0:
                tokens.append(Token(TK_ON, word))
            elif nocase_compare(word, "UNION") == 0:
                tokens.append(Token(TK_UNION, word))
            elif nocase_compare(word, "ALL") == 0:
                tokens.append(Token(TK_ALL, word))
            elif nocase_compare(word, "INTERSECT") == 0:
                tokens.append(Token(TK_INTERSECT, word))
            elif nocase_compare(word, "EXCEPT") == 0:
                tokens.append(Token(TK_EXCEPT, word))
            elif nocase_compare(word, "PRAGMA") == 0:
                tokens.append(Token(TK_PRAGMA, word))
            elif nocase_compare(word, "ALTER") == 0:
                tokens.append(Token(TK_ALTER, word))
            elif nocase_compare(word, "RENAME") == 0:
                tokens.append(Token(TK_RENAME, word))
            elif nocase_compare(word, "ADD") == 0:
                tokens.append(Token(TK_ADD, word))
            elif nocase_compare(word, "COLUMN") == 0:
                tokens.append(Token(TK_COLUMN, word))
            elif nocase_compare(word, "VIEW") == 0:
                tokens.append(Token(TK_VIEW, word))
            elif nocase_compare(word, "WITH") == 0:
                tokens.append(Token(TK_WITH, word))
            elif nocase_compare(word, "RECURSIVE") == 0:
                tokens.append(Token(TK_RECURSIVE, word))
            elif nocase_compare(word, "OVER") == 0:
                tokens.append(Token(TK_OVER, word))
            elif nocase_compare(word, "PARTITION") == 0:
                tokens.append(Token(TK_PARTITION, word))
            elif nocase_compare(word, "TRIGGER") == 0:
                tokens.append(Token(TK_TRIGGER, word))
            elif nocase_compare(word, "BEFORE") == 0:
                tokens.append(Token(TK_BEFORE, word))
            elif nocase_compare(word, "AFTER") == 0:
                tokens.append(Token(TK_AFTER, word))
            elif nocase_compare(word, "FOR") == 0:
                tokens.append(Token(TK_FOR, word))
            elif nocase_compare(word, "EACH") == 0:
                tokens.append(Token(TK_EACH, word))
            elif nocase_compare(word, "ROW") == 0:
                tokens.append(Token(TK_ROW, word))
            elif nocase_compare(word, "VIRTUAL") == 0:
                tokens.append(Token(TK_VIRTUAL, word))
            elif nocase_compare(word, "USING") == 0:
                tokens.append(Token(TK_USING, word))
            elif nocase_compare(word, "END") == 0:
                tokens.append(Token(TK_END, word))
            else:
                tokens.append(Token(TK_ID, word))
            continue

        i += 1

    if len(tokens) > n_done:
        tokens[len(tokens) - 1].start = iter_start
        tokens[len(tokens) - 1].end = i if i < n else n
    var eof = Token(TK_EOF, "")
    eof.start = n
    eof.end = n
    tokens.append(eof^)
    return tokens^


def split_sql_statements(sql: String) raises -> List[String]:
    """ Splits SQL text into individual statements at top-level semicolons.

    Inside `CREATE TRIGGER ... BEGIN ... END` the body's own semicolons do not end the
    statement; the trigger ends at the `;` that follows its final `END` (as in sqlite3_complete)."""
    var tokens = tokenize_sql(sql)
    var bytes = sql.as_bytes()
    var res = List[String]()
    var i = 0
    while i < len(tokens) and tokens[i].token_type != TK_EOF:
        if tokens[i].token_type == TK_SEMI:
            i += 1
            continue
        var first = i
        var is_trigger = False
        if tokens[i].token_type == TK_CREATE:
            var k = i + 1
            if k < len(tokens) and (nocase_compare(tokens[k].text, "TEMP") == 0 or nocase_compare(tokens[k].text, "TEMPORARY") == 0):
                k += 1
            is_trigger = k < len(tokens) and tokens[k].token_type == TK_TRIGGER
        var last = i
        while i < len(tokens) and tokens[i].token_type != TK_EOF:
            if tokens[i].token_type == TK_SEMI:
                if not is_trigger or (i > first and tokens[i - 1].token_type == TK_END):
                    break
            last = i
            i += 1
        var a = tokens[first].start
        var b = tokens[last].end
        if a >= 0 and b > a:
            res.append(String(StringSlice(unsafe_from_utf8=bytes[a:b])))
        if i < len(tokens) and tokens[i].token_type == TK_SEMI:
            i += 1
    return res^
