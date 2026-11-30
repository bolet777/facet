"""Consistent read-only SQLite snapshot that never writes the source directory.

``mode=ro&nolock=1`` cannot open a WAL database: the WAL index is coordinated
by a lock, and ``nolock`` turns that lock off, so SQLite answers
``unable to open database file`` even when the catalog was checkpointed and
the ``-wal`` / ``-shm`` files are already gone.

``immutable=1`` is not a fallback. It reads the main file and ignores commits
that exist only in the WAL, and it will not notice a checkpoint rewriting
pages underneath it.

This reader never opens the source path with SQLite. It never creates,
deletes, or rewrites files next to the source, never checkpoints, and never
changes the source journal mode. A private copy is kept only when the source
bytes are identical before the copy, in the bytes that were copied, and again
after the copy. Those fingerprints are a change detector for that window.
They do not prove that no writer exists: a writer can change the file and
restore the same bytes, open it after the check, or write from another
computer. SQLite then opens the copy, applies committed WAL frames, and
ignores frames of a transaction that has not committed. The source ``-wal``
is left in place. A zero-byte ``-wal`` has no 32-byte header and no frames:
SQLite creates that file when a WAL database is opened, and a clean close
can leave it and the ``-shm`` index behind. That is not a torn journal.
A non-empty file shorter than the header still is.

If the bytes change during the copy, the attempt is discarded and retried a
bounded number of times. When they still do not settle, the read fails with
``reason="busy"`` and returns no database. A partial copy is never returned.

``require_closed=True`` (the digiKam catalog path) additionally refuses when
a digiKam or Showfoto process is visible, or when any process on this
computer has the database or its ``-wal``, ``-shm``, or ``-journal`` open.
If that check cannot be completed, the read fails with ``reason="ambiguous"``
and does not fall back to copying. Seeing no such process is not a guarantee
that no writer exists.
"""

from __future__ import annotations

import hashlib
import os
import shutil
import sqlite3
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Literal

_ATTEMPTS = 8
_CHUNK = 1024 * 1024
_WAL_MAGIC = {0x377F0682, 0x377F0683}


class ConsistentReadError(Exception):
    """The database could not be snapshotted. Never an empty successful read."""

    def __init__(self, message: str, *, reason: str) -> None:
        super().__init__(message)
        self.reason = reason


class _Unstable(Exception):
    """The source changed between two reads. The caller may retry."""


class SnapshotConnection(sqlite3.Connection):
    """Connection to a private snapshot. ``close()`` deletes that snapshot."""

    _snapshot_dir: str | None = None
    _facet_snapshot_closed: bool = False

    def close(self) -> None:
        if getattr(self, "_facet_snapshot_closed", False):
            return
        self._facet_snapshot_closed = True
        directory = getattr(self, "_snapshot_dir", None)
        self._snapshot_dir = None
        try:
            super().close()
        finally:
            if directory:
                shutil.rmtree(directory, ignore_errors=True)

    def __exit__(self, exc_type, exc, tb) -> Literal[False]:
        self.close()
        return False


_DIGIKAM_PROCESS_NAMES = frozenset({
    "digikam",
    "digikam.exe",
    "showfoto",
    "showfoto.exe",
})


def _is_digikam_process_name(name: str | None) -> bool:
    if not name:
        return False
    return Path(name).name.casefold() in _DIGIKAM_PROCESS_NAMES


def _catalog_sidecars(path: Path) -> list[Path]:
    return [
        path,
        Path(str(path) + "-wal"),
        Path(str(path) + "-shm"),
        Path(str(path) + "-journal"),
    ]


def _running_digikam() -> tuple[list[tuple[int, str]], str | None]:
    """Return visible digiKam/Showfoto processes, or an error if the list cannot be read."""
    try:
        import psutil
    except ImportError as exc:
        return [], f"process list is unavailable ({exc})"
    found: list[tuple[int, str]] = []
    try:
        processes = psutil.process_iter(["pid", "name"])
    except Exception as exc:  # noqa: BLE001 — any failure here makes the check ambiguous
        return [], f"process list failed ({exc})"
    for proc in processes:
        try:
            info = proc.info
            name = info.get("name") or ""
            pid = info.get("pid")
        except Exception:  # noqa: BLE001 — one hidden process must not look like a closed catalog
            continue
        if isinstance(pid, int) and _is_digikam_process_name(name):
            found.append((pid, name))
    return found, None


def _holders_from_lsof(paths: list[Path]) -> list[tuple[int, str]]:
    try:
        result = subprocess.run(
            ["lsof", "-n", "-F", "pc", "--", *[str(path) for path in paths]],
            capture_output=True,
            text=True,
            timeout=20,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ConsistentReadError(
            f"could not check which processes have the catalog open ({exc})",
            reason="ambiguous",
        ) from exc
    if result.returncode not in (0, 1):
        detail = (result.stderr or "").strip() or f"exit {result.returncode}"
        raise ConsistentReadError(
            f"could not check which processes have the catalog open ({detail})",
            reason="ambiguous",
        )
    # macOS lsof exits 1 when the files exist and no process has them open.
    if result.returncode == 1 and (result.stderr or "").strip():
        raise ConsistentReadError(
            "could not check which processes have the catalog open "
            f"({result.stderr.strip()})",
            reason="ambiguous",
        )
    holders: dict[int, str] = {}
    pid: int | None = None
    for line in result.stdout.splitlines():
        if not line:
            continue
        kind, value = line[0], line[1:]
        if kind == "p" and value.isdigit():
            pid = int(value)
            holders.setdefault(pid, "?")
        elif kind == "c" and pid is not None:
            holders[pid] = value or "?"
    return list(holders.items())


def _holders_from_proc(paths: list[Path]) -> list[tuple[int, str]] | None:
    proc_root = Path("/proc")
    if not proc_root.is_dir():
        return None
    targets = {str(path.resolve()) for path in paths}
    holders: dict[int, str] = {}
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        pid = int(entry.name)
        try:
            command = (entry / "comm").read_text(encoding="utf-8", errors="replace").strip() or "?"
        except OSError:
            command = "?"
        try:
            fds = list((entry / "fd").iterdir())
        except OSError:
            continue
        for fd in fds:
            try:
                link = os.readlink(fd)
            except OSError:
                continue
            if not link.startswith("/"):
                continue
            try:
                resolved = str(Path(link).resolve())
            except OSError:
                resolved = link
            if link in targets or resolved in targets:
                holders[pid] = command
                break
    return list(holders.items())


def _holders_from_psutil(paths: list[Path]) -> list[tuple[int, str]]:
    try:
        import psutil
    except ImportError as exc:
        raise ConsistentReadError(
            f"could not check which processes have the catalog open ({exc})",
            reason="ambiguous",
        ) from exc
    targets = {str(path.resolve()) for path in paths}
    holders: dict[int, str] = {}
    inspected = 0
    denied = 0
    try:
        processes = list(psutil.process_iter(["pid", "name"]))
    except Exception as exc:  # noqa: BLE001
        raise ConsistentReadError(
            f"could not check which processes have the catalog open ({exc})",
            reason="ambiguous",
        ) from exc
    for proc in processes:
        try:
            files = proc.open_files()
            inspected += 1
        except (psutil.AccessDenied, psutil.NoSuchProcess, psutil.ZombieProcess):
            denied += 1
            continue
        except Exception as exc:  # noqa: BLE001
            raise ConsistentReadError(
                f"could not check which processes have the catalog open ({exc})",
                reason="ambiguous",
            ) from exc
        name = "?"
        try:
            name = proc.info.get("name") or proc.name() or "?"
        except Exception:  # noqa: BLE001
            name = "?"
        for opened in files:
            opened_path = getattr(opened, "path", "") or ""
            if not opened_path:
                continue
            try:
                resolved = str(Path(opened_path).resolve())
            except OSError:
                resolved = opened_path
            if opened_path in targets or resolved in targets:
                holders[proc.pid] = name
                break
    if inspected == 0 and denied:
        raise ConsistentReadError(
            "could not inspect open files of any process",
            reason="ambiguous",
        )
    return list(holders.items())


def _open_file_holders(paths: list[Path]) -> list[tuple[int, str]]:
    existing = [path for path in paths if path.exists()]
    if not existing:
        return []
    if shutil.which("lsof"):
        return _holders_from_lsof(existing)
    via_proc = _holders_from_proc(existing)
    if via_proc is not None:
        return via_proc
    return _holders_from_psutil(existing)


def _require_closed(path: Path) -> None:
    """Refuse when digiKam is visible, a file is open, or that cannot be shown.

    An empty result is evidence from this computer only. It is not proof that
    no writer exists.
    """
    digikam, error = _running_digikam()
    if error:
        raise ConsistentReadError(
            "Refusing to read because the process list could not be checked: "
            f"{error}. Close digiKam and retry once the check can run. "
            "Nothing was written, and no journal was removed.",
            reason="ambiguous",
        )
    if digikam:
        listed = ", ".join(f"{name} (pid {pid})" for pid, name in digikam)
        raise ConsistentReadError(
            f"digiKam is running: {listed}. Quit it completely and retry. "
            "Seeing no process is not a guarantee that no other writer exists. "
            "Nothing was written, and no journal was removed.",
            reason="writer_active",
        )
    holders = _open_file_holders(_catalog_sidecars(path))
    if holders:
        listed = ", ".join(f"{name} (pid {pid})" for pid, name in holders)
        raise ConsistentReadError(
            f"a process has the catalog open: {listed}. Close it and retry. "
            "This check does not prove that no other writer exists. "
            "Nothing was written, and no journal was removed.",
            reason="writer_active",
        )


def open_consistent_readonly(
    db_path: str | os.PathLike[str],
    *,
    require_closed: bool = False,
) -> SnapshotConnection:
    """Return a ``query_only`` connection to a consistent committed snapshot.

    ``require_closed`` refuses a visible digiKam process or any process that
    has the database files open, and refuses when that check cannot be made.
    It does not claim those checks see every possible writer.
    """
    path = Path(db_path).resolve()
    if not path.is_file():
        raise ConsistentReadError(f"database not found: {path}", reason="missing")
    for attempt in range(_ATTEMPTS):
        if require_closed:
            _require_closed(path)
        try:
            conn = _snapshot(path)
        except _Unstable:
            time.sleep(0.02 * (attempt + 1))
            continue
        if require_closed:
            try:
                _require_closed(path)
            except ConsistentReadError:
                conn.close()
                raise
        return conn
    raise ConsistentReadError(
        "the database files changed during the copy, so the snapshot was discarded. "
        "Matching fingerprints only show that the bytes stayed the same between reads; "
        "they do not prove that no writer exists. "
        "Nothing was written beside the source, and no journal was removed.",
        reason="busy",
    )


def _fingerprint(path: Path) -> tuple[int, bytes] | None:
    try:
        handle = path.open("rb")
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise ConsistentReadError(
            f"reading {path.name} failed: {exc}", reason="interrupted") from exc
    digest = hashlib.sha256()
    size = 0
    try:
        while True:
            chunk = handle.read(_CHUNK)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    except OSError as exc:
        raise ConsistentReadError(
            f"reading {path.name} failed: {exc}", reason="interrupted") from exc
    finally:
        handle.close()
    return size, digest.digest()


def _stable(path: Path) -> tuple[int, bytes] | None:
    first = _fingerprint(path)
    second = _fingerprint(path)
    if first != second:
        raise _Unstable()
    return first


def _header(path: Path) -> bytes:
    try:
        with path.open("rb") as handle:
            blob = handle.read(100)
    except OSError as exc:
        raise ConsistentReadError(
            f"reading {path.name} failed: {exc}", reason="interrupted") from exc
    if len(blob) < 20 or not blob.startswith(b"SQLite format 3\x00"):
        raise ConsistentReadError(
            f"{path.name} is not a SQLite database", reason="invalid")
    return blob


def _copy_verified(src: Path, dest: Path, expected: tuple[int, bytes]) -> None:
    digest = hashlib.sha256()
    size = 0
    try:
        with src.open("rb") as incoming, dest.open("wb") as outgoing:
            while True:
                chunk = incoming.read(_CHUNK)
                if not chunk:
                    break
                digest.update(chunk)
                size += len(chunk)
                outgoing.write(chunk)
    except OSError as exc:
        raise ConsistentReadError(
            f"reading {src.name} failed: {exc}", reason="interrupted") from exc
    if (size, digest.digest()) != expected:
        raise _Unstable()
    if _fingerprint(src) != expected:
        raise _Unstable()


def _wal_frames(fingerprint: tuple[int, bytes] | None) -> tuple[int, bytes] | None:
    """Return a WAL fingerprint that can contain frames.

    The WAL header is 32 bytes (SQLite file format, section 4.1). A missing
    file and a zero-byte file both have no header and no frames. Opening a
    WAL database creates the zero-byte file before any header is written, and
    a connection that then closes can leave that file and its ``-shm`` index
    in place. Committed pages are in the main database. A non-empty file
    shorter than the header is a torn journal and is not represented here.
    """
    if fingerprint is None or fingerprint[0] == 0:
        return None
    return fingerprint


def _refuse_inconsistent_companions(path: Path, version: int, wal: Path, journal: Path, shm: Path) -> None:
    wal_there = wal.exists()
    shm_there = shm.exists()
    journal_there = journal.exists()
    if version == 2 and shm_there and not wal_there:
        raise ConsistentReadError(
            "the WAL journal is missing while its shared-memory file is present. "
            "Committed frames may exist only in that journal. Close the program "
            "that has the database open. This reader leaves -wal and -shm files in place.",
            reason="journal_missing",
        )
    if version == 2 and journal_there:
        raise ConsistentReadError(
            "a WAL database also has a rollback journal; the read was refused",
            reason="invalid",
        )
    if version != 2 and wal_there:
        raise ConsistentReadError(
            "the database header is not WAL but a -wal file is present",
            reason="invalid",
        )
    if version != 2 and journal_there:
        raise ConsistentReadError(
            "a rollback journal is present; a transaction is uncommitted or was interrupted",
            reason="busy",
        )
    if version not in (1, 2):
        raise ConsistentReadError(
            f"unsupported SQLite file format version {version}", reason="invalid")


def _snapshot(path: Path) -> SnapshotConnection:
    header = _header(path)
    version = header[18]
    wal = Path(str(path) + "-wal")
    shm = Path(str(path) + "-shm")
    journal = Path(str(path) + "-journal")
    _refuse_inconsistent_companions(path, version, wal, journal, shm)

    db_fp = _stable(path)
    if db_fp is None:
        raise _Unstable()
    wal_fp = _stable(wal) if version == 2 and wal.exists() else None
    if version == 2 and wal.exists() and wal_fp is None:
        raise _Unstable()
    frames = _wal_frames(wal_fp)
    if frames is not None and frames[0] < 32:
        raise ConsistentReadError(
            "the WAL journal is truncated", reason="invalid")

    if _header(path)[18] != version:
        raise _Unstable()
    _refuse_inconsistent_companions(path, version, wal, journal, shm)

    tmp = Path(tempfile.mkdtemp(prefix="facet-sqlite-read-"))
    conn: SnapshotConnection | None = None
    try:
        dest = tmp / path.name
        _copy_verified(path, dest, db_fp)
        if frames is not None:
            wal_dest = tmp / (path.name + "-wal")
            _copy_verified(wal, wal_dest, frames)
            with wal_dest.open("rb") as handle:
                magic = int.from_bytes(handle.read(4), "big")
            if magic not in _WAL_MAGIC:
                raise ConsistentReadError(
                    "the WAL journal is not a SQLite journal", reason="invalid")
        if _fingerprint(path) != db_fp or _wal_frames(_fingerprint(wal)) != frames:
            raise _Unstable()
        if version != 2 and journal.exists():
            raise _Unstable()
        if version != 2 and wal.exists():
            raise _Unstable()
        if version == 2 and shm.exists() and not wal.exists():
            raise ConsistentReadError(
                "the WAL journal disappeared while it was being read",
                reason="journal_missing",
            )

        uri = dest.resolve().as_uri() + "?mode=ro"
        conn = sqlite3.connect(uri, uri=True, factory=SnapshotConnection)
        conn._snapshot_dir = str(tmp)
        conn.execute("PRAGMA query_only=1")
        row = conn.execute("PRAGMA quick_check").fetchone()
        if row is None or row[0] != "ok":
            raise ConsistentReadError(
                "the snapshot failed PRAGMA quick_check", reason="invalid")
        return conn
    except _Unstable:
        if conn is not None:
            conn.close()
        else:
            shutil.rmtree(tmp, ignore_errors=True)
        raise
    except ConsistentReadError:
        if conn is not None:
            conn.close()
        else:
            shutil.rmtree(tmp, ignore_errors=True)
        raise
    except sqlite3.Error as exc:
        if conn is not None:
            conn.close()
        else:
            shutil.rmtree(tmp, ignore_errors=True)
        raise ConsistentReadError(
            f"SQLite could not read the snapshot: {exc}", reason="invalid") from exc
    except Exception:
        if conn is not None:
            conn.close()
        else:
            shutil.rmtree(tmp, ignore_errors=True)
        raise
