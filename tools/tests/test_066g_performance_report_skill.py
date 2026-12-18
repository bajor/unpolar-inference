"""Native behavioral (@task-066g @agent B1-B7, A3) and architecture (@task-066g A1-A2) tests."""

from __future__ import annotations

import csv
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

from lib.git_utils import match_glob
from lib.governance_checks import FORBIDDEN_DEPENDENCY_PATTERNS
from lib.policy_and_release import load_protected_paths

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_REL_DIR = ".agents/skills/perf-report"
SKILL_MD_REL = f"{SKILL_REL_DIR}/SKILL.md"
FORBIDDEN_HELPER_FILENAMES: frozenset[str] = frozenset(
    {
        "check_reports.py",
        "report_facts.py",
        "report_metrics.py",
        "report_charts.py",
        "report_schema.py",
        "report_source_check.py",
    }
)
EXCLUDED_WALK_DIRS: frozenset[str] = frozenset(
    {".git", ".build", ".swiftpm", ".venv", "build", "__pycache__"}
)
SCRUBBED_GIT_ENV_VARS: tuple[str, ...] = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)
BENCHMARK_EXEC_RE = re.compile(
    r"(?:^|[;&|]\s*|sh\s+|bash\s+|python3?\s+)"
    r"(?:(?:\./)?bench/|decisions\s+(?:check|bench|serve|derive)\b"
    r"|swift\s+(?:test|run|build)\b|xcodebuild\b"
    r"|make\s+(?:test|check-device-perf|perf-engine|perf-charts|check-swift)\b)"
)


def _clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for var in (*SCRUBBED_GIT_ENV_VARS, "UNPOLAR_PERFORMANCE_REPO", "PERF_REPO", "REPORT_COMMIT"):
        env.pop(var, None)
    return env


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-c", "commit.gpgsign=false", "-c", "init.templateDir=", *args],
        cwd=repo,
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=False,
    )


def _perf_python() -> str:
    """Return a Python interpreter supporting datetime.UTC for unpolar-performance scripts."""
    if hasattr(dt, "UTC"):
        return sys.executable
    for name in ("python3", "python3.14", "python3.13", "python3.12", "python3.11"):
        candidate = shutil.which(name)
        if not candidate:
            continue
        probe = subprocess.run(
            [candidate, "-c", "import datetime as dt; raise SystemExit(0 if hasattr(dt, 'UTC') else 1)"],
            capture_output=True,
            check=False,
        )
        if probe.returncode == 0:
            return candidate
    raise unittest.SkipTest("unpolar-performance scripts require Python with datetime.UTC")


def _perf_repo_source() -> Path:
    env_override = os.environ.get("UNPOLAR_PERFORMANCE_REPO", "").strip()
    if env_override:
        candidate = Path(env_override).expanduser().resolve()
        if not (candidate / "scripts/check_reports.py").is_file():
            raise AssertionError(
                f"PERF-12 @agent test: UNPOLAR_PERFORMANCE_REPO={candidate} missing scripts/check_reports.py"
            )
        return candidate

    candidates = [REPO_ROOT.parent / "unpolar-performance"]
    common_proc = _git(REPO_ROOT, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if common_proc.returncode == 0 and common_proc.stdout.strip():
        candidates.append(Path(common_proc.stdout.strip()).parent.parent / "unpolar-performance")
    for candidate in candidates:
        if (candidate / "scripts/check_reports.py").is_file():
            return candidate

    if os.environ.get("CI") == "true" or os.environ.get("GITHUB_ACTIONS") == "true":
        raise unittest.SkipTest(
            "PERF-12 @agent test requires sibling unpolar-performance checkout (absent on GitHub Actions)"
        )
    origin_proc = _git(REPO_ROOT, "remote", "get-url", "origin")
    if origin_proc.returncode != 0 or "unpolar-inference" not in origin_proc.stdout:
        raise unittest.SkipTest(
            "PERF-12 @agent test skipped inside disposable fixture copy without unpolar-inference origin"
        )
    raise AssertionError(
        f"PERF-12 @agent test requires unpolar-performance checkout at {candidates[0]} "
        "(set UNPOLAR_PERFORMANCE_REPO if located elsewhere)"
    )


def _copy_perf_helpers(tmp_path: Path) -> Path:
    src = _perf_repo_source()
    dst = tmp_path / "unpolar-performance"
    shutil.copytree(src / "scripts", dst / "scripts")
    (dst / "reports/unpolar-inference").mkdir(parents=True, exist_ok=True)
    (dst / "reports/metrics").mkdir(parents=True, exist_ok=True)
    return dst


def _parse_markdown_sections(text: str) -> dict[str, str]:
    sections: dict[str, list[str]] = {"_preamble": []}
    current = "_preamble"
    for line in text.splitlines():
        if line.startswith("## "):
            current = line[3:].strip()
            sections[current] = []
        else:
            sections[current].append(line)
    return {name: "\n".join(lines) for name, lines in sections.items()}


def _extract_shell_code_blocks(section_text: str) -> list[str]:
    blocks: list[str] = []
    in_shell = False
    current: list[str] = []
    for line in section_text.splitlines():
        stripped = line.strip()
        if not in_shell and stripped.startswith("```") and stripped[3:].strip() in ("sh", "bash", "shell"):
            in_shell = True
            current = []
        elif in_shell and stripped.startswith("```"):
            blocks.append("\n".join(current))
            in_shell = False
        elif in_shell:
            current.append(line)
    return blocks


def _find_benchmark_commands_in_skill(skill_text: str) -> list[str]:
    sections = _parse_markdown_sections(skill_text)
    hits: list[str] = []
    for exec_section in ("Launch", "Doctor", "Drive"):
        for block in _extract_shell_code_blocks(sections.get(exec_section, "")):
            for line in block.splitlines():
                stripped = line.strip()
                if stripped and not stripped.startswith("#") and BENCHMARK_EXEC_RE.search(stripped):
                    hits.append(f"## {exec_section}: {stripped}")
    return hits


def _init_fixture_inference(tmp_path: Path) -> Path:
    repo = tmp_path / "unpolar-inference"
    repo.mkdir(parents=True, exist_ok=True)
    for args in (
        ("init", "-b", "main"),
        ("config", "user.name", "Fixture User"),
        ("config", "user.email", "fixture@unpolar.invalid"),
    ):
        proc = _git(repo, *args)
        assert proc.returncode == 0, proc.stderr
    shutil.copy2(REPO_ROOT / "Makefile", repo / "Makefile")
    return repo


def _commit_files(repo: Path, files: dict[str, str], message: str, date_iso: str) -> str:
    for rel, content in files.items():
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    env = _clean_env()
    env["GIT_AUTHOR_DATE"] = date_iso
    env["GIT_COMMITTER_DATE"] = date_iso
    for args in (["add", "-A"], ["commit", "-m", message]):
        proc = subprocess.run(
            ["git", "-c", "commit.gpgsign=false", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        assert proc.returncode == 0, proc.stderr
    rev = _git(repo, "rev-parse", "HEAD")
    assert rev.returncode == 0, rev.stderr
    return rev.stdout.strip()


def _run_make_check_perf_reports(
    repo: Path,
    perf_repo: Path | None = None,
    *,
    commit: str | None = None,
    extra_env: dict[str, str] | None = None,
    python_bin: str | None = None,
) -> subprocess.CompletedProcess[str]:
    env = _clean_env()
    if extra_env:
        env.update(extra_env)
    cmd = ["make", "--no-print-directory", "check-perf-reports", f"PYTHON={python_bin or _perf_python()}"]
    if perf_repo is not None:
        cmd.append(f"PERF_REPO={perf_repo}")
    if commit is not None:
        cmd.append(f"REPORT_COMMIT={commit}")
    return subprocess.run(cmd, cwd=repo, capture_output=True, text=True, env=env, check=False)


def _run_perf_helper(
    perf_repo: Path,
    script: str,
    args: list[str],
    *,
    cwd: Path,
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = _clean_env()
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [_perf_python(), str(perf_repo / "scripts" / script), *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )


def _read_csv(perf_repo: Path) -> list[dict[str, str]]:
    csv_path = perf_repo / "reports/metrics/unpolar-inference.csv"
    with csv_path.open("r", encoding="utf-8", newline="") as handle:
        return list(csv.DictReader(handle))


def _metric_value(
    metric: str,
    statistic: str,
    unit: str,
    value: float,
    command: str,
    threshold_pct: float,
    *,
    baseline_record: str | None = None,
    baseline_value: float | None = None,
    outcome: str | None = None,
) -> dict[str, Any]:
    item: dict[str, Any] = {
        "metric": metric,
        "statistic": statistic,
        "unit": unit,
        "value": value,
        "command": command,
        "threshold_pct": threshold_pct,
    }
    if baseline_record is not None:
        item["baseline_record"] = baseline_record
    if baseline_value is not None:
        item["baseline_value"] = baseline_value
    if outcome is not None:
        item["outcome"] = outcome
    return item


def _history_entry(
    *,
    measured_commit: str,
    device_or_host: str,
    outcome: str,
    values: list[dict[str, Any]],
    workload: str = "bench_fixture",
    cause: dict[str, Any] | None = None,
) -> str:
    payload: dict[str, Any] = {
        "schema": 1,
        "measured_commit": measured_commit,
        "device_or_host": device_or_host,
        "workload": workload,
        "outcome": outcome,
        "values": values,
    }
    if cause is not None:
        payload["cause"] = cause
    return json.dumps(payload, indent=2) + "\n"


def _write_report(
    *,
    perf_repo: Path,
    date_part: str,
    range_from: str,
    range_to: str,
    records_count: int,
    rows_count: int,
    path_body: str,
    changes_body: str,
    regressions_body: str = "None",
    improvements_body: str = "None",
    failed_body: str = "None",
    charts_body: str = "None",
) -> Path:
    report_path = perf_repo / f"reports/unpolar-inference/{date_part}-{range_to[:7]}.md"
    from_short = range_from[:7] if range_from != "root" else "root"
    content = (
        f"# {date_part}: unpolar-inference {from_short}..{range_to[:7]}\n\n"
        f"- Range: unpolar-inference {range_from}..{range_to}\n"
        f"- Records: {records_count} records, {rows_count} rows\n\n"
        f"## Path\n\n{path_body}\n\n"
        f"## Changes\n\n{changes_body}\n\n"
        f"## Regressions\n\n{regressions_body}\n\n"
        f"## Improvements\n\n{improvements_body}\n\n"
        f"## Failed and blocked\n\n{failed_body}\n\n"
        f"## Charts\n\n{charts_body}\n"
    )
    report_path.write_text(content, encoding="utf-8")
    return report_path


def _assert_writeup_matches_cause(report_text: str, record: dict[str, Any]) -> None:
    cause = record.get("cause")
    assert isinstance(cause, dict), "record missing structured cause"
    reg_lines = _parse_markdown_sections(report_text).get("Regressions", "").splitlines()
    commits_line = next((ln for ln in reg_lines if ln.startswith("- Commits:")), "")
    why_line = next((ln for ln in reg_lines if ln.startswith("- Why:")), "")
    expected_commit = str(cause["attributed_commit"])[:7]
    expected_summary = str(cause["summary"])
    if expected_commit not in commits_line:
        raise AssertionError(f"- Commits: {commits_line!r} omits cause commit {expected_commit!r}")
    if expected_summary not in why_line or "**[verified]**" not in why_line:
        raise AssertionError(f"- Why: {why_line!r} omits verified cause summary {expected_summary!r}")


class Task066GArchitectureTests(unittest.TestCase):
    """@task-066g host-portable architecture and contract checks (A1, A2, A3, POL-01)."""

    def test_a1_no_helper_copy_and_skill_contract(self) -> None:
        """@task-066g A1: Zero helper copies in tree; SKILL.md calls helpers with --repo unpolar-inference and no benchmarks."""
        found_helpers: list[str] = []
        for root, dirs, files in os.walk(REPO_ROOT):
            dirs[:] = [d for d in dirs if d not in EXCLUDED_WALK_DIRS]
            for name in files:
                if name in FORBIDDEN_HELPER_FILENAMES:
                    found_helpers.append(str(Path(root, name).relative_to(REPO_ROOT)))
        self.assertEqual(found_helpers, [], f"forbidden helper copies in unpolar-inference: {found_helpers}")

        skill_path = REPO_ROOT / SKILL_MD_REL
        self.assertTrue(skill_path.is_file(), f"missing {SKILL_MD_REL}")
        text = skill_path.read_text(encoding="utf-8")
        sections = _parse_markdown_sections(text)
        for heading in ("Launch", "Doctor", "Drive", "Evidence", "Cleanup", "Helpers", "Stop Conditions", "Report"):
            self.assertIn(heading, sections, f"{SKILL_MD_REL} missing ## {heading}")

        for required in (
            "name: perf-report",
            "--repo unpolar-inference",
            "--last-end unpolar-inference",
            "report_facts.py",
            "report_metrics.py",
            "report_charts.py",
            "check_reports.py",
            "--git-common-dir",
            "rev-list --count origin/main..HEAD",
            "push --dry-run origin origin/main:refs/heads/main",
            "docs/measurements/history/",
            "contract/profiles.yaml",
            "no metrics history yet",
            "make check-perf-reports",
        ):
            self.assertIn(required, text, f"{SKILL_MD_REL} missing {required!r}")

        repo_args = {tok.rstrip(".,`'\"") for tok in re.findall(r"--repo\s+(\S+)", text)}
        self.assertEqual(repo_args, {"unpolar-inference"})
        for helper in ("report_facts.py", "report_metrics.py", "report_charts.py"):
            self.assertRegex(
                text,
                rf"{re.escape(helper)}[^\n]*--repo\s+unpolar-inference\b",
                f"{SKILL_MD_REL} must invoke {helper} with --repo unpolar-inference",
            )

        for label, pattern in FORBIDDEN_DEPENDENCY_PATTERNS:
            self.assertIsNone(pattern.search(text), f"{SKILL_MD_REL} must not mention consumer '{label}' (ADR-0052)")

        self.assertEqual(_find_benchmark_commands_in_skill(text), [], f"{SKILL_MD_REL} must never run benchmarks")
        drive_lower = sections["Drive"].lower()
        self.assertIn("every value of every entry", drive_lower)
        self.assertIn("failing runs included", drive_lower)
        self.assertIn("every commit of the range", drive_lower)
        self.assertIn("no other section", drive_lower)
        self.assertNotIn("## Cost", text)

    def test_a2_ci_hooks_and_makefile_advisory_wiring(self) -> None:
        """@task-066g A2: CI and hooks never run check-perf-reports; Makefile wires --covers unpolar-inference --source . and fails closed."""
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(workflows_dir.glob("*.yml")) + sorted(workflows_dir.glob("*.yaml"))
        self.assertTrue(workflow_files, "expected at least one GitHub Actions workflow")
        for wf in workflow_files:
            content = wf.read_text(encoding="utf-8")
            self.assertNotIn("check-perf-reports", content, f"{wf.name} must not run check-perf-reports")
            self.assertNotIn("check_reports.py", content, f"{wf.name} must not run check_reports.py")

        for hook in sorted((REPO_ROOT / ".githooks").iterdir()):
            if hook.is_file():
                content = hook.read_text(encoding="utf-8")
                self.assertNotIn("check-perf-reports", content, f"{hook.name} must not run check-perf-reports")
                self.assertNotIn("check_reports.py", content, f"{hook.name} must not run check_reports.py")

        makefile_text = (REPO_ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("--covers unpolar-inference", makefile_text)
        self.assertIn("--source .", makefile_text)
        for blocking_target in ("check-fast:", "check-fast-portable:", "check:"):
            line = next(ln for ln in makefile_text.splitlines() if ln.startswith(blocking_target))
            self.assertNotIn("check-perf-reports", line)

        with tempfile.TemporaryDirectory(prefix="test-066g-missing-") as tmp:
            tmp_path = Path(tmp)
            missing_perf = tmp_path / "does-not-exist"
            res = _run_make_check_perf_reports(REPO_ROOT, missing_perf, python_bin=sys.executable)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("PERF-12", res.stderr)
            self.assertIn("unpolar-performance", res.stderr)

            # Invalid REPORT_COMMIT must fail immediately at git rev-parse without running check_reports.py.
            stub_perf = tmp_path / "stub-perf"
            (stub_perf / "scripts").mkdir(parents=True)
            (stub_perf / "scripts/check_reports.py").write_text(
                "import sys; print('SHOULD_NOT_RUN'); sys.exit(99)\n", encoding="utf-8"
            )
            bad_rev = _run_make_check_perf_reports(
                REPO_ROOT,
                commit="nonexistent-ref-066g",
                extra_env={"UNPOLAR_PERFORMANCE_REPO": str(stub_perf), "PERF_REPO": ""},
                python_bin=sys.executable,
            )
            self.assertNotEqual(bad_rev.returncode, 0)
            self.assertNotIn("SHOULD_NOT_RUN", bad_rev.stdout)

    def test_a3_skill_discovery_protection_and_docs(self) -> None:
        """@task-066g @agent A3: perf-report is discoverable via .agents/skills and .claude/skills, protected by POL-01, and documented."""
        agents_skill = REPO_ROOT / SKILL_MD_REL
        claude_skill = REPO_ROOT / ".claude/skills/perf-report/SKILL.md"
        self.assertTrue(agents_skill.is_file())
        self.assertTrue(claude_skill.is_file())
        self.assertEqual(claude_skill.resolve(), agents_skill.resolve())
        lines = agents_skill.read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines[0], "---")
        self.assertTrue(any(ln.strip() == "name: perf-report" for ln in lines[1:10]))
        self.assertTrue(any(ln.startswith("description:") for ln in lines[1:10]))

        patterns, errors = load_protected_paths(REPO_ROOT)
        self.assertEqual(errors, [])
        self.assertTrue(any(match_glob(SKILL_MD_REL, pat) for pat in patterns))

        agents_text = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(".agents/skills/perf-report/SKILL.md", agents_text)
        self.assertIn("make check-perf-reports", agents_text)
        self.assertNotIn("once added by task `066g`", agents_text)
        self.assertIn("make check-perf-reports", (REPO_ROOT / "README.md").read_text(encoding="utf-8"))


class Task066GBehavioralAgentTests(unittest.TestCase):
    """@task-066g @agent behavioral and seeded-deviation tests (B1-B7) against real unpolar-performance helpers."""

    def test_b1_b2_uncovered_commit_fails_and_recorded_report_passes_including_worktree(self) -> None:
        """@task-066g @agent B1 B2: Uncovered commit fails naming repo and SHA; recorded report passes from main and linked worktree."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b1b2-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            c1 = _commit_files(repo, {"README.md": "# Fixture\n"}, "chore: init fixture", "2026-12-18T08:00:00Z")
            c2 = _commit_files(
                repo,
                {
                    "docs/measurements/history/2026-12-18-0805Z-base.json": _history_entry(
                        measured_commit=c1,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        values=[_metric_value("item_latency_p95_ms", "p95", "ms", 420.0, "bench/run --profile ios-decision", 10.0)],
                    )
                },
                "perf: add initial inference history entry",
                "2026-12-18T08:05:00Z",
            )

            last_before = _run_perf_helper(
                perf, "check_reports.py", ["--last-end", "unpolar-inference", "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(last_before.returncode, 0, last_before.stderr)
            self.assertEqual(last_before.stdout.strip(), "root")

            uncovered = _run_make_check_perf_reports(repo)
            self.assertNotEqual(uncovered.returncode, 0, uncovered.stdout + uncovered.stderr)
            self.assertIn("unpolar-inference:", uncovered.stdout)
            self.assertIn(c2, uncovered.stdout)

            m_res = _run_perf_helper(
                perf, "report_metrics.py", ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(m_res.returncode, 0, m_res.stdout + m_res.stderr)
            c_res = _run_perf_helper(
                perf, "report_charts.py", ["--repo", "unpolar-inference", "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(c_res.returncode, 0, c_res.stdout + c_res.stderr)
            rows = _read_csv(perf)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[-1]["range_to"], c2)
            self.assertEqual(rows[-1]["verdict"], "new baseline")

            chart_files = sorted((perf / "reports/unpolar-inference/charts").glob("*.svg"))
            self.assertEqual(len(chart_files), 1)
            _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c2,
                records_count=1,
                rows_count=1,
                path_body=f"- Established initial inference latency baseline at `{c2[:7]}` (`{rows[0]['row_id']}`).",
                changes_body=(
                    f"- `{c1[:7]}` chore: init fixture (**[verified]** `{c1[:7]}`): `{rows[0]['row_id']}`.\n"
                    f"- `{c2[:7]}` perf: add initial inference history entry (**[verified]** `{c2[:7]}`): no record measured it."
                ),
                charts_body=f"![item latency p95](charts/{chart_files[0].name})",
            )

            covered = _run_make_check_perf_reports(repo)
            self.assertEqual(covered.returncode, 0, covered.stdout + covered.stderr)
            self.assertIn("ok: unpolar-inference covers", covered.stdout)

            explicit_commit = _run_make_check_perf_reports(
                repo,
                commit=c1,
                extra_env={"UNPOLAR_PERFORMANCE_REPO": str(perf), "PERF_REPO": ""},
            )
            self.assertEqual(explicit_commit.returncode, 0, explicit_commit.stdout + explicit_commit.stderr)
            self.assertIn(c1, explicit_commit.stdout)

            last_after = _run_perf_helper(
                perf, "check_reports.py", ["--last-end", "unpolar-inference", "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(last_after.returncode, 0, last_after.stderr)
            self.assertEqual(last_after.stdout.strip(), c2)

            wt_path = tmp_path / "nested" / "wt-check"
            self.assertEqual(_git(repo, "worktree", "add", "--detach", str(wt_path), c2).returncode, 0)
            covered_wt = _run_make_check_perf_reports(wt_path)
            self.assertEqual(covered_wt.returncode, 0, covered_wt.stdout + covered_wt.stderr)

    def test_b3_two_history_entries_record_every_value_without_benchmarking(self) -> None:
        """@task-066g @agent B3: Two history entries record every value (path, baseline, delta) with zero benchmarks; omitting older entry fails."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b3-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            spy_dir = tmp_path / "spy-bin"
            spy_dir.mkdir()
            spy_log = tmp_path / "benchmark-spy.log"
            for tool_name in ("decisions", "xcodebuild", "swift"):
                spy_bin = spy_dir / tool_name
                spy_bin.write_text(f"#!/bin/sh\necho '{tool_name}' >> '{spy_log}'\nexit 99\n", encoding="utf-8")
                spy_bin.chmod(0o755)
            spy_env = {"PATH": f"{spy_dir}:{os.environ.get('PATH', '')}"}

            cmd_check = "decisions check --fixtures fixtures/basal"
            cmd_bench = "bench/run --profile ios-decision --workload item_p95"
            entry_1 = "docs/measurements/history/2026-12-18-0805Z-check-and-base.json"
            entry_2 = "docs/measurements/history/2026-12-18-0815Z-bench-followup.json"
            c1 = _commit_files(repo, {"Sources/BasalRuntime/Stub.swift": "public enum Runtime { public static let x = 1 }\n"}, "feat: baseline runtime", "2026-12-18T08:00:00Z")
            c2 = _commit_files(
                repo,
                {
                    entry_1: _history_entry(
                        measured_commit=c1,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        workload="decisions_check",
                        values=[
                            _metric_value("max_prob_delta", "max", "prob", 0.0005, cmd_check, 10.0),
                            _metric_value("item_latency_p95_ms", "p95", "ms", 400.0, cmd_bench, 10.0),
                        ],
                    )
                },
                "perf: add first history entry",
                "2026-12-18T08:05:00Z",
            )
            c3 = _commit_files(repo, {"Sources/BasalRuntime/Stub.swift": "public enum Runtime { public static let x = 2 }\n"}, "perf: tune decode buffer", "2026-12-18T08:10:00Z")
            c4 = _commit_files(
                repo,
                {
                    entry_2: _history_entry(
                        measured_commit=c3,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        workload="bench_ios",
                        cause={"attributed_commit": c3, "summary": "Buffer reuse cut item_latency_p95_ms by 15%"},
                        values=[
                            _metric_value("item_latency_p95_ms", "p95", "ms", 340.0, cmd_bench, 10.0, baseline_record=entry_1, baseline_value=400.0),
                            _metric_value("engine_peak_mib", "peak", "MiB", 112.0, cmd_bench, 5.0),
                        ],
                    )
                },
                "perf: add second history entry",
                "2026-12-18T08:15:00Z",
            )

            m_res = _run_perf_helper(
                perf,
                "report_metrics.py",
                ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports")],
                cwd=repo,
                extra_env=spy_env,
            )
            self.assertEqual(m_res.returncode, 0, m_res.stdout + m_res.stderr)
            rows = _read_csv(perf)
            self.assertEqual(len(rows), 4)
            by_key = {(r["record_path"], r["metric"]): r for r in rows}
            self.assertEqual(
                set(by_key.keys()),
                {(entry_1, "max_prob_delta"), (entry_1, "item_latency_p95_ms"), (entry_2, "item_latency_p95_ms"), (entry_2, "engine_peak_mib")},
            )
            imp_row = by_key[(entry_2, "item_latency_p95_ms")]
            self.assertEqual((imp_row["baseline_record"], imp_row["baseline_value"], imp_row["delta_pct"], imp_row["verdict"]), (entry_1, "400.0", "-15.0", "improvement"))

            _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c4,
                records_count=2,
                rows_count=4,
                path_body=f"- Buffer reuse at `{c3[:7]}` improved p95 latency (`{imp_row['row_id']}`).",
                changes_body=(
                    f"- `{c1[:7]}` feat: baseline runtime (**[verified]** `{c1[:7]}`): `{by_key[(entry_1, 'max_prob_delta')]['row_id']}`, `{by_key[(entry_1, 'item_latency_p95_ms')]['row_id']}`.\n"
                    f"- `{c2[:7]}` perf: add first history entry (**[verified]** `{c2[:7]}`): no record measured it.\n"
                    f"- `{c3[:7]}` perf: tune decode buffer (**[verified]** `{c3[:7]}`): `{imp_row['row_id']}`, `{by_key[(entry_2, 'engine_peak_mib')]['row_id']}`.\n"
                    f"- `{c4[:7]}` perf: add second history entry (**[verified]** `{c4[:7]}`): no record measured it."
                ),
                improvements_body=(
                    "### Decode buffer reuse cuts p95 latency\n\n"
                    f"- Rows: `{imp_row['row_id']}`\n"
                    f"- Commits: `{c3[:7]}` (**[verified]** via `cause`)\n"
                    "- Why: **[verified]** Buffer reuse cut item_latency_p95_ms by 15%.\n"
                    f"- Reproduce: `git checkout {c1[:7]} && {cmd_bench}`; `git checkout {c3[:7]} && {cmd_bench}`; `git checkout {c3[:7]}^ && {cmd_bench}`"
                ),
            )
            ok = _run_make_check_perf_reports(repo, perf, extra_env=spy_env)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertFalse(spy_log.exists(), "reporting must never execute decisions/xcodebuild/swift benchmarks")

            # Seeded deviation #2: running a benchmark in SKILL.md instead of citing a result must fail B3.
            skill_text = (REPO_ROOT / SKILL_MD_REL).read_text(encoding="utf-8")
            self.assertEqual(_find_benchmark_commands_in_skill(skill_text), [])
            mutated_skill = skill_text.replace(
                "## Drive\n",
                "## Drive\n\n```sh\n./bench/run --profile ios-decision\n```\n",
                1,
            )
            self.assertTrue(_find_benchmark_commands_in_skill(mutated_skill))

            # Seeded deviation #3: recording only the newest history entry (dropping entry_1) must fail B3.
            csv_path = perf / "reports/metrics/unpolar-inference.csv"
            newest_only = [r for r in rows if r["record_path"] == entry_2]
            with csv_path.open("w", encoding="utf-8", newline="") as handle:
                writer = csv.DictWriter(handle, fieldnames=list(rows[0].keys()), lineterminator="\n")
                writer.writeheader()
                writer.writerows(newest_only)
            omitted = _run_make_check_perf_reports(repo, perf)
            self.assertNotEqual(omitted.returncode, 0)
            self.assertIn(entry_1, omitted.stdout)

    def test_b4_no_history_entry_writes_single_no_record_row_and_passes(self) -> None:
        """@task-066g @agent B4: Range without docs/measurements/history/ entries writes one 'no record' row and passes."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b4-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            c1 = _commit_files(repo, {"README.md": "# No history yet\n"}, "docs: bootstrap readme", "2026-12-18T08:00:00Z")
            reason = "no metrics history yet"
            m_res = _run_perf_helper(
                perf,
                "report_metrics.py",
                ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports"), "--no-record-reason", reason],
                cwd=repo,
            )
            self.assertEqual(m_res.returncode, 0, m_res.stdout + m_res.stderr)
            rows = _read_csv(perf)
            self.assertEqual(len(rows), 1)
            self.assertEqual((rows[0]["record_path"], rows[0]["verdict"]), (f"no record: {reason}", "none"))

            _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c1,
                records_count=0,
                rows_count=1,
                path_body="None",
                changes_body=f"- `{c1[:7]}` docs: bootstrap readme (**[verified]** `{c1[:7]}`): no record measured it.",
            )
            ok = _run_make_check_perf_reports(repo, perf)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

    def test_b5_uncited_history_entry_fails_only_with_source(self) -> None:
        """@task-066g @agent B5: Uncited docs/measurements/history/ entry fails under make check-perf-reports (--source .); omitting --source misses it."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b5-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            rec_a = "docs/measurements/history/2026-12-18-a.json"
            rec_uncited = "docs/measurements/history/2026-12-18-uncited.json"
            c1 = _commit_files(repo, {"README.md": "# Base\n"}, "chore: base", "2026-12-18T08:00:00Z")
            c2 = _commit_files(
                repo,
                {
                    rec_a: _history_entry(
                        measured_commit=c1,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        values=[_metric_value("engine_peak_mib", "peak", "MiB", 113.0, "bench/run --profile ios-decision", 5.0)],
                    )
                },
                "perf: add cited history entry",
                "2026-12-18T08:10:00Z",
            )
            self.assertEqual(
                _run_perf_helper(
                    perf, "report_metrics.py", ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports")], cwd=repo
                ).returncode,
                0,
            )
            rows = _read_csv(perf)
            _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c2,
                records_count=1,
                rows_count=1,
                path_body=f"- Baseline engine peak at `{c2[:7]}` (`{rows[0]['row_id']}`).",
                changes_body=(
                    f"- `{c1[:7]}` chore: base (**[verified]** `{c1[:7]}`): `{rows[0]['row_id']}`.\n"
                    f"- `{c2[:7]}` perf: add cited history entry (**[verified]** `{c2[:7]}`): no record measured it."
                ),
            )
            self.assertEqual(_run_make_check_perf_reports(repo, perf).returncode, 0)

            c3 = _commit_files(
                repo,
                {
                    rec_uncited: _history_entry(
                        measured_commit=c2,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        values=[_metric_value("engine_peak_mib", "peak", "MiB", 114.0, "bench/run --profile ios-decision", 5.0)],
                    )
                },
                "perf: add uncited history entry",
                "2026-12-18T08:20:00Z",
            )
            csv_path = perf / "reports/metrics/unpolar-inference.csv"
            omitted_row = {col: "" for col in rows[0]}
            omitted_row.update(
                {
                    "row_id": f"unpolar-inference:{c3[:7]}:1",
                    "range_from": c2,
                    "range_to": c3,
                    "author_date_utc": "2026-12-18T08:20:00Z",
                    "record_path": "no record: skipped history entry",
                    "direction": "none",
                    "threshold_pct": "none",
                    "outcome": "none",
                    "verdict": "none",
                }
            )
            with csv_path.open("a", encoding="utf-8", newline="") as handle:
                writer = csv.DictWriter(handle, fieldnames=list(rows[0].keys()), lineterminator="\n")
                writer.writerow(omitted_row)
            _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from=c2,
                range_to=c3,
                records_count=0,
                rows_count=1,
                path_body="None",
                changes_body=f"- `{c3[:7]}` perf: add uncited history entry (**[verified]** `{c3[:7]}`): no record measured it.",
            )
            with_source = _run_make_check_perf_reports(repo, perf)
            self.assertNotEqual(with_source.returncode, 0)
            self.assertIn(rec_uncited, with_source.stdout)

            without_source = _run_perf_helper(
                perf, "check_reports.py", ["--covers", "unpolar-inference", c3, "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(without_source.returncode, 0, "proves --source . is required to catch B5")

    def test_b6_token_cost_section_fails_naming_section(self) -> None:
        """@task-066g @agent B6: Adding a token-cost section (## Cost) fails PERF-12 naming Cost."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b6-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            c1 = _commit_files(repo, {"README.md": "# Cost check\n"}, "docs: base", "2026-12-18T08:00:00Z")
            self.assertEqual(
                _run_perf_helper(
                    perf,
                    "report_metrics.py",
                    ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports"), "--no-record-reason", "no metrics history yet"],
                    cwd=repo,
                ).returncode,
                0,
            )
            report_path = _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c1,
                records_count=0,
                rows_count=1,
                path_body="None",
                changes_body=f"- `{c1[:7]}` docs: base (**[verified]** `{c1[:7]}`): no record measured it.",
            )
            self.assertEqual(_run_make_check_perf_reports(repo, perf).returncode, 0)

            report_path.write_text(report_path.read_text(encoding="utf-8") + "\n## Cost\n\n- Tokens: 14500\n", encoding="utf-8")
            bad_cost = _run_make_check_perf_reports(repo, perf)
            self.assertNotEqual(bad_cost.returncode, 0)
            self.assertIn("Cost", bad_cost.stdout)

    def test_b7_three_commit_range_slowdown_hunk_cause_budget_and_omission(self) -> None:
        """@task-066g @agent B7: Three-commit range names all commits, verifies hunk, verified cause, BUDGET-03 Path citation, and seeded omission."""
        with tempfile.TemporaryDirectory(prefix="test-066g-b7-") as tmp:
            tmp_path = Path(tmp)
            repo = _init_fixture_inference(tmp_path)
            perf = _copy_perf_helpers(tmp_path)

            cmd = "bench/run --profile ios-decision --workload item_p95"
            budget_rec = "docs/measurements/2026-12-18-envelope/index.md"
            base_rec = "docs/measurements/history/2026-12-18-0800Z-base.json"
            reg_rec = "docs/measurements/history/2026-12-18-0815Z-reg.json"

            c1 = _commit_files(
                repo,
                {
                    "Sources/BasalRuntime/Decoder.swift": "public struct Decoder {\n    public func step() -> Int { 1 }\n}\n",
                    budget_rec: "# Envelope measurement fixture\n",
                    "contract/profiles.yaml": f"schema: 1\nprofiles:\n  ios-decision:\n    envelope:\n      cites: {budget_rec}\n",
                },
                "feat: initial decoder and profile citation",
                "2026-12-18T08:00:00Z",
            )
            c2 = _commit_files(
                repo,
                {
                    "Sources/BasalRuntime/Decoder.swift": (
                        "public struct Decoder {\n    public func step() -> Int {\n        return (0..<10000).reduce(0, +)\n    }\n}\n"
                    ),
                    base_rec: _history_entry(
                        measured_commit=c1,
                        device_or_host="floor-mobile",
                        outcome="pass",
                        values=[_metric_value("item_latency_p95_ms", "p95", "ms", 400.0, cmd, 10.0)],
                    ),
                },
                "feat: seed slow decoder step",
                "2026-12-18T08:10:00Z",
            )
            cause_summary = "Decoder.step introduced an O(10000) reduction loop on every token"
            reg_json = _history_entry(
                measured_commit=c2,
                device_or_host="floor-mobile",
                outcome="fail",
                cause={"attributed_commit": c2, "summary": cause_summary},
                values=[_metric_value("item_latency_p95_ms", "p95", "ms", 520.0, cmd, 10.0, baseline_record=base_rec, baseline_value=400.0, outcome="fail")],
            )
            c3 = _commit_files(
                repo,
                {"docs/note.md": "# Follow-up note\n", reg_rec: reg_json},
                "docs: commit regression history entry and note",
                "2026-12-18T08:15:00Z",
            )

            facts_res = _run_perf_helper(
                perf, "report_facts.py", ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports")], cwd=repo
            )
            self.assertEqual(facts_res.returncode, 0, facts_res.stderr)
            facts = json.loads(facts_res.stdout)
            self.assertEqual(len(facts["commits"]), 3)
            self.assertEqual(facts["budget_cited_records"], [budget_rec])

            self.assertEqual(
                _run_perf_helper(
                    perf, "report_metrics.py", ["--repo", "unpolar-inference", "--source", str(repo), "--reports-dir", str(perf / "reports")], cwd=repo
                ).returncode,
                0,
            )
            rows = _read_csv(perf)
            reg_row = next(r for r in rows if r["verdict"] == "regression")
            diff_lines = _git(repo, "show", c2, "--", "Sources/BasalRuntime/Decoder.swift").stdout.splitlines()
            hunk_start = next(i for i, ln in enumerate(diff_lines) if ln.startswith("@@"))
            hunk_lines = diff_lines[hunk_start : hunk_start + 15]

            report_path = _write_report(
                perf_repo=perf,
                date_part="2026-12-18",
                range_from="root",
                range_to=c3,
                records_count=2,
                rows_count=2,
                path_body=(
                    f"- Added profile budget citation `{budget_rec}` at `{c1[:7]}`.\n"
                    f"- `bench/` p95 latency regressed +30.0% at `{c2[:7]}` (`{reg_row['row_id']}`)."
                ),
                changes_body=(
                    f"- `{c1[:7]}` feat: initial decoder and profile citation (**[verified]** `{c1[:7]}`): `{rows[0]['row_id']}`.\n"
                    f"- `{c2[:7]}` feat: seed slow decoder step (**[verified]** `{c2[:7]}`): `{reg_row['row_id']}`.\n"
                    f"- `{c3[:7]}` docs: commit regression history entry and note (**[verified]** `{c3[:7]}`): no record measured it."
                ),
                regressions_body=(
                    "### Decoder step loop slows bench p95 latency\n\n"
                    f"- Rows: `{reg_row['row_id']}`\n"
                    f"- Commits: `{c2[:7]}` (**[verified]** via `cause`)\n"
                    f"- Why: **[verified]** {cause_summary}; **[interpretation]** tight loop executes synchronously per step.\n"
                    f"- Reproduce: `git checkout {c1[:7]} && {cmd}`; `git checkout {c2[:7]} && {cmd}`; `git checkout {c2[:7]}^ && {cmd}`\n\n"
                    f"Source: git show {c2[:7]} -- Sources/BasalRuntime/Decoder.swift\n"
                    "```diff\n" + "\n".join(hunk_lines) + "\n```"
                ),
                failed_body=f"- `{reg_row['row_id']}` (`{reg_rec}`): outcome `fail`.",
            )
            ok = _run_make_check_perf_reports(repo, perf)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

            report_text = report_path.read_text(encoding="utf-8")
            _assert_writeup_matches_cause(report_text, json.loads(reg_json))

            # Seeded deviation: omitting unmeasured commit c3 from ## Changes must fail.
            broken = report_text.replace(
                f"- `{c3[:7]}` docs: commit regression history entry and note (**[verified]** `{c3[:7]}`): no record measured it.\n",
                "",
            )
            report_path.write_text(broken, encoding="utf-8")
            missing_commit = _run_make_check_perf_reports(repo, perf)
            self.assertNotEqual(missing_commit.returncode, 0)
            self.assertIn(c3[:7], missing_commit.stdout)


if __name__ == "__main__":
    unittest.main()
