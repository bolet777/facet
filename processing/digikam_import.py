"""Import tag assignments from a digiKam SQLite catalog into Facet (read-only on the catalog)."""

from __future__ import annotations

import json
import logging
import os
import sqlite3
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from db.digikam import (
    DigiKamCatalogError,
    create_digikam_schema,
    digikam_tables_present,
    display_path_from_segments,
    normalize_segment,
    path_key_from_segments,
)
from db.transactions import savepoint
from processing.sqlite_readonly import ConsistentReadError, open_consistent_readonly

logger = logging.getLogger(__name__)

_PLAN_DETAIL_LIMIT = 200
_DIGIKAM_TABLES = ("AlbumRoots", "Albums", "ImageTags", "Images", "Tags")


def open_digikam_catalog(db_path: str | os.PathLike[str]) -> sqlite3.Connection:
    """Open a consistent read-only view of a digiKam catalog.

    The source directory is not written. See ``processing.sqlite_readonly``.
    """
    resolved = Path(db_path).resolve()
    if not resolved.is_file():
        raise DigiKamCatalogError(
            f"digiKam database not found: {resolved}", reason="missing")
    try:
        conn = open_consistent_readonly(resolved)
    except ConsistentReadError as exc:
        message = str(exc)
        if exc.reason == "busy":
            message = (
                "digiKam catalog changed while it was read. Close digiKam, or leave it "
                "open without writing, and retry. The catalog files were not modified."
            )
        raise DigiKamCatalogError(message, reason=exc.reason) from exc
    try:
        conn.row_factory = sqlite3.Row
        found = {
            row[0]
            for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table'"
            )
        }
        missing = [name for name in _DIGIKAM_TABLES if name not in found]
        if missing:
            raise DigiKamCatalogError(
                "digiKam catalog is incomplete (missing " + ", ".join(missing) + ")",
                reason="invalid",
            )
        return conn
    except Exception:
        conn.close()
        raise


def _build_tag_paths(conn: sqlite3.Connection) -> dict[int, dict[str, Any]]:
    rows = conn.execute("SELECT id, pid, name FROM Tags").fetchall()
    if not rows:
        return {}
    by_id: dict[int, dict[str, Any]] = {}
    for row in rows:
        try:
            name = normalize_segment(row["name"])
        except DigiKamCatalogError:
            logger.warning("Skipping digiKam tag id %s: invalid name", row["id"])
            continue
        by_id[int(row["id"])] = {"id": int(row["id"]), "pid": int(row["pid"] or 0), "name": name}
    cache: dict[int, tuple[list[str], str, str, str | None]] = {}

    def resolve(tag_id: int) -> tuple[list[str], str, str, str | None]:
        if tag_id in cache:
            return cache[tag_id]
        node = by_id.get(tag_id)
        if node is None:
            raise DigiKamCatalogError(f"unknown digiKam tag id {tag_id}")
        if node["pid"] and node["pid"] in by_id:
            parent_segments, _, _, parent_key = resolve(node["pid"])
            segments = [*parent_segments, node["name"]]
            parent_path_key = parent_key
        else:
            segments = [node["name"]]
            parent_path_key = None
        path_key = path_key_from_segments(segments)
        display_path = display_path_from_segments(segments)
        cache[tag_id] = (segments, path_key, display_path, parent_path_key)
        return cache[tag_id]

    result: dict[int, dict[str, Any]] = {}
    for tag_id in by_id:
        segments, path_key, display_path, parent_path_key = resolve(tag_id)
        result[tag_id] = {
            "digi_tag_id": tag_id,
            "name": segments[-1],
            "name_key": segments[-1].casefold(),
            "path_key": path_key,
            "display_path": display_path,
            "parent_path_key": parent_path_key,
        }
    return result


def _resolve_album_path(specific_path: str, relative_path: str, image_name: str,
                        prefix_map: dict[str, str]) -> tuple[str | None, str | None]:
    root = (specific_path or "").rstrip("/")
    facet_root = prefix_map.get(root)
    if facet_root is None:
        return None, "unmapped_album_root"
    parts = [facet_root.rstrip("/")]
    rel = (relative_path or "").strip("/")
    if rel:
        parts.append(rel)
    parts.append(image_name)
    joined = "/".join(parts)
    return os.path.normpath(joined), None


def _scope_paths(conn: sqlite3.Connection, root: str | None) -> set[str] | None:
    if root is None:
        return None
    root_norm = os.path.normpath(os.path.abspath(root))
    rows = conn.execute("SELECT path FROM photos WHERE path = ? OR path LIKE ?",
                        (root_norm, root_norm + os.sep + "%")).fetchall()
    return {row[0] for row in rows}


def read_digikam_assignments(
    dk_conn: sqlite3.Connection,
    *,
    prefix_map: dict[str, str],
    catalog_id: str,
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    tag_paths = _build_tag_paths(dk_conn)
    stats = {"catalog_tags": len(tag_paths), "image_tags": 0, "unmapped_roots": 0, "missing_images": 0}
    assignments: list[dict[str, Any]] = []
    query = """
        SELECT it.tagid, ar.specificPath, alb.relativePath, i.name
        FROM ImageTags it
        JOIN Images i ON i.id = it.imageid
        JOIN Albums alb ON alb.id = i.album
        JOIN AlbumRoots ar ON ar.id = alb.albumRoot
    """
    for row in dk_conn.execute(query):
        stats["image_tags"] += 1
        tag_id = int(row["tagid"])
        tag_info = tag_paths.get(tag_id)
        if tag_info is None:
            continue
        facet_path, reason = _resolve_album_path(
            row["specificPath"], row["relativePath"], row["name"], prefix_map)
        if facet_path is None:
            if reason == "unmapped_album_root":
                stats["unmapped_roots"] += 1
            continue
        assignments.append({
            "catalog_id": catalog_id,
            "facet_path": facet_path,
            "digi_tag_id": tag_id,
            **tag_info,
        })
    return assignments, stats


def _plan_entry(entries: list[dict], item: dict) -> None:
    if len(entries) < _PLAN_DETAIL_LIMIT:
        entries.append(item)


def import_digikam_tags(
    facet_conn: sqlite3.Connection,
    *,
    catalog_id: str,
    catalog_label: str,
    digikam_db_path: str,
    root_prefix_map: dict[str, str],
    dry_run: bool = False,
    reconcile: bool = False,
    scope_root: str | None = None,
) -> dict[str, Any]:
    """Preview or apply digiKam tag assignments for photos already in Facet."""
    if not catalog_id or not catalog_id.strip():
        raise DigiKamCatalogError("catalog_id is required")
    catalog_id = catalog_id.strip()
    if not dry_run:
        create_digikam_schema(facet_conn)

    scope = _scope_paths(facet_conn, scope_root)
    facet_paths = {
        row[0] for row in facet_conn.execute("SELECT path FROM photos").fetchall()
    }

    try:
        dk_conn = open_digikam_catalog(digikam_db_path)
    except (DigiKamCatalogError, sqlite3.Error) as exc:
        failure: dict[str, Any] = {
            "error": "catalog_unavailable",
            "message": str(exc),
        }
        reason = getattr(exc, "reason", None)
        if reason:
            failure["reason"] = reason
        return failure

    with closing(dk_conn):
        try:
            catalog_rows, catalog_stats = read_digikam_assignments(
                dk_conn, prefix_map=root_prefix_map, catalog_id=catalog_id)
        except (DigiKamCatalogError, sqlite3.Error) as exc:
            return {"error": "catalog_read_failed", "message": str(exc), "partial": True}

    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%fZ")
    entries: list[dict] = []
    would_add = would_keep = would_remove = 0
    missing_in_facet = ambiguous = 0
    catalog_assignments: dict[tuple[str, str, str], dict] = {}

    for row in catalog_rows:
        path = row["facet_path"]
        if scope is not None and path not in scope:
            continue
        if path not in facet_paths:
            missing_in_facet += 1
            _plan_entry(entries, {
                "facet_path": path,
                "display_path": row["display_path"],
                "reason": "not_in_facet",
            })
            continue
        key = (path, catalog_id, row["path_key"])
        if key in catalog_assignments:
            ambiguous += 1
            _plan_entry(entries, {"facet_path": path, "display_path": row["display_path"],
                                  "reason": "duplicate_catalog_assignment"})
            continue
        catalog_assignments[key] = row

    existing = {}
    if digikam_tables_present(facet_conn):
        for r in facet_conn.execute(
            "SELECT photo_path, catalog_id, path_key, display_path "
            "FROM photo_digikam_tag_assignments WHERE catalog_id=?",
            (catalog_id,),
        ):
            existing[(r[0], r[1], r[2])] = r[3]

    tombstones = set()
    if digikam_tables_present(facet_conn):
        for r in facet_conn.execute(
            "SELECT photo_path, catalog_id, path_key FROM digikam_assignment_tombstones WHERE catalog_id=?",
            (catalog_id,),
        ):
            tombstones.add((r[0], r[1], r[2]))

    for key, row in catalog_assignments.items():
        if key in existing:
            would_keep += 1
        else:
            would_add += 1
            _plan_entry(entries, {
                "facet_path": key[0],
                "display_path": row["display_path"],
                "path_key": row["path_key"],
                "change": "add",
            })

    removals: list[tuple[str, str, str]] = []
    if reconcile:
        for key in existing:
            if key not in catalog_assignments and key not in tombstones:
                if scope is None or key[0] in scope:
                    removals.append(key)
                    would_remove += 1
                    _plan_entry(entries, {
                        "facet_path": key[0],
                        "display_path": existing[key],
                        "path_key": key[2],
                        "change": "remove",
                    })

    result = {
        "dry_run": dry_run,
        "catalog_id": catalog_id,
        "reconcile": reconcile,
        "would_add": would_add,
        "would_keep": would_keep,
        "would_remove": would_remove,
        "missing_in_facet": missing_in_facet,
        "ambiguous": ambiguous,
        "catalog_stats": catalog_stats,
        "entries": entries,
        "entries_truncated": (would_add + would_remove) > len(entries),
    }

    if dry_run:
        return result

    with savepoint(facet_conn):
        facet_conn.execute(
            "INSERT INTO digikam_catalog_sources(catalog_id, label, db_path, root_prefix_map, updated_at) "
            "VALUES (?,?,?,?,?) "
            "ON CONFLICT(catalog_id) DO UPDATE SET "
            "label=excluded.label, db_path=excluded.db_path, "
            "root_prefix_map=excluded.root_prefix_map, updated_at=excluded.updated_at",
            (catalog_id, catalog_label, str(Path(digikam_db_path).resolve()),
             json.dumps(root_prefix_map, ensure_ascii=False, sort_keys=True), now),
        )
        tag_defs = {row["path_key"]: row for row in catalog_rows}
        for path_key, row in tag_defs.items():
            facet_conn.execute(
                "INSERT INTO digikam_tag_definitions"
                "(catalog_id, path_key, digi_tag_id, name, name_key, parent_path_key, display_path) "
                "VALUES (?,?,?,?,?,?,?) "
                "ON CONFLICT(catalog_id, path_key) DO UPDATE SET "
                "digi_tag_id=excluded.digi_tag_id, name=excluded.name, name_key=excluded.name_key, "
                "parent_path_key=excluded.parent_path_key, display_path=excluded.display_path",
                (catalog_id, path_key, row["digi_tag_id"], row["name"], row["name_key"],
                 row["parent_path_key"], row["display_path"]),
            )

        added = 0
        for key, row in catalog_assignments.items():
            if key in existing:
                continue
            if key in tombstones:
                continue
            facet_conn.execute(
                "INSERT OR IGNORE INTO photo_digikam_tag_assignments "
                "(photo_path, catalog_id, path_key, display_path, digi_tag_id, synced_at) "
                "VALUES (?,?,?,?,?,?)",
                (key[0], catalog_id, key[2], row["display_path"], row["digi_tag_id"], now),
            )
            added += facet_conn.execute("SELECT changes()").fetchone()[0]

        removed = 0
        if reconcile:
            for photo_path, cat, path_key in removals:
                facet_conn.execute(
                    "DELETE FROM photo_digikam_tag_assignments "
                    "WHERE photo_path=? AND catalog_id=? AND path_key=?",
                    (photo_path, cat, path_key),
                )
                removed += facet_conn.execute("SELECT changes()").fetchone()[0]

        result["added"] = added
        result["removed"] = removed

    return result


def digikam_catalogs_from_config(config: dict) -> list[dict[str, Any]]:
    block = config.get("digikam") or {}
    catalogs = block.get("catalogs") or []
    if not isinstance(catalogs, list):
        return []
    result = []
    for entry in catalogs:
        if not isinstance(entry, dict) or not entry.get("id"):
            continue
        result.append(entry)
    return result
