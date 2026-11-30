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
changes the source journal mode. A private copy is accepted only when the
source bytes stay identical across the copy. SQLite then opens that copy,
applies committed WAL frames, and ignores frames of a transaction that has
not committed. If the source keeps changing, the read fails with
``reason="busy"`` instead of returning a partial database.
"""

from __future__ import annotations

import hashlib
import os
import shutil
import sqlite3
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


def open_consistent_readonly(db_path: str | os.PathLike[str]) -> SnapshotConnection:
    """Return a ``query_only`` connection to a consistent committed snapshot."""
    path = Path(db_path).resolve()
    if not path.is_file():
        raise ConsistentReadError(f"database not found: {path}", reason="missing")
    for attempt in range(_ATTEMPTS):
        try:
            return _snapshot(path)
        except _Unstable:
            time.sleep(0.02 * (attempt + 1))
    raise ConsistentReadError(
        "the database changed while it was read; a writer is active. "
        "Pause or close that program and retry. Nothing was written to the source.",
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


def _refuse_inconsistent_companions(path: Path, version: int, wal: Path, journal: Path, shm: Path) -> None:
    wal_there = wal.exists()
    shm_there = shm.exists()
    journal_there = journal.exists()
    if version == 2 and shm_there and not wal_there:
        raise ConsistentReadError(
            "the WAL journal is missing while its shared-memory file is present. "
            "Committed frames may exist only in that journal. Close the program "
            "that has the database open. This reader does not delete -wal or -shm files.",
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
    if wal_fp is not None and wal_fp[0] < 32:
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
        if wal_fp is not None:
            wal_dest = tmp / (path.name + "-wal")
            _copy_verified(wal, wal_dest, wal_fp)
            with wal_dest.open("rb") as handle:
                magic = int.from_bytes(handle.read(4), "big")
            if magic not in _WAL_MAGIC:
                raise ConsistentReadError(
                    "the WAL journal is not a SQLite journal", reason="invalid")
        if _fingerprint(path) != db_fp or _fingerprint(wal) != wal_fp:
            raise _Unstable()
        if version != 2 and journal.exists():
            raise _Unstable()
        if version == 2 and shm.exists() and not wal.exists():
            raise ConsistentReadError(
                "the WAL journal disappeared while it was being read",
                reason="journal_missing",
            )
        if (version == 2 and wal.exists()) != (wal_fp is not None):
            raise _Unstable()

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
