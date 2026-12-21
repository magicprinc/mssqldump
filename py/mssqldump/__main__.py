"""Run mssqldump as a module or as a package directory script."""

from __future__ import annotations

import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from mssqldump.cli import main
else:
    from .cli import main

if __name__ == "__main__":
    raise SystemExit(main())
