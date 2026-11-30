"""DigiKam catalog tag assignments stored apart from AI and manual flat tags.

Assignments are keyed by a stable ``(catalog_id, path_key)`` identity derived from
the tag's hierarchical path inside one digiKam database, not by digiKam's numeric
tag id alone (ids are only meaningful within a single catalog file).
"""

from __future__ import annotations

import json
import unicodedata
from typing import Any

from db.schema import (
    DIGIKAM_ASSIGNMENT_TOMBSTONES_COLUMNS,
    DIGIKAM_CATALOG_SOURCES_COLUMNS,
    DIGIKAM_SYNC_RECEIPTS_COLUMNS,
    DIGIKAM_TAG_DEFINITIONS_COLUMNS,
    PHOTO_DIGIKAM_TAG_ASSIGNMENTS_COLUMNS,
)

PATH_KEY_SEP = "\x1f"
DISPLAY_PATH_SEP = "|"


class DigiKamCatalogError(ValueError):
    """The digiKam catalog could not be read or interpreted.

    ``reason`` is a stable token (``missing``, ``busy``, ``writer_active``,
    ``ambiguous``, ``journal_missing``, ``invalid``, ``interrupted``). A failed
    read is never an empty catalog and never a proposal to delete a journal.
    """

    def __init__(self, message: str, *, reason: str = "unavailable") -> None:
        super().__init__(message)
        self.reason = reason


def normalize_segment(value: str) -> str:
    if not isinstance(value, str):
        raise DigiKamCatalogError("tag name must be text")
    text = unicodedata.normalize("NFC", value)
    if any(unicodedata.category(ch) in {"Cc", "Cf"} for ch in text):
        raise DigiKamCatalogError("tag name must not contain control or format characters")
    text = " ".join(text.strip().split())
    if not text or len(text) > 64:
        raise DigiKamCatalogError("tag name must be 1–64 characters")
    return text


def path_key_from_segments(segments: list[str]) -> str:
    return PATH_KEY_SEP.join(s.casefold() for s in segments)


def display_path_from_segments(segments: list[str]) -> str:
    return DISPLAY_PATH_SEP.join(segments)


def parse_root_prefix_map(raw: str | dict[str, str] | None) -> dict[str, str]:
    if raw is None or raw == "":
        return {}
    if isinstance(raw, dict):
        result = {str(k).rstrip("/"): str(v).rstrip("/") for k, v in raw.items()}
        return result
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise DigiKamCatalogError("root_prefix_map must be JSON") from exc
    if not isinstance(data, dict):
        raise DigiKamCatalogError("root_prefix_map must be a JSON object")
    return {str(k).rstrip("/"): str(v).rstrip("/") for k, v in data.items()}


def create_digikam_schema(conn) -> None:
    from db.schema import _build_create_table_sql

    conn.execute(
        _build_create_table_sql(
            "digikam_catalog_sources",
            DIGIKAM_CATALOG_SOURCES_COLUMNS,
            constraints=["PRIMARY KEY (catalog_id)"],
        )
    )
    conn.execute(
        _build_create_table_sql(
            "digikam_tag_definitions",
            DIGIKAM_TAG_DEFINITIONS_COLUMNS,
            constraints=["PRIMARY KEY (catalog_id, path_key)"],
        )
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_digikam_tag_definitions_catalog_name "
        "ON digikam_tag_definitions(catalog_id, name_key)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_digikam_tag_definitions_parent "
        "ON digikam_tag_definitions(catalog_id, parent_path_key)"
    )
    conn.execute(
        _build_create_table_sql(
            "photo_digikam_tag_assignments",
            PHOTO_DIGIKAM_TAG_ASSIGNMENTS_COLUMNS,
            constraints=["PRIMARY KEY (photo_path, catalog_id, path_key)"],
        )
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_photo_digikam_tags_catalog_path "
        "ON photo_digikam_tag_assignments(catalog_id, path_key, photo_path)"
    )
    conn.execute(
        _build_create_table_sql(
            "digikam_assignment_tombstones",
            DIGIKAM_ASSIGNMENT_TOMBSTONES_COLUMNS,
            constraints=["PRIMARY KEY (photo_path, catalog_id, path_key)"],
        )
    )
    conn.execute(
        _build_create_table_sql(
            "digikam_sync_receipts",
            DIGIKAM_SYNC_RECEIPTS_COLUMNS,
            constraints=["PRIMARY KEY (catalog_id)"],
        )
    )
    conn.execute(
        """CREATE TRIGGER IF NOT EXISTS digikam_assignment_photo_move
        AFTER UPDATE OF path ON photos WHEN OLD.path IS NOT NEW.path BEGIN
        UPDATE photo_digikam_tag_assignments SET photo_path=NEW.path WHERE photo_path=OLD.path;
        UPDATE digikam_assignment_tombstones SET photo_path=NEW.path WHERE photo_path=OLD.path;
        END"""
    )


def digikam_tables_present(conn) -> bool:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='photo_digikam_tag_assignments'"
    ).fetchone()
    return row is not None


def is_descendant_path(path_key: str, branch_key: str) -> bool:
    if not branch_key:
        return False
    if path_key == branch_key:
        return True
    prefix = branch_key + PATH_KEY_SEP
    return path_key.startswith(prefix)


def load_digikam_assignments(conn, photo_path: str, *, catalog_id: str | None = None) -> list[dict[str, Any]]:
    if not digikam_tables_present(conn):
        return []
    if catalog_id:
        rows = conn.execute(
            "SELECT catalog_id, path_key, display_path, digi_tag_id, synced_at "
            "FROM photo_digikam_tag_assignments WHERE photo_path=? AND catalog_id=? "
            "ORDER BY display_path",
            (photo_path, catalog_id),
        ).fetchall()
    else:
        rows = conn.execute(
            "SELECT catalog_id, path_key, display_path, digi_tag_id, synced_at "
            "FROM photo_digikam_tag_assignments WHERE photo_path=? ORDER BY catalog_id, display_path",
            (photo_path,),
        ).fetchall()
    return [
        {
            "catalog_id": row[0],
            "path_key": row[1],
            "display_path": row[2],
            "digi_tag_id": row[3],
            "synced_at": row[4],
        }
        for row in rows
    ]
