""" Text-level helpers for the DDL stored in sqlite_master.

SQLite keeps each schema object's original CREATE statement text in sqlite_master and
re-parses it on open, so LeanSQL stores (and edits) that text rather than regenerating it.
These helpers work on raw SQL text so that formatting, comments and constraints survive.
"""

from src.core.utf import nocase_compare
from src.engine.schema import quote_identifier


def _sub(b: Span[UInt8, _], start: Int, end: Int) -> String:
    if end <= start:
        return String()
    return String(StringSlice(unsafe_from_utf8=b[start:end]))


def _is_word_byte(c: UInt8) -> Bool:
    return (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 36 or c >= 128


def _skip_space(b: Span[UInt8, _], pos: Int) -> Int:
    """ Skips whitespace and SQL comments."""
    var i = pos
    var n = len(b)
    while i < n:
        var c = b[i]
        if c == 32 or c == 9 or c == 10 or c == 13 or c == 11 or c == 12:
            i += 1
        elif c == 45 and i + 1 < n and b[i + 1] == 45:
            while i < n and b[i] != 10:
                i += 1
        elif c == 47 and i + 1 < n and b[i + 1] == 42:
            i += 2
            while i + 1 < n and not (b[i] == 42 and b[i + 1] == 47):
                i += 1
            i += 2
        else:
            break
    return i if i < n else n


def _token_end(b: Span[UInt8, _], pos: Int) -> Int:
    """ Returns the end offset of the token starting at `pos` (word, quoted name, or 1 byte)."""
    var n = len(b)
    if pos >= n:
        return n
    var c = b[pos]
    if c == 34 or c == 39 or c == 96:  # "..." '...' `...`
        var i = pos + 1
        while i < n:
            if b[i] == c:
                if i + 1 < n and b[i + 1] == c:
                    i += 2
                    continue
                return i + 1
            i += 1
        return n
    if c == 91:  # [...]
        var i = pos + 1
        while i < n and b[i] != 93:
            i += 1
        return i + 1 if i < n else n
    if _is_word_byte(c):
        var i = pos
        while i < n and _is_word_byte(b[i]):
            i += 1
        return i
    return pos + 1


def _word_at(b: Span[UInt8, _], pos: Int, word: String) -> Bool:
    var end = _token_end(b, pos)
    return nocase_compare(_sub(b, pos, end), word) == 0


def _trim_end(b: Span[UInt8, _], start: Int) -> Int:
    """ End offset after dropping trailing whitespace and semicolons."""
    var end = len(b)
    while end > start and (b[end - 1] == 32 or b[end - 1] == 9 or b[end - 1] == 10 or b[end - 1] == 13 or b[end - 1] == 59):
        end -= 1
    return end


def _name_text(b: Span[UInt8, _], start: Int, end: Int) -> String:
    """ Unquotes an identifier token."""
    if end - start >= 2:
        var c = b[start]
        if c == 34 or c == 96 or c == 39:
            return _sub(b, start + 1, end - 1).replace(chr(Int(c)) + chr(Int(c)), chr(Int(c)))
        if c == 91:
            return _sub(b, start + 1, end - 1)
    return _sub(b, start, end)


def canonical_create_sql(sql: String) -> String:
    """ Returns the CREATE statement text as SQLite stores it in sqlite_master:
    `CREATE [UNIQUE] TABLE|INDEX|VIEW|TRIGGER <rest>` with TEMP / IF NOT EXISTS removed
    and trailing semicolons and whitespace stripped."""
    var b = sql.as_bytes()
    var pos = _skip_space(b, 0)
    if not _word_at(b, pos, "CREATE"):
        return sql
    pos = _skip_space(b, _token_end(b, pos))
    if _word_at(b, pos, "TEMP") or _word_at(b, pos, "TEMPORARY"):
        pos = _skip_space(b, _token_end(b, pos))
    var prefix = String("CREATE ")
    if _word_at(b, pos, "UNIQUE"):
        prefix += "UNIQUE "
        pos = _skip_space(b, _token_end(b, pos))
    var kind_end = _token_end(b, pos)
    prefix += _sub(b, pos, kind_end).upper() + " "
    pos = _skip_space(b, kind_end)
    if _word_at(b, pos, "IF"):
        var p2 = _skip_space(b, _token_end(b, pos))
        if _word_at(b, p2, "NOT"):
            var p3 = _skip_space(b, _token_end(b, p2))
            if _word_at(b, p3, "EXISTS"):
                pos = _skip_space(b, _token_end(b, p3))
    return prefix + _sub(b, pos, _trim_end(b, pos))


def replace_create_name(sql: String, new_name: String) -> String:
    """ Replaces the object name right after `CREATE [UNIQUE] <kind>` in canonical DDL."""
    var b = sql.as_bytes()
    var pos = _skip_space(b, 0)
    pos = _skip_space(b, _token_end(b, pos))  # CREATE
    if _word_at(b, pos, "UNIQUE"):
        pos = _skip_space(b, _token_end(b, pos))
    pos = _skip_space(b, _token_end(b, pos))  # kind
    var name_end = _token_end(b, pos)
    # schema-qualified name: main.x
    var after = _skip_space(b, name_end)
    if after < len(b) and b[after] == 46:
        name_end = _token_end(b, _skip_space(b, after + 1))
    return _sub(b, 0, pos) + quote_identifier(new_name) + _sub(b, name_end, len(b))


def rename_identifier_in_sql(sql: String, old_name: String, new_name: String, body_only: Bool) -> String:
    """ Renames every identifier token equal to `old_name` (case-insensitive) outside string
    literals. With `body_only`, text before the first '(' (the object's own name) is kept."""
    var b = sql.as_bytes()
    var n = len(b)
    var res = String()
    var seg = 0
    var pos = 0
    if body_only:
        while pos < n and b[pos] != 40:
            var e = _token_end(b, pos)
            pos = e if e > pos else pos + 1
    while pos < n:
        pos = _skip_space(b, pos)
        if pos >= n:
            break
        var end = _token_end(b, pos)
        var c = b[pos]
        if c != 39 and (c == 34 or c == 96 or c == 91 or _is_word_byte(c)):
            if nocase_compare(_name_text(b, pos, end), old_name) == 0:
                res += _sub(b, seg, pos) + quote_identifier(new_name)
                seg = end
        pos = end
    res += _sub(b, seg, n)
    return res^


def add_column_to_create_sql(sql: String, column_def_sql: String) -> String:
    """ Appends `, <column-def>` before the closing ')' of a CREATE TABLE statement."""
    var b = sql.as_bytes()
    var close_pos = -1
    var depth = 0
    var pos = 0
    while pos < len(b):
        var c = b[pos]
        if c == 34 or c == 39 or c == 96 or c == 91:
            pos = _token_end(b, pos)
            continue
        if c == 40:
            depth += 1
        elif c == 41:
            depth -= 1
            if depth == 0:
                close_pos = pos
        pos += 1
    if close_pos < 0:
        return sql
    return _sub(b, 0, close_pos) + ", " + column_def_sql + _sub(b, close_pos, len(b))


def alter_add_column_text(sql: String) -> String:
    """ Extracts the column definition text from `ALTER TABLE t ADD [COLUMN] <def>`."""
    var b = sql.as_bytes()
    var pos = _skip_space(b, 0)
    while pos < len(b):
        var end = _token_end(b, pos)
        if _word_at(b, pos, "ADD"):
            pos = _skip_space(b, end)
            if _word_at(b, pos, "COLUMN"):
                pos = _skip_space(b, _token_end(b, pos))
            return _sub(b, pos, _trim_end(b, pos))
        pos = _skip_space(b, end if end > pos else pos + 1)
    return String()
