"""DigiKam gallery filter: API contract and demo dataset on temp databases only."""

from __future__ import annotations

import sqlite3
from pathlib import Path
from unittest import mock

import pytest
from fastapi.testclient import TestClient

from db.digikam import path_key_from_segments
from processing.digikam_import import import_digikam_tags
from tests.test_digikam_connector import (
    _assign,
    _build_digikam_db,
    _facet_db,
    _seed_photo,
)
from api.auth import CurrentUser, get_optional_user, require_authenticated
from tests.test_gallery import (
    _async_conn_factory,
    _conn_factory,
    _existing_columns,
    _VIEWER_CONFIG,
)
from api import create_app


@pytest.fixture
def demo_lib(tmp_path):
    """Photos: dk-only, ai-only, both, homonyms; two catalogs sharing numeric tag ids."""
    facet_db = _facet_db(tmp_path)
    photos_dir = tmp_path / "photos"
    paths = {
        "dk_only": str(photos_dir / "Café été" / "dk_only.jpg"),
        "ai_only": str(photos_dir / "plain" / "ai_only.jpg"),
        "both": str(photos_dir / "Café été" / "both.jpg"),
        "places": str(photos_dir / "Café été" / "places.jpg"),
        "child_place": str(photos_dir / "Café été" / "child.jpg"),
    }
    for p in paths.values():
        Path(p).parent.mkdir(parents=True, exist_ok=True)
        Path(p).write_bytes(b"jpeg")

    facet = sqlite3.connect(facet_db)
    _seed_photo(facet, paths["dk_only"], "")
    _seed_photo(facet, paths["ai_only"], "architecture")
    _seed_photo(facet, paths["both"], "architecture")
    _seed_photo(facet, paths["places"], "")
    _seed_photo(facet, paths["child_place"], "")
    facet.commit()
    facet.close()

    (tmp_path / "cat_a").mkdir()
    (tmp_path / "cat_b").mkdir()
    dk_a = _build_digikam_db(
        tmp_path / "cat_a",
        tag_specs=[(10, 0, "Architecture"), (20, 0, "Places"), (21, 20, "Architecture")],
    )
    dk_b = _build_digikam_db(
        tmp_path / "cat_b",
        tag_specs=[(10, 0, "Architecture")],
    )
    for dk_path in (dk_a, dk_b):
        conn = sqlite3.connect(dk_path)
        conn.execute("UPDATE Albums SET relativePath=? WHERE id=1", ("Café été",))
        conn.commit()
        conn.close()
    _assign(dk_a, 1, 10)  # img.jpg stays unmapped — not in Facet
    conn = sqlite3.connect(dk_a)
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (2,1,'dk_only.jpg',1,1)")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (3,1,'both.jpg',1,1)")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (4,1,'places.jpg',1,1)")
    conn.execute("INSERT INTO Images(id, album, name, status, category) VALUES (5,1,'child.jpg',1,1)")
    conn.commit()
    conn.close()
    _assign(dk_a, 2, 10)
    _assign(dk_a, 3, 10)
    _assign(dk_a, 4, 21)
    _assign(dk_a, 5, 20)

    prefix_a = {"/Photos/TestVol": str(photos_dir)}
    facet = sqlite3.connect(facet_db)
    import_digikam_tags(
        facet,
        catalog_id="cat-a",
        catalog_label="Catalog A",
        digikam_db_path=str(dk_a),
        root_prefix_map=prefix_a,
        dry_run=False,
    )
    import_digikam_tags(
        facet,
        catalog_id="cat-b",
        catalog_label="Catalog B",
        digikam_db_path=str(dk_b),
        root_prefix_map=prefix_a,
        dry_run=False,
    )
    facet.close()
    mtime_a = dk_a.stat().st_mtime
    return {
        "facet_db": facet_db,
        "paths": paths,
        "dk_a": dk_a,
        "mtime_a": mtime_a,
        "root_arch": path_key_from_segments(["Architecture"]),
        "places_arch": path_key_from_segments(["Places", "Architecture"]),
        "places_root": path_key_from_segments(["Places"]),
    }


def _create_app_no_auth():
    app = create_app()
    user = CurrentUser(user_id="t1", role="user", display_name="Test")
    app.dependency_overrides[get_optional_user] = lambda: None
    app.dependency_overrides[require_authenticated] = lambda: user
    return app


def _client(db_path: str):
    app = _create_app_no_auth()
    import api.db_helpers as db_helpers
    db_helpers._side_table_present.clear()
    ctx = (
        mock.patch("db.DEFAULT_DB_PATH", db_path),
        mock.patch("api.db_helpers.DEFAULT_DB_PATH", db_path),
        mock.patch("api.routers.gallery.get_db", _conn_factory(db_path)),
        mock.patch("api.routers.gallery.get_async_db", _async_conn_factory(db_path)),
        mock.patch("api.routers.gallery.VIEWER_CONFIG", _VIEWER_CONFIG),
        mock.patch("api.db_helpers._existing_columns_cache", _existing_columns(db_path)),
        mock.patch("api.routers.filter_options.get_db", _conn_factory(db_path)),
        mock.patch.dict("api.config._count_cache", {}, clear=True),
    )
    return app, ctx


def test_api_digikam_architecture_filter_separate_from_ai(demo_lib):
    db_path = str(demo_lib["facet_db"])
    app, ctx = _client(db_path)
    arch = demo_lib["root_arch"]
    with ctx[0], ctx[1], ctx[2], ctx[3], ctx[4], ctx[5], ctx[6], ctx[7]:
        client = TestClient(app)
        dk = client.get(
            "/api/photos",
            params={
                "page": 1,
                "tag_provenance": "digikam",
                "digikam_catalog": "cat-a",
                "digikam_tag_path": arch,
            },
        )
        assert dk.status_code == 200
        dk_paths = {p["path"] for p in dk.json()["photos"]}
        assert demo_lib["paths"]["dk_only"] in dk_paths
        assert demo_lib["paths"]["both"] in dk_paths
        assert demo_lib["paths"]["ai_only"] not in dk_paths

        ai = client.get("/api/photos", params={"page": 1, "tag_provenance": "ai", "tag": "architecture"})
        ai_paths = {p["path"] for p in ai.json()["photos"]}
        assert demo_lib["paths"]["ai_only"] in ai_paths
        assert demo_lib["paths"]["both"] in ai_paths
        assert demo_lib["paths"]["dk_only"] not in ai_paths

        homonym = client.get(
            "/api/photos",
            params={
                "page": 1,
                "tag_provenance": "digikam",
                "digikam_catalog": "cat-a",
                "digikam_tag_path": demo_lib["places_arch"],
            },
        )
        hom_paths = {p["path"] for p in homonym.json()["photos"]}
        assert demo_lib["paths"]["places"] in hom_paths
        assert demo_lib["paths"]["dk_only"] not in hom_paths


def test_api_filter_options_lists_catalogs_and_tags(demo_lib):
    db_path = str(demo_lib["facet_db"])
    app, ctx = _client(db_path)
    with ctx[0], ctx[1], ctx[2], ctx[3], ctx[4], ctx[5], ctx[6], ctx[7]:
        client = TestClient(app)
        response = client.get("/api/filter_options/digikam_catalogs")
        catalogs = response.json()["catalogs"]
        assert {c["id"] for c in catalogs} == {"cat-a", "cat-b"}
        assert all(set(c) == {"id", "label"} for c in catalogs)
        assert str(Path(demo_lib["facet_db"]).parent) not in response.text
        tags = client.get(
            "/api/filter_options/digikam_tags", params={"catalog_id": "cat-a"}
        ).json()["tags"]
        display = {t["display_path"] for t in tags}
        assert "Architecture" in display
        assert "Places|Architecture" in display


def test_descendants_toggle(demo_lib):
    db_path = str(demo_lib["facet_db"])
    app, ctx = _client(db_path)
    places = demo_lib["places_root"]
    with ctx[0], ctx[1], ctx[2], ctx[3], ctx[4], ctx[5], ctx[6], ctx[7]:
        client = TestClient(app)
        with_desc = client.get(
            "/api/photos",
            params={
                "page": 1,
                "tag_provenance": "digikam",
                "digikam_catalog": "cat-a",
                "digikam_tag_path": places,
            },
        ).json()["photos"]
        without_desc = client.get(
            "/api/photos",
            params={
                "page": 1,
                "tag_provenance": "digikam",
                "digikam_catalog": "cat-a",
                "digikam_tag_path": places,
                "digikam_include_descendants": "0",
            },
        ).json()["photos"]
        assert len(with_desc) >= len(without_desc)
        assert {p["path"] for p in without_desc} <= {p["path"] for p in with_desc}


def test_demo_sources_unchanged_after_reads(demo_lib):
    assert demo_lib["dk_a"].stat().st_mtime == demo_lib["mtime_a"]
    aux = list(demo_lib["dk_a"].parent.glob("digikam4.db*"))
    assert [p.name for p in aux] == ["digikam4.db"]
