"""Temporary viewer for the digiKam sync browser check.

Run as a program. Importing this module changes nothing. The process-name
check is replaced only here, after the paths have been refused unless they
live under /tmp. No route, header, or request field can ask for that
replacement. The catalog file-open check stays the real one.

The first apply waits while ``<root>/hold-first-apply`` exists and
``<root>/release-first-apply`` does not. That wait is local to this process.
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path


def _refuse_outside_tmp(root: Path) -> Path:
    resolved = root.resolve()
    temporary = Path("/tmp").resolve()
    if resolved != temporary and temporary not in resolved.parents:
        raise SystemExit(f"refusing {resolved}: the harness only serves a directory under /tmp")
    return resolved


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit("usage: digikam_sync_browser_server.py /tmp/facet-sync-ui")
    root = _refuse_outside_tmp(Path(sys.argv[1]))
    database = root / "facet.db"
    config = root / "scoring_config.json"
    if not database.is_file() or not config.is_file():
        raise SystemExit("the temporary database and scoring_config.json must already exist")
    os.environ["DB_PATH"] = str(database)
    os.environ["FACET_CONFIG"] = str(config)
    os.environ.pop("FACET_INSTALL_ROOT", None)
    os.environ.pop("FACET_ACCESS_KEY", None)

    repo = Path(__file__).resolve().parents[1]
    if str(repo) not in sys.path:
        sys.path.insert(0, str(repo))

    import processing.digikam_import as digikam_import
    import processing.sqlite_readonly as readonly

    readonly._running_digikam = lambda: ([], None)
    real_import = digikam_import.import_digikam_tags
    held = {"done": False}
    hold = root / "hold-first-apply"
    release = root / "release-first-apply"

    def _import_with_optional_hold(*args, **kwargs):
        if not kwargs.get("dry_run") and hold.is_file() and not held["done"]:
            held["done"] = True
            while not release.is_file():
                time.sleep(0.05)
        return real_import(*args, **kwargs)

    digikam_import.import_digikam_tags = _import_with_optional_hold

    import uvicorn

    uvicorn.run(
        "api:create_app",
        factory=True,
        host="127.0.0.1",
        port=8765,
        access_log=False,
    )


if __name__ == "__main__":
    main()
