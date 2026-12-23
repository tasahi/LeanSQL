#!/usr/bin/env bash
set -e

# Activate the conda 'mojo' environment if not already active (override with CONDA_ROOT)
CONDA_ROOT="${CONDA_ROOT:-$HOME/conda}"
if [ "${CONDA_DEFAULT_ENV:-}" != "mojo" ] && [ -f "$CONDA_ROOT/bin/activate" ]; then
    source "$CONDA_ROOT/bin/activate" mojo
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

cleanup() {
    rm -f "CREATE "* "INSERT "* "DELETE "* "UPDATE "* "SELECT "* "DROP "* suite13_persist.db test_driver_suite.db test_mem.db leansql_py_test.db
    rm -f suite29_multipage.db* suite30_concurrency.db* suite32_simop.db* suite33_* suite35_*
}
trap cleanup EXIT

echo "Running LeanSQL Full Extended SQLite Test Suite (100% Pure Mojo)..."
mojo run -I . tests/run_all_test_suites.mojo

echo "Building native Python module _leansql.so..."
mojo build --emit shared-lib -I . src/interop/py_export.mojo -o _leansql.so

echo "Running Python DB-API driver tests (leansql over _leansql.so)..."
python tests/interop/test_python_interop.py
python tests/interop/test_leansql_python_driver.py
python tests/interop/test_phase4_dbapi_sqlalchemy.py
python tests/interop/test_suite_34_python_dbapi.py

echo "All test suites passed."
