"""SQLite Rollback Journal Management.

Corresponds to `sqlite/src/pager.c` (journal subroutines) and `sqlite/src/wal.c`.

Implements:
- 28-byte SQLite Rollback Journal Header:
  - Magic string: 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7
  - Page count in journal (-1 if not finalized, 0 after commit)
  - Random nonce (checksum seed)
  - Initial database size in pages
  - Sector size
  - Page size
- Journal record format: (4-byte pgno, page_data[page_size], 4-byte checksum)
"""

from std.memory import Pointer
from src.core.types import *
from src.vfs import MemFile, VFS
from src.vfs.vfs_os import DiskFile

# Rollback Journal 8-byte magic: 0xd9d505f920a163d7
comptime JOURNAL_MAGIC_0 = 0xD9
comptime JOURNAL_MAGIC_1 = 0xD5
comptime JOURNAL_MAGIC_2 = 0x05
comptime JOURNAL_MAGIC_3 = 0xF9
comptime JOURNAL_MAGIC_4 = 0x20
comptime JOURNAL_MAGIC_5 = 0xA1
comptime JOURNAL_MAGIC_6 = 0x63
comptime JOURNAL_MAGIC_7 = 0xD7

# Journal Modes
comptime JOURNAL_MODE_DELETE = 1
comptime JOURNAL_MODE_PERSIST = 2
comptime JOURNAL_MODE_OFF = 3
comptime JOURNAL_MODE_TRUNCATE = 4
comptime JOURNAL_MODE_MEMORY = 5
comptime JOURNAL_MODE_WAL = 6

comptime WAL_MAGIC_LE: UInt32 = 0x377F0682
comptime WAL_HEADER_SIZE = 32
comptime WAL_FRAME_HEADER_SIZE = 24


struct JournalRecord(ImplicitlyCopyable, Copyable, Movable):
    """ Holds an uncommitted page snapshot for rollback."""
    var pgno: UInt32
    var data: List[UInt8]
    var checksum: UInt32

    def __init__(out self, pgno: UInt32, data: List[UInt8], checksum: UInt32 = 0):
        self.pgno = pgno
        self.data = data.copy()
        self.checksum = checksum

    def __init__(out self, *, copy: Self):
        self.pgno = copy.pgno
        self.data = copy.data.copy()
        self.checksum = copy.checksum

    def __init__(out self, *, deinit move: Self):
        self.pgno = move.pgno
        self.data = move.data^
        self.checksum = move.checksum


struct Journal(Movable):
    """ Manages rollback journal records for an in-flight transaction."""
    var _records: List[JournalRecord]
    var _page_size: Int
    var _initial_db_size: UInt32
    var _journal_mode: Int
    var _is_active: Bool

    def __init__(out self, page_size: Int = 4096, mode: Int = JOURNAL_MODE_DELETE):
        self._records = List[JournalRecord]()
        self._page_size = page_size
        self._initial_db_size = 0
        self._journal_mode = mode
        self._is_active = False

    def __init__(out self, *, deinit move: Self):
        self._records = move._records^
        self._page_size = move._page_size
        self._initial_db_size = move._initial_db_size
        self._journal_mode = move._journal_mode
        self._is_active = move._is_active

    def begin_transaction(mut self, db_size: UInt32):
        """ Starts recording page modifications."""
        self._records = List[JournalRecord]()
        self._initial_db_size = db_size
        self._is_active = True

    def is_active(self) -> Bool:
        return self._is_active

    def record_count(self) -> Int:
        return len(self._records)

    def initial_db_size(self) -> UInt32:
        return self._initial_db_size

    def has_page(self, pgno: UInt32) -> Bool:
        """ Returns True if the original version of `pgno` has already been recorded."""
        for i in range(len(self._records)):
            if self._records[i].pgno == pgno:
                return True
        return False

    def record_page(mut self, pgno: UInt32, data: List[UInt8]):
        """ Snapshots the original page content before it is modified."""
        if not self._is_active:
            return
        if not self.has_page(pgno):
            # Compute a simple 32-bit checksum
            var cs: UInt32 = 0
            for i in range(len(data)):
                cs = (cs * 33) + UInt32(data[i])
            self._records.append(JournalRecord(pgno, data, cs))

    def commit(mut self):
        """ Finalizes transaction by clearing journal records."""
        self._records = List[JournalRecord]()
        self._is_active = False

    def rollback(mut self) -> List[JournalRecord]:
        """ Returns all preserved original pages to be restored."""
        var recs = self._records.copy()
        self._records = List[JournalRecord]()
        self._is_active = False
        return recs^

    def encode_header(self, page_count: Int) -> List[UInt8]:
        """ Serializes 28-byte SQLite Rollback Journal Header."""
        var res = List[UInt8]()
        # 8-byte magic
        res.append(UInt8(JOURNAL_MAGIC_0))
        res.append(UInt8(JOURNAL_MAGIC_1))
        res.append(UInt8(JOURNAL_MAGIC_2))
        res.append(UInt8(JOURNAL_MAGIC_3))
        res.append(UInt8(JOURNAL_MAGIC_4))
        res.append(UInt8(JOURNAL_MAGIC_5))
        res.append(UInt8(JOURNAL_MAGIC_6))
        res.append(UInt8(JOURNAL_MAGIC_7))

        # 4-byte Page count (-1 for unfinalized, or actual count)
        var pc = UInt32(page_count)
        res.append(UInt8((pc >> 24) & 0xFF))
        res.append(UInt8((pc >> 16) & 0xFF))
        res.append(UInt8((pc >> 8) & 0xFF))
        res.append(UInt8(pc & 0xFF))

        # 4-byte random nonce
        res.append(0x12)
        res.append(0x34)
        res.append(0x56)
        res.append(0x78)

        # 4-byte initial db size
        var init_sz = self._initial_db_size
        res.append(UInt8((init_sz >> 24) & 0xFF))
        res.append(UInt8((init_sz >> 16) & 0xFF))
        res.append(UInt8((init_sz >> 8) & 0xFF))
        res.append(UInt8(init_sz & 0xFF))

        # 4-byte sector size (default 512)
        res.append(0)
        res.append(0)
        res.append(2)
        res.append(0)

        # 4-byte page size
        var ps = UInt32(self._page_size)
        res.append(UInt8((ps >> 24) & 0xFF))
        res.append(UInt8((ps >> 16) & 0xFF))
        res.append(UInt8((ps >> 8) & 0xFF))
        res.append(UInt8(ps & 0xFF))

        return res^


struct WalFrame(ImplicitlyCopyable, Copyable, Movable):
    """ Holds a single WAL frame (page number, commit db size, and page data)."""
    var pgno: UInt32
    var db_size_after_commit: UInt32
    var data: List[UInt8]

    def __init__(out self, pgno: UInt32, db_size_after_commit: UInt32, data: List[UInt8]):
        self.pgno = pgno
        self.db_size_after_commit = db_size_after_commit
        self.data = data.copy()

    def __init__(out self, *, copy: Self):
        self.pgno = copy.pgno
        self.db_size_after_commit = copy.db_size_after_commit
        self.data = copy.data.copy()

    def __init__(out self, *, deinit move: Self):
        self.pgno = move.pgno
        self.db_size_after_commit = move.db_size_after_commit
        self.data = move.data^


def _append_u32_be(mut buf: List[UInt8], v: UInt32):
    buf.append(UInt8((v >> 24) & 0xFF))
    buf.append(UInt8((v >> 16) & 0xFF))
    buf.append(UInt8((v >> 8) & 0xFF))
    buf.append(UInt8(v & 0xFF))


def _read_u32_be(buf: List[UInt8], off: Int) -> UInt32:
    return (
        (UInt32(buf[off]) << 24)
        | (UInt32(buf[off + 1]) << 16)
        | (UInt32(buf[off + 2]) << 8)
        | UInt32(buf[off + 3])
    )


comptime WAL_MAGIC_BE: UInt32 = 0x377F0683


def _wal_checksum(buf: List[UInt8], start: Int, length: Int, big_endian: Bool, mut s1: UInt32, mut s2: UInt32):
    """ SQLite WAL checksum (walChecksumBytes): Fibonacci-weighted sums over 32-bit word pairs."""
    var i = start
    var end = start + length
    while i + 8 <= end:
        var x0: UInt32
        var x1: UInt32
        if big_endian:
            x0 = _read_u32_be(buf, i)
            x1 = _read_u32_be(buf, i + 4)
        else:
            x0 = (UInt32(buf[i + 3]) << 24) | (UInt32(buf[i + 2]) << 16) | (UInt32(buf[i + 1]) << 8) | UInt32(buf[i])
            x1 = (UInt32(buf[i + 7]) << 24) | (UInt32(buf[i + 6]) << 16) | (UInt32(buf[i + 5]) << 8) | UInt32(buf[i + 4])
        s1 = s1 + x0 + s2
        s2 = s2 + x1 + s1
        i += 8


def write_wal_file(db_path: String, page_size: Int, frames: List[WalFrame], salt1: UInt32 = 0x12345678) raises:
    """ Writes a valid single-transaction WAL to `<db_path>-wal` (atomically, via a temp file).

    Frames carry correct salts and a cumulative checksum, and the last frame is the commit
    frame, so both LeanSQL and SQLite apply them only when the whole WAL is intact."""
    var vfs = VFS()
    var wal_path = db_path + "-wal"
    var tmp_path = wal_path + "-leansql-tmp"
    var salt2: UInt32 = salt1 * 2654435761 + 0x9E3779B9

    var wal_buf = List[UInt8](capacity=WAL_HEADER_SIZE + len(frames) * (WAL_FRAME_HEADER_SIZE + page_size))
    _append_u32_be(wal_buf, WAL_MAGIC_BE)
    _append_u32_be(wal_buf, 3007000)  # WAL format version
    _append_u32_be(wal_buf, UInt32(page_size))
    _append_u32_be(wal_buf, 0)  # checkpoint sequence
    _append_u32_be(wal_buf, salt1)
    _append_u32_be(wal_buf, salt2)
    var s1: UInt32 = 0
    var s2: UInt32 = 0
    _wal_checksum(wal_buf, 0, 24, True, s1, s2)
    _append_u32_be(wal_buf, s1)
    _append_u32_be(wal_buf, s2)

    for i in range(len(frames)):
        var hdr_off = len(wal_buf)
        _append_u32_be(wal_buf, frames[i].pgno)
        var commit_size = frames[i].db_size_after_commit if i == len(frames) - 1 else UInt32(0)
        _append_u32_be(wal_buf, commit_size)
        _append_u32_be(wal_buf, salt1)
        _append_u32_be(wal_buf, salt2)
        _append_u32_be(wal_buf, 0)  # checksum placeholders
        _append_u32_be(wal_buf, 0)
        var data_off = len(wal_buf)
        for b in range(page_size):
            if b < len(frames[i].data):
                wal_buf.append(frames[i].data[b])
            else:
                wal_buf.append(0)
        _wal_checksum(wal_buf, hdr_off, 8, True, s1, s2)
        _wal_checksum(wal_buf, data_off, page_size, True, s1, s2)
        var c_off = hdr_off + 16
        wal_buf[c_off] = UInt8((s1 >> 24) & 0xFF)
        wal_buf[c_off + 1] = UInt8((s1 >> 16) & 0xFF)
        wal_buf[c_off + 2] = UInt8((s1 >> 8) & 0xFF)
        wal_buf[c_off + 3] = UInt8(s1 & 0xFF)
        wal_buf[c_off + 4] = UInt8((s2 >> 24) & 0xFF)
        wal_buf[c_off + 5] = UInt8((s2 >> 16) & 0xFF)
        wal_buf[c_off + 6] = UInt8((s2 >> 8) & 0xFF)
        wal_buf[c_off + 7] = UInt8(s2 & 0xFF)

    if vfs.file_exists(tmp_path):
        vfs.delete_file(tmp_path)
    var wf = vfs.open_disk(tmp_path, read_only=False, create=True)
    wf.truncate(0)
    wf.write_all(0, len(wal_buf), wal_buf.unsafe_ptr())
    wf.sync()
    wf.close()
    vfs.rename_file(tmp_path, wal_path)


def write_empty_shm(db_path: String) raises:
    """ Writes a zeroed `<db_path>-shm`. An all-zero wal-index header is never valid, so any
    reader (LeanSQL or SQLite) rebuilds the index from the WAL instead of trusting stale data."""
    var vfs = VFS()
    var shm_path = db_path + "-shm"
    var shm_buf = List[UInt8](capacity=32)
    for _ in range(32):
        shm_buf.append(0)
    var sf = vfs.open_disk(shm_path, read_only=False, create=True)
    sf.truncate(0)
    sf.write_all(0, len(shm_buf), shm_buf.unsafe_ptr())
    sf.close()


def read_wal_frames(db_path: String, page_size: Int) raises -> List[WalFrame]:
    """ Returns the committed frames of `<db_path>-wal`, validated the way SQLite recovery does:
    frames must match the header salts and continue the checksum chain, and only frames up to
    the last commit frame (non-zero db size) are returned. Anything else is ignored."""
    var frames = List[WalFrame]()
    var vfs = VFS()
    var wal_path = db_path + "-wal"
    if not vfs.file_exists(wal_path):
        return frames^

    var wf = vfs.open_disk(wal_path, read_only=True, create=False)
    var sz = Int(wf.file_size())
    if sz < WAL_HEADER_SIZE:
        wf.close()
        return frames^

    var buf = List[UInt8](capacity=sz)
    for _ in range(sz):
        buf.append(0)
    wf.read_all(0, sz, buf.unsafe_ptr())
    wf.close()

    var magic = _read_u32_be(buf, 0)
    if magic != WAL_MAGIC_LE and magic != WAL_MAGIC_BE:
        return frames^
    var big_endian = magic == WAL_MAGIC_BE
    if Int(_read_u32_be(buf, 8)) != page_size:
        return frames^
    var s1: UInt32 = 0
    var s2: UInt32 = 0
    _wal_checksum(buf, 0, 24, big_endian, s1, s2)
    if s1 != _read_u32_be(buf, 24) or s2 != _read_u32_be(buf, 28):
        return frames^
    var salt1 = _read_u32_be(buf, 16)
    var salt2 = _read_u32_be(buf, 20)

    var pending = List[WalFrame]()
    var frame_stride = WAL_FRAME_HEADER_SIZE + page_size
    var off = WAL_HEADER_SIZE
    while off + frame_stride <= sz:
        var pgno = _read_u32_be(buf, off)
        var db_sz = _read_u32_be(buf, off + 4)
        if pgno == 0 or _read_u32_be(buf, off + 8) != salt1 or _read_u32_be(buf, off + 12) != salt2:
            break
        _wal_checksum(buf, off, 8, big_endian, s1, s2)
        _wal_checksum(buf, off + WAL_FRAME_HEADER_SIZE, page_size, big_endian, s1, s2)
        if s1 != _read_u32_be(buf, off + 16) or s2 != _read_u32_be(buf, off + 20):
            break
        var data = List[UInt8](capacity=page_size)
        for b in range(page_size):
            data.append(buf[off + WAL_FRAME_HEADER_SIZE + b])
        pending.append(WalFrame(pgno, db_sz, data))
        if db_sz != 0:
            for k in range(len(pending)):
                frames.append(pending[k].copy())
            pending = List[WalFrame]()
        off += frame_stride

    return frames^


# === SQLite rollback journal (`<db>-journal`) used for crash-safe in-place writes ===

comptime JOURNAL_SECTOR_SIZE = 512


def _journal_cksum(init: UInt32, data: List[UInt8], off: Int, page_size: Int) -> UInt32:
    """ pager_cksum(): the nonce plus every 200th byte of the page, counted from the end."""
    var ck = init
    var i = page_size - 200
    while i > 0:
        ck = ck + UInt32(data[off + i])
        i -= 200
    return ck


def write_rollback_journal(db_path: String, image: List[UInt8], page_size: Int, nonce: UInt32) raises:
    """ Writes `<db_path>-journal` holding every page of `image` (the database's current content)
    in SQLite's format and fsyncs it. The record count is written in a second, separately synced
    step, so a torn journal is never replayed."""
    var vfs = VFS()
    var path = db_path + "-journal"
    var n_pages = len(image) // page_size
    var buf = List[UInt8](capacity=JOURNAL_SECTOR_SIZE + n_pages * (page_size + 8))
    buf.append(JOURNAL_MAGIC_0)
    buf.append(JOURNAL_MAGIC_1)
    buf.append(JOURNAL_MAGIC_2)
    buf.append(JOURNAL_MAGIC_3)
    buf.append(JOURNAL_MAGIC_4)
    buf.append(JOURNAL_MAGIC_5)
    buf.append(JOURNAL_MAGIC_6)
    buf.append(JOURNAL_MAGIC_7)
    _append_u32_be(buf, 0)  # nRec: filled in after the records are durable
    _append_u32_be(buf, nonce)
    _append_u32_be(buf, UInt32(n_pages))
    _append_u32_be(buf, UInt32(JOURNAL_SECTOR_SIZE))
    _append_u32_be(buf, UInt32(page_size))
    while len(buf) < JOURNAL_SECTOR_SIZE:
        buf.append(0)
    for p in range(n_pages):
        _append_u32_be(buf, UInt32(p + 1))
        var off = p * page_size
        for b in range(page_size):
            buf.append(image[off + b])
        _append_u32_be(buf, _journal_cksum(nonce, image, off, page_size))
    var jf = vfs.open_disk(path, read_only=False, create=True)
    jf.truncate(0)
    jf.write_all(0, len(buf), buf.unsafe_ptr())
    jf.sync()
    var n_rec = List[UInt8]()
    _append_u32_be(n_rec, UInt32(n_pages))
    jf.write_all(8, 4, n_rec.unsafe_ptr())
    jf.sync()
    jf.close()


def journal_is_nonempty(db_path: String) -> Bool:
    var vfs = VFS()
    var path = db_path + "-journal"
    if not vfs.file_exists(path):
        return False
    try:
        var jf = vfs.open_disk(path, read_only=True, create=False)
        var sz = jf.file_size()
        jf.close()
        return sz > 0
    except:
        return False


def playback_hot_journal(db_path: String, mut db_file: DiskFile) raises:
    """ Rolls a hot `<db_path>-journal` back into the database (caller holds an EXCLUSIVE lock),
    exactly like SQLite's pager_playback(), then deletes the journal."""
    var vfs = VFS()
    var path = db_path + "-journal"
    var jf = vfs.open_disk(path, read_only=True, create=False)
    var sz = Int(jf.file_size())
    var buf = List[UInt8](capacity=sz)
    for _ in range(sz):
        buf.append(0)
    if sz > 0:
        jf.read_all(0, sz, buf.unsafe_ptr())
    jf.close()
    # A journal is a sequence of segments, each a sector-aligned header followed by its page
    # records (SQLite starts a new segment every time it syncs the journal mid-transaction).
    var magic = List[UInt8]()
    magic.append(JOURNAL_MAGIC_0)
    magic.append(JOURNAL_MAGIC_1)
    magic.append(JOURNAL_MAGIC_2)
    magic.append(JOURNAL_MAGIC_3)
    magic.append(JOURNAL_MAGIC_4)
    magic.append(JOURNAL_MAGIC_5)
    magic.append(JOURNAL_MAGIC_6)
    magic.append(JOURNAL_MAGIC_7)
    var hdr_off = 0
    var first = True
    var orig_pages = 0
    var page_size = 0
    var sector = JOURNAL_SECTOR_SIZE
    var replayed = False
    var done = False
    while not done and hdr_off + 28 <= sz:
        for i in range(8):
            if buf[hdr_off + i] != magic[i]:
                done = True
        if done:
            break
        var n_rec = Int(_read_u32_be(buf, hdr_off + 8))
        var nonce = _read_u32_be(buf, hdr_off + 12)
        if first:
            orig_pages = Int(_read_u32_be(buf, hdr_off + 16))
            sector = Int(_read_u32_be(buf, hdr_off + 20))
            page_size = Int(_read_u32_be(buf, hdr_off + 24))
            if sector < 32 or sector > 65536:
                sector = JOURNAL_SECTOR_SIZE
            if page_size < 512 or page_size > 65536:
                break
            first = False
        var rec_size = page_size + 8
        var off = hdr_off + sector
        if n_rec == 0xFFFFFFFF:
            n_rec = (sz - off) // rec_size
        if n_rec == 0:
            break
        for _ in range(n_rec):
            if off + rec_size > sz:
                done = True
                break
            var pgno = Int(_read_u32_be(buf, off))
            if _journal_cksum(nonce, buf, off + 4, page_size) != _read_u32_be(buf, off + 4 + page_size):
                done = True  # torn record: the rest of the journal was never synced
                break
            if pgno >= 1:
                db_file.write_all(Int64(pgno - 1) * Int64(page_size), page_size, Pointer[UInt8, MutAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()) + off + 4))
                replayed = True
            off += rec_size
        # next segment header starts at the next sector boundary
        hdr_off = ((off + sector - 1) // sector) * sector
    if not first and page_size > 0:
        db_file.truncate(Int64(orig_pages) * Int64(page_size))
        db_file.sync()
    _ = replayed
    vfs.delete_file(path)
