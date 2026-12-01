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
_EXCLUDED_TAG_LIMIT = 50
_DIGIKAM_TABLES = ("AlbumRoots", "Albums", "ImageTags", "Images", "Tags")
# digiKam TagsCache::propertyNameDigikamInternalTag. Written into user databases;
# the match is this exact property name, not the tag's display name.
_INTERNAL_TAG_PROPERTY = "internalTag"
_AI_QUERY_CHUNK = 400


def _catalog_read_message(exc: ConsistentReadError) -> str:
    """Explain a refused catalog read without asking anyone to delete a journal."""
    detail = str(exc)
    if exc.reason == "busy":
        return (
            "The digiKam catalog files changed while they were copied, so the snapshot "
            "was discarded. Quit digiKam completely and retry. Identical fingerprints "
            "only mean those bytes did not change during the copy; they do not prove "
            "that no writer exists. Nothing was written beside the catalog, and no "
            f"journal was removed. Detail: {detail}"
        )
    if exc.reason == "writer_active":
        return (
            "Refusing to read the digiKam catalog while digiKam is running or a process "
            "has the catalog open. Quit digiKam completely and retry. A process check on "
            "this computer is not a guarantee against every possible writer. Nothing was "
            f"written beside the catalog, and no journal was removed. Detail: {detail}"
        )
    if exc.reason == "ambiguous":
        return (
            "Refusing to read the digiKam catalog because it is not possible to establish "
            "that it is closed. Close digiKam and retry once process and file checks can "
            "run. The catalog was not read. Nothing was written, and no journal was "
            f"removed. Detail: {detail}"
        )
    if exc.reason in {"journal_missing", "invalid", "interrupted"}:
        return (
            f"{detail} The reader did not remove or checkpoint any journal."
        )
    return detail


def open_digikam_catalog(db_path: str | os.PathLike[str]) -> sqlite3.Connection:
    """Open a consistent read-only view of a digiKam catalog.

    The source directory is not written. See ``processing.sqlite_readonly``.
    """
    resolved = Path(db_path).resolve()
    if not resolved.is_file():
        raise DigiKamCatalogError(
            f"digiKam database not found: {resolved}", reason="missing")
    try:
        conn = open_consistent_readonly(resolved, require_closed=True)
    except ConsistentReadError as exc:
        message = _catalog_read_message(exc)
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


def _load_tags(conn: sqlite3.Connection) -> dict[int, dict[str, Any]]:
    by_id: dict[int, dict[str, Any]] = {}
    for row in conn.execute("SELECT id, pid, name FROM Tags"):
        by_id[int(row["id"])] = {
            "id": int(row["id"]),
            "pid": int(row["pid"] or 0),
            "name": row["name"] if isinstance(row["name"], str) else "",
        }
    return by_id


def _internal_marker_ids(conn: sqlite3.Connection) -> tuple[set[int], str]:
    """Tags digiKam itself marks with the ``internalTag`` property.

    Returns ``(ids, "absent")`` when the catalog has no ``TagProperties`` table.
    A missing table is not a name search: nothing is excluded. A table that
    cannot say which tag carries the property fails the read.
    """
    tables = {
        row[0]
        for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")
    }
    if "TagProperties" not in tables:
        return set(), "absent"
    columns = {row[1] for row in conn.execute("PRAGMA table_info(TagProperties)")}
    if not {"tagid", "property"} <= columns:
        raise DigiKamCatalogError(
            "TagProperties has no tagid and property columns, so internal tags "
            "cannot be identified. Nothing was imported.",
            reason="invalid",
        )
    marked = {
        int(row[0])
        for row in conn.execute(
            "SELECT DISTINCT tagid FROM TagProperties WHERE property = ?",
            (_INTERNAL_TAG_PROPERTY,),
        )
        if row[0] is not None
    }
    return marked, "present"


def _exclusion_reasons(by_id: dict[int, dict[str, Any]], marked: set[int]) -> dict[int, str]:
    """Map each technical tag to ``internal_property`` or ``internal_descendant``.

    A tag is technical when it carries ``internalTag`` or when one of its
    ancestors does. The tag name is not consulted. A cycle fails the read
    instead of excluding an arbitrary part of the tree.
    """
    reasons: dict[int, str] = {}
    visiting: set[int] = set()

    def classify(tag_id: int) -> str | None:
        if tag_id in reasons:
            return reasons[tag_id]
        if tag_id in visiting:
            raise DigiKamCatalogError(
                "digiKam tag parents form a cycle, so internal tags cannot be "
                "separated from user tags. Nothing was imported.",
                reason="invalid",
            )
        node = by_id.get(tag_id)
        if node is None:
            return None
        visiting.add(tag_id)
        parent_reason = None
        parent_id = node["pid"]
        if parent_id and parent_id != tag_id and parent_id in by_id:
            parent_reason = classify(parent_id)
        visiting.remove(tag_id)
        if tag_id in marked:
            reasons[tag_id] = "internal_property"
            return reasons[tag_id]
        if parent_reason:
            reasons[tag_id] = "internal_descendant"
            return reasons[tag_id]
        return None

    for tag_id in by_id:
        classify(tag_id)
    return reasons


def _display_chain(by_id: dict[int, dict[str, Any]], tag_id: int, cache: dict[int, str]) -> str:
    if tag_id in cache:
        return cache[tag_id]
    node = by_id[tag_id]
    name = " ".join((node["name"] or "").split()) or "(unnamed)"
    parent_id = node["pid"]
    if parent_id and parent_id != tag_id and parent_id in by_id:
        cache[tag_id] = _display_chain(by_id, parent_id, cache) + "|" + name
    else:
        cache[tag_id] = name
    return cache[tag_id]


def _empty_reason_counts() -> dict[str, int]:
    return {
        "tag_definitions": 0,
        "assignments": 0,
        "mapped_assignments": 0,
        "in_facet_assignments": 0,
        "not_in_facet_assignments": 0,
        "unmapped_assignments": 0,
    }


def _build_tag_paths(
    by_id: dict[int, dict[str, Any]],
    excluded: set[int],
) -> dict[int, dict[str, Any]]:
    usable: dict[int, dict[str, Any]] = {}
    for tag_id, node in by_id.items():
        if tag_id in excluded:
            continue
        try:
            name = normalize_segment(node["name"])
        except DigiKamCatalogError:
            logger.warning("Skipping digiKam tag id %s: invalid name", tag_id)
            continue
        usable[tag_id] = {"id": tag_id, "pid": node["pid"], "name": name}
    cache: dict[int, tuple[list[str], str, str, str | None]] = {}

    def resolve(tag_id: int) -> tuple[list[str], str, str, str | None]:
        if tag_id in cache:
            return cache[tag_id]
        node = usable.get(tag_id)
        if node is None:
            raise DigiKamCatalogError(f"unknown digiKam tag id {tag_id}")
        if node["pid"] and node["pid"] in usable:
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
    for tag_id in usable:
        segments, path_key, display_path, parent_path_key = resolve(tag_id)
        result[tag_id] = {
            "digi_tag_id": tag_id,
            "name": segments[-1],
            "name_key": segments[-1].casefold(),
            "path_key": path_key,
            "display_path": display_path,
            "parent_path_key": parent_path_key,
            "root_name": segments[0],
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
    facet_paths: set[str] | None = None,
    scope_paths: set[str] | None = None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Read importable assignments and count technical tags that were left out.

    Technical tags are those carrying digiKam's ``internalTag`` property and
    their descendants. User tags that merely share a name, including ``People``
    and a tag named ``_Digikam_Internal_Tags_`` outside that tree, stay.
    """
    by_id = _load_tags(dk_conn)
    marked, marker_table = _internal_marker_ids(dk_conn)
    reasons = _exclusion_reasons(by_id, marked)
    tag_paths = _build_tag_paths(by_id, set(reasons))
    reason_counts = {
        "internal_property": _empty_reason_counts(),
        "internal_descendant": _empty_reason_counts(),
    }
    for tag_id, reason in reasons.items():
        reason_counts[reason]["tag_definitions"] += 1
    per_tag_assignments: dict[int, int] = {tag_id: 0 for tag_id in reasons}
    display_cache: dict[int, str] = {}
    unmapped_roots: set[str] = set()
    unmapped_assignments = 0
    stats: dict[str, Any] = {"image_tag_rows": 0, "marker_table": marker_table}
    assignments: list[dict[str, Any]] = []
    query = """
        SELECT it.tagid, ar.specificPath, alb.relativePath, i.name
        FROM ImageTags it
        JOIN Images i ON i.id = it.imageid
        JOIN Albums alb ON alb.id = i.album
        JOIN AlbumRoots ar ON ar.id = alb.albumRoot
    """
    for row in dk_conn.execute(query):
        stats["image_tag_rows"] += 1
        tag_id = int(row["tagid"])
        exclusion_reason = reasons.get(tag_id)
        facet_path, path_reason = _resolve_album_path(
            row["specificPath"], row["relativePath"], row["name"], prefix_map)
        if exclusion_reason is not None:
            bucket = reason_counts[exclusion_reason]
            bucket["assignments"] += 1
            per_tag_assignments[tag_id] = per_tag_assignments.get(tag_id, 0) + 1
            if facet_path is None:
                bucket["unmapped_assignments"] += 1
                continue
            if scope_paths is not None and facet_path not in scope_paths:
                continue
            bucket["mapped_assignments"] += 1
            if facet_paths is not None and facet_path in facet_paths:
                bucket["in_facet_assignments"] += 1
            else:
                bucket["not_in_facet_assignments"] += 1
            continue
        tag_info = tag_paths.get(tag_id)
        if tag_info is None:
            continue
        if facet_path is None:
            if path_reason == "unmapped_album_root":
                unmapped_assignments += 1
                unmapped_roots.add((row["specificPath"] or "").rstrip("/"))
            continue
        if scope_paths is not None and facet_path not in scope_paths:
            continue
        assignments.append({
            "catalog_id": catalog_id,
            "facet_path": facet_path,
            **tag_info,
        })
    excluded_tags: list[dict[str, Any]] = []
    ordered = sorted(
        reasons.items(),
        key=lambda item: (_display_chain(by_id, item[0], display_cache), item[0]),
    )
    for tag_id, reason in ordered:
        if len(excluded_tags) >= _EXCLUDED_TAG_LIMIT:
            break
        excluded_tags.append({
            "digi_tag_id": tag_id,
            "display_path": _display_chain(by_id, tag_id, display_cache),
            "reason": reason,
            "assignments": per_tag_assignments.get(tag_id, 0),
        })
    stats["unmapped_assignments"] = unmapped_assignments
    stats["unmapped_roots"] = sorted(unmapped_roots)
    stats["excluded_internal"] = {
        "marker_table": marker_table,
        "tag_definitions": sum(item["tag_definitions"] for item in reason_counts.values()),
        "assignments": sum(item["assignments"] for item in reason_counts.values()),
        "mapped_assignments": sum(item["mapped_assignments"] for item in reason_counts.values()),
        "in_facet_assignments": sum(item["in_facet_assignments"] for item in reason_counts.values()),
        "not_in_facet_assignments": sum(
            item["not_in_facet_assignments"] for item in reason_counts.values()),
        "unmapped_assignments": sum(item["unmapped_assignments"] for item in reason_counts.values()),
        "reasons": reason_counts,
        "tags": excluded_tags,
        "tags_truncated": len(reasons) > len(excluded_tags),
    }
    return assignments, stats


def _plan_entry(entries: list[dict], item: dict) -> None:
    if len(entries) < _PLAN_DETAIL_LIMIT:
        entries.append(item)


def _split_ai_tags(tags: str | None) -> set[str]:
    if not tags:
        return set()
    return {part.strip().casefold() for part in str(tags).split(",") if part.strip()}


def _ai_tokens_for(conn: sqlite3.Connection, paths: set[str]) -> dict[str, set[str]]:
    found: dict[str, set[str]] = {}
    ordered = list(paths)
    for start in range(0, len(ordered), _AI_QUERY_CHUNK):
        chunk = ordered[start:start + _AI_QUERY_CHUNK]
        placeholders = ",".join("?" * len(chunk))
        for path, tags in conn.execute(
            f"SELECT path, tags FROM photos WHERE path IN ({placeholders})",
            chunk,
        ):
            found[path] = _split_ai_tags(tags)
    return found


def _tag_root_summary(
    assignments: dict[tuple[str, str, str], dict],
    existing: dict,
    ai_by_path: dict[str, set[str]],
) -> list[dict[str, Any]]:
    """Per root tag: distinct in-library photos, assignments, and AI overlap.

    A nested homonym such as ``Places|Architecture`` is counted under ``Places``,
    not under the root tag ``Architecture``.
    """
    buckets: dict[str, dict[str, Any]] = {}
    for key, row in assignments.items():
        name = row["root_name"]
        bucket = buckets.get(name)
        if bucket is None:
            bucket = {"photos": set(), "assignments": 0, "would_add": 0, "would_keep": 0}
            buckets[name] = bucket
        bucket["assignments"] += 1
        bucket["photos"].add(key[0])
        if key in existing:
            bucket["would_keep"] += 1
        else:
            bucket["would_add"] += 1
    summary = []
    for name in sorted(buckets):
        bucket = buckets[name]
        token = name.casefold()
        with_ai = 0
        with_token = 0
        for path in bucket["photos"]:
            tokens = ai_by_path.get(path, set())
            if tokens:
                with_ai += 1
            if token in tokens:
                with_token += 1
        summary.append({
            "name": name,
            "photos": len(bucket["photos"]),
            "assignments": bucket["assignments"],
            "would_add": bucket["would_add"],
            "would_keep": bucket["would_keep"],
            "photos_with_ai_tags": with_ai,
            "photos_with_same_ai_token": with_token,
        })
    return summary


def _reconcile_refusal(
    removals: list[tuple[str, str, str]],
    catalog_assignments: dict,
    catalog_stats: dict[str, Any],
    ambiguous_assignments: int,
    root_prefix_map: dict[str, str],
) -> str | None:
    """Why removing these assignments cannot be trusted, or None.

    A removal means "digiKam no longer tags this photo". That only holds when every
    catalog root resolved, the read produced assignments, and the photo lies under
    a mapped root, so its absence from the read is a real absence.
    """
    if not removals:
        return None
    if catalog_stats.get("unmapped_assignments"):
        return "unmapped_album_roots"
    if ambiguous_assignments:
        return "ambiguous_assignments"
    if not catalog_assignments:
        return "empty_catalog_read"
    roots = [os.path.normpath(value) for value in root_prefix_map.values() if value]
    for photo_path, _catalog, _key in removals:
        if not any(photo_path == root or photo_path.startswith(root.rstrip(os.sep) + os.sep)
                   for root in roots):
            return "removal_outside_mapped_roots"
    return None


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
                dk_conn,
                prefix_map=root_prefix_map,
                catalog_id=catalog_id,
                facet_paths=facet_paths,
                scope_paths=scope,
            )
        except (DigiKamCatalogError, sqlite3.Error) as exc:
            failure = {"error": "catalog_read_failed", "message": str(exc)}
            reason = getattr(exc, "reason", None)
            if reason:
                failure["reason"] = reason
            return failure

    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%fZ")
    entries: list[dict] = []
    would_add = would_keep = would_remove = 0
    missing_assignments = 0
    missing_paths: set[str] = set()
    ambiguous_assignments = 0
    catalog_assignments: dict[tuple[str, str, str], dict] = {}

    for row in catalog_rows:
        path = row["facet_path"]
        if scope is not None and path not in scope:
            continue
        if path not in facet_paths:
            missing_assignments += 1
            missing_paths.add(path)
            _plan_entry(entries, {
                "facet_path": path,
                "display_path": row["display_path"],
                "reason": "not_in_facet",
            })
            continue
        key = (path, catalog_id, row["path_key"])
        if key in catalog_assignments:
            ambiguous_assignments += 1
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

    useful_photos = {key[0] for key in catalog_assignments}
    ai_by_path = _ai_tokens_for(facet_conn, useful_photos)
    excluded = catalog_stats["excluded_internal"]
    result = {
        "dry_run": dry_run,
        "catalog_id": catalog_id,
        "reconcile": reconcile,
        "would_add": would_add,
        "would_keep": would_keep,
        "would_remove": would_remove,
        "photos_with_useful_tag": len(useful_photos),
        "importable_assignments": would_add + would_keep,
        "importable_tag_definitions": len({row["path_key"] for row in catalog_assignments.values()}),
        "not_in_facet": {"photos": len(missing_paths), "assignments": missing_assignments},
        "unmapped_album_roots": {
            "roots": catalog_stats["unmapped_roots"],
            "assignments": catalog_stats["unmapped_assignments"],
        },
        "ambiguous_assignments": ambiguous_assignments,
        "excluded_internal": excluded,
        "tag_roots": _tag_root_summary(catalog_assignments, existing, ai_by_path),
        "catalog_stats": {
            "image_tag_rows": catalog_stats["image_tag_rows"],
            "marker_table": catalog_stats["marker_table"],
        },
        "entries": entries,
        "entries_truncated": (would_add + would_remove) > len(entries),
    }

    refusal = _reconcile_refusal(removals, catalog_assignments, catalog_stats,
                                 ambiguous_assignments, root_prefix_map)
    if refusal:
        result["error"] = "reconcile_refused"
        result["reason"] = refusal
        return result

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
        tag_defs = {row["path_key"]: row for row in catalog_assignments.values()}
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
