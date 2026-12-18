"""Behavioral tests for task 066l: lock simplicity-and-reuse and Apple skills."""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from lib.governance_checks import check_licenses
from lib.policy_and_release import load_protected_paths, run_policy_gate
from lib.skills_lock import check_skills, load_skills_lock

ROOT = Path(__file__).resolve().parents[2]
REQUIRED_066L_SKILLS = (
    "simplicity-and-reuse",
    "apple-build-verify",
    "apple-debug",
    "apple-smoke-test",
    "apple-performance",
)
APPLE_SKILLS = (
    "apple-build-verify",
    "apple-debug",
    "apple-smoke-test",
    "apple-performance",
)


def _copy_skill_sandbox(tmp_root: Path) -> None:
    shutil.copy2(ROOT / "skills.lock.json", tmp_root / "skills.lock.json")
    shutil.copytree(ROOT / ".agents", tmp_root / ".agents", symlinks=True)
    (tmp_root / ".claude").mkdir()
    os.symlink("../.agents/skills", tmp_root / ".claude" / "skills")


def _run_check_skills_cli(
    target_root: Path,
    *,
    verify_source: bool = False,
    source: str | None = None,
) -> subprocess.CompletedProcess[str]:
    cmd = [sys.executable, str(ROOT / "tools" / "inference"), "--root", str(target_root), "check-skills"]
    if verify_source:
        cmd.append("--verify-source")
    if source is not None:
        cmd.extend(["--source", source])
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def _init_git_repo(repo_dir: Path) -> None:
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Skills Test"],
        ["config", "user.email", "skills@unpolar.invalid"],
    ):
        subprocess.run(["git", *args], cwd=repo_dir, check=True, capture_output=True)


def _local_skills_source_for_commit(commit: str) -> str | None:
    sibling = ROOT.parent / "skills"
    if not (sibling / ".git").exists():
        return None
    proc = subprocess.run(
        ["git", "-C", str(sibling), "cat-file", "-e", f"{commit}^{{commit}}"],
        capture_output=True,
        check=False,
    )
    return str(sibling) if proc.returncode == 0 else None


class Task066LSkillsSyncTests(unittest.TestCase):
    """Inline behavioral checks @task-066l (B1, B2, A1) and seeded deviations."""

    def test_b1_make_check_skills_verifies_all_five_added_skills(self) -> None:
        """@task-066l B1: make check-skills passes and all 5 added skills are locked with notices."""
        data, errors = load_skills_lock(ROOT)
        self.assertEqual(errors, [])
        assert data is not None

        cmd = ["make", "check-skills"]
        local_source = _local_skills_source_for_commit(str(data["source"]["commit"]))
        if local_source is not None:
            cmd.append(f"SKILLS_SOURCE={local_source}")
        proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, msg=f"{proc.stdout}\n{proc.stderr}")

        skills = data["skills"]
        for name in REQUIRED_066L_SKILLS:
            self.assertIn(name, skills)
            self.assertTrue((ROOT / ".agents" / "skills" / name / "SKILL.md").is_file())
        for apple_skill in APPLE_SKILLS:
            self.assertTrue((ROOT / ".agents" / "skills" / apple_skill / "LICENSE").is_file())
        self.assertTrue((ROOT / "LICENSES" / "dimillian-skills-MIT.txt").is_file())
        self.assertEqual(
            skills["simplicity-and-reuse"]["files"]["scripts/inspect_diff.py"]["mode"],
            "100755",
        )

    def test_b2_skl02_protected_paths_and_lic01_pass(self) -> None:
        """@task-066l B2: SKL-02 protected-path gating and LIC-01 pass."""
        self.assertEqual(check_licenses(ROOT), [])
        patterns, errors = load_protected_paths(ROOT)
        self.assertEqual(errors, [])
        self.assertIn("skills.lock.json", patterns)
        self.assertIn(".agents/skills/**", patterns)

        with tempfile.TemporaryDirectory(prefix="test-066l-pol-") as tmp:
            repo = Path(tmp)
            shutil.copytree(ROOT / ".github", repo / ".github")
            shutil.copytree(ROOT / "tools", repo / "tools")
            shutil.copy2(ROOT / "skills.lock.json", repo / "skills.lock.json")
            _init_git_repo(repo)
            subprocess.run(["git", "add", "-A"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "Base"], cwd=repo, check=True, capture_output=True)
            base_sha = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()

            lock_data = json.loads((repo / "skills.lock.json").read_text(encoding="utf-8"))
            lock_data["source"]["commit"] = "a" * 40
            (repo / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "add", "skills.lock.json"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "Bump lock"], cwd=repo, check=True, capture_output=True)

            code, output = run_policy_gate(repo, base=base_sha, head="HEAD")
            self.assertEqual(code, 2, msg=output)
            self.assertIn("skills.lock.json", output)

    def test_a1_harness_links_resolve_all_locked_skills(self) -> None:
        """@task-066l A1: .claude/skills and configured harness links resolve all 5 skills."""
        data, errors = load_skills_lock(ROOT)
        self.assertEqual(errors, [])
        assert data is not None
        links = data["harness_links"]
        self.assertIn(".claude/skills", links)
        for link_rel, expected_target in links.items():
            link_path = ROOT / link_rel
            self.assertTrue(link_path.is_symlink(), f"{link_rel} must be a symlink")
            self.assertEqual(os.readlink(link_path), expected_target)
            for name in REQUIRED_066L_SKILLS:
                resolved = (link_path / name / "SKILL.md").resolve(strict=True)
                self.assertTrue(resolved.is_file(), f"unresolved harness link {link_rel} for {name}")

    def test_seeded_deviation_one_byte_edit_fails_naming_skill_and_file(self) -> None:
        """@task-066l seeded deviation 1: 1-byte edit fails check-skills naming skill and file."""
        with tempfile.TemporaryDirectory(prefix="test-066l-drift-") as tmp:
            tmp_root = Path(tmp)
            _copy_skill_sandbox(tmp_root)

            target = tmp_root / ".agents" / "skills" / "simplicity-and-reuse" / "SKILL.md"
            target.write_bytes(target.read_bytes() + b" ")

            proc = _run_check_skills_cli(tmp_root)
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed 1-byte drift")
            self.assertIn("SKL-01", combined)
            self.assertIn("simplicity-and-reuse", combined)
            self.assertIn("SKILL.md", combined)

    def test_seeded_deviation_nonexistent_commit_fails_verify_source(self) -> None:
        """@task-066l seeded deviation 2a: nonexistent 40-hex source.commit fails make check-skills."""
        with tempfile.TemporaryDirectory(prefix="test-066l-commit-") as tmp:
            tmp_root = Path(tmp) / "sandbox"
            tmp_root.mkdir()
            _copy_skill_sandbox(tmp_root)

            fake_remote = Path(tmp) / "fake-skills-remote"
            fake_remote.mkdir()
            _init_git_repo(fake_remote)
            (fake_remote / "README.md").write_text("# empty\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md"], cwd=fake_remote, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "init"], cwd=fake_remote, check=True, capture_output=True)

            data = json.loads((tmp_root / "skills.lock.json").read_text(encoding="utf-8"))
            data["source"]["commit"] = "deadbeef" * 5
            (tmp_root / "skills.lock.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

            proc = _run_check_skills_cli(tmp_root, verify_source=True, source=str(fake_remote))
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed nonexistent source.commit")
            self.assertIn("SKL-01", combined)
            self.assertIn("source.commit", combined)

    def test_seeded_deviation_wrong_tree_sha_fails_check_skills(self) -> None:
        """@task-066l seeded deviation 2b: wrong tree_sha256 alone fails check-skills."""
        with tempfile.TemporaryDirectory(prefix="test-066l-tree-") as tmp:
            tmp_root = Path(tmp)
            _copy_skill_sandbox(tmp_root)

            data = json.loads((tmp_root / "skills.lock.json").read_text(encoding="utf-8"))
            data["skills"]["apple-build-verify"]["tree_sha256"] = "0" * 64
            (tmp_root / "skills.lock.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

            proc = _run_check_skills_cli(tmp_root)
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="check-skills allowed wrong tree_sha256")
            self.assertIn("SKL-01", combined)
            self.assertIn("apple-build-verify", combined)

    def test_skl01_rejects_missing_files_manifest_symlink_dir_and_mode_drift(self) -> None:
        """@task-066l hardening: missing files map, symlinked skill dir, and chmod -x fail SKL-01."""
        with tempfile.TemporaryDirectory(prefix="test-066l-hardening-") as tmp:
            base = Path(tmp)

            missing_files = base / "missing-files"
            missing_files.mkdir()
            _copy_skill_sandbox(missing_files)
            lock_data = json.loads((missing_files / "skills.lock.json").read_text(encoding="utf-8"))
            del lock_data["skills"]["tdd"]["files"]
            (missing_files / "skills.lock.json").write_text(json.dumps(lock_data, indent=2) + "\n", encoding="utf-8")
            errs = check_skills(missing_files)
            self.assertTrue(any("tdd" in err and "files" in err for err in errs), errs)

            symlinked = base / "symlinked-dir"
            symlinked.mkdir()
            _copy_skill_sandbox(symlinked)
            outside = base / "outside-tdd"
            shutil.move(str(symlinked / ".agents" / "skills" / "tdd"), str(outside))
            os.symlink(str(outside), symlinked / ".agents" / "skills" / "tdd")
            errs = check_skills(symlinked)
            self.assertTrue(any("tdd" in err and "symlink" in err for err in errs), errs)

            mode_drift = base / "mode-drift"
            mode_drift.mkdir()
            _copy_skill_sandbox(mode_drift)
            script = mode_drift / ".agents" / "skills" / "simplicity-and-reuse" / "scripts" / "inspect_diff.py"
            os.chmod(script, script.stat().st_mode & ~(stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))
            errs = check_skills(mode_drift)
            self.assertTrue(
                any("simplicity-and-reuse" in err and "scripts/inspect_diff.py" in err and "mode" in err for err in errs),
                errs,
            )


if __name__ == "__main__":
    unittest.main()
