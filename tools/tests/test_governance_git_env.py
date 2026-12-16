"""Regression test: HYG-01 reads the pinned github-workflows clone even inside a git hook."""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.governance_checks import _git_head_sha


_HOOK_GIT_ENV = ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX")


def _fixture_env() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if k not in _HOOK_GIT_ENV}


def _repo_with_one_commit(prefix: str) -> tuple[Path, str]:
    repo = Path(tempfile.mkdtemp(prefix=prefix))
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Env Test"],
        ["config", "user.email", "env@unpolar.invalid"],
        ["commit", "--allow-empty", "-m", f"Initial {prefix}"],
    ):
        subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, env=_fixture_env())
    head = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
        env=_fixture_env(),
    ).stdout.strip()
    return repo, head


class GitEnvIsolationTests(unittest.TestCase):
    def test_given_hook_git_dir_when_reading_clone_head_then_clone_head_is_returned(self) -> None:
        """HYG-01: a hook's GIT_DIR (set in worktrees) must not redirect the clone's rev-parse."""
        clone, clone_head = _repo_with_one_commit("hyg01-clone-")
        hook_repo, hook_head = _repo_with_one_commit("hyg01-hook-")
        self.addCleanup(shutil.rmtree, clone, True)
        self.addCleanup(shutil.rmtree, hook_repo, True)
        self.assertNotEqual(clone_head, hook_head)
        with mock.patch.dict(os.environ, {"GIT_DIR": str(hook_repo / ".git")}):
            self.assertEqual(_git_head_sha(clone), clone_head)


if __name__ == "__main__":
    unittest.main()
