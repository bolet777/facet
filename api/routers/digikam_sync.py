"""Viewer control for an additive digiKam tag import.

The catalog file and the image files are never opened for writing. Assignments
land in the digiKam side tables, apart from AI tags and manual tags. A second
import refuses to start while one is already running.
"""

from __future__ import annotations

import logging
import sqlite3
import threading
from datetime import datetime, timezone
from typing import Any, Literal

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from api.auth import CurrentUser, require_authenticated, require_edition
from api.database import get_db_connection
from db.digikam import create_digikam_schema, parse_root_prefix_map
from processing.digikam_import import digikam_catalogs_from_config, import_digikam_tags

router = APIRouter(prefix="/api/digikam/sync", tags=["digikam"])
logger = logging.getLogger(__name__)

_import_lock = threading.Lock()
_jobs: dict[str, dict[str, Any]] = {}
_jobs_guard = threading.Lock()


class SyncCatalog(BaseModel):
    id: str
    label: str


class SyncCatalogsResponse(BaseModel):
    catalogs: list[SyncCatalog]


class SyncPreviewRequest(BaseModel):
    catalog_id: str = Field(min_length=1, max_length=128)


class SyncPreview(BaseModel):
    catalog_id: str
    would_add: int
    would_keep: int
    would_remove: int
    photos: int
    definitions: int
    excluded_assignments: int


class SyncJobStart(BaseModel):
    job_id: str
    phase: Literal["importing"]


class SyncJob(BaseModel):
    job_id: str
    catalog_id: str
    phase: Literal["importing", "done", "error"]
    added: int | None = None
    kept: int | None = None
    photos: int | None = None
    definitions: int | None = None
    excluded_assignments: int | None = None
    error: str | None = None


class SyncReceipt(BaseModel):
    catalog_id: str
    last_success_at: str | None = None
    added: int = 0
    kept: int = 0
    photos: int = 0
    definitions: int = 0
    excluded_assignments: int = 0
    last_attempt_at: str | None = None
    last_attempt_status: str | None = None


class SyncStatusResponse(BaseModel):
    receipts: list[SyncReceipt]


def configured_catalogs() -> list[dict[str, Any]]:
    """Catalogs named in the server scoring config. Paths stay on the server."""
    from api.config import server_scoring_config

    return digikam_catalogs_from_config(server_scoring_config().config)


def _catalog(catalog_id: str) -> dict[str, Any]:
    for entry in configured_catalogs():
        if entry.get("id") == catalog_id:
            if not entry.get("db_path"):
                raise HTTPException(status_code=422, detail="catalog_path_missing")
            return entry
    raise HTTPException(status_code=404, detail="catalog_not_configured")


def _summary(stats: dict[str, Any]) -> dict[str, Any]:
    excluded = stats.get("excluded_internal") or {}
    return {
        "would_add": int(stats.get("would_add") or 0),
        "would_keep": int(stats.get("would_keep") or 0),
        "would_remove": int(stats.get("would_remove") or 0),
        "photos": int(stats.get("photos_with_useful_tag") or 0),
        "definitions": int(stats.get("importable_tag_definitions") or 0),
        "excluded_assignments": int(excluded.get("in_facet_assignments") or 0),
        "added": int(stats.get("added") or 0),
        "kept": int(stats.get("would_keep") or 0),
    }


def _refuse_if_busy() -> None:
    if not _import_lock.acquire(blocking=False):
        raise HTTPException(status_code=409, detail="import_in_progress")


def _run_import(conn, entry: dict[str, Any], *, dry_run: bool) -> dict[str, Any]:
    prefixes = entry.get("album_root_prefixes") or {}
    stats = import_digikam_tags(
        conn,
        catalog_id=str(entry["id"]),
        catalog_label=str(entry.get("label") or entry["id"]),
        digikam_db_path=str(entry["db_path"]),
        root_prefix_map=parse_root_prefix_map(prefixes),
        dry_run=dry_run,
        reconcile=False,
    )
    if stats.get("error"):
        logger.info(
            "digiKam sync %s refused catalog %s: %s",
            "preview" if dry_run else "apply",
            entry.get("id"),
            stats.get("reason") or stats.get("error"),
        )
        raise HTTPException(status_code=422, detail=stats.get("reason") or stats["error"])
    if not dry_run and int(stats.get("removed") or 0) != 0:
        raise HTTPException(status_code=500, detail="additive_import_removed_rows")
    return stats


def _stamp() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _save_receipt(conn, catalog_id: str, summary: dict[str, Any], *, status: str) -> None:
    create_digikam_schema(conn)
    now = _stamp()
    if status == "success":
        conn.execute(
            "INSERT INTO digikam_sync_receipts("
            "catalog_id, last_success_at, added, kept, photos, definitions, "
            "excluded_assignments, last_attempt_at, last_attempt_status) "
            "VALUES (?,?,?,?,?,?,?,?,?) "
            "ON CONFLICT(catalog_id) DO UPDATE SET "
            "last_success_at=excluded.last_success_at, added=excluded.added, "
            "kept=excluded.kept, photos=excluded.photos, definitions=excluded.definitions, "
            "excluded_assignments=excluded.excluded_assignments, "
            "last_attempt_at=excluded.last_attempt_at, last_attempt_status=excluded.last_attempt_status",
            (
                catalog_id, now, summary["added"], summary["kept"], summary["photos"],
                summary["definitions"], summary["excluded_assignments"], now, status,
            ),
        )
    else:
        conn.execute(
            "INSERT INTO digikam_sync_receipts(catalog_id, last_attempt_at, last_attempt_status) "
            "VALUES (?,?,?) "
            "ON CONFLICT(catalog_id) DO UPDATE SET "
            "last_attempt_at=excluded.last_attempt_at, last_attempt_status=excluded.last_attempt_status",
            (catalog_id, now, status),
        )


def _remember(job_id: str, payload: dict[str, Any]) -> None:
    with _jobs_guard:
        _jobs[job_id] = payload
        if len(_jobs) > 20:
            finished = [key for key, row in _jobs.items() if row.get("phase") != "importing"]
            for key in finished[:-10]:
                _jobs.pop(key, None)


def _record_failure(conn, catalog_id: str) -> None:
    if conn.in_transaction:
        conn.rollback()
    try:
        _save_receipt(conn, catalog_id, {}, status="error")
        conn.commit()
    except sqlite3.Error:
        if conn.in_transaction:
            conn.rollback()


def _apply_worker(job_id: str, entry: dict[str, Any]) -> None:
    # The job turns "done" or "error" only after the connection is closed and the
    # lock released, so a client that sees it finished can start the next run.
    catalog_id = str(entry["id"])
    outcome: dict[str, Any] = {
        "job_id": job_id, "catalog_id": catalog_id, "phase": "error", "error": "import_failed",
    }
    conn = None
    try:
        conn = get_db_connection()
        conn.execute("BEGIN IMMEDIATE")
        stats = _run_import(conn, entry, dry_run=False)
        summary = _summary(stats)
        _save_receipt(conn, catalog_id, summary, status="success")
        conn.commit()
        outcome = {
            "job_id": job_id,
            "catalog_id": catalog_id,
            "phase": "done",
            "added": summary["added"],
            "kept": summary["kept"],
            "photos": summary["photos"],
            "definitions": summary["definitions"],
            "excluded_assignments": summary["excluded_assignments"],
            "error": None,
        }
    except HTTPException as exc:
        if conn is not None:
            _record_failure(conn, catalog_id)
        outcome["error"] = str(exc.detail)
    except Exception:
        logger.exception("digiKam sync failed for catalog %s", catalog_id)
        if conn is not None:
            _record_failure(conn, catalog_id)
    finally:
        try:
            if conn is not None:
                conn.close()
        finally:
            _import_lock.release()
            _remember(job_id, outcome)


@router.get("/catalogs", response_model=SyncCatalogsResponse)
def list_catalogs(user: CurrentUser = Depends(require_authenticated)):
    rows = []
    for entry in configured_catalogs():
        catalog_id = entry.get("id")
        if not catalog_id:
            continue
        rows.append(SyncCatalog(id=str(catalog_id), label=str(entry.get("label") or catalog_id)))
    return SyncCatalogsResponse(catalogs=rows)


@router.get("/status", response_model=SyncStatusResponse)
def sync_status(user: CurrentUser = Depends(require_authenticated)):
    conn = get_db_connection()
    try:
        present = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='digikam_sync_receipts'"
        ).fetchone()
        if not present:
            return SyncStatusResponse(receipts=[])
        rows = conn.execute(
            "SELECT catalog_id, last_success_at, added, kept, photos, definitions, "
            "excluded_assignments, last_attempt_at, last_attempt_status "
            "FROM digikam_sync_receipts ORDER BY catalog_id"
        ).fetchall()
    finally:
        conn.close()
    return SyncStatusResponse(receipts=[
        SyncReceipt(
            catalog_id=row["catalog_id"],
            last_success_at=row["last_success_at"],
            added=row["added"] or 0,
            kept=row["kept"] or 0,
            photos=row["photos"] or 0,
            definitions=row["definitions"] or 0,
            excluded_assignments=row["excluded_assignments"] or 0,
            last_attempt_at=row["last_attempt_at"],
            last_attempt_status=row["last_attempt_status"],
        )
        for row in rows
    ])


@router.post("/preview", response_model=SyncPreview)
def preview_sync(body: SyncPreviewRequest, user: CurrentUser = Depends(require_edition)):
    entry = _catalog(body.catalog_id)
    _refuse_if_busy()
    conn = None
    try:
        conn = get_db_connection()
        stats = _run_import(conn, entry, dry_run=True)
    finally:
        try:
            if conn is not None:
                if conn.in_transaction:
                    conn.rollback()
                conn.close()
        finally:
            _import_lock.release()
    summary = _summary(stats)
    return SyncPreview(
        catalog_id=str(entry["id"]),
        would_add=summary["would_add"],
        would_keep=summary["would_keep"],
        would_remove=summary["would_remove"],
        photos=summary["photos"],
        definitions=summary["definitions"],
        excluded_assignments=summary["excluded_assignments"],
    )


@router.post("/apply", response_model=SyncJobStart)
def apply_sync(body: SyncPreviewRequest, user: CurrentUser = Depends(require_edition)):
    import secrets

    entry = _catalog(body.catalog_id)
    _refuse_if_busy()
    job_id = secrets.token_hex(16)
    _remember(job_id, {
        "job_id": job_id,
        "catalog_id": str(entry["id"]),
        "phase": "importing",
    })
    try:
        threading.Thread(target=_apply_worker, args=(job_id, entry), daemon=True).start()
    except RuntimeError:
        _import_lock.release()
        _remember(job_id, {"job_id": job_id, "catalog_id": str(entry["id"]),
                           "phase": "error", "error": "import_failed"})
        raise
    return SyncJobStart(job_id=job_id, phase="importing")


@router.get("/jobs/{job_id}", response_model=SyncJob)
def job_status(job_id: str, user: CurrentUser = Depends(require_edition)):
    with _jobs_guard:
        payload = _jobs.get(job_id)
    if payload is None:
        raise HTTPException(status_code=404, detail="job_not_found")
    return SyncJob(**payload)
