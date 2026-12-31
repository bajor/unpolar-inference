"""Native Python behavioral and architecture tests for 066a (@task-066a)."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from lib.contract_checks import check_contract_package, check_contract_version
from lib.policy_and_release import run_policy_gate
from lib.release_pipeline import run_release_publish
from tests.test_078b_release_pipeline import seed_floor_evidence

REPO_ROOT = Path(__file__).resolve().parents[2]


def _init_fixture_repo() -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="unpolar-066a-test-"))
    for name in (
        ".github",
        "contract",
        "docs/measurements",
        "tools",
        "Sources",
        "Package.swift",
        "Makefile",
        "LICENSE",
        "NOTICE",
        "README.md",
    ):
        src = REPO_ROOT / name
        dst = tmp / name
        if src.is_dir():
            dst.parent.mkdir(parents=True, exist_ok=True)
            ignore = (
                shutil.ignore_patterns("history", "charts")
                if name == "docs/measurements"
                else None
            )
            shutil.copytree(src, dst, ignore=ignore)
        elif src.is_file():
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Contract Test"],
        ["config", "user.email", "contract@unpolar.invalid"],
        ["add", "-A"],
        ["commit", "-m", "Initial contract v1"],
    ):
        subprocess.run(["git", *args], cwd=tmp, check=True, capture_output=True)
    return tmp


def _commit(repo: Path, rel: str, content: str, msg: str = "Update") -> str:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    subprocess.run(["git", "add", rel], cwd=repo, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", msg], cwd=repo, check=True, capture_output=True)
    return subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
    ).stdout.strip()


class PublishedContractUnitTests(unittest.TestCase):
    def test_b1_edit_under_contract_without_version_raise_fails(self) -> None:
        """@task-066a B1 edit under contract/ without raising VERSION fails naming the path."""
        repo = _init_fixture_repo()
        try:
            rel = "contract/allowed-derivations.json"
            orig = (repo / rel).read_text(encoding="utf-8")
            _commit(repo, rel, orig + "\n")
            errors = check_contract_version(repo, base="HEAD~1", head="HEAD")
            self.assertTrue(
                any("MODEL-08" in err and rel in err for err in errors),
                msg=f"Expected MODEL-08 mentioning {rel}, got {errors}",
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b1_staged_format2_change_without_version_raise_fails(self) -> None:
        """@task-066a B1 staged BasalRuntime format-2 change without raising VERSION fails."""
        repo = _init_fixture_repo()
        try:
            rel = "Sources/BasalRuntime/PromptRenderer.swift"
            target = repo / rel
            target.write_text("public let format2Marker = true\n", encoding="utf-8")
            subprocess.run(["git", "add", rel], cwd=repo, check=True, capture_output=True)
            errors = check_contract_version(repo, staged=True)
            self.assertTrue(
                any("MODEL-08" in err and rel in err for err in errors),
                msg=f"Expected MODEL-08 mentioning {rel}, got {errors}",
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b2_lowering_artifact_cap_fails_without_raise_and_passes_with_raise(self) -> None:
        """@task-066a B2 lowering model_artifact_mib fails unbumped and passes when VERSION rises."""
        repo = _init_fixture_repo()
        try:
            rel = "contract/profiles.yaml"
            orig = (repo / rel).read_text(encoding="utf-8")
            lowered = orig.replace("model_artifact_mib: 572", "model_artifact_mib: 500")
            self.assertNotEqual(orig, lowered)
            _commit(repo, rel, lowered, msg="Lower cap without bump")
            unbumped = check_contract_version(repo, base="HEAD~1", head="HEAD")
            self.assertTrue(any("MODEL-08" in err and rel in err for err in unbumped), unbumped)

            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            next_ver = cur_ver + 1
            _commit(repo, "contract/VERSION", f"{next_ver}\n", msg="Bump VERSION")
            bumped = check_contract_version(repo, base="HEAD~2", head="HEAD")
            self.assertEqual(bumped, [], bumped)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b2_staged_followup_commit_after_branch_version_raise_passes(self) -> None:
        """@task-066a B2 multi-commit branch already raising VERSION passes staged check."""
        repo = _init_fixture_repo()
        try:
            subprocess.run(
                ["git", "update-ref", "refs/remotes/origin/main", "HEAD"],
                cwd=repo,
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["git", "checkout", "-b", "feat/contract-v2"],
                cwd=repo,
                check=True,
                capture_output=True,
            )
            profiles = repo / "contract/profiles.yaml"
            orig = profiles.read_text(encoding="utf-8")
            profiles.write_text(
                orig.replace("model_artifact_mib: 572", "model_artifact_mib: 550"),
                encoding="utf-8",
            )
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            next_ver = cur_ver + 1
            (repo / "contract/VERSION").write_text(f"{next_ver}\n", encoding="utf-8")
            subprocess.run(
                ["git", "add", "contract/profiles.yaml", "contract/VERSION"],
                cwd=repo,
                check=True,
                capture_output=True,
            )
            self.assertEqual(check_contract_version(repo, staged=True), [])
            subprocess.run(
                ["git", "commit", "-m", "Bump to v2"],
                cwd=repo,
                check=True,
                capture_output=True,
            )

            profiles.write_text(
                orig.replace("model_artifact_mib: 572", "model_artifact_mib: 500"),
                encoding="utf-8",
            )
            subprocess.run(
                ["git", "add", "contract/profiles.yaml"],
                cwd=repo,
                check=True,
                capture_output=True,
            )
            self.assertEqual(check_contract_version(repo, staged=True), [])
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b3_release_step_tags_major_minor_and_skips_docs(self) -> None:
        """@task-066a B3 release step tags MAJOR on VERSION raise, MINOR on shipped edit, none on docs."""
        repo = _init_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            subprocess.run(
                ["git", "tag", "-a", f"v{cur_ver}.0.0", "-m", f"Seed v{cur_ver}.0.0", "HEAD"],
                cwd=repo,
                check=True,
                capture_output=True,
            )
            _commit(repo, "README.md", "# Updated\n", msg="Docs only")
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)
            self.assertIn("tagging nothing", out)

            mod_rel = "Sources/DecisionContract/DecisionContractModule.swift"
            _commit(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Shipped edit")
            seed_floor_evidence(repo)
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)

            next_ver = cur_ver + 1
            _commit(repo, "contract/VERSION", f"{next_ver}\n", msg="Raise VERSION")
            seed_floor_evidence(repo)
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)
            tags = set(
                subprocess.run(
                    ["git", "tag", "-l"], cwd=repo, check=True, capture_output=True, text=True
                ).stdout.splitlines()
            )
            self.assertEqual(tags, {f"v{cur_ver}.0.0", f"v{cur_ver}.1.0", f"v{next_ver}.0.0"})
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b4_live_contract_package_passes(self) -> None:
        """@task-066a B4 live contract/ package passes caps and citation checks."""
        self.assertEqual(check_contract_package(REPO_ROOT), [])

    def test_b4_contract_package_rejects_uncited_or_bare_measurements(self) -> None:
        """@task-066a B4 uncited value, bare scalar, omitted cites, or missing ledger source fails."""
        cites_line = "        cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json"
        mutations = (
            (
                f"      n_ctx:\n        value: 1024\n{cites_line}",
                "      n_ctx:\n        value: 1024\n        cites: null",
                "n_ctx",
            ),
            (
                f"      n_ctx:\n        value: 1024\n{cites_line}",
                "      n_ctx: 1024",
                "n_ctx",
            ),
            (
                f"      n_ctx:\n        value: 1024\n{cites_line}",
                "      n_ctx:\n        value: 1024",
                "n_ctx",
            ),
            (
                "        source: measured M-2026-11-24 llama.cpp log 12.00 MiB at qualified n_ctx 1,024",
                "        source: null",
                "pico-t-kv-cache-ctx1024",
            ),
        )
        for old, new, needle in mutations:
            with self.subTest(needle=needle, new=new):
                repo = _init_fixture_repo()
                try:
                    profiles = repo / "contract/profiles.yaml"
                    orig = profiles.read_text(encoding="utf-8")
                    tampered = orig.replace(old, new, 1)
                    self.assertNotEqual(tampered, orig)
                    profiles.write_text(tampered, encoding="utf-8")
                    errors = check_contract_package(repo)
                    self.assertTrue(
                        any("BUDGET-03" in err and needle in err for err in errors),
                        msg=f"Expected BUDGET-03 mentioning {needle}, got {errors}",
                    )
                finally:
                    shutil.rmtree(repo, ignore_errors=True)

    def test_b4_contract_package_rejects_extra_profile_missing_artifact_cap(self) -> None:
        """@task-066a B4 any extra profile under profiles: must declare model_artifact_mib."""
        repo = _init_fixture_repo()
        try:
            profiles = repo / "contract/profiles.yaml"
            profiles.write_text(
                profiles.read_text(encoding="utf-8") + "  extra-profile:\n    envelope: {}\n",
                encoding="utf-8",
            )
            errors = check_contract_package(repo)
            self.assertTrue(
                any("extra-profile.model_artifact_mib" in err for err in errors),
                msg=f"Expected model_artifact_mib error for extra-profile, got {errors}",
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_a1_removing_contract_from_protected_paths_fails_policy_gate(self) -> None:
        """@task-066a A1 policy-gate requires contract/** in tools/protected-paths.yaml."""
        repo = _init_fixture_repo()
        try:
            pp = repo / "tools/protected-paths.yaml"
            removed = pp.read_text(encoding="utf-8").replace("  - contract/**\n", "")
            _commit(repo, "tools/protected-paths.yaml", removed, msg="Remove contract/**")
            code, out = run_policy_gate(repo, base="HEAD~1", head="HEAD")
            self.assertEqual(code, 1, out)
            self.assertIn("contract/**", out)
        finally:
            shutil.rmtree(repo, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
