#!/usr/bin/env bash
# Targeted checks of the places where the fork plugs into upstream code, run in
# the integrated tree before an update replaces the served clone. Not the full
# suite: the full CI on the merge SHA remains the reference.
#
# Uses FACET_GATE_PYTHON (the served clone's interpreter). Tests build their own
# temporary databases; no library, catalog or port of the installed app is used.
set -euo pipefail

py="${FACET_GATE_PYTHON:-}"
if [[ -z "$py" || ! -x "$py" ]]; then
  echo "verify-update-gates: FACET_GATE_PYTHON must name the served clone's Python (got '${py:-<empty>}')." >&2
  exit 1
fi

"$py" -m ruff check .

"$py" -m pytest -q -p no:cacheprovider \
  tests/test_digikam_connector.py \
  tests/test_digikam_wal_read.py \
  tests/test_digikam_gallery_flow.py \
  tests/test_digikam_sync_api.py \
  tests/test_relink.py \
  tests/test_viewer_db_export.py \
  tests/test_rewrite_db_paths.py \
  tests/test_schema_migration.py \
  tests/test_route_coverage.py \
  tests/test_open_install_refusal.py \
  tests/test_dump_filter_keys.py \
  "tests/test_scan.py::TestLibraryJobCoverage::test_every_cli_flag_is_classified_for_the_library_lock" \
  "tests/test_scan.py::TestLibraryJobCoverage::test_the_lock_classification_names_no_dead_flags"
