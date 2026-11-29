"""Choose the fork's fast CI pytest nodes and Angular specs.

Official ``ci.yml`` still decides the full suite. This script only answers a
work-branch push. It reuses the official allowlist (client, i18n, docs,
``.claude``, READMEs, ``CHANGELOG``) for the cross-file scope, then adds the
tests that share a changed module's real dependencies.

Importing ``db.schema`` or ``api.routers.gallery`` is not a reason to run
every such test: those modules are imported across the suite. A schema change
selects the index inventory, the relink registry and the viewer-export
contract. A filter or provenance change selects the tests and specs that
call those contracts, including files whose names do not contain ``digikam``.
The full shards, Windows and Playwright stay on ``ci.yml``.
"""

from __future__ import annotations

import argparse
import ast
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

ALLOWLIST = re.compile(
    r"^(?:client/|i18n/|docs/|\.claude/|README[^/]*\.md$|CHANGELOG\.md$)"
)
OFFICIAL_CLIENT = re.compile(r"^(?:client|i18n)/|^\.github/workflows/ci\.yml$")

# Importers of these modules are most of the suite. Contracts below replace
# "every file that imports this".
BROAD_MODULES = frozenset({
    "api.auth",
    "api.db_helpers",
    "api.models.gallery",
    "api.routers.filter_options",
    "api.routers.gallery",
    "db.connection",
    "db.maintenance",
    "db.relink",
    "db.schema",
    "facet",
})
CLI_LOCK_PYTEST = (
    "tests/test_scan.py::TestLibraryJobCoverage::test_every_cli_flag_is_classified_for_the_library_lock",
    "tests/test_scan.py::TestLibraryJobCoverage::test_the_lock_classification_names_no_dead_flags",
)
MAX_IMPORT_FANOUT = 6

SCHEMA_PYTEST = (
    "tests/test_a2_db_and_comparisons_migration.py::TestSchemaInfoIndexCount",
    "tests/test_relink.py",
    "tests/test_photo_stacks.py::test_relink_reference_inventory_and_rewrite",
    "tests/test_schema_column_order.py",
    "tests/test_schema_migration.py",
    "tests/test_viewer_db_export.py",
)
RELINK_PYTEST = (
    "tests/test_relink.py",
    "tests/test_photo_stacks.py::test_relink_reference_inventory_and_rewrite",
)
FILTER_PYTEST = (
    "tests/test_digikam_connector.py",
    "tests/test_dump_filter_keys.py",
)
FILTER_ANGULAR = (
    "app/features/gallery/gallery-filter-label.pipe.spec.ts",
    "app/features/gallery/gallery-filter-sidebar.component.spec.ts",
    "app/features/gallery/gallery-filters.util.spec.ts",
)
PROVENANCE_ROUTE = "/api/photo/provenance"
AUTH_PYTEST = (
    "tests/test_auth.py",
    "tests/test_photo_provenance.py",
    "tests/test_personal_star_filter.py",
)
FEATURE_NEEDLES = ("digikam", "tag_provenance", "photo_provenance", "photoprovenance")


@dataclass
class FastSelection:
    """What the fast workflow runs, and what it deliberately leaves out."""

    official_scope: str
    official_client: bool
    pytest_mode: str
    pytest: tuple[str, ...] = ()
    angular: tuple[str, ...] = ()
    schema_dts: bool = False
    gaps: tuple[str, ...] = ()
    reasons: tuple[str, ...] = field(default_factory=tuple)

    def as_github_output(self) -> str:
        lines = [
            f"official_scope={self.official_scope}",
            f"official_client={'true' if self.official_client else 'false'}",
            f"pytest_mode={self.pytest_mode}",
            f"schema_dts={'true' if self.schema_dts else 'false'}",
            _heredoc("pytest_args", "\n".join(self.pytest)),
            _heredoc("angular", "\n".join(self.angular)),
            _heredoc("gaps", "\n".join(self.gaps)),
            _heredoc("reasons", "\n".join(self.reasons)),
        ]
        return "\n".join(lines) + "\n"


def _heredoc(key: str, value: str) -> str:
    if not value:
        return f"{key}="
    return f"{key}<<__FAST_EOF__\n{value}\n__FAST_EOF__"


def official_change_scope(paths: list[str]) -> tuple[str, bool]:
    """Same decision as the ``changes`` job in ``.github/workflows/ci.yml``.

    A push that is not a pull request never reaches this function there: that
    job forces ``scope=full``. Here it describes what a pull request would do,
    so the fast summary can say so without running those shards.
    """
    cleaned = [path for path in paths if path]
    full = any(path.endswith(".py") or ALLOWLIST.match(path) is None for path in cleaned)
    client = any(OFFICIAL_CLIENT.match(path) for path in cleaned)
    if not cleaned:
        return "full", True
    return ("full" if full else "cross-file"), client


def select(paths: list[str], root: Path | None = None) -> FastSelection:
    root = root or Path(__file__).resolve().parents[1]
    changed = tuple(dict.fromkeys(_normalize(path) for path in paths if path.strip()))
    scope, client = official_change_scope(list(changed))
    pytest: set[str] = set()
    angular: set[str] = set()
    reasons: list[str] = []
    claimed: set[str] = set()
    schema_dts = False
    imports = _test_imports(root)

    def add_pytest(nodes: tuple[str, ...] | list[str], reason: str) -> None:
        fresh = [node for node in nodes if node not in pytest]
        if fresh:
            pytest.update(fresh)
            reasons.append(reason)

    def add_angular(specs: tuple[str, ...] | list[str], reason: str) -> None:
        fresh = [spec for spec in specs if spec not in angular and _exists(root, f"client/src/{spec}")]
        if fresh:
            angular.update(fresh)
            reasons.append(reason)

    for path in changed:
        text = _read(root, path).lower()
        module = _module_name(path)
        if path.startswith("api/") and path.endswith(".py"):
            schema_dts = True
        if path in {"db/schema.py", "db/digikam.py"} or module == "db.schema":
            claimed.add(path)
            add_pytest(SCHEMA_PYTEST, "schema contract: index inventory, relink registry, viewer export")
            if _mentions_feature(text):
                add_pytest(
                    ("tests/test_digikam_connector.py",),
                    "connector tests: this schema file defines the digiKam tables",
                )
                add_pytest(
                    _tests_mentioning(root, PROVENANCE_ROUTE),
                    "provenance API tests read those tables and authenticate",
                )
        if path == "facet.py":
            claimed.add(path)
            add_pytest(
                CLI_LOCK_PYTEST,
                "library-lock classification of every CLI flag, including ones not named digikam",
            )
        if path == "db/relink.py" or module == "db.relink":
            claimed.add(path)
            add_pytest(RELINK_PYTEST, "relink registry, including tests not named digikam")
        feature = (
            _mentions_feature(text)
            and path.endswith(".py")
            and not path.startswith("tests/")
            and path not in {
                "db/schema.py",
                "db/digikam.py",
                "db/relink.py",
                "scripts/ci_fast_select.py",
            }
        )
        filter_path = path in {
            "api/models/gallery.py",
            "scripts/dump_filter_keys.py",
            "api/db_helpers.py",
            "api/routers/filter_options.py",
        }
        if filter_path or (feature and "tag_provenance" in text):
            claimed.add(path)
            add_pytest(FILTER_PYTEST, "filter-key contract (dump_filter_keys and the connector)")
            add_angular(FILTER_ANGULAR, "Angular filter contracts for the tag-source keys")
        if path.startswith("api/models/") and path.endswith(".py"):
            claimed.add(path)
            add_pytest(("tests/test_api_contract.py",), "API wire contract for the changed model")
        if feature and (
            path.startswith("api/") or "photo_provenance" in text or "photoprovenance" in text
        ):
            claimed.add(path)
            add_pytest(
                _tests_mentioning(root, PROVENANCE_ROUTE),
                "authenticated provenance API tests, whichever file name they use",
            )
        if path == "api/db_helpers.py":
            claimed.add(path)
            add_pytest(("tests/test_db_helpers.py",), "direct db_helpers tests")
        if path == "api/routers/filter_options.py":
            claimed.add(path)
            add_pytest(
                ("tests/test_filter_options.py",),
                "filter_options API tests, not only digikam-named ones",
            )
            found = _tests_mentioning(root, "digikam_catalog")
            if found:
                add_pytest(found, "tests that mention the digiKam catalog filter")
            else:
                reasons.append(
                    "no test mentions digikam_catalog; the whole filter_options suite is not a stand-in"
                )
        if path in {"api/auth.py", "tests/conftest.py"}:
            claimed.add(path)
            add_pytest(AUTH_PYTEST, "auth fixtures used by the provenance routes")
            reasons.append("tests/test_rbac.py stays on the full suite")
        if path == "scripts/ci_fast_select.py" or path.startswith(".github/workflows/ci"):
            claimed.add(path)
            add_pytest(("tests/test_ci_fast_select.py",), "this selector's own tests")
        if path.startswith("tests/") and path.endswith(".py") and path not in {
            "tests/conftest.py",
            "tests/_sharding.py",
        }:
            claimed.add(path)
            add_pytest((path,), "the changed test file itself")
        if path == "tests/_sharding.py":
            claimed.add(path)
            reasons.append("tests/_sharding.py selects the full shards; the fast run does not execute them")
        spec = _sibling_spec(root, path)
        if spec:
            claimed.add(path)
            add_angular((spec,), f"spec next to {path}")
        if path.startswith("i18n/"):
            claimed.add(path)
            add_angular(FILTER_ANGULAR, "translation bundles: filter labels in every language")
        if module and module not in BROAD_MODULES and not path.startswith("tests/"):
            importers = sorted(imports.get(module, ()))
            if importers and len(importers) <= MAX_IMPORT_FANOUT:
                claimed.add(path)
                add_pytest(importers, f"tests that import {module}")
            elif len(importers) > MAX_IMPORT_FANOUT:
                reasons.append(
                    f"{module} is imported by {len(importers)} test files; "
                    "the fast run keeps the contract set instead of those importers"
                )
        if ALLOWLIST.match(path) and not path.startswith("client/src/"):
            claimed.add(path)

    gaps = tuple(
        f"{path}: no targeted test; the full suite was not run for this path"
        for path in changed
        if path not in claimed and not path.startswith("docs/") and not path.startswith(".claude/")
    )
    if scope == "cross-file":
        mode = "cross-file"
        # The cross-file marker is the official narrow pytest set. Keep any
        # extra nodes out of this mode: pytest ANDs -m with a file list.
        pytest_nodes: tuple[str, ...] = ()
        reasons.insert(0, "official cross-file scope: pytest -m cross_file, not the four shards")
    elif pytest:
        mode = "targeted"
        pytest_nodes = tuple(sorted(pytest))
    else:
        mode = "none"
        pytest_nodes = ()
    if scope == "full":
        reasons.append(
            "official detection would run the full Linux and Windows shards; this workflow does not"
        )
    return FastSelection(
        official_scope=scope,
        official_client=client,
        pytest_mode=mode,
        pytest=pytest_nodes,
        angular=tuple(sorted(angular)),
        schema_dts=schema_dts,
        gaps=gaps,
        reasons=tuple(reasons),
    )


def _normalize(path: str) -> str:
    path = path.replace("\\", "/").strip()
    while path.startswith("./"):
        path = path[2:]
    return path


def _module_name(path: str) -> str | None:
    if not path.endswith(".py") or path.startswith("tests/"):
        return None
    stem = path[:-3]
    if stem.endswith("/__init__"):
        stem = stem[: -len("/__init__")]
    return stem.replace("/", ".")


def _read(root: Path, path: str) -> str:
    file = root / path
    if not file.is_file():
        return ""
    return file.read_text(encoding="utf-8", errors="replace")


def _exists(root: Path, path: str) -> bool:
    return (root / path).is_file()


def _mentions_feature(text: str) -> bool:
    return any(needle in text for needle in FEATURE_NEEDLES)


def _tests_mentioning(root: Path, needle: str) -> tuple[str, ...]:
    found = []
    tests = root / "tests"
    if not tests.is_dir():
        return ()
    for path in sorted(tests.glob("test_*.py")):
        try:
            body = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if needle in body:
            found.append(f"tests/{path.name}")
    return tuple(found)


def _sibling_spec(root: Path, path: str) -> str | None:
    if not path.startswith("client/src/") or path.startswith("client/e2e/"):
        return None
    rel = path[len("client/src/"):]
    if rel.endswith(".spec.ts"):
        return rel if _exists(root, path) else None
    if rel.endswith(".html"):
        candidate = rel[: -len(".html")] + ".spec.ts"
    elif rel.endswith(".ts"):
        candidate = rel[:-3] + ".spec.ts"
    else:
        return None
    if _exists(root, f"client/src/{candidate}"):
        return candidate
    return None


def _test_imports(root: Path) -> dict[str, set[str]]:
    """Map an imported module to the test files that import it."""
    found: dict[str, set[str]] = {}
    tests = root / "tests"
    if not tests.is_dir():
        return found
    for path in tests.glob("test_*.py"):
        rel = f"tests/{path.name}"
        try:
            tree = ast.parse(path.read_text(encoding="utf-8", errors="replace"))
        except SyntaxError:
            continue
        for node in ast.walk(tree):
            modules: list[str] = []
            if isinstance(node, ast.Import):
                modules = [alias.name for alias in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module:
                modules = [node.module]
            for module in modules:
                found.setdefault(module, set()).add(rel)
    return found


def _read_list(path: str) -> list[str]:
    return [
        line.strip()
        for line in Path(path).read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", dest="list_path", required=True)
    parser.add_argument("--github-output", dest="github_output")
    parser.add_argument("--root", default=None)
    args = parser.parse_args(argv)
    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[1]
    selection = select(_read_list(args.list_path), root)
    text = selection.as_github_output()
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as handle:
            handle.write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
