""" Phase 5 Verification: End-to-End simop Integration Test (WAL + BLOBs + Multi-Table JOINs)."""

from tests.harness import TestHarness
from src.vfs.vfs_os import VFS
from src.engine.connection import connect
from src.ext.crypto import hex_encode



def _remove_db_files(path: String) raises:
    """ Starts each run from a fresh database (and drops any -wal/-shm left by a previous run)."""
    var vfs = VFS()
    for suffix in ["", "-wal", "-shm", "-leansql-tmp"]:
        if vfs.file_exists(path + suffix):
            vfs.delete_file(path + suffix)

def run_simop_integration_tests(mut h: TestHarness) raises:
    print("\n=======================================================")
    print("=== Suite 32: simop End-to-End Integration          ===")
    print("=======================================================")

    var db_path = "suite32_simop.db"
    _remove_db_files(db_path)
    var sim_con = connect(db_path)
    _ = sim_con.execute("PRAGMA journal_mode=WAL")

    _ = sim_con.execute("CREATE TABLE UserAccount (id INT, username TEXT)")
    _ = sim_con.execute("CREATE TABLE AvatarAppearance (user_id INT, visual_params BLOB)")
    _ = sim_con.execute("CREATE TABLE Assets (id INT, name TEXT, data BLOB)")
    _ = sim_con.execute("CREATE TABLE SceneObject (id INT, owner_id INT, asset_id INT, pos_x REAL)")

    # 218-byte VisualParams BLOB
    var vp = List[UInt8](capacity=218)
    for i in range(218):
        vp.append(UInt8((i * 41 + 3) & 0xFF))

    # 8 KB binary Asset BLOB
    var asset_data = List[UInt8](capacity=8192)
    for i in range(8192):
        asset_data.append(UInt8((i * 17 + 11) & 0xFF))

    _ = sim_con.execute("INSERT INTO UserAccount VALUES (1, 'Alice')")
    _ = sim_con.execute("INSERT INTO AvatarAppearance VALUES (1, X'" + hex_encode(vp) + "')")
    _ = sim_con.execute("INSERT INTO Assets VALUES (10, 'terrain_tex', X'" + hex_encode(asset_data) + "')")
    _ = sim_con.execute("INSERT INTO SceneObject VALUES (100, 1, 10, 128.5)")

    # Second concurrent reader connection (e.g. FastAPI thread)
    var api_con = connect(db_path)
    _ = api_con.execute("PRAGMA journal_mode=WAL")
    var cur_join = api_con.execute(
        "SELECT u.username, a.name, s.pos_x, ap.visual_params, a.data "
        "FROM SceneObject s "
        "JOIN UserAccount u ON s.owner_id = u.id "
        "JOIN Assets a ON s.asset_id = a.id "
        "JOIN AvatarAppearance ap ON u.id = ap.user_id "
        "WHERE s.id = 100"
    )
    var rows = cur_join.fetchall()
    h.assert_equal_int("simop-1.1a", len(rows), 1, "Multi-table JOIN returns 1 row")
    h.assert_equal("simop-1.1b", rows[0].get_string(0), "Alice", "Joined username matches")
    h.assert_equal("simop-1.1c", rows[0].get_string(1), "terrain_tex", "Joined asset name matches")
    h.assert_equal_float("simop-1.1d", rows[0].get_float(2), 128.5, 0.001, "Joined pos_x matches")

    var got_vp = rows[0].get_blob(3)
    var got_asset = rows[0].get_blob(4)
    h.assert_equal_int("simop-1.2a", len(got_vp), 218, "VisualParams 218-byte BLOB round-trips")
    h.assert_equal_int("simop-1.2b", Int(got_vp[217]), Int(vp[217]), "VisualParams last byte matches")
    h.assert_equal_int("simop-1.2c", len(got_asset), 8192, "Assets 8 KB overflow BLOB round-trips")
    h.assert_equal_int("simop-1.2d", Int(got_asset[8191]), Int(asset_data[8191]), "Assets last byte matches")

    # api_con updates SceneObject; sim_con sees it via cache coherence
    _ = api_con.execute("UPDATE SceneObject SET pos_x = 256.25 WHERE id = 100")
    var cur_sim = sim_con.execute("SELECT pos_x FROM SceneObject WHERE id = 100")
    var sim_rows = cur_sim.fetchall()
    h.assert_equal_float("simop-1.3a", sim_rows[0].get_float(0), 256.25, 0.001, "sim_con sees api_con update")

    api_con.close()
    sim_con.close()


def main() raises:
    var h = TestHarness("Suite 32: simop End-to-End Integration")
    run_simop_integration_tests(h)
    h.summary()
