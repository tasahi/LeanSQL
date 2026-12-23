"""Deprecated alias of `leansql`, kept so `import leansqlean_driver` keeps working.

`leansql` is the single LeanSQL DB-API 2.0 driver (a drop-in for the `sqlite3` module);
import it directly in new code.
"""

import sys

import leansql as _leansql
from leansql import *  # noqa: F401,F403
from leansql import Connection, Cursor, Row, connect  # noqa: F401

sys.modules[__name__] = _leansql
