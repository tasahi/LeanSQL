""" SQLite Index B-Tree Writer and Key Comparison.

Corresponds to index handling in `sqlite/src/btree.c` and `sqlite/src/vdbeaux.c`
(`sqlite3VdbeRecordCompare`).

Index b-trees are true B-trees (not B+trees): every entry is stored exactly once,
either on a leaf page (type 0x0A) or as a divider on an interior page (type 0x02).
Each entry is a record of the indexed key values followed by the table rowid.
"""

from src.core.types import *
from src.core.varint import encode_varint
from src.engine.row import Value
from src.storage.record import encode_record


# === Value comparison (SQLite sort order) ===


def _storage_class(v: Value) -> Int:
    """ NULL < INTEGER/REAL < TEXT < BLOB."""
    if v.type_tag == SQLITE_NULL:
        return 0
    if v.type_tag == SQLITE_INTEGER or v.type_tag == SQLITE_FLOAT:
        return 1
    if v.type_tag == SQLITE_TEXT:
        return 2
    return 3


def _memcmp(a: Span[UInt8, _], a_len: Int, b: Span[UInt8, _], b_len: Int) -> Int:
    var n = a_len if a_len < b_len else b_len
    for i in range(n):
        if a[i] != b[i]:
            return -1 if a[i] < b[i] else 1
    if a_len == b_len:
        return 0
    return -1 if a_len < b_len else 1


def _nocase_memcmp(a: Span[UInt8, _], a_len: Int, b: Span[UInt8, _], b_len: Int) -> Int:
    var n = a_len if a_len < b_len else b_len
    for i in range(n):
        var ca = a[i]
        var cb = b[i]
        if ca >= 65 and ca <= 90:
            ca += 32
        if cb >= 65 and cb <= 90:
            cb += 32
        if ca != cb:
            return -1 if ca < cb else 1
    if a_len == b_len:
        return 0
    return -1 if a_len < b_len else 1


def _rtrim_len(b: Span[UInt8, _]) -> Int:
    var n = len(b)
    while n > 0 and b[n - 1] == 32:
        n -= 1
    return n


def compare_text(a: String, b: String, collation: String) -> Int:
    """ Compares two strings under BINARY (default), NOCASE or RTRIM collation."""
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    if collation == "NOCASE":
        return _nocase_memcmp(ab, len(ab), bb, len(bb))
    if collation == "RTRIM":
        return _memcmp(ab, _rtrim_len(ab), bb, _rtrim_len(bb))
    return _memcmp(ab, len(ab), bb, len(bb))


def compare_values(a: Value, b: Value, collation: String = "") -> Int:
    """ Three-way comparison of two values in SQLite's index sort order."""
    var ca = _storage_class(a)
    var cb = _storage_class(b)
    if ca != cb:
        return -1 if ca < cb else 1
    if ca == 0:
        return 0
    if ca == 1:
        if a.type_tag == SQLITE_INTEGER and b.type_tag == SQLITE_INTEGER:
            if a.int_val == b.int_val:
                return 0
            return -1 if a.int_val < b.int_val else 1
        var fa = Float64(a.int_val) if a.type_tag == SQLITE_INTEGER else a.float_val
        var fb = Float64(b.int_val) if b.type_tag == SQLITE_INTEGER else b.float_val
        if fa == fb:
            return 0
        return -1 if fa < fb else 1
    if ca == 2:
        return compare_text(a.text_val, b.text_val, collation)
    return _memcmp(Span(a.blob_val), len(a.blob_val), Span(b.blob_val), len(b.blob_val))


struct IndexEntry(ImplicitlyCopyable, Copyable, Movable):
    """ One index entry: the key column values plus the rowid of the table row."""
    var keys: List[Value]
    var rowid: Int64

    def __init__(out self, keys: List[Value], rowid: Int64):
        self.keys = keys.copy()
        self.rowid = rowid

    def __init__(out self, *, copy: Self):
        self.keys = copy.keys.copy()
        self.rowid = copy.rowid

    def __init__(out self, *, deinit move: Self):
        self.keys = move.keys^
        self.rowid = move.rowid


def compare_index_keys(a: IndexEntry, b: IndexEntry, collations: List[String], descs: List[Bool]) -> Int:
    """ Compares the key columns only (without the trailing rowid)."""
    for i in range(len(a.keys)):
        var coll = collations[i] if i < len(collations) else String()
        var c = compare_values(a.keys[i], b.keys[i], coll)
        if c != 0:
            if i < len(descs) and descs[i]:
                return -c
            return c
    return 0


def compare_index_entries(a: IndexEntry, b: IndexEntry, collations: List[String], descs: List[Bool]) -> Int:
    var c = compare_index_keys(a, b, collations, descs)
    if c != 0:
        return c
    if a.rowid == b.rowid:
        return 0
    return -1 if a.rowid < b.rowid else 1


def sort_index_entries(mut entries: List[IndexEntry], collations: List[String], descs: List[Bool]):
    """ Stable bottom-up merge sort of index entries."""
    var n = len(entries)
    if n < 2:
        return
    var src = entries.copy()
    var dst = entries.copy()
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = lo + width if lo + width < n else n
            var hi = lo + 2 * width if lo + 2 * width < n else n
            var i = lo
            var j = mid
            var k = lo
            while i < mid and j < hi:
                if compare_index_entries(src[j], src[i], collations, descs) < 0:
                    dst[k] = src[j].copy()
                    j += 1
                else:
                    dst[k] = src[i].copy()
                    i += 1
                k += 1
            while i < mid:
                dst[k] = src[i].copy()
                i += 1
                k += 1
            while j < hi:
                dst[k] = src[j].copy()
                j += 1
                k += 1
            lo += 2 * width
        var tmp = src^
        src = dst^
        dst = tmp^
        width *= 2
    entries = src^


def find_duplicate_key(entries: List[IndexEntry], collations: List[String], descs: List[Bool]) -> Int:
    """ For sorted entries, returns the position of the first entry whose key equals its
    predecessor's (UNIQUE violation), or -1. Keys containing NULL never conflict."""
    for i in range(1, len(entries)):
        var has_null = False
        for k in range(len(entries[i].keys)):
            if entries[i].keys[k].is_null():
                has_null = True
                break
        if has_null:
            continue
        if compare_index_keys(entries[i - 1], entries[i], collations, descs) == 0:
            return i
    return -1


def encode_index_payload(entry: IndexEntry) -> List[UInt8]:
    var vals = entry.keys.copy()
    vals.append(Value.of_int(entry.rowid))
    return encode_record(vals)


# === Index B-Tree page writer ===


def calc_index_local_size(payload_size: Int, usable_size: Int) -> Int:
    """ Local payload bytes kept on an index page (leaf or interior) before overflowing."""
    var x = ((usable_size - 12) * 64 // 255) - 23
    if payload_size <= x:
        return payload_size
    var m = ((usable_size - 12) * 32 // 255) - 23
    var k = m + ((payload_size - m) % (usable_size - 4))
    if k <= x:
        return k
    return m


def _new_page(page_size: Int) -> List[UInt8]:
    var p = List[UInt8](capacity=page_size)
    for _ in range(page_size):
        p.append(0)
    return p^


def encode_index_cell_body(payload: List[UInt8], page_size: Int, usable_size: Int, mut pages: List[List[UInt8]]) -> List[UInt8]:
    """ Encodes `varint(size) + local payload [+ 4-byte overflow page]`, appending overflow pages.
    A leaf cell is this body; an interior cell is a 4-byte left-child pointer followed by it."""
    var total_len = len(payload)
    var local_size = calc_index_local_size(total_len, usable_size)
    var res = encode_varint(UInt64(total_len))
    for i in range(local_size):
        res.append(payload[i])
    if total_len <= local_size:
        return res^
    var max_ov_data = usable_size - 4
    var pos = local_size
    var first_ov_pgno = UInt32(len(pages) + 1)
    while pos < total_len:
        var ov_page = _new_page(page_size)
        var chunk = total_len - pos
        if chunk > max_ov_data:
            chunk = max_ov_data
        var next_pgno = UInt32(0)
        if pos + chunk < total_len:
            next_pgno = UInt32(len(pages) + 2)
        ov_page[0] = UInt8((next_pgno >> 24) & 0xFF)
        ov_page[1] = UInt8((next_pgno >> 16) & 0xFF)
        ov_page[2] = UInt8((next_pgno >> 8) & 0xFF)
        ov_page[3] = UInt8(next_pgno & 0xFF)
        for i in range(chunk):
            ov_page[4 + i] = payload[pos + i]
        pages.append(ov_page^)
        pos += chunk
    res.append(UInt8((first_ov_pgno >> 24) & 0xFF))
    res.append(UInt8((first_ov_pgno >> 16) & 0xFF))
    res.append(UInt8((first_ov_pgno >> 8) & 0xFF))
    res.append(UInt8(first_ov_pgno & 0xFF))
    return res^


def _put_u32(mut page: List[UInt8], off: Int, v: Int):
    page[off] = UInt8((v >> 24) & 0xFF)
    page[off + 1] = UInt8((v >> 16) & 0xFF)
    page[off + 2] = UInt8((v >> 8) & 0xFF)
    page[off + 3] = UInt8(v & 0xFF)


def _write_index_page(
        mut page: List[UInt8],
        page_size: Int,
        is_leaf: Bool,
        bodies: List[List[UInt8]],
        item_ids: List[Int],
        start: Int,
        end: Int,
        child_pgnos: List[Int],
        right_child: Int,
    ):
    """ Packs items [start, end) into an index page. For interior pages, item k's left child
    is child_pgnos[k] and the page's right-most child is `right_child`."""
    var hdr_size = 8 if is_leaf else 12
    var count = end - start
    var content_offset = page_size
    for k in range(start, end):
        var body = bodies[item_ids[k]].copy()
        var cell_len = len(body) + (0 if is_leaf else 4)
        content_offset -= cell_len
        var w = content_offset
        if not is_leaf:
            _put_u32(page, w, child_pgnos[k])
            w += 4
        for b in range(len(body)):
            page[w + b] = body[b]
        var ptr_off = hdr_size + (k - start) * 2
        page[ptr_off] = UInt8((content_offset >> 8) & 0xFF)
        page[ptr_off + 1] = UInt8(content_offset & 0xFF)
    page[0] = 0x0A if is_leaf else 0x02
    page[1] = 0
    page[2] = 0
    page[3] = UInt8((count >> 8) & 0xFF)
    page[4] = UInt8(count & 0xFF)
    var co = content_offset if content_offset < 65536 else 0
    page[5] = UInt8((co >> 8) & 0xFF)
    page[6] = UInt8(co & 0xFF)
    page[7] = 0
    if not is_leaf:
        _put_u32(page, 8, right_child)


def _partition(sizes: List[Int], capacity: Int) -> List[Int]:
    """ Splits items into consecutive non-empty groups separated by one divider item each.
    Returns flat (start, end) pairs; the divider after a group is the item at `end`."""
    var groups = List[Int]()
    var m = len(sizes)
    var i = 0
    while i < m:
        var start = i
        var used = 0
        while i < m and (used + sizes[i] <= capacity or i == start):
            used += sizes[i]
            i += 1
        if i >= m:
            groups.append(start)
            groups.append(m)
            break
        if i == m - 1:
            # The divider would be the last item, leaving an empty right page: shift by one.
            groups.append(start)
            groups.append(i - 1)
            groups.append(i)
            groups.append(m)
            break
        groups.append(start)
        groups.append(i)
        i += 1  # item i becomes the divider promoted to the parent level
    return groups^


def write_index_btree(
        mut pages: List[List[UInt8]],
        page_size: Int,
        usable_size: Int,
        payloads: List[List[UInt8]],
    ) -> Int:
    """ Writes a complete index b-tree for sorted entry `payloads`; returns its root page number."""
    var n = len(payloads)
    var bodies = List[List[UInt8]](capacity=n)
    for i in range(n):
        bodies.append(encode_index_cell_body(payloads[i], page_size, usable_size, pages))

    # Level 0: leaves. `items` are entry ids at the current level.
    var items = List[Int](capacity=n)
    var sizes = List[Int](capacity=n)
    for i in range(n):
        items.append(i)
        sizes.append(len(bodies[i]) + 2)
    var no_children = List[Int]()

    if n == 0 or 8 + _sum(sizes) <= page_size:
        var leaf = _new_page(page_size)
        _write_index_page(leaf, page_size, True, bodies, items, 0, n, no_children, 0)
        pages.append(leaf^)
        return len(pages)

    var groups = _partition(sizes, page_size - 8)
    var children = List[Int]()
    var dividers = List[Int]()
    for g in range(0, len(groups), 2):
        var leaf = _new_page(page_size)
        _write_index_page(leaf, page_size, True, bodies, items, groups[g], groups[g + 1], no_children, 0)
        pages.append(leaf^)
        children.append(len(pages))
        if g + 2 < len(groups):
            dividers.append(items[groups[g + 1]])

    # Interior levels: dividers[k] has left child children[k]; right-most child is children[-1].
    while True:
        var m = len(dividers)
        var d_sizes = List[Int](capacity=m)
        for k in range(m):
            d_sizes.append(len(bodies[dividers[k]]) + 4 + 2)
        if 12 + _sum(d_sizes) <= page_size:
            var root = _new_page(page_size)
            _write_index_page(root, page_size, False, bodies, dividers, 0, m, children, children[m])
            pages.append(root^)
            return len(pages)
        var d_groups = _partition(d_sizes, page_size - 12)
        var next_children = List[Int]()
        var next_dividers = List[Int]()
        for g in range(0, len(d_groups), 2):
            var a = d_groups[g]
            var b = d_groups[g + 1]
            var page = _new_page(page_size)
            _write_index_page(page, page_size, False, bodies, dividers, a, b, children, children[b])
            pages.append(page^)
            next_children.append(len(pages))
            if g + 2 < len(d_groups):
                next_dividers.append(dividers[b])
        children = next_children^
        dividers = next_dividers^


def _sum(v: List[Int]) -> Int:
    var t = 0
    for i in range(len(v)):
        t += v[i]
    return t
