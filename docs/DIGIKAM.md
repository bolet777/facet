# DigiKam catalog tag connector

> English · See also [Interop](INTEROP.md) for sidecar round-trips.

Facet can mirror **tag assignments from a digiKam SQLite catalog** (`digikam4.db`) into its own database. Assignments are stored separately from AI tags (`photos.tags`) and manual/sidecar tags (`photo_manual_tags`). Nothing is written back to digiKam or to image files.

## Configuration

Add one or more catalog entries under `digikam.catalogs` in `scoring_config.json`:

```json
"digikam": {
  "catalogs": [
    {
      "id": "librairie-dk",
      "label": "Librairie digiKam",
      "db_path": "/Volumes/Photos/Photos/_Management/DigiKam/digikam4.db",
      "album_root_prefixes": {
        "/Photos/Librairie_Amateur": "/Volumes/Photos/Photos/Librairie_Amateur"
      }
    }
  ]
}
```

- **`id`**: stable identity on this Facet install (not digiKam’s numeric tag ids).
- **`album_root_prefixes`**: maps each digiKam `AlbumRoots.specificPath` to the absolute path Facet uses in `photos.path`.

## Import

Preview (read-only Facet DB connection; digiKam opened `mode=ro`):

```bash
python facet.py --db /path/to/facet.db --config /path/to/scoring_config.json \
  --import-digikam-tags --dry-run \
  --digikam-catalog-id librairie-dk \
  --digikam-db /path/to/digikam4.db \
  --digikam-root-map '{"\/Photos\/Librairie_Amateur":"\/Volumes\/Photos\/Photos\/Librairie_Amateur"}'
```

Apply (writes Facet DB only, transactional):

```bash
python facet.py --db ... --import-digikam-tags \
  --digikam-catalog-id librairie-dk --digikam-db ...
```

Optional scope: `--import-digikam-tags /Volumes/.../2026/04`

Remove Facet assignments that disappeared from the catalog (never touches AI or manual tags):

```bash
python facet.py ... --import-digikam-tags --reconcile-digikam-tags ...
```

Preview removals with `--dry-run --reconcile-digikam-tags`. If the catalog file is missing or unreadable, **no removals are applied**.

## Gallery filters

- **Tag source**: All sources (default union), AI only, manual/sidecar only, digiKam catalog only.
- With **DigiKam catalog**, set the catalog `id` and optional **branch** (`path_key` from the import preview) to include descendant assignments.

Photo detail **Metadata sources** lists digiKam assignments with their hierarchical display path.

## Limits

- Only photos **already in Facet** are linked; unmatched digiKam paths are reported, never auto-scanned.
- No filename-only matching; paths must resolve through configured album-root prefixes.
- Homonymous tags in different branches are distinct (`Places|Architecture` vs root `Architecture`).
- Tags present only in digiKam’s DB (not written to files) are imported; embedded file keywords are **not** treated as digiKam.