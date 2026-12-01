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

Preview (neither database nor its directory is written; digiKam is read from a private consistent snapshot — see [Reading the catalog](#reading-the-catalog)):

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

A reconcile that would remove assignments is also refused, in the preview and in the apply, with `"error": "reconcile_refused"` and nothing written (not even additions), when the absence cannot be trusted:

| `reason` | Meaning |
|---|---|
| `unmapped_album_roots` | A catalog album root has no entry in `album_root_prefixes` / `--digikam-root-map` |
| `ambiguous_assignments` | The read produced the same assignment twice |
| `empty_catalog_read` | The read produced no importable assignment at all |
| `removal_outside_mapped_roots` | A photo to clear lies under none of the mapped Facet roots |

A viewer database export keeps catalog labels, tag definitions and assignments, but clears the catalog file path, the album-root map and the sync receipts. Imports always read those from the config. An incremental export does not update digiKam assignments already in the viewer database.

## Gallery filters

- **Tag source**: All sources (default union), AI only, manual/sidecar only, digiKam catalog only.
- With **DigiKam catalog**, set the catalog `id` and optional **branch** (`path_key` from the import preview) to include descendant assignments.

Photo detail **Metadata sources** lists digiKam assignments with their hierarchical display path.

## Tags that are not imported

digiKam marks its own technical tags with a `TagProperties` row whose `property` is exactly `internalTag` (`TagsCache::propertyNameDigikamInternalTag`). On a current catalog that set is the root `_Digikam_Internal_Tags_` and the tags digiKam creates under it: color and pick labels, version markers, “Scanned for Faces”, and the history markers. Facet excludes every tag that carries this property, and every descendant of such a tag even when the descendant has no property of its own.

The decision follows the property and the parent chain. It does not search tag names. A tag you created named `_Digikam_Internal_Tags_`, `People`, or `Architecture` is imported when it does not carry `internalTag` and does not sit under a tag that does. Person tags (`person`, `unknownPerson`, `unconfirmedPerson`, `ignoredPerson`) are ordinary tags. A catalog with no `TagProperties` table has no internal-tag marker, so nothing is dropped by name. A `TagProperties` table that has no `tagid` and `property` columns fails the read instead of guessing.

The preview reports excluded tag definitions and assignments apart from the importable ones. Each excluded tag is `internal_property` or `internal_descendant`. `assignments` counts every image-tag row on those tags in the catalog. `mapped_assignments`, `in_facet_assignments`, `not_in_facet_assignments`, and `unmapped_assignments` split that set by album root and by whether the resolved photo is already in Facet. Those are assignment counts. `not_in_facet.photos` and `unmapped_album_roots.roots` are different units (photos, and album-root paths).

`tag_roots` rolls importable in-library assignments up to the top tag name. `Places|Architecture` is counted under `Places`, not under a root tag named `Architecture`. `photos` is distinct photos. `assignments`, `would_add`, and `would_keep` are assignment rows. `photos_with_ai_tags` counts photos that also have an AI tag; `photos_with_same_ai_token` counts those whose AI tags include the root name.

## Reading the catalog

Quit digiKam completely before a preview or an import. An open, idle digiKam is refused. This version does not read a catalog that a program still has open.

The reader does not open the digiKam file with SQLite. `mode=ro&nolock=1` cannot open a WAL catalog: the WAL index needs a lock, and `nolock` disables it, so SQLite returns `unable to open database file` even after a clean checkpoint with no `-wal` or `-shm` left behind. `immutable=1` is not a fallback. It ignores commits that exist only in the `-wal` file.

A private snapshot is taken instead, and only after a closed-catalog check:

- On this computer, the reader looks for a digiKam or Showfoto process and for any process that has the database, `-wal`, `-shm`, or `-journal` file open. If it finds one, it stops (`writer_active`). If the check cannot be run, it stops (`ambiguous`) and does not fall back to a copy.
- That check is not a guarantee. It cannot see a writer on another machine, a process that opens the file after the check, or a writer that puts the same bytes back. The fingerprints below are only a change detector for the copy.
- The main file, and the `-wal` file when one exists, must read back identically across the copy. A copy taken while those bytes change is discarded and retried a bounded number of times. If they never settle, the read fails with `busy` and returns no rows.
- SQLite opens that copy with `mode=ro` and `PRAGMA query_only`. It applies committed WAL frames, including a residual `-wal` left behind after digiKam has quit, and ignores frames that belong to a transaction that has not committed. A zero-byte `-wal` has no 32-byte header and no frames. Opening a WAL database creates that file, and closing the connection can leave it and the `-shm` index behind; the committed pages are already in the main file. The reader accepts that state and leaves both files where they are. A non-empty file shorter than the header is still a truncated journal.
- The copy lives in a temporary directory and is removed when the connection closes. Nothing is created, deleted, or rewritten beside the source. There is no checkpoint and no journal-mode change. The `-wal` file is left where it is.
- A `-shm` file without a `-wal` file fails with `journal_missing`. A truncated or unreadable journal fails with `invalid` or `interrupted`. Those results have no removal list and do not ask you to delete the journal: reconciliation does not delete assignments when the read did not finish.
- A catalog whose tables exist and that really has no assignments is a successful empty read. A file that is not a digiKam database, or a snapshot that fails `PRAGMA quick_check`, is not.

## Viewer

An edition session can start the same additive import from the gallery filter sidebar. The button reads the catalogs configured above. It shows a preview (assignments to add, assignments already stored, internal tags left out), then asks for confirmation before writing. The write is additive: it does not remove assignments that disappeared from digiKam. A second preview or import is refused while one is running. When it finishes, the sidebar keeps the last successful time (`dd/MM/yyyy`) and the added and kept counts in `digikam_sync_receipts`. The digiKam file and the image files are not opened for writing. AI tags and manual tags are not modified.

## Limits

- Only photos **already in Facet** are linked; unmatched digiKam paths are reported, never auto-scanned.
- No filename-only matching; paths must resolve through configured album-root prefixes.
- Homonymous tags in different branches are distinct (`Places|Architecture` vs root `Architecture`).
- Tags present only in digiKam’s DB (not written to files) are imported; embedded file keywords are **not** treated as digiKam.