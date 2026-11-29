"""The fast selector follows shared contracts, not the substring ``digikam``."""

import importlib.util
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "ci_fast_select", ROOT / "scripts" / "ci_fast_select.py"
)
select_mod = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = select_mod
spec.loader.exec_module(select_mod)


def _select(*paths):
    return select_mod.select(list(paths), ROOT)


def test_schema_change_keeps_relink_and_index_contracts_without_the_whole_suite():
    chosen = _select("db/schema.py")
    assert chosen.official_scope == "full"
    assert chosen.pytest_mode == "targeted"
    assert "tests/test_relink.py" in chosen.pytest
    assert "tests/test_photo_stacks.py::test_relink_reference_inventory_and_rewrite" in chosen.pytest
    assert "tests/test_a2_db_and_comparisons_migration.py::TestSchemaInfoIndexCount" in chosen.pytest
    assert "tests/test_viewer_db_export.py" in chosen.pytest
    assert "tests/test_digikam_connector.py" in chosen.pytest
    assert "tests/test_photo_provenance.py" in chosen.pytest
    assert "tests/test_personal_star_filter.py" in chosen.pytest
    assert "tests/test_gallery.py" not in chosen.pytest
    assert "tests/test_cull.py" not in chosen.pytest
    assert len(chosen.pytest) < 15


def test_import_closure_of_the_connector_does_not_pull_the_schema_contract():
    chosen = _select("processing/digikam_import.py")
    assert "tests/test_digikam_connector.py" in chosen.pytest
    assert "tests/test_relink.py" not in chosen.pytest
    assert chosen.angular == ()


def test_gallery_router_does_not_select_every_importer():
    chosen = _select("api/routers/gallery.py")
    assert "tests/test_photo_provenance.py" in chosen.pytest
    assert "tests/test_personal_star_filter.py" in chosen.pytest
    assert "tests/test_dump_filter_keys.py" in chosen.pytest
    assert "tests/test_cull.py" not in chosen.pytest
    assert "tests/test_histogram.py" not in chosen.pytest
    assert "app/features/gallery/gallery-filter-label.pipe.spec.ts" in chosen.angular
    assert chosen.schema_dts is True


def test_docs_only_change_stays_on_the_official_cross_file_scope():
    chosen = _select("docs/VIEWER.md")
    assert chosen.official_scope == "cross-file"
    assert chosen.official_client is False
    assert chosen.pytest_mode == "cross-file"
    assert chosen.pytest == ()
    assert chosen.angular == ()
    assert chosen.gaps == ()


def test_provenance_component_selects_its_spec_and_not_the_full_angular_suite():
    chosen = _select("client/src/app/features/photo-detail/photo-provenance.component.ts")
    assert chosen.official_scope == "cross-file"
    assert chosen.official_client is True
    assert chosen.angular == ("app/features/photo-detail/photo-provenance.component.spec.ts",)
    assert "app/features/gallery/gallery.component.spec.ts" not in chosen.angular


def test_the_selector_script_does_not_match_its_own_vocabulary():
    chosen = _select("scripts/ci_fast_select.py")
    assert chosen.pytest == ("tests/test_ci_fast_select.py",)
    assert chosen.angular == ()


def test_facet_py_selects_the_lock_classification_without_the_whole_scan_module():
    chosen = _select("facet.py")
    assert (
        "tests/test_scan.py::TestLibraryJobCoverage::test_every_cli_flag_is_classified_for_the_library_lock"
        in chosen.pytest
    )
    assert "tests/test_scan.py" not in chosen.pytest
    assert chosen.pytest_mode == "targeted"


def test_workflow_edit_runs_this_selector_test_and_records_that_the_full_suite_is_not_run():
    chosen = _select(".github/workflows/ci-fast.yml")
    assert chosen.pytest == ("tests/test_ci_fast_select.py",)
    assert chosen.pytest_mode == "targeted"
    assert any("full Linux and Windows" in reason for reason in chosen.reasons)
