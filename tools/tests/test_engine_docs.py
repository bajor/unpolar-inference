"""Unit tests for the engine documentation gate ENG-04 (docs/engine is the single source of truth)."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.engine_docs import check_engine_docs

REPO_ROOT = Path(__file__).resolve().parents[2]

GENERATOR = '''import sys
from pathlib import Path
out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
(out / "flow.svg").write_text('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"></svg>\\n')
'''

SCOPE = {
    "schema_version": 1,
    "documentation": ["docs/engine/**"],
    "watched": ["engine/**", "Cargo.toml", "contract/engine/**"],
    "required_files": [
        "docs/engine/README.md",
        "docs/engine/design.md",
        "docs/engine/decisions.md",
        "docs/engine/scope.json",
        "docs/engine/diagrams/generate.py",
    ],
}


# A git hook exports repository-scoped GIT_* variables; without this, the
# fixture repositories below would write into the repository under test.
_HOOK_GIT_ENV = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX")


def _fixture_env() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if k not in _HOOK_GIT_ENV}


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=repo, check=True, capture_output=True, text=True, env=_fixture_env()
    ).stdout.strip()


def _write(repo: Path, rel: str, content: str) -> None:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


def _commit_all(repo: Path, message: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "commit", "-m", message)
    return _git(repo, "rev-parse", "HEAD")


def _docs_repo() -> tuple[Path, str]:
    """A git repo holding a minimal, valid docs/engine; returns (repo, initial commit)."""
    repo = Path(tempfile.mkdtemp(prefix="unpolar-engine-docs-"))
    _git(repo, "init", "-b", "main")
    _git(repo, "config", "user.name", "Docs Test")
    _git(repo, "config", "user.email", "docs@unpolar.invalid")
    _write(repo, "docs/engine/README.md", "# Index\n\nSee [design](design.md#1-scope).\n")
    _write(
        repo,
        "docs/engine/design.md",
        "# Design\n\n## 1. Scope\n\n![Flow](diagrams/flow.svg)\n\nSee [decisions](decisions.md).\n",
    )
    _write(repo, "docs/engine/decisions.md", "# Decisions\n\n## ED-01. One\n")
    _write(repo, "docs/engine/scope.json", json.dumps(SCOPE))
    _write(repo, "docs/engine/diagrams/generate.py", GENERATOR)
    subprocess.run(
        ["python3", "docs/engine/diagrams/generate.py", "docs/engine/diagrams"],
        cwd=repo,
        check=True,
    )
    _write(repo, "README.md", "# Repo\n")
    return repo, _commit_all(repo, "Initial")


class EngineDocsTests(unittest.TestCase):
    def setUp(self) -> None:
        patcher = mock.patch.dict(os.environ)
        patcher.start()
        self.addCleanup(patcher.stop)
        for var in _HOOK_GIT_ENV:
            os.environ.pop(var, None)
        self.repo, self.base = _docs_repo()

    def tearDown(self) -> None:
        shutil.rmtree(self.repo, ignore_errors=True)

    def _errors(self, base: str | None = None) -> list[str]:
        return check_engine_docs(self.repo, base=base, auto_base=False)

    def test_given_valid_docs_when_checked_then_no_errors(self) -> None:
        """ENG-04: a complete docs/engine with generated diagrams passes."""
        self.assertEqual(self._errors(), [])

    def test_given_missing_required_file_when_checked_then_it_is_named(self) -> None:
        """ENG-04: every required documentation file must exist."""
        (self.repo / "docs/engine/decisions.md").unlink()
        errors = self._errors()
        self.assertTrue(any("docs/engine/decisions.md" in e for e in errors), errors)

    def test_given_link_to_missing_file_when_checked_then_it_fails(self) -> None:
        """ENG-04: a relative link inside docs/engine must resolve."""
        _write(self.repo, "docs/engine/decisions.md", "# Decisions\n\n[gone](missing.md)\n")
        errors = self._errors()
        self.assertTrue(any("missing.md" in e for e in errors), errors)

    def test_given_link_to_missing_heading_when_checked_then_it_fails(self) -> None:
        """ENG-04: a link anchor must match a heading of the target document."""
        _write(self.repo, "docs/engine/README.md", "# Index\n\n[x](design.md#9-nowhere)\n")
        errors = self._errors()
        self.assertTrue(any("#9-nowhere" in e for e in errors), errors)

    def test_given_svg_linked_by_no_document_when_checked_then_it_fails(self) -> None:
        """ENG-04: every diagram is linked by at least one document."""
        _write(self.repo, "docs/engine/design.md", "# Design\n\n## 1. Scope\n\n[d](decisions.md)\n")
        errors = self._errors()
        self.assertTrue(any("flow.svg" in e and "linked by no document" in e for e in errors), errors)

    def test_given_hand_edited_svg_when_checked_then_drift_fails(self) -> None:
        """ENG-04: committed SVGs equal the generator's output."""
        _write(self.repo, "docs/engine/diagrams/flow.svg", "<svg viewBox=\"0 0 1 1\"></svg>\n")
        errors = self._errors()
        self.assertTrue(any("flow.svg" in e and "generate.py" in e for e in errors), errors)

    def test_given_engine_change_without_docs_when_diffed_then_it_fails(self) -> None:
        """ENG-04: a watched engine path changed without docs/engine fails."""
        _write(self.repo, "engine/core/src/lib.rs", "pub fn f() {}\n")
        _commit_all(self.repo, "Engine change")
        errors = self._errors(base=self.base)
        self.assertTrue(any("engine/core/src/lib.rs" in e for e in errors), errors)

    def test_given_engine_change_with_docs_when_diffed_then_it_passes(self) -> None:
        """ENG-04: the same change passes when docs/engine changes too."""
        _write(self.repo, "engine/core/src/lib.rs", "pub fn f() {}\n")
        _write(self.repo, "docs/engine/decisions.md", "# Decisions\n\n## ED-01. One\n\n## ED-02. Two\n")
        _commit_all(self.repo, "Engine change with docs")
        self.assertEqual(self._errors(base=self.base), [])

    def test_given_engine_file_deleted_without_docs_when_diffed_then_it_fails(self) -> None:
        """ENG-04: deleting a watched path also needs a docs/engine change."""
        _write(self.repo, "Cargo.toml", "[workspace]\n")
        _write(self.repo, "docs/engine/decisions.md", "# Decisions\n\n## ED-01. One\n\nCargo.\n")
        base = _commit_all(self.repo, "Add workspace")
        (self.repo / "Cargo.toml").unlink()
        _commit_all(self.repo, "Remove workspace")
        errors = self._errors(base=base)
        self.assertTrue(any("Cargo.toml" in e for e in errors), errors)

    def test_given_unwatched_change_when_diffed_then_it_passes(self) -> None:
        """ENG-04: a change outside the watched paths needs no docs change."""
        _write(self.repo, "README.md", "# Repo\n\nMore.\n")
        _commit_all(self.repo, "Readme")
        self.assertEqual(self._errors(base=self.base), [])

    def test_given_this_repository_when_checked_then_its_docs_pass(self) -> None:
        """ENG-04: this repository's own docs/engine is complete and in sync."""
        self.assertEqual(check_engine_docs(REPO_ROOT, auto_base=False), [])


if __name__ == "__main__":
    unittest.main()
