"""Viewer digiKam sync: preview, confirm, additive write, on temporary files only."""

from __future__ import annotations

import hashlib
import os
import sqlite3
from pathlib import Path

import pytest

from db.schema import init_database


def _build_catalog(tmp_path: Path) -> tuple[Path, str]:
    root = tmp_path / "photos"
    photo_dir = root / "2026" / "04"
    photo_dir.mkdir(parents=True)
    (photo_dir / "img.jpg").write_bytes(b"jpeg")
    dk = tmp_path / "catalog" / "digikam4.db"
    dk.parent.mkdir()
    conn = sqlite3.connect(dk)
    conn.executescript(
        """
        CREATE TABLE Tags (id INTEGER PRIMARY KEY, pid INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL);
        CREATE TABLE TagProperties (tagid INTEGER, property TEXT, value TEXT);
        CREATE TABLE AlbumRoots (id INTEGER PRIMARY KEY, specificPath TEXT);
        CREATE TABLE Albums (id INTEGER PRIMARY KEY, albumRoot INTEGER, relativePath TEXT);
        CREATE TABLE Images (id INTEGER PRIMARY KEY, album INTEGER, name TEXT, status INTEGER, category INTEGER);
        CREATE TABLE ImageTags (imageid INTEGER, tagid INTEGER);
        """
    )
    conn.execute("INSERT INTO Tags(id, pid, name) VALUES (10, 0, 'Architecture')")
    conn.execute("INSERT INTO Tags(id, pid, name) VALUES (99, 0, 'Pick Label')")
    conn.execute("INSERT INTO TagProperties(tagid, property, value) VALUES (99, 'internalTag', '1')")
    conn.execute("INSERT INTO AlbumRoots(id, specificPath) VALUES (1, '/Photos/TestVol')")
    conn.execute("INSERT INTO Albums(id, albumRoot, relativePath) VALUES (1, 1, '2026/04')")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (1, 1, 'img.jpg', 1, 1)")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 10)")
    conn.execute("INSERT INTO ImageTags(imageid, tagid) VALUES (1, 99)")
    conn.commit()
    conn.close()
    return dk, str(photo_dir / "img.jpg")


def _fingerprint(path: Path) -> tuple[int, str]:
    data = path.read_bytes()
    return len(data), hashlib.sha256(data).hexdigest()


@pytest.fixture
def synced(tmp_path, monkeypatch):
    facet_db = tmp_path / "facet.db"
    init_database(facet_db)
    dk, photo = _build_catalog(tmp_path)
    conn = sqlite3.connect(facet_db)
    conn.execute(
        "INSERT INTO photos(path, filename, tags) VALUES (?,?,?)",
        (photo, "img.jpg", "architecture"),
    )
    conn.execute(
        "INSERT INTO photo_manual_tags(photo_path, tag, source) VALUES (?,'trip','user')",
        (photo,),
    )
    conn.commit()
    conn.close()
    monkeypatch.setattr("api.database.DEFAULT_DB_PATH", str(facet_db))
    monkeypatch.setattr(
        "api.routers.digikam_sync.configured_catalogs",
        lambda: [{
            "id": "temp-cat",
            "label": "Temporary",
            "db_path": str(dk),
            "album_root_prefixes": {"/Photos/TestVol": str(tmp_path / "photos")},
        }],
    )
    return {"facet_db": facet_db, "dk": dk, "photo": photo}


def _wait_job(client, job_id: str) -> dict:
    from tests.conftest import wait_until

    seen: dict = {}

    def finished() -> bool:
        response = client.get(f"/api/digikam/sync/jobs/{job_id}")
        assert response.status_code == 200
        seen.clear()
        seen.update(response.json())
        return seen["phase"] != "importing"

    # The closed-catalog check walks the process table. On the Windows runner
    # one preview took about 35s, and giving up left that worker holding the
    # in-process import lock for the next test.
    wait_until(finished, timeout=90, message="digiKam sync job did not finish")
    return dict(seen)


def _assignments(facet_db: Path) -> int:
    conn = sqlite3.connect(facet_db)
    try:
        present = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE name='photo_digikam_tag_assignments'"
        ).fetchone()
        if not present:
            return 0
        return conn.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
    finally:
        conn.close()


def test_preview_uses_the_closed_catalog_reader(edition_client, synced):
    before = _fingerprint(synced["dk"])
    names_before = {path.name for path in synced["dk"].parent.iterdir()}
    preview = edition_client.post("/api/digikam/sync/preview", json={"catalog_id": "temp-cat"})
    if preview.status_code == 422 and preview.json()["detail"] == "writer_active":
        assert _assignments(synced["facet_db"]) == 0
    else:
        assert preview.status_code == 200, preview.text
        body = preview.json()
        assert body["would_add"] == 1
        assert body["would_remove"] == 0
        assert body["excluded_assignments"] == 1
        started = edition_client.post("/api/digikam/sync/apply", json={"catalog_id": "temp-cat"})
        assert started.status_code == 200, started.text
        job = _wait_job(edition_client, started.json()["job_id"])
        assert job["phase"] == "done"
        assert job["added"] == 1
    assert _fingerprint(synced["dk"]) == before
    assert {path.name for path in synced["dk"].parent.iterdir()} == names_before
    assert not (synced["dk"].parent / "digikam4.db-wal").exists()


def test_confirm_persists_an_additive_result(edition_client, synced, monkeypatch):
    before = _fingerprint(synced["dk"])
    names_before = {path.name for path in synced["dk"].parent.iterdir()}

    def canned(conn, **kwargs):
        assert kwargs["dry_run"] is False or kwargs["dry_run"] is True
        assert kwargs["reconcile"] is False
        assert kwargs["digikam_db_path"] == str(synced["dk"])
        existing = 0
        if conn.execute(
            "SELECT 1 FROM sqlite_master WHERE name='photo_digikam_tag_assignments'"
        ).fetchone():
            existing = conn.execute(
                "SELECT COUNT(*) FROM photo_digikam_tag_assignments"
            ).fetchone()[0]
        would_add = 0 if existing else 1
        if not kwargs["dry_run"] and would_add:
            from db.digikam import create_digikam_schema
            create_digikam_schema(conn)
            conn.execute(
                "INSERT INTO photo_digikam_tag_assignments"
                "(photo_path, catalog_id, path_key, display_path, digi_tag_id) "
                "VALUES (?, 'temp-cat', 'architecture', 'Architecture', 10)",
                (synced["photo"],),
            )
        return {
            "would_add": would_add,
            "would_keep": existing,
            "would_remove": 0,
            "removed": 0,
            "added": would_add if not kwargs["dry_run"] else 0,
            "photos_with_useful_tag": 1,
            "importable_tag_definitions": 1,
            "excluded_internal": {"in_facet_assignments": 1},
        }

    monkeypatch.setattr("api.routers.digikam_sync.import_digikam_tags", canned)
    catalogs = edition_client.get("/api/digikam/sync/catalogs")
    assert catalogs.status_code == 200
    assert catalogs.json()["catalogs"] == [{"id": "temp-cat", "label": "Temporary"}]
    assert "db_path" not in catalogs.text

    preview = edition_client.post("/api/digikam/sync/preview", json={"catalog_id": "temp-cat"})
    assert preview.status_code == 200, preview.text
    body = preview.json()
    assert body["would_add"] == 1
    assert body["would_keep"] == 0
    assert body["would_remove"] == 0
    assert body["excluded_assignments"] == 1

    conn = sqlite3.connect(synced["facet_db"])
    assert conn.execute("SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0] == 0
    conn.close()

    started = edition_client.post("/api/digikam/sync/apply", json={"catalog_id": "temp-cat"})
    assert started.status_code == 200, started.text
    job = _wait_job(edition_client, started.json()["job_id"])
    assert job["phase"] == "done"
    assert job["added"] == 1
    assert job["kept"] == 0

    again = edition_client.post("/api/digikam/sync/preview", json={"catalog_id": "temp-cat"})
    assert again.status_code == 200, again.text
    assert again.json()["would_add"] == 0
    assert again.json()["would_keep"] == 1
    assert again.json()["would_remove"] == 0

    started = edition_client.post("/api/digikam/sync/apply", json={"catalog_id": "temp-cat"})
    job = _wait_job(edition_client, started.json()["job_id"])
    assert job["added"] == 0
    assert job["kept"] == 1

    status = edition_client.get("/api/digikam/sync/status").json()["receipts"]
    assert status[0]["catalog_id"] == "temp-cat"
    assert status[0]["last_success_at"]
    assert status[0]["added"] == 0
    assert status[0]["kept"] == 1
    assert status[0]["last_attempt_status"] == "success"

    conn = sqlite3.connect(synced["facet_db"])
    assert conn.execute("SELECT tags FROM photos").fetchone()[0] == "architecture"
    assert conn.execute("SELECT tag FROM photo_manual_tags").fetchone()[0] == "trip"
    rows = conn.execute(
        "SELECT display_path FROM photo_digikam_tag_assignments"
    ).fetchall()
    conn.close()
    assert [row[0] for row in rows] == ["Architecture"]
    assert _fingerprint(synced["dk"]) == before
    assert {path.name for path in synced["dk"].parent.iterdir()} == names_before
    assert not (synced["dk"].parent / "digikam4.db-wal").exists()


def test_second_import_is_refused_while_one_holds_the_lock(edition_client, synced):
    from api.routers import digikam_sync

    assert digikam_sync._import_lock.acquire(blocking=False)
    try:
        refused = edition_client.post("/api/digikam/sync/preview", json={"catalog_id": "temp-cat"})
        assert refused.status_code == 409
        assert refused.json()["detail"] == "import_in_progress"
    finally:
        digikam_sync._import_lock.release()


def test_job_turns_done_after_commit_close_and_lock_release(synced, monkeypatch):
    from api.routers import digikam_sync

    closed: list[bool] = []
    real_connection = digikam_sync.get_db_connection

    def tracked_connection():
        conn = real_connection()
        real_close = conn.close

        class Tracked:
            def __getattr__(self, name):
                return getattr(conn, name)

            def close(self):
                closed.append(True)
                real_close()

        return Tracked()

    def canned(conn, **kwargs):
        conn.execute(
            "INSERT INTO photo_digikam_tag_assignments"
            "(photo_path, catalog_id, path_key, display_path, digi_tag_id) "
            "VALUES (?, 'temp-cat', 'architecture', 'Architecture', 10)",
            (synced["photo"],),
        )
        return {"added": 1, "would_keep": 0, "removed": 0, "photos_with_useful_tag": 1,
                "importable_tag_definitions": 1, "excluded_internal": {}}

    seen: list[dict] = []
    real_remember = digikam_sync._remember

    def spy(job_id, payload):
        reader = sqlite3.connect(synced["facet_db"])
        try:
            committed = reader.execute(
                "SELECT COUNT(*) FROM photo_digikam_tag_assignments").fetchone()[0]
            receipt = reader.execute(
                "SELECT last_attempt_status FROM digikam_sync_receipts").fetchone()
        finally:
            reader.close()
        seen.append({
            "phase": payload["phase"],
            "lock_free": not digikam_sync._import_lock.locked(),
            "closed": bool(closed),
            "committed": committed,
            "receipt": receipt[0] if receipt else None,
        })
        real_remember(job_id, payload)

    from db.digikam import create_digikam_schema
    setup = sqlite3.connect(synced["facet_db"])
    create_digikam_schema(setup)
    setup.commit()
    setup.close()
    monkeypatch.setattr(digikam_sync, "get_db_connection", tracked_connection)
    monkeypatch.setattr(digikam_sync, "import_digikam_tags", canned)
    monkeypatch.setattr(digikam_sync, "_remember", spy)
    assert digikam_sync._import_lock.acquire(blocking=False)
    digikam_sync._apply_worker("job-done", digikam_sync.configured_catalogs()[0])

    assert seen == [{"phase": "done", "lock_free": True, "closed": True,
                     "committed": 1, "receipt": "success"}]
    assert digikam_sync._import_lock.acquire(blocking=False)
    digikam_sync._import_lock.release()


def test_unopenable_database_releases_the_lock(synced, monkeypatch):
    from api.routers import digikam_sync

    def broken():
        raise sqlite3.OperationalError("unable to open database file")

    monkeypatch.setattr(digikam_sync, "get_db_connection", broken)
    assert digikam_sync._import_lock.acquire(blocking=False)
    digikam_sync._apply_worker("job-broken", digikam_sync.configured_catalogs()[0])
    assert digikam_sync._jobs["job-broken"]["phase"] == "error"
    assert digikam_sync._import_lock.acquire(blocking=False)
    digikam_sync._import_lock.release()


def test_process_check_is_not_a_request_switch(edition_client):
    """A caller cannot ask the installed server to ignore a running digiKam."""
    router = Path("api/routers/digikam_sync.py").read_text()
    assert "_running_digikam" not in router
    assert "hold-first-apply" not in router
    refused = edition_client.post(
        "/api/digikam/sync/preview",
        json={"catalog_id": "temp-cat", "ignore_running_digikam": True},
    )
    assert refused.status_code != 200


def test_browser_harness_does_not_change_the_installed_check():
    import importlib.util
    import processing.sqlite_readonly as readonly

    original = readonly._running_digikam
    spec = importlib.util.spec_from_file_location(
        "digikam_sync_browser_server",
        Path(__file__).resolve().parent / "digikam_sync_browser_server.py",
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    assert readonly._running_digikam is original
    assert module.main.__module__ == "digikam_sync_browser_server"


def test_unknown_catalog_does_not_open_a_path(edition_client, synced):
    missing = edition_client.post("/api/digikam/sync/preview", json={"catalog_id": "other"})
    assert missing.status_code == 404
    assert os.path.exists(synced["dk"])
