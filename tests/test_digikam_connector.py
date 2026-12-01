"""DigiKam catalog tag connector: import, filters, and idempotence on temp data only."""

from __future__ import annotations

import json
import os
import sqlite3
import sys
from pathlib import Path

import pytest

from api.db_helpers import _add_tag_provenance_filter
from db.schema import init_database
from processing.digikam_import import import_digikam_tags, open_digikam_catalog


def _facet_db(tmp_path: Path) -> Path:
    db = tmp_path / "facet.db"
    init_database(db)
    return db


def _seed_photo(conn: sqlite3.Connection, path: str, tags: str = "") -> None:
    conn.execute(
        "INSERT INTO photos(path, filename, tags) VALUES (?,?,?)",
        (path, os.path.basename(path), tags),
    )


def _build_digikam_db(tmp_path: Path, *, tag_specs: list[tuple[int, int, str]]) -> Path:
    """tag_specs: (id, pid, name)"""
    dk = tmp_path / "digikam4.db"
    conn = sqlite3.connect(dk)
    conn.executescript(
        """
        CREATE TABLE Tags (id INTEGER PRIMARY KEY, pid INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL,
                           icon INTEGER, iconkde TEXT);
        CREATE TABLE AlbumRoots (id INTEGER PRIMARY KEY, label TEXT, status INTEGER, type INTEGER,
                                 identifier TEXT, specificPath TEXT, caseSensitivity INTEGER);
        CREATE TABLE Albums (id INTEGER PRIMARY KEY, albumRoot INTEGER, relativePath TEXT NOT NULL,
                             date DATE, caption TEXT, collection TEXT, icon INTEGER, modificationDate TEXT);
        CREATE TABLE Images (id INTEGER PRIMARY KEY, album INTEGER, name TEXT NOT NULL, status INTEGER,
                             category INTEGER, modificationDate TEXT, fileSize INTEGER, uniqueHash TEXT,
                             manualOrder INTEGER);
        CREATE TABLE ImageTags (imageid INTEGER, tagid INTEGER);
        """
    )
    for tag_id, pid, name in tag_specs:
        conn.execute("INSERT INTO Tags(id, pid, name) VALUES (?,?,?)", (tag_id, pid, name))
    conn.execute(
        "INSERT INTO AlbumRoots(id, label, status, type, specificPath) VALUES (1,'Vol',1,1,?)",
        ("/Photos/TestVol",),
    )
    conn.execute("INSERT INTO Albums(id, albumRoot, relativePath) VALUES (1,1,'2026/04')")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (1,1,'img.jpg',1,1)")
    conn.commit()
    conn.close()
    return dk


def _assign(dk: Path, image_id: int, tag_id: int) -> None:
    conn = sqlite3.connect(dk)
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (?,?)", (image_id, tag_id))
    conn.commit()
    conn.close()


@pytest.fixture
def lib(tmp_path):
    facet_db = _facet_db(tmp_path)
    photo = str(tmp_path / "photos/2026/04/img.jpg")
    (tmp_path / "photos/2026/04").mkdir(parents=True)
    (tmp_path / "photos/2026/04/img.jpg").write_bytes(b"jpeg")
    dk = _build_digikam_db(
        tmp_path,
        tag_specs=[
            (10, 0, "Architecture"),
            (20, 0, "Places"),
            (30, 0, "Buildings"),
        ],
    )
    conn = sqlite3.connect(dk)
    conn.execute("INSERT INTO Tags(id, pid, name) VALUES (21, 20, 'Architecture')")
    conn.commit()
    conn.close()
    _assign(dk, 1, 10)
    _assign(dk, 1, 21)
    prefix = {"/Photos/TestVol": str(tmp_path / "photos")}
    facet = sqlite3.connect(facet_db)
    facet.row_factory = sqlite3.Row
    _seed_photo(facet, photo, "architecture,street")
    facet.execute("INSERT INTO photo_manual_tags(photo_path, tag, source) VALUES (?,'trip','user')", (photo,))
    facet.commit()
    facet.close()
    mtime_before = dk.stat().st_mtime
    return {
        "facet_db": facet_db,
        "dk": dk,
        "photo": photo,
        "prefix": prefix,
        "mtime_before": mtime_before,
    }


def test_catalog_read_only_and_no_auxiliary_files(lib, tmp_path):
    dk = lib["dk"]
    before = {p.name for p in tmp_path.iterdir() if p.name.startswith("digikam4")}
    with open_digikam_catalog(dk):
        pass
    after = {p.name for p in tmp_path.iterdir() if p.name.startswith("digikam4")}
    assert before == after
    assert dk.stat().st_mtime == lib["mtime_before"]


def test_import_preview_and_apply_idempotent(lib):
    facet = sqlite3.connect(lib["facet_db"])
    preview = import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test volume",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=True,
    )
    assert preview["would_add"] >= 2
    assert preview["not_in_facet"] == {"photos": 0, "assignments": 0}
    assert any(e.get("change") == "add" for e in preview["entries"])
    applied = import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test volume",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
    )
    assert applied["added"] >= 2
    count1 = facet.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test volume",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
    )
    count2 = facet.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    assert count1 == count2
    row = facet.execute(
        "SELECT tags FROM photos WHERE path=?", (lib["photo"],)
    ).fetchone()[0]
    assert "architecture" in row
    manual = facet.execute(
        "SELECT tag FROM photo_manual_tags WHERE photo_path=?", (lib["photo"],)
    ).fetchall()
    assert [r[0] for r in manual] == ["trip"]
    dk_rows = facet.execute(
        "SELECT display_path FROM photo_digikam_tag_assignments WHERE photo_path=? ORDER BY display_path",
        (lib["photo"],),
    ).fetchall()
    assert len(dk_rows) >= 2
    paths = {r[0] for r in dk_rows}
    assert "Architecture" in paths or any("Architecture" in p for p in paths)
    assert any("Places" in p for p in paths)
    facet.close()


def test_provenance_filters_separate_ai_and_digikam(lib):
    conn = sqlite3.connect(lib["facet_db"])
    import_digikam_tags(
        conn,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
    )
    conn.row_factory = sqlite3.Row

    def match(provenance: str, tag: str = "architecture") -> bool:
        where, params = [], []
        _add_tag_provenance_filter(where, params, {"tag_provenance": provenance, "tag": tag}, conn=conn)
        sql = "SELECT path FROM photos WHERE " + " AND ".join(where)
        return conn.execute(sql, params).fetchone() is not None

    assert match("ai")
    assert match("digikam")
    where, params = [], []
    _add_tag_provenance_filter(where, params, {"tag_provenance": "manual", "tag": "trip"}, conn=conn)
    assert conn.execute("SELECT path FROM photos WHERE " + " AND ".join(where), params).fetchone()

    where, params = [], []
    _add_tag_provenance_filter(where, params, {"tag_provenance": "digikam", "tag": "architecture", "digikam_catalog": "test-vol"}, conn=conn)
    assert conn.execute("SELECT path FROM photos WHERE " + " AND ".join(where), params).fetchone()

    where, params = [], []
    _add_tag_provenance_filter(where, params, {"tag_provenance": "ai", "tag": "architecture"}, conn=conn)
    ai = conn.execute("SELECT path FROM photos WHERE " + " AND ".join(where), params).fetchone()

    where, params = [], []
    _add_tag_provenance_filter(where, params, {"tag_provenance": "digikam", "tag": "architecture"}, conn=conn)
    dk = conn.execute("SELECT path FROM photos WHERE " + " AND ".join(where), params).fetchone()
    assert ai and dk and ai[0] == dk[0]
    conn.close()


def test_reconcile_removes_only_digikam_assignments(lib):
    facet = sqlite3.connect(lib["facet_db"])
    import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
    )
    conn = sqlite3.connect(lib["dk"])
    conn.execute("DELETE FROM ImageTags WHERE tagid = 21")
    conn.commit()
    conn.close()
    preview = import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=True,
        reconcile=True,
    )
    assert "error" not in preview
    assert preview["would_remove"] == 1
    applied = import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
        reconcile=True,
    )
    assert applied["removed"] == 1
    rows = facet.execute("SELECT display_path FROM photo_digikam_tag_assignments").fetchall()
    assert [r[0] for r in rows] == ["Architecture"]
    tags = facet.execute("SELECT tags FROM photos").fetchone()[0]
    assert "architecture" in tags
    facet.close()


def _reconcile(facet, lib, *, dry_run, prefix=None):
    return import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"] if prefix is None else prefix,
        dry_run=dry_run,
        reconcile=True,
    )


def _imported(lib):
    facet = sqlite3.connect(lib["facet_db"])
    import_digikam_tags(
        facet, catalog_id="test-vol", catalog_label="Test", digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"], dry_run=False,
    )
    return facet


def _count(facet):
    return facet.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]


@pytest.mark.parametrize("dry_run", [True, False])
def test_reconcile_refuses_an_empty_catalog_read(lib, dry_run):
    facet = _imported(lib)
    before = _count(facet)
    conn = sqlite3.connect(lib["dk"])
    conn.execute("DELETE FROM ImageTags")
    conn.commit()
    conn.close()
    result = _reconcile(facet, lib, dry_run=dry_run)
    assert result["error"] == "reconcile_refused"
    assert result["reason"] == "empty_catalog_read"
    assert _count(facet) == before
    facet.close()


@pytest.mark.parametrize("dry_run", [True, False])
def test_reconcile_refuses_unmapped_album_roots(lib, dry_run):
    facet = _imported(lib)
    before = _count(facet)
    result = _reconcile(facet, lib, dry_run=dry_run, prefix={"/Photos/Other": "/elsewhere"})
    assert result["error"] == "reconcile_refused"
    assert result["reason"] == "unmapped_album_roots"
    assert _count(facet) == before
    facet.close()


def test_reconcile_refuses_a_removal_outside_the_mapped_roots(lib, tmp_path):
    facet = _imported(lib)
    outside = str(tmp_path / "elsewhere" / "img.jpg")
    _seed_photo(facet, outside, "")
    facet.execute(
        "INSERT INTO photo_digikam_tag_assignments(photo_path, catalog_id, path_key, display_path, digi_tag_id) "
        "VALUES (?, 'test-vol', 'architecture', 'Architecture', 10)", (outside,))
    facet.commit()
    before = _count(facet)
    result = _reconcile(facet, lib, dry_run=False)
    assert result["error"] == "reconcile_refused"
    assert result["reason"] == "removal_outside_mapped_roots"
    assert _count(facet) == before
    facet.close()


def test_missing_catalog_does_not_imply_mass_removal(lib):
    facet = sqlite3.connect(lib["facet_db"])
    import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path=str(lib["dk"]),
        root_prefix_map=lib["prefix"],
        dry_run=False,
    )
    before = facet.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    bad = import_digikam_tags(
        facet,
        catalog_id="test-vol",
        catalog_label="Test",
        digikam_db_path="/no/such/digikam4.db",
        root_prefix_map=lib["prefix"],
        dry_run=True,
        reconcile=True,
    )
    assert bad.get("error") == "catalog_unavailable"
    after = facet.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    assert before == after
    facet.close()


def test_same_filename_different_paths_never_cross_assigns(tmp_path):
    """Path identity is directory + name; basename alone must not link photos."""
    facet_db = _facet_db(tmp_path)
    photos_dir = tmp_path / "photos"
    path_a = str(photos_dir / "a" / "dup.jpg")
    path_b = str(photos_dir / "b" / "dup.jpg")
    for p in (path_a, path_b):
        Path(p).parent.mkdir(parents=True, exist_ok=True)
        Path(p).write_bytes(b"j")
    facet = sqlite3.connect(facet_db)
    _seed_photo(facet, path_a, "")
    _seed_photo(facet, path_b, "")
    facet.commit()
    facet.close()

    dk = _build_digikam_db(tmp_path, tag_specs=[(10, 0, "Architecture")])
    conn = sqlite3.connect(dk)
    conn.execute("INSERT INTO Albums(id, albumRoot, relativePath) VALUES (2,1,'a')")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (2,2,'dup.jpg',1,1)")
    conn.commit()
    conn.close()
    _assign(dk, 2, 10)

    facet = sqlite3.connect(facet_db)
    result = import_digikam_tags(
        facet,
        catalog_id="vol",
        catalog_label="Vol",
        digikam_db_path=str(dk),
        root_prefix_map={"/Photos/TestVol": str(photos_dir)},
        dry_run=False,
    )
    assert result["added"] == 1
    rows = facet.execute(
        "SELECT photo_path FROM photo_digikam_tag_assignments ORDER BY photo_path",
    ).fetchall()
    assert [r[0] for r in rows] == [path_a]
    facet.close()


def test_unmapped_root_reports_not_in_facet(tmp_path):
    facet_db = _facet_db(tmp_path)
    dk = _build_digikam_db(tmp_path, tag_specs=[(1, 0, "Architecture")])
    _assign(dk, 1, 1)
    facet = sqlite3.connect(facet_db)
    result = import_digikam_tags(
        facet,
        catalog_id="x",
        catalog_label="X",
        digikam_db_path=str(dk),
        root_prefix_map={},
        dry_run=True,
    )
    assert result["not_in_facet"] == {"photos": 0, "assignments": 0}
    assert result["unmapped_album_roots"]["assignments"] == 1
    assert result["unmapped_album_roots"]["roots"] == ["/Photos/TestVol"]
    assert result["would_add"] == 0
    facet.close()


def _catalog_config(catalog_id, db_path, facet_root):
    return {
        "digikam": {
            "catalogs": [{
                "id": catalog_id,
                "label": catalog_id,
                "db_path": db_path,
                "album_root_prefixes": {"/Photos/TestVol": facet_root},
            }],
        },
    }


def _write_config(path: Path, payload: dict) -> None:
    path.write_text(json.dumps(payload), encoding="utf-8")


def _prepare_cli_library(tmp_path: Path):
    """A temporary Facet database and a closed digiKam catalog. No real library."""
    facet_db = _facet_db(tmp_path)
    photos = tmp_path / "photos"
    photo = os.path.normpath(str(photos / "2026" / "04" / "img.jpg"))
    dk = _build_digikam_db(tmp_path, tag_specs=[(10, 0, "Architecture")])
    _assign(dk, 1, 10)
    conn = sqlite3.connect(facet_db)
    try:
        _seed_photo(conn, photo, "architecture")
        conn.commit()
    finally:
        conn.close()
    return facet_db, dk, str(photos)


def _isolate_cli_config(monkeypatch, tmp_path: Path) -> None:
    """Keep resolution off the operator's config, catalog and environment."""
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("FACET_CONFIG", raising=False)
    monkeypatch.delenv("FACET_LICENSING_MODE", raising=False)
    absent = str(tmp_path / "absent-default.json")
    monkeypatch.setattr("config.scoring_config.default_config_path", lambda: absent)
    monkeypatch.setattr("config_resolve.default_config_path", lambda: absent)


def _run_digikam_cli(monkeypatch, argv):
    import facet

    monkeypatch.setattr(sys, "argv", argv)
    held = []
    real_acquire = facet.LibraryLock.acquire

    def acquire(self):
        held.append(self)
        return real_acquire(self)

    monkeypatch.setattr(facet.LibraryLock, "acquire", acquire)
    try:
        try:
            facet.main()
        except SystemExit as exc:
            return exc.code
        return None
    finally:
        for lock in held:
            lock.release()


def _preview_json(code, capsys):
    assert code in (None, 0)
    return json.loads(capsys.readouterr().out)


def _assert_preview_wrote_nothing(facet_db: Path, dk: Path, facet_before: bytes, dk_names: set[str]) -> None:
    assert facet_db.read_bytes() == facet_before
    assert {path.name for path in dk.parent.iterdir() if path.name.startswith("digikam4")} == dk_names


def test_cli_finds_catalog_in_resolved_config_without_explicit_flags(tmp_path, monkeypatch, capsys):
    facet_db, dk, photos = _prepare_cli_library(tmp_path)
    _write_config(tmp_path / "scoring_config.json", _catalog_config("from-cwd", str(dk), photos))
    _isolate_cli_config(monkeypatch, tmp_path)
    before, names = facet_db.read_bytes(), {path.name for path in dk.parent.iterdir() if path.name.startswith("digikam4")}

    code = _run_digikam_cli(monkeypatch, [
        "facet.py", "--db", str(facet_db), "--import-digikam-tags", "--dry-run",
    ])

    stats = _preview_json(code, capsys)
    assert stats["dry_run"] is True
    assert stats["catalog_id"] == "from-cwd"
    assert stats["would_add"] >= 1
    assert stats["not_in_facet"] == {"photos": 0, "assignments": 0}
    _assert_preview_wrote_nothing(facet_db, dk, before, names)


def test_cli_uses_an_explicit_config_file(tmp_path, monkeypatch, capsys):
    facet_db, dk, photos = _prepare_cli_library(tmp_path)
    chosen = tmp_path / "chosen.json"
    _write_config(tmp_path / "scoring_config.json", _catalog_config("decoy", str(tmp_path / "missing.db"), "/wrong"))
    _write_config(chosen, _catalog_config("chosen", str(dk), photos))
    _isolate_cli_config(monkeypatch, tmp_path)
    before = facet_db.read_bytes()

    code = _run_digikam_cli(monkeypatch, [
        "facet.py", "--db", str(facet_db), "--config", str(chosen),
        "--import-digikam-tags", "--dry-run",
    ])

    stats = _preview_json(code, capsys)
    assert stats["catalog_id"] == "chosen"
    assert stats["would_add"] >= 1
    assert not (tmp_path / "missing.db").exists()
    assert facet_db.read_bytes() == before


def test_cli_explicit_arguments_override_the_configured_catalog(tmp_path, monkeypatch, capsys):
    facet_db, dk, photos = _prepare_cli_library(tmp_path)
    _write_config(
        tmp_path / "scoring_config.json",
        _catalog_config("from-config", str(tmp_path / "other.db"), "/does/not/match"),
    )
    _isolate_cli_config(monkeypatch, tmp_path)
    before, names = facet_db.read_bytes(), {path.name for path in dk.parent.iterdir() if path.name.startswith("digikam4")}

    code = _run_digikam_cli(monkeypatch, [
        "facet.py", "--db", str(facet_db), "--import-digikam-tags", "--dry-run",
        "--digikam-catalog-id", "from-cli",
        "--digikam-db", str(dk),
        "--digikam-root-map", json.dumps({"/Photos/TestVol": photos}),
    ])

    stats = _preview_json(code, capsys)
    assert stats["catalog_id"] == "from-cli"
    assert stats["would_add"] >= 1
    assert stats["not_in_facet"] == {"photos": 0, "assignments": 0}
    assert not (tmp_path / "other.db").exists()
    _assert_preview_wrote_nothing(facet_db, dk, before, names)


def test_cli_names_a_missing_explicit_config(tmp_path, monkeypatch):
    facet_db, dk, _photos = _prepare_cli_library(tmp_path)
    missing = tmp_path / "absent.json"
    _isolate_cli_config(monkeypatch, tmp_path)
    before, names = facet_db.read_bytes(), {path.name for path in dk.parent.iterdir() if path.name.startswith("digikam4")}

    with pytest.raises(FileNotFoundError, match="Config file not found") as raised:
        _run_digikam_cli(monkeypatch, [
            "facet.py", "--db", str(facet_db), "--config", str(missing),
            "--import-digikam-tags", "--dry-run",
        ])

    assert str(missing) in str(raised.value)
    assert "named explicitly" in str(raised.value)
    _assert_preview_wrote_nothing(facet_db, dk, before, names)
