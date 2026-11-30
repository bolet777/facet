"""WAL-safe digiKam catalog reads. Temporary databases only; the source directory stays unchanged."""

from __future__ import annotations

import hashlib
import os
import sqlite3
import stat
import sys
import tempfile
from pathlib import Path

import pytest

from db.digikam import DigiKamCatalogError
from db.schema import init_database
from processing.digikam_import import import_digikam_tags, open_digikam_catalog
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


def _track_snapshots(monkeypatch) -> list[str]:
    """Record snapshot directories this process creates.

    A global glob of the temp directory races with the other xdist workers,
    which create and remove ``facet-sqlite-read-*`` directories of their own.
    """
    created: list[str] = []
    real = tempfile.mkdtemp

    def tracking(*args, **kwargs):
        path = real(*args, **kwargs)
        prefix = kwargs.get("prefix", args[1] if len(args) > 1 else None)
        if isinstance(prefix, str) and prefix.startswith("facet-sqlite-read-"):
            created.append(path)
        return path

    monkeypatch.setattr("processing.sqlite_readonly.tempfile.mkdtemp", tracking)
    return created


def _assert_snapshots_removed(created: list[str]) -> None:
    lingering = [path for path in created if Path(path).exists()]
    assert lingering == []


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


def _no_deletion_proposal(message: str) -> None:
    lowered = message.lower()
    for phrase in (
        "delete the",
        "remove the journal",
        "remove the -wal",
        "unlink the",
        "rm -",
    ):
        assert phrase not in lowered


def _restore_pair(db: Path, db_bytes: bytes, wal_bytes: bytes) -> None:
    db.write_bytes(db_bytes)
    wal = Path(str(db) + "-wal")
    wal.write_bytes(wal_bytes)
    shm = Path(str(db) + "-shm")
    if shm.exists():
        shm.unlink()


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


def test_residual_wal_commit_is_visible_after_the_writer_closes(tmp_path: Path):
    directory = tmp_path / "residual"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('only-wal')")
    holder.commit()
    wal = Path(str(db) + "-wal")
    db_bytes = db.read_bytes()
    wal_bytes = wal.read_bytes()
    assert len(db_bytes) == 4096
    assert len(wal_bytes) > 32
    holder.close()
    _restore_pair(db, db_bytes, wal_bytes)
    before = _files(directory)
    assert _read_values(db) == ["only-wal"]
    assert _files(directory) == before
    assert db.read_bytes() == db_bytes
    assert wal.read_bytes() == wal_bytes


def _empty_wal_leftover(db: Path) -> tuple[Path, Path]:
    """Return the zero-byte WAL and 32 KiB index a clean close can leave.

    SQLite 3.51 leaves both files after ``backup()`` and ``close()``. A build
    that deletes them is put back into that same state: an empty WAL has no
    header and no frames, and the index beside it is the transient ``-shm``.
    """
    wal = Path(str(db) + "-wal")
    shm = Path(str(db) + "-shm")
    if wal.exists() and wal.stat().st_size != 0:
        raise AssertionError("the backup left a non-empty WAL")
    if not wal.exists():
        wal.write_bytes(b"")
    if not shm.exists():
        shm.write_bytes(bytes(32768))
    return wal, shm


def test_sqlite_backup_empty_wal_and_shm_can_be_previewed(tmp_path: Path):
    directory = tmp_path / "library"
    directory.mkdir()
    db = directory / "library.db"
    conn = sqlite3.connect(db)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("CREATE TABLE t(v TEXT)")
    conn.execute("INSERT INTO t(v) VALUES ('kept')")
    conn.commit()
    conn.close()
    source = sqlite3.connect(db)
    backup = sqlite3.connect(directory / "library-backup.db")
    try:
        source.backup(backup)
    finally:
        backup.close()
        source.close()
    wal, shm = _empty_wal_leftover(db)
    before = _files(directory)
    assert wal.stat().st_size == 0
    assert shm.stat().st_size >= 32768
    with open_consistent_readonly(db) as opened:
        assert [row[0] for row in opened.execute("SELECT v FROM t")] == ["kept"]
    with open_consistent_readonly(db, require_closed=True) as opened:
        assert [row[0] for row in opened.execute("SELECT v FROM t")] == ["kept"]
    assert _files(directory) == before
    assert wal.read_bytes() == b""


def test_short_nonempty_wal_is_still_truncated(tmp_path: Path, monkeypatch):
    db = tmp_path / "torn.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('kept')")
    holder.commit()
    holder.close()
    wal = Path(str(db) + "-wal")
    wal.write_bytes(b"x" * 31)
    created = _track_snapshots(monkeypatch)
    before = _files(tmp_path)
    with pytest.raises(ConsistentReadError) as torn:
        open_consistent_readonly(db)
    assert torn.value.reason == "invalid"
    _no_deletion_proposal(str(torn.value))
    assert wal.read_bytes() == b"x" * 31
    assert _files(tmp_path) == before
    _assert_snapshots_removed(created)


def test_residual_uncommitted_wal_frames_are_not_visible(tmp_path: Path):
    directory = tmp_path / "residual-open-tx"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('committed')")
    holder.commit()
    holder.execute("BEGIN")
    holder.execute("INSERT INTO t(v) VALUES (?)", ("U" * 200_000,))
    db_bytes = db.read_bytes()
    wal_bytes = Path(str(db) + "-wal").read_bytes()
    holder.rollback()
    holder.close()
    _restore_pair(db, db_bytes, wal_bytes)
    before = _files(directory)
    assert _read_values(db) == ["committed"]
    assert _files(directory) == before


def test_open_connection_is_refused_instead_of_read(tmp_path: Path):
    directory = tmp_path / "live"
    db = directory / "digikam4.db"
    _digikam(db)
    image = directory / "frame.jpg"
    image.write_bytes(b"jpeg-bytes")
    holder = sqlite3.connect(db)
    holder.execute("BEGIN")
    before = _files(directory)
    try:
        with pytest.raises(DigiKamCatalogError) as refused:
            open_digikam_catalog(db)
        assert refused.value.reason == "writer_active"
        _no_deletion_proposal(str(refused.value))
        assert _files(directory) == before
        assert image.read_bytes() == b"jpeg-bytes"
    finally:
        holder.close()


def test_source_directory_need_not_be_writable(tmp_path: Path):
    directory = tmp_path / "readonly-dir"
    db = directory / "catalog.db"
    conn = _make_table(db, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('readable')")
    conn.commit()
    conn.close()
    before = _files(directory)
    if sys.platform == "win32":
        # Directory mode bits do not remove the owner's write access on Windows.
        assert _read_values(db) == ["readable"]
        assert _files(directory) == before
        return
    os.chmod(directory, 0o555)
    try:
        assert not os.access(directory, os.W_OK)
        assert _read_values(db) == ["readable"]
        assert _files(directory) == before
    finally:
        os.chmod(directory, 0o755)


def test_unreadable_file_and_missing_journal_fail_explicitly(tmp_path: Path):
    if sys.platform != "win32":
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
            _no_deletion_proposal(str(denied.value))
        finally:
            os.chmod(blocked, stat.S_IRUSR | stat.S_IWUSR)

    directory = tmp_path / "missing-wal"
    db = directory / "catalog.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('needs-journal')")
    holder.commit()
    shm = Path(str(db) + "-shm")
    assert shm.exists()
    shm_bytes = shm.read_bytes()
    holder.close()
    wal = Path(str(db) + "-wal")
    if wal.exists():
        wal.unlink()
    shm.write_bytes(shm_bytes)
    before = _files(directory)
    with pytest.raises(ConsistentReadError) as missing:
        open_consistent_readonly(db)
    assert missing.value.reason == "journal_missing"
    _no_deletion_proposal(str(missing.value))
    assert _files(directory) == before
    assert shm.read_bytes() == shm_bytes


def test_permission_error_does_not_propose_deletion(tmp_path: Path, monkeypatch):
    blocked = tmp_path / "blocked.db"
    conn = _make_table(blocked, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('hidden')")
    conn.commit()
    conn.close()
    before = _files(tmp_path)
    real_open = Path.open

    def _deny(self, mode="r", *args, **kwargs):
        if Path(self).name == blocked.name:
            raise PermissionError("denied")
        return real_open(self, mode, *args, **kwargs)

    monkeypatch.setattr(Path, "open", _deny)
    with pytest.raises(ConsistentReadError) as denied:
        open_consistent_readonly(blocked)
    assert denied.value.reason == "interrupted"
    _no_deletion_proposal(str(denied.value))
    monkeypatch.undo()
    assert _files(tmp_path) == before


def test_truncated_journal_is_not_an_empty_catalog(tmp_path: Path, monkeypatch):
    db = tmp_path / "torn.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('kept')")
    holder.commit()
    holder.close()
    wal = Path(str(db) + "-wal")
    wal.write_bytes(b"truncated")
    created = _track_snapshots(monkeypatch)
    with pytest.raises(ConsistentReadError) as torn:
        open_consistent_readonly(db)
    assert torn.value.reason == "invalid"
    _assert_snapshots_removed(created)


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
    holder.execute("BEGIN")
    try:
        refused = import_digikam_tags(
            facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
            root_prefix_map=prefix, dry_run=True, reconcile=True,
        )
        assert refused["error"] == "catalog_unavailable"
        assert refused["reason"] == "writer_active"
        assert "would_remove" not in refused
        _no_deletion_proposal(refused["message"])
        assert facet.execute(
            "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == before
    finally:
        holder.close()

    closed = sqlite3.connect(dk)
    closed.execute("PRAGMA journal_mode=WAL")
    closed.execute("PRAGMA wal_autocheckpoint=0")
    closed.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 1)")
    closed.commit()
    closed.close()
    wal = Path(str(dk) + "-wal")
    if wal.exists():
        wal.unlink()
    shm = Path(str(dk) + "-shm")
    shm.write_bytes(b"leftover-index")
    source_before = _files(dk.parent)
    failed = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=True, reconcile=True,
    )
    assert failed["error"] == "catalog_unavailable"
    assert failed["reason"] == "journal_missing"
    assert "would_remove" not in failed
    _no_deletion_proposal(failed["message"])
    assert facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == before
    assert _files(dk.parent) == source_before
    assert shm.read_bytes() == b"leftover-index"
    facet.close()


def test_closed_classic_and_checkpointed_wal_catalogs_can_be_read(tmp_path: Path):
    classic = tmp_path / "classic" / "digikam4.db"
    _digikam(classic)
    image = classic.parent / "keep.jpg"
    image.write_bytes(b"classic-photo")
    before = _files(classic.parent)
    with open_digikam_catalog(classic) as conn:
        assert conn.execute("SELECT name FROM Tags").fetchone()[0] == "Architecture"
    assert _files(classic.parent) == before

    wal_dir = tmp_path / "wal"
    wal_db = wal_dir / "digikam4.db"
    _digikam(wal_db)
    conn = sqlite3.connect(wal_db)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.close()
    assert not Path(str(wal_db) + "-wal").exists()
    assert wal_db.read_bytes()[18] == 2
    before_wal = _files(wal_dir)
    with open_digikam_catalog(wal_db) as conn:
        assert conn.execute("SELECT name FROM Tags").fetchone()[0] == "Architecture"
    assert _files(wal_dir) == before_wal
    assert wal_db.read_bytes()[18] == 2


def test_closed_residual_wal_digikam_catalog_keeps_the_journal(tmp_path: Path):
    directory = tmp_path / "held-wal"
    db = directory / "digikam4.db"
    db.parent.mkdir(parents=True)
    conn = sqlite3.connect(db)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA wal_autocheckpoint=0")
    conn.executescript(
        """
        CREATE TABLE Tags (id INTEGER PRIMARY KEY, pid INTEGER, name TEXT);
        CREATE TABLE AlbumRoots (id INTEGER PRIMARY KEY, specificPath TEXT);
        CREATE TABLE Albums (id INTEGER PRIMARY KEY, albumRoot INTEGER, relativePath TEXT);
        CREATE TABLE Images (id INTEGER PRIMARY KEY, album INTEGER, name TEXT);
        CREATE TABLE ImageTags (imageid INTEGER, tagid INTEGER);
        INSERT INTO Tags(id, pid, name) VALUES (1, 0, 'People');
        INSERT INTO AlbumRoots(id, specificPath) VALUES (1, '/Photos/TestVol');
        INSERT INTO Albums(id, albumRoot, relativePath) VALUES (1, 1, '2026');
        INSERT INTO Images(id, album, name) VALUES (1, 1, 'img.jpg');
        INSERT INTO ImageTags(imageid, tagid) VALUES (1, 1);
        """
    )
    conn.commit()
    wal = Path(str(db) + "-wal")
    db_bytes = db.read_bytes()
    wal_bytes = wal.read_bytes()
    conn.close()
    _restore_pair(db, db_bytes, wal_bytes)
    before = _files(directory)
    with open_digikam_catalog(db) as opened:
        assert opened.execute("SELECT name FROM Tags").fetchone()[0] == "People"
    assert _files(directory) == before
    assert wal.read_bytes() == wal_bytes


def test_invalid_journal_on_a_closed_catalog_is_not_a_deletion_prompt(tmp_path: Path, monkeypatch):
    db = tmp_path / "torn.db"
    holder = _make_table(db, journal="WAL")
    holder.execute("INSERT INTO t(v) VALUES ('kept')")
    holder.commit()
    holder.close()
    wal = Path(str(db) + "-wal")
    wal.write_bytes(b"truncated")
    before = _files(tmp_path)
    created = _track_snapshots(monkeypatch)
    with pytest.raises(ConsistentReadError) as torn:
        open_consistent_readonly(db, require_closed=True)
    assert torn.value.reason == "invalid"
    _no_deletion_proposal(str(torn.value))
    assert wal.read_bytes() == b"truncated"
    assert _files(tmp_path) == before
    _assert_snapshots_removed(created)


def test_digikam_process_and_uncheckable_state_are_refused(tmp_path: Path, monkeypatch):
    db = tmp_path / "digikam4.db"
    _digikam(db)
    before = _files(tmp_path)
    monkeypatch.setattr(
        "processing.sqlite_readonly._running_digikam",
        lambda: ([(42, "digikam")], None),
    )
    with pytest.raises(DigiKamCatalogError) as running:
        open_digikam_catalog(db)
    assert running.value.reason == "writer_active"
    _no_deletion_proposal(str(running.value))
    assert _files(tmp_path) == before

    monkeypatch.setattr(
        "processing.sqlite_readonly._running_digikam",
        lambda: ([], None),
    )

    def _ambiguous(_paths):
        raise ConsistentReadError("lsof failed: permission denied", reason="ambiguous")

    monkeypatch.setattr("processing.sqlite_readonly._open_file_holders", _ambiguous)
    with pytest.raises(DigiKamCatalogError) as unclear:
        open_digikam_catalog(db)
    assert unclear.value.reason == "ambiguous"
    _no_deletion_proposal(str(unclear.value))
    assert "would_remove" not in str(unclear.value)
    assert _files(tmp_path) == before


def test_change_during_copy_is_retried_or_refused_without_a_partial_result(tmp_path: Path, monkeypatch):
    db = tmp_path / "moving.db"
    conn = _make_table(db, journal="DELETE")
    conn.execute("INSERT INTO t(v) VALUES ('one')")
    conn.execute("INSERT INTO t(v) VALUES ('two')")
    conn.commit()
    conn.close()
    import processing.sqlite_readonly as reader

    real_copy = reader._copy_verified
    calls = {"n": 0}

    def _partial_then_real(src, dest, expected):
        calls["n"] += 1
        if calls["n"] == 1:
            dest.write_bytes(b"partial")
            raise _Unstable()
        return real_copy(src, dest, expected)

    monkeypatch.setattr(reader, "_copy_verified", _partial_then_real)
    created = _track_snapshots(monkeypatch)
    assert _read_values(db) == ["one", "two"]
    assert calls["n"] >= 2
    _assert_snapshots_removed(created)

    def _always_unstable(src, dest, expected):
        dest.write_bytes(b"partial")
        raise _Unstable()

    monkeypatch.setattr(reader, "_copy_verified", _always_unstable)
    with pytest.raises(ConsistentReadError) as busy:
        open_consistent_readonly(db)
    assert busy.value.reason == "busy"
    _no_deletion_proposal(str(busy.value))
    _assert_snapshots_removed(created)


def _facet_with_photo(tmp_path: Path, name: str = "img.jpg") -> tuple[sqlite3.Connection, Path, dict[str, str]]:
    facet_db = tmp_path / "facet.db"
    init_database(facet_db)
    photo = tmp_path / "photos" / "2026" / name
    photo.parent.mkdir(parents=True)
    photo.write_bytes(b"jpeg")
    facet = sqlite3.connect(facet_db)
    facet.execute(
        "INSERT INTO photos(path, filename, tags) VALUES (?,?,?)",
        (str(photo), name, "architecture,people"),
    )
    facet.commit()
    return facet, photo, {"/Photos/TestVol": str(tmp_path / "photos")}


def _tagged_catalog(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE Tags (id INTEGER PRIMARY KEY, pid INTEGER, name TEXT);
        CREATE TABLE TagProperties (tagid INTEGER, property TEXT, value TEXT);
        CREATE TABLE AlbumRoots (id INTEGER PRIMARY KEY, specificPath TEXT);
        CREATE TABLE Albums (id INTEGER PRIMARY KEY, albumRoot INTEGER, relativePath TEXT);
        CREATE TABLE Images (id INTEGER PRIMARY KEY, album INTEGER, name TEXT);
        CREATE TABLE ImageTags (imageid INTEGER, tagid INTEGER);
        INSERT INTO Tags(id, pid, name) VALUES
            (1, 0, '_Digikam_Internal_Tags_'),
            (2, 1, 'Scanned for Faces'),
            (3, 1, 'People'),
            (4, 3, 'Alice'),
            (5, 1, 'Architecture'),
            (10, 0, 'People'),
            (11, 10, 'Alice'),
            (12, 10, '_Digikam_Internal_Tags_'),
            (13, 0, 'Architecture'),
            (14, 13, 'Church'),
            (15, 0, 'internal notes');
        INSERT INTO TagProperties(tagid, property, value) VALUES
            (1, 'internalTag', '_Digikam_Internal_Tags_'),
            (2, 'internalTag', ''),
            (5, 'internalTag', NULL),
            (10, 'person', ''),
            (11, 'person', 'Alice'),
            (15, 'internalTags', 'not the marker');
        INSERT INTO AlbumRoots(id, specificPath) VALUES
            (1, '/Photos/TestVol'),
            (2, '/Photos/Unmapped');
        INSERT INTO Albums(id, albumRoot, relativePath) VALUES
            (1, 1, '2026'),
            (2, 2, 'elsewhere'),
            (3, 1, 'missing');
        INSERT INTO Images(id, album, name) VALUES
            (1, 1, 'img.jpg'),
            (2, 2, 'other.jpg'),
            (3, 3, 'absent.jpg');
        """
    )
    for tag_id in (1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15):
        conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, ?)", (tag_id,))
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (2, 13)")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (3, 13)")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (3, 14)")
    conn.commit()
    conn.close()


def test_internal_tags_are_excluded_and_user_homonyms_stay(tmp_path: Path):
    facet, photo, prefix = _facet_with_photo(tmp_path)
    dk = tmp_path / "digikam4.db"
    _tagged_catalog(dk)
    image = dk.parent / "untouched.jpg"
    image.write_bytes(b"source-image")
    catalog_names = ("digikam4.db", "digikam4.db-wal", "digikam4.db-shm", "untouched.jpg")
    before = {name: _files(dk.parent).get(name) for name in catalog_names}
    result = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=True,
    )
    assert "error" not in result
    kept = {
        entry["display_path"]
        for entry in result["entries"]
        if entry.get("change") == "add"
    }
    assert kept == {
        "People",
        "People|Alice",
        "People|_Digikam_Internal_Tags_",
        "Architecture",
        "Architecture|Church",
        "internal notes",
    }
    assert result["photos_with_useful_tag"] == 1
    assert result["importable_assignments"] == 6
    assert result["importable_tag_definitions"] == 6
    assert result["would_add"] == 6
    excluded = result["excluded_internal"]
    assert excluded["marker_table"] == "present"
    assert excluded["reasons"]["internal_property"]["tag_definitions"] == 3
    assert excluded["reasons"]["internal_descendant"]["tag_definitions"] == 2
    assert excluded["tag_definitions"] == 5
    assert excluded["in_facet_assignments"] == 5
    assert excluded["reasons"]["internal_descendant"]["in_facet_assignments"] == 2
    assert {tag["display_path"] for tag in excluded["tags"]} == {
        "_Digikam_Internal_Tags_",
        "_Digikam_Internal_Tags_|Scanned for Faces",
        "_Digikam_Internal_Tags_|People",
        "_Digikam_Internal_Tags_|People|Alice",
        "_Digikam_Internal_Tags_|Architecture",
    }
    reasons = {tag["display_path"]: tag["reason"] for tag in excluded["tags"]}
    assert reasons["_Digikam_Internal_Tags_|People"] == "internal_descendant"
    assert reasons["_Digikam_Internal_Tags_|People|Alice"] == "internal_descendant"
    assert reasons["_Digikam_Internal_Tags_"] == "internal_property"
    assert result["not_in_facet"] == {"photos": 1, "assignments": 2}
    assert result["unmapped_album_roots"] == {
        "roots": ["/Photos/Unmapped"],
        "assignments": 1,
    }
    roots = {row["name"]: row for row in result["tag_roots"]}
    assert roots["Architecture"]["photos"] == 1
    assert roots["Architecture"]["assignments"] == 2
    assert roots["Architecture"]["would_add"] == 2
    assert roots["Architecture"]["photos_with_ai_tags"] == 1
    assert roots["Architecture"]["photos_with_same_ai_token"] == 1
    assert roots["People"]["photos"] == 1
    assert roots["People"]["assignments"] == 3
    assert roots["People"]["photos_with_same_ai_token"] == 1
    assert "Places|Architecture" not in kept
    after = {name: _files(dk.parent).get(name) for name in catalog_names}
    assert after == before
    applied = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False,
    )
    assert applied["added"] == 6
    stored = {
        row[0]
        for row in facet.execute("SELECT display_path FROM photo_digikam_tag_assignments")
    }
    assert stored == kept
    assert "internalTag" not in stored
    assert "_Digikam_Internal_Tags_|Scanned for Faces" not in stored
    facet.close()


def test_internal_name_without_the_marker_table_is_kept(tmp_path: Path):
    facet, _photo, prefix = _facet_with_photo(tmp_path)
    dk = tmp_path / "digikam4.db"
    _digikam(dk)
    conn = sqlite3.connect(dk)
    conn.execute(
        "INSERT INTO Tags(id, pid, name) VALUES (2, 0, '_Digikam_Internal_Tags_')")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 2)")
    conn.commit()
    conn.close()
    result = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=True,
    )
    assert result["excluded_internal"]["marker_table"] == "absent"
    assert result["excluded_internal"]["tag_definitions"] == 0
    kept = {entry["display_path"] for entry in result["entries"] if entry.get("change") == "add"}
    assert kept == {"Architecture", "_Digikam_Internal_Tags_"}
    facet.close()


def test_tag_parent_cycle_does_not_import_or_remove(tmp_path: Path):
    facet, photo, prefix = _facet_with_photo(tmp_path)
    dk = tmp_path / "digikam4.db"
    _digikam(dk)
    seeded = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False,
    )
    assert seeded["added"] == 1
    before = facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    conn = sqlite3.connect(dk)
    conn.execute("CREATE TABLE TagProperties (tagid INTEGER, property TEXT, value TEXT)")
    conn.execute("INSERT INTO Tags(id, pid, name) VALUES (8, 9, 'Loop')")
    conn.execute("INSERT INTO Tags(id, pid, name) VALUES (9, 8, 'Back')")
    conn.execute("INSERT INTO TagProperties(tagid, property, value) VALUES (8, 'internalTag', '')")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 8)")
    conn.commit()
    conn.close()
    failed = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=False, reconcile=True,
    )
    assert failed["error"] == "catalog_read_failed"
    assert failed["reason"] == "invalid"
    assert "would_remove" not in failed
    _no_deletion_proposal(failed["message"])
    assert facet.execute(
        "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == before
    assert facet.execute("SELECT tags FROM photos").fetchone()[0] == "architecture,people"
    assert photo.read_bytes() == b"jpeg"
    facet.close()


def test_dry_run_does_not_initialize_the_facet_schema(tmp_path: Path, monkeypatch):
    facet, _photo, prefix = _facet_with_photo(tmp_path)
    dk = tmp_path / "digikam4.db"
    _digikam(dk)

    def _boom(*_args, **_kwargs):
        raise AssertionError("dry run must not create the digiKam schema")

    monkeypatch.setattr("processing.digikam_import.create_digikam_schema", _boom)
    result = import_digikam_tags(
        facet, catalog_id="vol", catalog_label="Vol", digikam_db_path=str(dk),
        root_prefix_map=prefix, dry_run=True,
    )
    assert result["would_add"] == 1
    facet.close()
