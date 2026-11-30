"""WAL-safe digiKam catalog reads. Temporary databases only; the source directory stays unchanged."""

from __future__ import annotations

import hashlib
import os
import sqlite3
import stat
import tempfile
import threading
import time
from pathlib import Path

import pytest

from db.schema import init_database
from processing.digikam_import import import_digikam_tags
from processing.sqlite_readonly import (
    ConsistentReadError,
    _Unstable,
    open_consistent_readonly,
)


def _files(directory: Path) -> dict[str, str]:
    found = {}
    for path in directory.iterdir():
        if path.is_file():
            found[path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
    return found


def _leftovers() -> set[Path]:
    return set(Path(tempfile.gettempdir()).glob("facet-sqlite-read-*"))


def _make_table(path: Path, *, journal: str) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path)
    conn.execute(f"PRAGMA journal_mode={journal}")
    conn.execute("PRAGMA wal_autocheckpoint=0")
    conn.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")
    return conn


def _read_values(path: Path) -> list[str]:
    with open_consistent_readonly(path) as conn:
        return [row[0] for row in conn.execute("SELECT v FROM t ORDER BY id")]


def test_rollback_database_reads_without_creating_source_files(tmp_path: Path):
    directory = tmp_path / "classic"
    db = directory / "catalog.db"
    conn = _make_table(db, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('classic')")
    conn.commit()
    conn.close()
    before = _files(directory)
    assert _read_values(db) == ["classic"]
    assert _files(directory) == before
    assert not (directory / "catalog.db-wal").exists()
    assert not (directory / "catalog.db-shm").exists()


def test_checkpointed_wal_reads_committed_rows_and_leaves_no_sidecars(tmp_path: Path):
    directory = tmp_path / "closed"
    db = directory / "catalog.db"
    conn = _make_table(db, journal="WAL")
    conn.execute("INSERT INTO t(v) VALUES ('checkpointed')")
    conn.commit()
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.close()
    assert not (db.parent / (db.name + "-wal")).exists()
    assert not (db.parent / (db.name + "-shm")).exists()
    before = _files(directory)
    assert db.read_bytes()[18] == 2
    assert _read_values(db) == ["checkpointed"]
    assert _files(directory) == before
    assert db.read_bytes()[18] == 2


def test_open_wal_sees_a_commit_that_is_only_in_the_journal(tmp_path: Path):
    directory = tmp_path / "held"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('only-wal')")
    holder.commit()
    wal = Path(str(db) + "-wal")
    try:
        assert db.stat().st_size == 4096
        assert wal.stat().st_size > 32
        before = _files(directory)
        assert _read_values(db) == ["only-wal"]
        assert _files(directory) == before
        assert db.stat().st_size == 4096
    finally:
        holder.close()


def test_uncommitted_wal_frames_are_not_visible(tmp_path: Path):
    directory = tmp_path / "open-tx"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('committed')")
    holder.commit()
    holder.execute("BEGIN")
    holder.execute("INSERT INTO t(v) VALUES (?)", ("U" * 200_000,))
    try:
        before = _files(directory)
        assert _read_values(db) == ["committed"]
        assert _files(directory) == before
    finally:
        holder.rollback()
        holder.close()


def test_concurrent_writer_is_not_confused_with_the_reader(tmp_path: Path):
    directory = tmp_path / "live"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(id, v) VALUES (1, 'seed')")
    holder.commit()
    idle = _files(directory)
    assert _read_values(db) == ["seed"]
    assert _files(directory) == idle

    stop = threading.Event()
    committed: list[int] = []
    errors: list[BaseException] = []

    def writer() -> None:
        try:
            conn = sqlite3.connect(db)
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA wal_autocheckpoint=0")
            number = 1
            while not stop.is_set():
                number += 1
                conn.execute("INSERT INTO t(id, v) VALUES (?, 'row')", (number,))
                conn.commit()
                committed.append(number)
            conn.close()
        except BaseException as exc:  # noqa: BLE001 — the test must see a writer crash
            errors.append(exc)

    thread = threading.Thread(target=writer)
    thread.start()
    time.sleep(0.05)
    names_during = {path.name for path in directory.iterdir()}
    try:
        try:
            with open_consistent_readonly(db) as conn:
                ids = [row[0] for row in conn.execute("SELECT id FROM t ORDER BY id")]
        except ConsistentReadError as exc:
            assert exc.reason == "busy"
            ids = None
        assert not errors
        assert names_during <= {"catalog.db", "catalog.db-wal", "catalog.db-shm"}
        assert {path.name for path in directory.iterdir()} <= names_during | {
            "catalog.db", "catalog.db-wal", "catalog.db-shm"}
        if ids is not None:
            assert ids == list(range(1, ids[-1] + 1))
            assert ids[0] == 1
    finally:
        stop.set()
        thread.join(timeout=5)
        holder.close()
    assert not thread.is_alive()
    assert not errors
    if ids is not None:
        limit = max(committed) if committed else 1
        assert ids[-1] <= limit


def test_source_directory_need_not_be_writable(tmp_path: Path):
    directory = tmp_path / "readonly-dir"
    db = directory / "catalog.db"
    conn = _make_table(db, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('readable')")
    conn.commit()
    conn.close()
    before = _files(directory)
    os.chmod(directory, 0o555)
    try:
        assert not os.access(directory, os.W_OK)
        assert _read_values(db) == ["readable"]
        assert _files(directory) == before
    finally:
        os.chmod(directory, 0o755)


def test_unreadable_file_and_missing_journal_fail_explicitly(tmp_path: Path):
    blocked = tmp_path / "blocked.db"
    conn = _make_table(blocked, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('hidden')")
    conn.commit()
    conn.close()
    os.chmod(blocked, 0)
    try:
        with pytest.raises(ConsistentReadError) as denied:
            open_consistent_readonly(blocked)
        assert denied.value.reason == "interrupted"
    finally:
        os.chmod(blocked, stat.S_IRUSR | stat.S_IWUSR)

    directory = tmp_path / "missing-wal"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('needs-journal')")
    holder.commit()
    wal = Path(str(db) + "-wal")
    shm = Path(str(db) + "-shm")
    assert shm.exists()
    wal.unlink()
    before = _files(directory)
    try:
        with pytest.raises(ConsistentReadError) as missing:
            open_consistent_readonly(db)
        assert missing.value.reason == "journal_missing"
        assert _files(directory) == before
        assert shm.exists()
    finally:
        holder.close()


def test_truncated_journal_is_not_an_empty_catalog(tmp_path: Path):
    db = tmp_path / "torn.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('kept')")
    holder.commit()
    wal = Path(str(db) + "-wal")
    wal.write_bytes(b"truncated")
    before = _leftovers()
    try:
        with pytest.raises(ConsistentReadError) as torn:
            open_consistent_readonly(db)
        assert torn.value.reason == "invalid"
        assert _leftovers() == before
    finally:
        holder.close()


def test_paths_with_spaces_and_accents(tmp_path: Path):
    directory = tmp_path / "Librairie été" / "mes photos"
    db = directory / "digikam4.db"
    conn = _make_table(db, journal="WAL")
    conn.execute("INSERT INTO t(v) VALUES ('façade')")
    conn.commit()
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.close()
    before = _files(directory)
    assert _read_values(db) == ["façade"]
    assert _files(directory) == before


def test_unstable_source_fails_instead_of_returning_rows(tmp_path: Path, monkeypatch):
    db = tmp_path / "moving.db"
    conn = _make_table(db, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('row')")
    conn.commit()
    conn.close()
    before = _files(tmp_path)

    def _never_stable(path: Path):
        raise _Unstable()

    monkeypatch.setattr("processing.sqlite_readonly._stable", _never_stable)
    with pytest.raises(ConsistentReadError) as busy:
        open_consistent_readonly(db)
    assert busy.value.reason == "busy"
    assert _files(tmp_path) == before


def _digikam(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE Tags (id INTEGER PRIMARY KEY, pid INTEGER, name TEXT);
        CREATE TABLE AlbumRoots (id INTEGER PRIMARY KEY, specificPath TEXT);
        CREATE TABLE Albums (id INTEGER PRIMARY KEY, albumRoot INTEGER, relativePath TEXT);
        CREATE TABLE Images (id INTEGER PRIMARY KEY, album INTEGER, name TEXT);
        CREATE TABLE ImageTags (imageid INTEGER, tagid INTEGER);
        INSERT INTO Tags(id, pid, name) VALUES (1, 0, 'Architecture');
        INSERT INTO AlbumRoots(id, specificPath) VALUES (1, '/Photos/TestVol');
        INSERT INTO Albums(id, albumRoot, relativePath) VALUES (1, 1, '2026');
        INSERT INTO Images(id, album, name) VALUES (1, 1, 'img.jpg');
        INSERT INTO ImageTags(imageid, tagid) VALUES (1, 1);
        """
    )
    conn.commit()
    conn.close()


def test_incomplete_catalog_read_does_not_plan_removal(tmp_path: Path, monkeypatch):
    facet_db = tmp_path / "facet.db"
    init_database(facet_db)
    photo = str(tmp_path / "photos" / "2026" / "img.jpg")
    Path(photo).parent.mkdir(parents=True)
    facet = sqlite3.connect(facet_db)
    facet.execute(
        "INSERT INTO photos(path, filename, tags) VALUES (?,?,?)",
        (photo, "img.jpg", "architecture"),
    )
    facet.commit()
    dk = tmp_path / "digikam4.db"
    _digikam(dk)
    prefix = {"/Photos/TestVol": str(tmp_path / "photos")}
    applied = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False,
    )
    assert applied["added"] == 1
    before = facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]

    def _boom(*_args, **_kwargs):
        raise sqlite3.OperationalError("read interrupted")

    monkeypatch.setattr("processing.digikam_import.read_digikam_assignments", _boom)
    failed = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False, reconcile=True,
    )
    assert failed["error"] == "catalog_read_failed"
    assert "would_remove" not in failed
    assert facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == before
    tags = facet.execute("SELECT tags FROM photos").fetchone()[0]
    assert tags == "architecture"
    facet.close()


def test_missing_journal_does_not_reconcile_away_assignments(tmp_path: Path):
    facet_db = tmp_path / "facet.db"
    init_database(facet_db)
    photo = str(tmp_path / "photos" / "2026" / "img.jpg")
    Path(photo).parent.mkdir(parents=True)
    facet = sqlite3.connect(facet_db)
    facet.execute(
        "INSERT INTO photos(path, filename, tags) VALUES (?,?,?)",
        (photo, "img.jpg", "architecture"),
    )
    facet.commit()
    dk = tmp_path / "live" / "digikam4.db"
    _digikam(dk)
    prefix = {"/Photos/TestVol": str(tmp_path / "photos")}
    assert import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False,
    )["added"] == 1
    before = facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]

    holder = sqlite3.connect(dk)
    holder.execute("PRAGMA journal_mode=WAL")
    holder.execute("PRAGMA wal_autocheckpoint=0")
    holder.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 1)")
    holder.commit()
    wal = Path(str(dk) + "-wal")
    assert wal.exists()
    wal.unlink()
    source_before = _files(dk.parent)
    try:
        failed = import_digikam_tags(
            facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
            root_prefix_map=prefix, dry_run=True, reconcile=True,
        )
        assert failed["error"] == "catalog_unavailable"
        assert failed["reason"] == "journal_missing"
        assert "would_remove" not in failed
        assert facet.execute(
            "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == before
        assert _files(dk.parent) == source_before
    finally:
        holder.close()
        facet.close()
