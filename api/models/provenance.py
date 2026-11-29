"""Read-only current metadata authority, deliberately excluding private paths/actors."""

from typing import Literal

from pydantic import BaseModel


class ReviewFieldSource(BaseModel):
    field: Literal['star_rating', 'is_favorite', 'is_rejected', 'is_kept']
    value: int | None
    source: Literal['local', 'xmp', 'unrecorded']
    changed_at: str | None
    source_at: str | None


class ManualTagSource(BaseModel):
    tag: str
    source: Literal['user', 'xmp', 'unrecorded']


class DigiKamTagSource(BaseModel):
    catalog_id: str
    display_path: str
    path_key: str
    digi_tag_id: int
    synced_at: str | None = None


class PhotoProvenance(BaseModel):
    review_scope: Literal['personal', 'catalog']
    review: list[ReviewFieldSource]
    manual_tags: list[ManualTagSource]
    manual_tags_truncated: bool
    digikam_tags: list[DigiKamTagSource] = []
    digikam_tags_truncated: bool = False
    capture_date_override: bool
    gps_override: bool
