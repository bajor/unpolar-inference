"""Inline behavioral and architecture tests for task 066d (DIAG-01)."""

from __future__ import annotations

import ast
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from lib.arch_diagram import (
    DEFAULT_DIAGRAM_REL_PATH,
    parse_package_manifest,
    render_architecture_svg,
    render_repo_architecture_svg,
)
from lib.governance_checks import FORBIDDEN_DEPENDENCY_PATTERNS

ROOT = Path(__file__).resolve().parents[2]
ISO_TIMESTAMP_RE = re.compile(
    r"\b20\d{2}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2})?(?:Z|[+-]\d{2}:?\d{2})?)?\b"
)
SCRUBBED_GIT_ENV = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)


def _clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in SCRUBBED_GIT_ENV:
        env.pop(key, None)
    return env


def _git(repo_dir: Path, *args: str) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        ["git", "-c", "commit.gpgsign=false", "-c", "init.templateDir=", *args],
        cwd=repo_dir,
        env=_clean_env(),
        check=True,
        capture_output=True,
    )


def _init_git_repo(repo_dir: Path) -> None:
    for args in (
        ("init", "-b", "main"),
        ("config", "user.name", "Diagram Test"),
        ("config", "user.email", "diag@unpolar.invalid"),
        ("add", "-A"),
        ("commit", "-m", "Base"),
    ):
        _git(repo_dir, *args)


def _create_sandbox(tmp_root: Path) -> None:
    """Create a minimal offline copy of unpolar-inference for CLI/make testing."""
    for rel in (
        "Package.swift",
        "Makefile",
        "LICENSE",
        "NOTICE",
        "licenses.yaml",
        "skills.lock.json",
        ".gitattributes",
        "docs/diagrams/architecture.svg",
    ):
        src = ROOT / rel
        dst = tmp_root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
    for rel_dir in ("tools", "Sources", ".agents", "contract", "docs/measurements"):
        dst = tmp_root / rel_dir
        dst.parent.mkdir(parents=True, exist_ok=True)
        ignore = shutil.ignore_patterns("history") if rel_dir == "docs/measurements" else None
        shutil.copytree(ROOT / rel_dir, dst, symlinks=True, ignore=ignore)
    (tmp_root / ".claude").mkdir()
    os.symlink("../.agents/skills", tmp_root / ".claude" / "skills")
    _init_git_repo(tmp_root)


def _run_make(repo_dir: Path, target: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["make", target, f"PYTHON={sys.executable}"],
        cwd=repo_dir,
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=False,
    )


def _parse_svg_targets_and_edges(svg_bytes: bytes) -> tuple[dict[str, set[str]], set[tuple[str, str]]]:
    root_el = ET.fromstring(svg_bytes)
    groups: dict[str, set[str]] = {}
    for el in root_el.iter():
        group_key = el.attrib.get("data-group")
        if group_key is not None and "data-target" not in el.attrib:
            members = {
                child.attrib["data-target"]
                for child in el.iter()
                if "data-target" in child.attrib
            }
            groups[group_key] = members
    edges = {
        (el.attrib["data-from"], el.attrib["data-to"])
        for el in root_el.iter()
        if "data-from" in el.attrib and "data-to" in el.attrib
    }
    return groups, edges


def _imported_top_modules(path: Path) -> set[str]:
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    modules: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            modules.update(alias.name.split(".", 1)[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            modules.add(node.module.split(".", 1)[0])
    return modules


class Task066DArchitectureDiagramTests(unittest.TestCase):
    """Inline behavioral checks @task-066d (B1-B4, A1-A3) and parser invariants."""

    def test_b1_double_render_matches_committed_svg_byte_for_byte(self) -> None:
        """@task-066d B1: two fresh renders are byte-identical with no timestamps and match generated SVG."""
        cmd = [sys.executable, str(ROOT / "tools" / "inference"), "--root", str(ROOT), "gen-arch-diagram", "--stdout"]
        first = subprocess.run(cmd, env=_clean_env(), capture_output=True, check=False)
        second = subprocess.run(cmd, env=_clean_env(), capture_output=True, check=False)
        self.assertEqual(first.returncode, 0, msg=first.stderr.decode("utf-8", "replace"))
        self.assertEqual(second.returncode, 0, msg=second.stderr.decode("utf-8", "replace"))
        self.assertEqual(first.stdout, second.stdout)
        ET.fromstring(first.stdout)
        self.assertIsNone(
            ISO_TIMESTAMP_RE.search(first.stdout.decode("utf-8")),
            "Rendered SVG must not contain timestamps",
        )

        with tempfile.TemporaryDirectory(prefix="test-066d-b1-") as tmp:
            sandbox = Path(tmp)
            _create_sandbox(sandbox)
            regen = _run_make(sandbox, "gen-arch-diagram")
            self.assertEqual(regen.returncode, 0, msg=regen.stderr)
            written = (sandbox / DEFAULT_DIAGRAM_REL_PATH).read_bytes()
            self.assertEqual(first.stdout, written)
            self.assertEqual(_run_make(sandbox, "check-arch-diagram").returncode, 0)

    def test_b2_new_target_fails_diag01_without_blocking_fast_checks_then_passes(self) -> None:
        """@task-066d B2: new SwiftPM target fails make check-arch-diagram, not check-fast/pre-commit."""
        makefile_text = (ROOT / "Makefile").read_text(encoding="utf-8")
        pre_commit_text = (ROOT / ".githooks" / "pre-commit").read_text(encoding="utf-8")
        self.assertNotIn("check-arch-diagram", pre_commit_text)
        for line in makefile_text.splitlines():
            if line.startswith(("check-fast:", "check-fast-portable:", "check-fast-staged:")):
                self.assertNotIn("check-arch-diagram", line)

        with tempfile.TemporaryDirectory(prefix="test-066d-b2-") as tmp:
            sandbox = Path(tmp)
            _create_sandbox(sandbox)

            pkg = sandbox / "Package.swift"
            new_target = (
                '        .target(\n'
                '            name: "DiagnosticProbe",\n'
                '            dependencies: ["DecisionContract"],\n'
                '            path: "Sources/DiagnosticProbe"\n'
                '        ),\n'
                '        .testTarget('
            )
            updated = pkg.read_text(encoding="utf-8").replace("        .testTarget(", new_target, 1)
            pkg.write_text(updated, encoding="utf-8")

            drift = _run_make(sandbox, "check-arch-diagram")
            combined = f"{drift.stdout}\n{drift.stderr}"
            self.assertNotEqual(drift.returncode, 0, msg="DIAG-01 failed to catch added target")
            self.assertIn(DEFAULT_DIAGRAM_REL_PATH, combined)
            self.assertIn("DiagnosticProbe", combined)

            fast = subprocess.run(
                [sys.executable, str(sandbox / "tools" / "inference"), "--root", str(sandbox), "check-fast-portable"],
                env=_clean_env(),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(fast.returncode, 0, msg=f"check-fast-portable must stay unblocked:\n{fast.stdout}\n{fast.stderr}")

            # Verify 066d's own unit tests do not turn DIAG-01 into a check-fast-portable blocker on drift.
            drift_suite_env = dict(_clean_env(), PYTHONPATH=str(sandbox / "tools"))
            drift_suite = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "unittest",
                    "tools.tests.test_066d_architecture_diagram.Task066DArchitectureDiagramTests.test_b1_double_render_matches_committed_svg_byte_for_byte",
                    "tools.tests.test_066d_architecture_diagram.Task066DArchitectureDiagramTests.test_b4_pure_group_marks_only_decision_contract_and_model_admission",
                    "tools.tests.test_066d_architecture_diagram.Task066DArchitectureDiagramTests.test_a3_skill_is_discoverable_and_verifier_writes_evidence",
                ],
                cwd=sandbox,
                env=drift_suite_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                drift_suite.returncode,
                0,
                msg=f"066d unit tests must stay advisory-safe on stale SVG:\n{drift_suite.stdout}\n{drift_suite.stderr}",
            )

            regen = _run_make(sandbox, "gen-arch-diagram")
            self.assertEqual(regen.returncode, 0, msg=regen.stderr)
            recheck = _run_make(sandbox, "check-arch-diagram")
            self.assertEqual(recheck.returncode, 0, msg=recheck.stderr)
            groups, edges = _parse_svg_targets_and_edges((sandbox / DEFAULT_DIAGRAM_REL_PATH).read_bytes())
            self.assertIn("DiagnosticProbe", groups["effectful"])
            self.assertIn(("DiagnosticProbe", "DecisionContract"), edges)

    def test_b3_new_dependency_fails_diag01_without_blocking_staged_commits(self) -> None:
        """@task-066d B3: new target dependency fails advisory check-arch-diagram without blocking commits."""
        with tempfile.TemporaryDirectory(prefix="test-066d-b3-") as tmp:
            sandbox = Path(tmp)
            _create_sandbox(sandbox)

            pkg = sandbox / "Package.swift"
            original = pkg.read_text(encoding="utf-8")
            updated, count = re.subn(
                r'(name:\s*"BasalRuntime",\s*dependencies:\s*\[)',
                r'\1\n                "ModelAdmission",',
                original,
                count=1,
            )
            self.assertEqual(count, 1)
            self.assertNotEqual(original, updated)
            pkg.write_text(updated, encoding="utf-8")
            _git(sandbox, "add", "Package.swift")

            staged_fast = subprocess.run(
                [sys.executable, str(sandbox / "tools" / "inference"), "--root", str(sandbox), "check-fast-portable", "--staged"],
                env=_clean_env(),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(staged_fast.returncode, 0, msg=staged_fast.stderr)

            drift = _run_make(sandbox, "check-arch-diagram")
            combined = f"{drift.stdout}\n{drift.stderr}"
            self.assertNotEqual(drift.returncode, 0, msg="DIAG-01 failed to catch added dependency")
            self.assertIn(DEFAULT_DIAGRAM_REL_PATH, combined)
            self.assertIn("BasalRuntime->ModelAdmission", combined)

            self.assertEqual(_run_make(sandbox, "gen-arch-diagram").returncode, 0)
            self.assertEqual(_run_make(sandbox, "check-arch-diagram").returncode, 0)
            _, edges = _parse_svg_targets_and_edges((sandbox / DEFAULT_DIAGRAM_REL_PATH).read_bytes())
            self.assertIn(("BasalRuntime", "ModelAdmission"), edges)

    def test_b4_pure_group_marks_only_decision_contract_and_model_admission(self) -> None:
        """@task-066d B4: PURE-01 group holds strictly DecisionContract and ModelAdmission."""
        svg_bytes = render_repo_architecture_svg(ROOT).encode("utf-8")
        root_el = ET.fromstring(svg_bytes)
        pure_groups = [
            el
            for el in root_el.iter()
            if el.attrib.get("data-group") == "pure" and el.attrib.get("data-gate") == "PURE-01"
        ]
        self.assertEqual(len(pure_groups), 1)
        pure_members = {
            child.attrib["data-target"]
            for child in pure_groups[0].iter()
            if "data-target" in child.attrib
        }
        self.assertEqual(pure_members, {"DecisionContract", "ModelAdmission"})

        groups, edges = _parse_svg_targets_and_edges(svg_bytes)
        all_targets = set().union(*groups.values())
        for required in (
            "DecisionContract",
            "ModelAdmission",
            "BasalRuntime",
            "ModelPreparation",
            "decisions",
            "bench",
        ):
            self.assertIn(required, all_targets)
        self.assertIn(("ModelAdmission", "DecisionContract"), edges)
        self.assertIn(("BasalRuntime", "DecisionContract"), edges)
        self.assertIn(("ModelPreparation", "ModelAdmission"), edges)
        self.assertIn(("decisions", "ModelPreparation"), edges)
        self.assertIn(("bench", "BasalRuntime"), edges)

    def test_a1_hand_edited_svg_fails_diag01(self) -> None:
        """@task-066d A1: hand-editing committed SVG on an unchanged tree fails DIAG-01."""
        with tempfile.TemporaryDirectory(prefix="test-066d-a1-") as tmp:
            sandbox = Path(tmp)
            _create_sandbox(sandbox)

            svg = sandbox / DEFAULT_DIAGRAM_REL_PATH
            svg.write_bytes(svg.read_bytes() + b"<!-- manual edit -->\n")

            proc = _run_make(sandbox, "check-arch-diagram")
            combined = f"{proc.stdout}\n{proc.stderr}"
            self.assertNotEqual(proc.returncode, 0, msg="DIAG-01 allowed hand-edited SVG")
            self.assertIn("DIAG-01", combined)
            self.assertIn(DEFAULT_DIAGRAM_REL_PATH, combined)

    def test_a2_generator_has_no_product_or_training_dependencies(self) -> None:
        """@task-066d A2: generator and skill helper depend only on stdlib and repo-local lib."""
        stdlib_names = getattr(sys, "stdlib_module_names", frozenset())
        checked_files = (
            ROOT / "tools" / "lib" / "arch_diagram.py",
            ROOT / ".agents" / "skills" / "architecture-diagram" / "scripts" / "verify_architecture_diagram.py",
        )
        for path in checked_files:
            text = path.read_text(encoding="utf-8")
            for label, pattern in FORBIDDEN_DEPENDENCY_PATTERNS:
                self.assertIsNone(
                    pattern.search(text),
                    msg=f"{path.name} must not reference forbidden repo '{label}'",
                )
            if stdlib_names:
                disallowed = _imported_top_modules(path) - (stdlib_names | {"lib"})
                self.assertEqual(disallowed, set(), msg=f"Non-stdlib imports in {path.name}: {disallowed}")

    def test_a3_skill_is_discoverable_and_verifier_writes_evidence(self) -> None:
        """@task-066d A3: fresh session discovers architecture-diagram skill and helper passes."""
        canonical = ROOT / ".agents" / "skills" / "architecture-diagram" / "SKILL.md"
        claude_link = ROOT / ".claude" / "skills" / "architecture-diagram" / "SKILL.md"
        self.assertTrue(canonical.is_file())
        self.assertTrue(claude_link.is_file())
        self.assertEqual(canonical.resolve(), claude_link.resolve())

        skill_text = canonical.read_text(encoding="utf-8")
        self.assertIn("name: architecture-diagram", skill_text)
        self.assertIn("make gen-arch-diagram", skill_text)
        self.assertIn("make check-arch-diagram", skill_text)
        self.assertIn(DEFAULT_DIAGRAM_REL_PATH, skill_text)
        for heading in ("## Launch", "## Doctor", "## Drive", "## Evidence", "## Cleanup", "## Helpers"):
            self.assertIn(heading, skill_text)

        script = ROOT / ".agents" / "skills" / "architecture-diagram" / "scripts" / "verify_architecture_diagram.py"
        self.assertTrue(os.access(script, os.X_OK), "Helper script must be executable")
        doctor = subprocess.run(
            [sys.executable, str(script), "doctor", "--repo-root", str(ROOT)],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(doctor.returncode, 0, msg=f"{doctor.stdout}\n{doctor.stderr}")

        with tempfile.TemporaryDirectory(prefix="test-066d-proof-") as tmp:
            sandbox = Path(tmp) / "sandbox"
            sandbox.mkdir()
            _create_sandbox(sandbox)
            self.assertEqual(_run_make(sandbox, "gen-arch-diagram").returncode, 0)
            proof_dir = Path(tmp) / "proof"
            proc = subprocess.run(
                [sys.executable, str(script), "all", "--repo-root", str(sandbox), "--evidence-dir", str(proof_dir)],
                env=_clean_env(),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=f"{proc.stdout}\n{proc.stderr}")
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)
            report = json.loads((proof_dir / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["overall"], "PASS")
            self.assertEqual(
                report["checks"]["verify-determinism"]["details"]["pure_group_targets"],
                ["DecisionContract", "ModelAdmission"],
            )
            self.assertTrue((proof_dir / "summary.md").is_file())

    def test_manifest_parser_handles_comments_dependency_forms_and_fails_closed(self) -> None:
        """@task-066d parser: ignores commented/string-embedded tokens, parses all dep forms, routes non-adjacent same-row edges, and fails closed."""
        sample = """
        // swift-tools-version: 6.0
        import PackageDescription
        let decoy = "Package(\\(String("nested"))"
        let package = Package(
            name: "SampleKit",
            products: [.library(name: "SampleKit", targets: ["DecisionContract"])],
            targets: [
                /* .target(name: "CommentedOut", dependencies: []) */
                .target(name: "DecisionContract", dependencies: []),
                .binaryTarget(name: "AlphaBin", url: "https://example.invalid/a.zip", checksum: "00"),
                .target(name: "MiddleLib", dependencies: []),
                .target(
                    name: "ZetaRuntime",
                    dependencies: [
                        .target(name: "DecisionContract"),
                        .byName(name: "AlphaBin", condition: .when(platforms: [.macOS])),
                        .product(name: "ExternalPkg", package: "ext"),
                    ]
                ),
            ]
        )
        """
        graph = parse_package_manifest(sample)
        self.assertEqual([t.name for t in graph.targets], ["DecisionContract", "AlphaBin", "MiddleLib", "ZetaRuntime"])
        self.assertIn(("ZetaRuntime", "DecisionContract"), graph.edges)
        self.assertIn(("ZetaRuntime", "AlphaBin"), graph.edges)
        self.assertIn(("ZetaRuntime", "ExternalPkg"), graph.edges)
        svg = render_architecture_svg(graph)
        # Non-adjacent same-row edge ZetaRuntime -> AlphaBin uses a cubic curve ("C") instead of cutting straight through MiddleLib.
        self.assertRegex(svg, r'data-from="ZetaRuntime" data-to="AlphaBin" d="M [^"]+ C ')

        for broken in (
            "let x = 1\n",
            'let package = Package(name: "Empty", targets: [])\n',
            'let package = Package(name: "Bad", targets: [ /* unclosed\n',
        ):
            with self.assertRaises(ValueError):
                parse_package_manifest(broken)


if __name__ == "__main__":
    unittest.main()
