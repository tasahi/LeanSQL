#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

OUT_DIR="$REPO_ROOT/dist"
CLEAN=0
BUILD_SHARED_LIB=0
VERIFY=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Build LeanSQL precompiled Mojo package (.mojoc / .mojopkg) artifacts.

Options:
  --out-dir <DIR>   Output directory (default: $REPO_ROOT/dist)
  --clean           Remove existing output directory before building
  --shared-lib      Also build the native Python module (_leansql.so) used by leansql.py
  --verify          Run an isolated smoke test against the generated package
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir)
            if [[ $# -lt 2 ]]; then
                echo "Error: --out-dir requires a directory path" >&2
                exit 1
            fi
            OUT_DIR="$2"
            shift 2
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        --shared-lib)
            BUILD_SHARED_LIB=1
            shift
            ;;
        --verify)
            VERIFY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# Activate the 'mojo' conda environment if not already active (override with CONDA_ROOT)
CONDA_ROOT="${CONDA_ROOT:-$HOME/conda}"
if [[ "${CONDA_DEFAULT_ENV:-}" != "mojo" ]] && [[ -f "$CONDA_ROOT/bin/activate" ]]; then
    set +u
    # shellcheck disable=SC1091
    source "$CONDA_ROOT/bin/activate" mojo
    set -u
fi

if ! command -v mojo >/dev/null 2>&1; then
    echo "Error: 'mojo' executable not found on PATH." >&2
    exit 1
fi

# Detect Mojo 1.2+ 'precompile' (.mojoc) vs legacy 'package' (.mojopkg)
if mojo precompile --help >/dev/null 2>&1; then
    PKG_CMD="precompile"
    PKG_EXT="mojoc"
else
    PKG_CMD="package"
    PKG_EXT="mojopkg"
fi

if [[ "$CLEAN" -eq 1 ]]; then
    rm -rf "$OUT_DIR"
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
MODULES_DIR="$OUT_DIR/modules"
mkdir -p "$MODULES_DIR"

echo "=== Building LeanSQL Package ($PKG_CMD -> .$PKG_EXT) ==="
echo "Mojo:       $(mojo --version)"
echo "Repo root:  $REPO_ROOT"
echo "Output dir: $OUT_DIR"
echo ""

# 1. Unified top-level package (leansql.mojoc)
TOP_PKG="$OUT_DIR/leansql.$PKG_EXT"
echo "[1/2] Building top-level package: $TOP_PKG"
mojo "$PKG_CMD" -I "$REPO_ROOT" "$REPO_ROOT/src" -o "$TOP_PKG"

# 2. Individual subpackage modules (modules/<name>.mojoc)
echo "[2/2] Building subpackage modules in: $MODULES_DIR"
for subpkg in "$REPO_ROOT/src"/*/; do
    [[ -f "${subpkg}__init__.mojo" ]] || continue
    name="$(basename "$subpkg")"
    sub_out="$MODULES_DIR/${name}.${PKG_EXT}"
    echo "  - $name -> ${name}.${PKG_EXT}"
    mojo "$PKG_CMD" -I "$REPO_ROOT" "${subpkg%/}" -o "$sub_out"
done

# 3. Optional shared library (leansql.so)
if [[ "$BUILD_SHARED_LIB" -eq 1 ]]; then
    SO_OUT="$OUT_DIR/_leansql.so"
    echo "[opt] Building native Python module: $SO_OUT (leansql.py loads it from dist/)"
    mojo build --emit shared-lib -I "$REPO_ROOT" "$REPO_ROOT/src/interop/py_export.mojo" -o "$SO_OUT"
fi

echo ""
echo "=== Build Summary ==="
ls -lh "$OUT_DIR"
echo ""
echo "=== Subpackage Modules ($MODULES_DIR) ==="
ls -lh "$MODULES_DIR"

# 4. Optional isolated verification
if [[ "$VERIFY" -eq 1 ]]; then
    echo ""
    echo "=== Verifying Standalone Package Import (isolated -I $OUT_DIR) ==="
    TMP_VERIFY_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_VERIFY_DIR"' EXIT
    cat > "$TMP_VERIFY_DIR/verify_pkg.mojo" <<'MOJO'
from leansql import connect, Connection


def main() raises:
    var db: Connection = connect(":memory:")
    _ = db.execute("CREATE TABLE items (id INT, name TEXT)")
    _ = db.execute("INSERT INTO items VALUES (1, 'alpha')")
    _ = db.execute("INSERT INTO items VALUES (2, 'beta')")
    var cur = db.execute("SELECT id, name FROM items ORDER BY id")
    var rows = cur.fetchall()
    if len(rows) != 2:
        raise Error("Expected 2 rows from packaged leansql")
    if rows[0].get_int(0) != 1 or rows[0].get_string(1) != "alpha":
        raise Error("Unexpected row 0 values")
    if rows[1].get_int(0) != 2 or rows[1].get_string(1) != "beta":
        raise Error("Unexpected row 1 values")
    print("VERIFY_OK:", rows[0].get_int(0), rows[0].get_string(1), "|", rows[1].get_int(0), rows[1].get_string(1))
    db.close()
MOJO
    (cd "$TMP_VERIFY_DIR" && mojo run -I "$OUT_DIR" "$TMP_VERIFY_DIR/verify_pkg.mojo")
fi

echo ""
echo "Import in another Mojo project using:"
echo "  mojo run -I \"$OUT_DIR\" your_app.mojo"
echo "  # with: from leansql import connect, Connection"
