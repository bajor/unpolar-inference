"""Native behavioral and architecture tests for 066i (B1-B2, A1, @task-066i)."""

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
from typing import Any

from lib.git_utils import match_glob
from lib.policy_and_release import load_protected_paths

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_REL_DIR = ".agents/skills/verify-performance-sync"
SKILL_MD_REL = f"{SKILL_REL_DIR}/SKILL.md"
SCRIPT_PATH = REPO_ROOT / SKILL_REL_DIR / "scripts/verify_performance_sync.py"

SCRUBBED_GIT_ENV_VARS: tuple[str, ...] = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)

PROFILES_FIXTURE_YAML = """\
schema: 1
contract_version: 1
memory_unit: MiB
profiles:
  ios-decision:
    model_artifact_mib: 572
    engine_peak_mib: {value: null, cites: null, ledger_sum_mib: 113.66}
    envelope:
      runtime: llama.cpp
      runtime_version: b12110
      build:
        ggml_metal: false
        ggml_blas: apple
        cites: docs/measurements/2026-12-09-fixture/index.md
      n_ctx: {value: null, cites: null}
      feasibility:
        cites: docs/measurements/2026-12-09-fixture/index.md
        n_ctx: 1024
  macos-decision:
    model_artifact_mib: 858
    engine_peak_mib: {value: null, cites: null, ledger_sum_mib: 308.63}
    envelope:
      runtime: llama.cpp
      runtime_version: b12110
      build:
        ggml_metal: true
        ggml_blas: apple
        cites: docs/measurements/2026-12-09-fixture/index.md
"""


def _clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for var in (*SCRUBBED_GIT_ENV_VARS, "UNPOLAR_PERFORMANCE_REPO"):
        env.pop(var, None)
    return env


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args],
        cwd=repo,
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=False,
    )


def _init_git_repo(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    for args in (
        ("init", "-b", "main"),
        ("config", "user.name", "Fixture User"),
        ("config", "user.email", "fixture@unpolar.invalid"),
    ):
        proc = _git(path, *args)
        assert proc.returncode == 0, proc.stderr


def _commit_all(repo: Path, message: str) -> str:
    add = _git(repo, "add", "-A")
    assert add.returncode == 0, add.stderr
    commit = _git(repo, "commit", "-m", message)
    assert commit.returncode == 0, commit.stderr
    return _git(repo, "rev-parse", "HEAD").stdout.strip()


def _create_inference_fixture(tmp_dir: Path, *, with_profiles: bool = False) -> Path:
    """Create a minimal disposable github.com/bajor/unpolar-inference fixture repo."""
    repo = tmp_dir / "unpolar-inference-fixture"
    _init_git_repo(repo)
    (repo / "docs").mkdir(parents=True, exist_ok=True)
    (repo / "docs/r2-model-requirements.md").write_text("# R2 fixture\n", encoding="utf-8")
    shutil.copy2(REPO_ROOT / "licenses.yaml", repo / "licenses.yaml")
    shutil.copy2(REPO_ROOT / "Package.swift", repo / "Package.swift")
    (repo / "Sources/DecisionContract").mkdir(parents=True, exist_ok=True)
    (repo / "Sources/DecisionContract/Stub.swift").write_text("public enum Stub {}\n", encoding="utf-8")
    if with_profiles:
        (repo / "contract").mkdir(parents=True, exist_ok=True)
        (repo / "contract/VERSION").write_text("1\n", encoding="utf-8")
        (repo / "contract/profiles.yaml").write_text(PROFILES_FIXTURE_YAML, encoding="utf-8")
        meas = repo / "docs/measurements/2026-12-09-fixture/index.md"
        meas.parent.mkdir(parents=True, exist_ok=True)
        meas.write_text("# Measurement fixture\n", encoding="utf-8")
    _commit_all(repo, "chore: init inference fixture")
    return repo


def _create_perf_fixture(
    tmp_dir: Path,
    *,
    inference_commit: str | None = None,
    ios_artifact_mib: int = 572,
    mac_artifact_mib: int = 858,
    runtime_version: str = "b12110",
    progress_record: str | None = "arch:docs/measurements/2026-11-27-floor-iphone/index.md",
    make_check_exit: int = 0,
    html_ios_mib: int | None = None,
    html_runtime_version: str | None = None,
) -> Path:
    """Create a self-contained disposable github.com/bajor/unpolar-performance fixture."""
    perf = tmp_dir / "unpolar-performance"
    _init_git_repo(perf)
    for sub in ("data", "scripts", "src"):
        (perf / sub).mkdir()
    meta: dict[str, Any] = {
        "as_of": "2026-12-17",
        "source_commit": "deadbeef1234",
        "source_commits": (
            {"unpolar-inference": inference_commit} if inference_commit is not None else {}
        ),
    }
    charts: dict[str, Any] = {
        "mem-budgets": {
            "rows": [
                {"title": "iPad Air M3, handler Safari", "limit": {"value": 124}},
                {"title": "Mac M4, stock pico", "limit": {"value": 730}},
            ]
        },
        "model-file": {
            "rows": [
                {"title": "iOS: plik pico-t (MiB)", "limit": {"value": ios_artifact_mib}},
                {"title": "Mac: plik stock pico (MiB)", "limit": {"value": mac_artifact_mib}},
            ]
        },
        "context-split": {
            "marks": [{"value": 1024, "label": "n_ctx 1 024", "limit": True}],
        },
    }
    progress: dict[str, Any] = {
        "shape": "iPad Air M3, pico-t",
        "reference": "F0",
        "steps": [
            {
                "id": "F0",
                "label": f"llama.cpp <code>{runtime_version}</code>",
                "record": progress_record,
            }
        ],
    }
    (perf / "data/meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    (perf / "data/charts.json").write_text(json.dumps(charts, indent=2) + "\n", encoding="utf-8")
    (perf / "data/progress.json").write_text(json.dumps(progress, indent=2) + "\n", encoding="utf-8")
    (perf / "scripts/build.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
    (perf / "scripts/check_site.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
    check_cmd = "@echo ok" if make_check_exit == 0 else f"@exit {make_check_exit}"
    (perf / "Makefile").write_text(f".PHONY: check\ncheck:\n\t{check_cmd}\n", encoding="utf-8")
    shown_ios = ios_artifact_mib if html_ios_mib is None else html_ios_mib
    shown_ver = runtime_version if html_runtime_version is None else html_runtime_version
    (perf / "src/model.html").write_text(
        f'<p>iOS {shown_ios}&#8239;MiB, Mac {mac_artifact_mib}&#8239;MiB, {shown_ver}, '
        '<a href="https://github.com/bajor/unpolar-inference/blob/main/docs/r2-model-requirements.md">R2</a>.</p>\n',
        encoding="utf-8",
    )
    (perf / "src/mapa.html").write_text(
        f"<p>Plik iOS {shown_ios} MiB, Mac {mac_artifact_mib} MiB.</p>\n", encoding="utf-8"
    )
    _commit_all(perf, "chore: init perf fixture")
    return perf


def _run_verifier(
    command: str,
    *,
    repo_root: Path,
    perf_root: Path | None,
    branch_safe: bool = False,
    evidence_dir: Path | None = None,
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    cmd = [
        sys.executable,
        str(SCRIPT_PATH),
        command,
        "--repo-root",
        str(repo_root),
    ]
    if perf_root is not None:
        cmd.extend(["--perf-root", str(perf_root)])
    if branch_safe:
        cmd.append("--branch-safe")
    if evidence_dir is not None:
        cmd.extend(["--evidence-dir", str(evidence_dir)])
    env = _clean_env()
    if extra_env:
        env.update(extra_env)
    return subprocess.run(cmd, cwd=repo_root, capture_output=True, text=True, env=env, check=False)


class Task066iPerformanceSyncSkillTests(unittest.TestCase):
    """@task-066i behavioral (B1-B2), architecture (A1), and CLI contract tests."""

    def test_b1_not_yet_initialized_repo_passes(self) -> None:
        """@task-066i B1: Pre-066a/069a clean repo exits 0 with not-yet-initialized."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("not-yet-initialized", res.stdout)
            self.assertIn("Overall: PASS (total_errors=0)", res.stdout)

    def test_evidence_dir_writes_report_and_summary_on_pass(self) -> None:
        """@task-066i Deliver #1: --evidence-dir writes report.json and summary.md on PASS."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            evidence_dir = tmp_path / "proof"

            res = _run_verifier("all", repo_root=repo, perf_root=perf, evidence_dir=evidence_dir)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            report = json.loads((evidence_dir / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["total_errors"], 0)
            self.assertTrue((evidence_dir / "summary.md").is_file())

    def test_b1_synced_source_commits_inference_passes(self) -> None:
        """@task-066i B1: Initialized repo synced via source_commits['unpolar-inference'] passes."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            head_sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
            perf = _create_perf_fixture(tmp_path, inference_commit=head_sha)

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("Overall: PASS (total_errors=0)", res.stdout)

    def test_b2_uncommitted_profiles_edit_fails(self) -> None:
        """@task-066i B2: Uncommitted contract/profiles.yaml edit fails naming drift and remediation."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            (repo / "contract").mkdir(exist_ok=True)
            (repo / "contract/profiles.yaml").write_text(PROFILES_FIXTURE_YAML, encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("Overall: FAIL", res.stdout)
            self.assertIn("contract/profiles.yaml", res.stdout)
            self.assertIn("refresh-limits", res.stdout)
            self.assertIn("data/progress.json", res.stdout)

    def test_b2_uncommitted_measurements_edit_fails(self) -> None:
        """@task-066i B2: Uncommitted docs/measurements/ edit fails naming drift and remediation."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            meas = repo / "docs/measurements/2026-12-17-run/index.md"
            meas.parent.mkdir(parents=True, exist_ok=True)
            meas.write_text("# Synthetic measurement\n", encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("Overall: FAIL", res.stdout)
            self.assertIn("docs/measurements/2026-12-17-run/index.md", res.stdout)
            self.assertIn("refresh-limits", res.stdout)
            self.assertIn("data/progress.json", res.stdout)

    def test_a1_stale_source_commit_fails_strict_until_resynced(self) -> None:
        """@task-066i A1: Passing perf make check with stale source_commits['unpolar-inference'] fails strict all."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            base_sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
            perf = _create_perf_fixture(tmp_path, inference_commit=base_sha)

            profiles_file = repo / "contract/profiles.yaml"
            profiles_file.write_text(
                profiles_file.read_text(encoding="utf-8") + "\n# drift\n",
                encoding="utf-8",
            )
            new_sha = _commit_all(repo, "perf: update profiles without syncing perf repo")

            stale = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertNotEqual(stale.returncode, 0, stale.stdout)
            self.assertIn("Overall: FAIL", stale.stdout)
            self.assertIn("contract/profiles.yaml", stale.stdout)
            self.assertIn("refresh-limits", stale.stdout)

            meta_path = perf / "data/meta.json"
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            meta["source_commits"]["unpolar-inference"] = new_sha
            meta_path.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
            _commit_all(perf, "chore: sync unpolar-inference commit")

            synced = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertEqual(synced.returncode, 0, f"{synced.stdout}\n{synced.stderr}")
            self.assertIn("Overall: PASS (total_errors=0)", synced.stdout)

    def test_unseeded_main_falls_back_to_parity_without_deadlock(self) -> None:
        """@task-066i Deliver #1: Unseeded source_commits on main falls back to parity without deadlocking."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("falling back to contract/profiles.yaml and data/progress.json parity check", res.stdout)
            self.assertIn("Overall: PASS (total_errors=0)", res.stdout)

    def test_unseeded_non_ancestor_origin_main_skips_diff_without_deadlock(self) -> None:
        """@task-066i Deliver #1: Unseeded source_commits with non-ancestor origin/main exits 0 without deadlocking."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            self.assertEqual(_git(repo, "checkout", "--orphan", "unrelated-remote").returncode, 0)
            self.assertEqual(_git(repo, "rm", "-rf", ".").returncode, 0)
            (repo / "README.md").write_text("# Orphan\n", encoding="utf-8")
            orphan_sha = _commit_all(repo, "chore: orphan remote base")
            self.assertEqual(_git(repo, "checkout", "main").returncode, 0)
            self.assertEqual(_git(repo, "update-ref", "refs/remotes/origin/main", orphan_sha).returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("Overall: PASS (total_errors=0)", res.stdout)

    def test_unseeded_unpushed_commit_ahead_of_origin_main_fails(self) -> None:
        """@task-066i B2: Unseeded source_commits with reachable origin/main fails on unpushed watched commit."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            base_sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
            self.assertEqual(_git(repo, "update-ref", "refs/remotes/origin/main", base_sha).returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            (repo / "contract").mkdir(exist_ok=True)
            (repo / "contract/VERSION").write_text("1\n", encoding="utf-8")
            _commit_all(repo, "feat: add contract VERSION ahead of origin/main")

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("contract/VERSION", res.stdout)

    def test_parity_fails_on_stale_artifact_cap(self) -> None:
        """@task-066i Deliver #1: Drifted iOS model_artifact_mib cap fails parity naming charts.json and refresh-limits."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, ios_artifact_mib=500)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("charts.json", res.stdout)
            self.assertIn("refresh-limits", res.stdout)

    def test_parity_fails_on_stale_macos_artifact_cap(self) -> None:
        """@task-066i Deliver #1: Drifted macOS model_artifact_mib cap fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, mac_artifact_mib=700)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("macOS model artifact cap", res.stdout)

    def test_parity_fails_when_artifact_cap_missing_from_html(self) -> None:
        """@task-066i Deliver #1: Missing model_artifact_mib in src/model.html and src/mapa.html fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, html_ios_mib=500)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("/src: missing iOS model artifact cap", res.stdout)

    def test_parity_fails_on_stale_runtime_version_in_progress(self) -> None:
        """@task-066i Deliver #1: Drifted runtime_version fails parity naming data/progress.json and refresh-limits."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, runtime_version="b99999")

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("data/progress.json", res.stdout)
            self.assertIn("refresh-limits", res.stdout)

    def test_parity_fails_when_runtime_version_missing_from_html(self) -> None:
        """@task-066i Deliver #1: Missing runtime_version in perf src/*.html fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, html_runtime_version="b99999")

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("/src: missing runtime_version", res.stdout)

    def test_parity_fails_when_engine_bound_exceeds_mem_budget_cap(self) -> None:
        """@task-066i Deliver #1: Engine ledger_sum_mib exceeding published mem-budgets cap fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            profiles = repo / "contract/profiles.yaml"
            profiles.write_text(
                profiles.read_text(encoding="utf-8").replace("ledger_sum_mib: 113.66", "ledger_sum_mib: 140.0"),
                encoding="utf-8",
            )
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("exceeds published floor cap", res.stdout)

    def test_parity_fails_when_mem_budget_row_is_missing(self) -> None:
        """@task-066i Deliver #1: Renamed or missing mem-budgets row fails parity closed."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            charts_path = perf / "data/charts.json"
            charts_path.write_text(
                charts_path.read_text(encoding="utf-8").replace("iPad Air M3", "iPad Air (M3)"),
                encoding="utf-8",
            )

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("mem-budgets row `iPad Air M3` missing", res.stdout)

    def test_parity_fails_when_explicit_engine_peak_value_exceeds_cap(self) -> None:
        """@task-066i Deliver #1: Non-null engine_peak_mib.value exceeding published cap fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            profiles = repo / "contract/profiles.yaml"
            profiles.write_text(
                profiles.read_text(encoding="utf-8").replace(
                    "engine_peak_mib: {value: null, cites: null, ledger_sum_mib: 113.66}",
                    "engine_peak_mib: {value: 130.5, cites: null, ledger_sum_mib: 113.66}",
                ),
                encoding="utf-8",
            )
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("130.5", res.stdout)

    def test_parity_fails_when_n_ctx_missing_from_context_split(self) -> None:
        """@task-066i Deliver #1: ios-decision feasibility n_ctx absent from context-split fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            profiles = repo / "contract/profiles.yaml"
            profiles.write_text(
                profiles.read_text(encoding="utf-8").replace("n_ctx: 1024", "n_ctx: 2048"),
                encoding="utf-8",
            )
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("context-split missing ios-decision n_ctx", res.stdout)

    def test_parity_fails_when_explicit_n_ctx_value_missing_from_context_split(self) -> None:
        """@task-066i Deliver #1: Non-null envelope.n_ctx.value absent from context-split fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            profiles = repo / "contract/profiles.yaml"
            profiles.write_text(
                profiles.read_text(encoding="utf-8").replace(
                    "n_ctx: {value: null, cites: null}",
                    "n_ctx: {value: 2048, cites: null}",
                ),
                encoding="utf-8",
            )
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("2048", res.stdout)

    def test_parity_fails_on_broken_profile_citation(self) -> None:
        """@task-066i Deliver #1: Missing relative cites path in contract/profiles.yaml fails parity."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            (repo / "docs/measurements/2026-12-09-fixture/index.md").unlink()
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("broken measurement citation", res.stdout)

    def test_detect_excludes_each_excluded_prefix(self) -> None:
        """@task-066i Deliver #1: Every EXCLUDED_PREFIXES directory suppresses llama-flag detection."""
        for prefix in ("Sources", "Tests", "tools/tests", ".agents", ".claude"):
            with self.subTest(prefix=prefix), tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                repo = _create_inference_fixture(tmp_path, with_profiles=False)
                perf = _create_perf_fixture(tmp_path, inference_commit=None)
                target = repo / prefix / "llama-flags.cmake"
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("# excluded\n", encoding="utf-8")

                res = _run_verifier("detect", repo_root=repo, perf_root=perf)
                self.assertEqual(res.returncode, 0, f"{prefix}: {res.stdout}\n{res.stderr}")

    def test_detect_ignores_package_swift_edit(self) -> None:
        """@task-066i Deliver #1: Routine Package.swift edits do not trigger detect."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            pkg = repo / "Package.swift"
            pkg.write_text(pkg.read_text(encoding="utf-8") + "// comment\n", encoding="utf-8")

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")

    def test_detect_watches_llama_build_flag_file(self) -> None:
        """@task-066i Deliver #1: llama.cpp build flag files outside excluded directories trigger detect."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            (repo / "tools").mkdir(exist_ok=True)
            (repo / "tools/llama-flags.cmake").write_text("set(GGML_METAL OFF)\n", encoding="utf-8")
            flag_res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertNotEqual(flag_res.returncode, 0, flag_res.stdout)
            self.assertIn("tools/llama-flags.cmake", flag_res.stdout)

    def test_detect_ignores_non_flag_llama_docs(self) -> None:
        """@task-066i Deliver #1: Docs files outside docs/measurements/ do not trigger detect even with llama-build names."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)

            (repo / "docs/llama-build.yaml").write_text("note: doc\n", encoding="utf-8")
            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")

    def test_detect_ignores_unrelated_licenses_yaml_edit(self) -> None:
        """@task-066i Deliver #1: Editing a non-llama-cpp entry in licenses.yaml does not trigger detect."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            lic = repo / "licenses.yaml"
            lic.write_text(lic.read_text(encoding="utf-8").replace("tag: v2.8.1", "tag: v2.8.2"), encoding="utf-8")

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")

    def test_detect_triggers_on_llama_cpp_pin_edit_in_licenses_yaml(self) -> None:
        """@task-066i Deliver #1: Changing the llama-cpp entry in licenses.yaml triggers detect."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            lic = repo / "licenses.yaml"
            lic.write_text(lic.read_text(encoding="utf-8").replace("tag: b12110", "tag: b12200"), encoding="utf-8")

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("licenses.yaml", res.stdout)

    def test_detect_catches_committed_rename_out_of_watched_path(self) -> None:
        """@task-066i Deliver #1: Committed git mv out of bench/ is caught via --no-renames."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            (repo / "bench").mkdir(exist_ok=True)
            (repo / "bench/README.md").write_text("# Bench harness\n", encoding="utf-8")
            base_sha = _commit_all(repo, "chore: add bench readme")
            perf = _create_perf_fixture(tmp_path, inference_commit=base_sha)

            (repo / "tools").mkdir(exist_ok=True)
            self.assertEqual(_git(repo, "mv", "bench/README.md", "tools/bench-notes.md").returncode, 0)
            _commit_all(repo, "refactor: move bench readme")

            res = _run_verifier("detect", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("bench/README.md", res.stdout)

    def test_branch_safe_defers_watched_sync_on_feature_branch(self) -> None:
        """@task-066i Deliver #1: --branch-safe defers watched-path sync on non-main branches."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            base_sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
            perf = _create_perf_fixture(tmp_path, inference_commit=base_sha)

            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)
            (repo / "contract").mkdir(exist_ok=True)
            (repo / "contract/profiles.yaml").write_text(PROFILES_FIXTURE_YAML, encoding="utf-8")

            safe = _run_verifier("detect", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertEqual(safe.returncode, 0, f"{safe.stdout}\n{safe.stderr}")
            self.assertIn("deferring detect gate", safe.stdout)

    def test_branch_safe_warns_dirty_perf_on_feature_branch(self) -> None:
        """@task-066i Deliver #1: --branch-safe warns instead of failing on dirty perf tree on feature branches."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)
            (perf / "src/dirty.tmp").write_text("wip\n", encoding="utf-8")

            safe = _run_verifier("site", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertEqual(safe.returncode, 0, f"{safe.stdout}\n{safe.stderr}")
            self.assertIn("[site] WARN:", safe.stdout)

    def test_branch_safe_is_strict_on_main(self) -> None:
        """@task-066i Deliver #1: --branch-safe stays strict on main so pre-push blocks unsynced main pushes."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            base_sha = _git(repo, "rev-parse", "HEAD").stdout.strip()
            perf = _create_perf_fixture(tmp_path, inference_commit=base_sha)
            (repo / "contract").mkdir(exist_ok=True)
            (repo / "contract/profiles.yaml").write_text(PROFILES_FIXTURE_YAML, encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("contract/profiles.yaml", res.stdout)

    def test_branch_safe_defers_links_on_feature_branch(self) -> None:
        """@task-066i Deliver #1: --branch-safe defers broken-link checks on non-main branches."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            (perf / "src/model.html").write_text(
                '<a href="https://github.com/bajor/unpolar-inference/blob/main/docs/missing.md">bad</a>\n',
                encoding="utf-8",
            )

            res = _run_verifier("links", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("deferring link check", res.stdout)

    def test_branch_safe_defers_parity_on_feature_branch(self) -> None:
        """@task-066i Deliver #1: --branch-safe defers parity checks on non-main branches."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, ios_artifact_mib=500)

            res = _run_verifier("parity", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("deferring unmerged-branch parity check", res.stdout)

    def test_site_fails_when_perf_make_check_fails(self) -> None:
        """@task-066i Deliver #1: site fails when make check in unpolar-performance returns non-zero."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None, make_check_exit=2)

            res = _run_verifier("site", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("`make check`", res.stdout)

    def test_site_strict_fails_on_dirty_perf_repo(self) -> None:
        """@task-066i Deliver #1: Strict site check on main fails when unpolar-performance is dirty."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            (perf / "src/dirty.tmp").write_text("wip\n", encoding="utf-8")

            res = _run_verifier("site", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("working tree is dirty", res.stdout)

    def test_site_strict_fails_on_unpushed_perf_commit(self) -> None:
        """@task-066i Deliver #1: Strict site check on main fails when unpolar-performance is ahead of origin/main."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            bare_origin = tmp_path / "perf-origin.git"
            self.assertEqual(_git(tmp_path, "init", "--bare", str(bare_origin)).returncode, 0)
            self.assertEqual(_git(perf, "remote", "add", "origin", str(bare_origin)).returncode, 0)
            self.assertEqual(_git(perf, "push", "-u", "origin", "main").returncode, 0)
            (perf / "src/note.html").write_text("<p>ahead</p>\n", encoding="utf-8")
            _commit_all(perf, "chore: unpushed perf commit")

            res = _run_verifier("site", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("unpushed commit(s)", res.stdout)

    def test_site_branch_safe_logs_info_on_unpushed_perf_commit(self) -> None:
        """@task-066i Deliver #1: --branch-safe logs INFO instead of failing on unpushed perf commits on feature branches."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            bare_origin = tmp_path / "perf-origin.git"
            self.assertEqual(_git(tmp_path, "init", "--bare", str(bare_origin)).returncode, 0)
            self.assertEqual(_git(perf, "remote", "add", "origin", str(bare_origin)).returncode, 0)
            self.assertEqual(_git(perf, "push", "-u", "origin", "main").returncode, 0)
            (perf / "src/note.html").write_text("<p>ahead</p>\n", encoding="utf-8")
            _commit_all(perf, "chore: unpushed perf commit")

            res = _run_verifier("site", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("[site] INFO:", res.stdout)

    def test_links_fails_on_broken_inference_file_link(self) -> None:
        """@task-066i Deliver #1: links fails when perf HTML cites a missing unpolar-inference blob path."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            (perf / "src/model.html").write_text(
                '<a href="https://github.com/bajor/unpolar-inference/blob/main/docs/missing.md">bad</a>\n',
                encoding="utf-8",
            )

            res = _run_verifier("links", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("docs/missing.md", res.stdout)

    def test_links_fails_on_legacy_forge_link(self) -> None:
        """@task-066i Deliver #1: links rejects forbidden pre-GitHub Entire forge URLs (ADR-0070)."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            legacy_url = "https://entire.com/" + "et/" + "unpolar/unpolar-inference"
            (perf / "src/model.html").write_text(f'<a href="{legacy_url}">legacy</a>\n', encoding="utf-8")

            res = _run_verifier("links", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("ADR-0070", res.stdout)

    def test_parity_ignores_external_progress_record_prefixes(self) -> None:
        """@task-066i Deliver #1: parity ignores unpolar-performance renderer prefixes (lcpp:, eng:, arch:)."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(
                tmp_path,
                inference_commit=None,
                progress_record="lcpp:ggml/src/ggml-cpu/ggml-cpu.c",
            )

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")

    def test_parity_fails_on_broken_inference_progress_record_url(self) -> None:
        """@task-066i Deliver #1: parity fails when progress.json cites a missing unpolar-inference blob/tree URL."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(
                tmp_path,
                inference_commit=None,
                progress_record="https://github.com/bajor/unpolar-inference/tree/main/docs/measurements/missing?plain=1",
            )

            res = _run_verifier("parity", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("docs/measurements/missing", res.stdout)
            self.assertIn("data/progress.json", res.stdout)

    def test_parity_reports_invalid_charts_json_without_traceback(self) -> None:
        """@task-066i Deliver #1: Invalid data/charts.json produces a structured FAIL instead of crashing."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            (perf / "data/charts.json").write_text("{invalid json\n", encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("Overall: FAIL", res.stdout)
            self.assertIn("charts.json", res.stdout)

    def test_parity_reports_malformed_charts_schema_without_traceback(self) -> None:
        """@task-066i Deliver #1: Malformed data/charts.json section shapes produce FAIL and evidence."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            evidence_dir = tmp_path / "proof"
            (perf / "data/charts.json").write_text('{"model-file": [], "mem-budgets": [], "context-split": []}\n', encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf, evidence_dir=evidence_dir)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("Overall: FAIL", res.stdout)
            self.assertIn("must be a JSON object", res.stdout)
            self.assertTrue((evidence_dir / "report.json").is_file())

    def test_evidence_dir_written_on_check_failure(self) -> None:
        """@task-066i Deliver #1: --evidence-dir still writes report.json when a check fails."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=True)
            perf = _create_perf_fixture(tmp_path, inference_commit=None)
            evidence_dir = tmp_path / "proof"
            (perf / "data/charts.json").write_text("{invalid json\n", encoding="utf-8")

            res = _run_verifier("all", repo_root=repo, perf_root=perf, evidence_dir=evidence_dir)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            report = json.loads((evidence_dir / "report.json").read_text(encoding="utf-8"))
            self.assertGreater(report["total_errors"], 0)

    def test_default_sibling_discovers_perf_root(self) -> None:
        """@task-066i Deliver #1: Default discovery finds sibling ../unpolar-performance without flags or env."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            _create_perf_fixture(tmp_path, inference_commit=None)

            res = _run_verifier("doctor", repo_root=repo, perf_root=None)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("[doctor] OK (errors=0)", res.stdout)

    def test_worktree_discovers_perf_root_via_git_common_dir(self) -> None:
        """@task-066i Deliver #1: Default discovery resolves ../unpolar-performance from an external git worktree."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            main_parent = tmp_path / "workspace"
            repo = _create_inference_fixture(main_parent, with_profiles=False)
            _create_perf_fixture(main_parent, inference_commit=None)
            wt_dir = tmp_path / "isolated-worktrees" / "wt-066i"
            wt_dir.parent.mkdir(parents=True, exist_ok=True)
            add_wt = _git(repo, "worktree", "add", "-b", "r1/wt-test", str(wt_dir))
            self.assertEqual(add_wt.returncode, 0, add_wt.stderr)

            res = _run_verifier("doctor", repo_root=wt_dir, perf_root=None)
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("[doctor] OK (errors=0)", res.stdout)

    def test_env_var_discovers_perf_root(self) -> None:
        """@task-066i Deliver #1: UNPOLAR_PERFORMANCE_REPO locates unpolar-performance without --perf-root."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf_dir = tmp_path / "custom-location"
            perf = _create_perf_fixture(perf_dir, inference_commit=None)

            res = _run_verifier(
                "doctor",
                repo_root=repo,
                perf_root=None,
                extra_env={"UNPOLAR_PERFORMANCE_REPO": str(perf)},
            )
            self.assertEqual(res.returncode, 0, f"{res.stdout}\n{res.stderr}")
            self.assertIn("[doctor] OK (errors=0)", res.stdout)

    def test_branch_safe_still_enforces_source_commit_ancestry(self) -> None:
        """@task-066i Deliver #1: --branch-safe still rejects unresolvable source_commits['unpolar-inference']."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            perf = _create_perf_fixture(tmp_path, inference_commit="f" * 40)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf").returncode, 0)

            res = _run_verifier("detect", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("does not resolve", res.stdout)

    def test_branch_safe_rejects_non_ancestor_source_commit(self) -> None:
        """@task-066i Deliver #1: --branch-safe rejects a valid SHA that is not an ancestor of HEAD."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo = _create_inference_fixture(tmp_path, with_profiles=False)
            self.assertEqual(_git(repo, "checkout", "-b", "r1/side-branch").returncode, 0)
            (repo / "README.md").write_text("# Side\n", encoding="utf-8")
            side_sha = _commit_all(repo, "chore: side commit")
            self.assertEqual(_git(repo, "checkout", "-b", "r1/feature-perf", "main").returncode, 0)
            perf = _create_perf_fixture(tmp_path, inference_commit=side_sha)

            res = _run_verifier("detect", repo_root=repo, perf_root=perf, branch_safe=True)
            self.assertNotEqual(res.returncode, 0, res.stdout)
            self.assertIn("is not an ancestor", res.stdout)

    def test_verifier_script_is_executable(self) -> None:
        """@task-066i Deliver #1: verify_performance_sync.py has the user execute bit set."""
        mode = SCRIPT_PATH.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), f"{SCRIPT_PATH} must be executable")

    def test_skill_md_has_required_sections(self) -> None:
        """@task-066i Deliver #1: SKILL.md contains all six create-verification-skill sections."""
        skill_text = (REPO_ROOT / SKILL_MD_REL).read_text(encoding="utf-8")
        for section in ("## Launch", "## Doctor", "## Drive", "## Evidence", "## Cleanup", "## Helpers"):
            self.assertIn(section, skill_text)

    def test_feature_docs_have_four_required_headings(self) -> None:
        """@task-066i Deliver #1: features/*.md documents each include the four required H2 headings."""
        features_dir = REPO_ROOT / SKILL_REL_DIR / "features"
        feature_docs = [p for p in sorted(features_dir.glob("*.md")) if p.name != "README.md"]
        self.assertGreaterEqual(len(feature_docs), 3)
        for doc_path in feature_docs:
            text = doc_path.read_text(encoding="utf-8")
            for heading in ("## Sub-features", "## How to get to it (user POV)", "## Driving it with", "## Gotchas"):
                self.assertIn(heading, text, f"{doc_path.name} missing {heading}")

    def test_skill_is_protected_by_policy_gate(self) -> None:
        """@task-066i SKL-02/POL-01: verify-performance-sync skill matches tools/protected-paths.yaml."""
        patterns, errors = load_protected_paths(REPO_ROOT)
        self.assertEqual(errors, [])
        self.assertTrue(any(match_glob(SKILL_MD_REL, pat) for pat in patterns))

    def test_agents_md_mandates_verify_performance_sync(self) -> None:
        """@task-066i Deliver #2: Root AGENTS.md mandates running verify-performance-sync before pushing."""
        agents_text = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(".agents/skills/verify-performance-sync/SKILL.md", agents_text)
        self.assertIn("--branch-safe", agents_text)
        self.assertNotIn("once added by task `066i`", agents_text)

    def test_pre_push_hook_invokes_verify_performance_sync(self) -> None:
        """@task-066i Deliver #1: .githooks/pre-push runs verify_performance_sync.py with --branch-safe."""
        pre_push_text = (REPO_ROOT / ".githooks/pre-push").read_text(encoding="utf-8")
        self.assertIn("verify_performance_sync.py", pre_push_text)
        self.assertIn("--branch-safe", pre_push_text)


if __name__ == "__main__":
    unittest.main()
