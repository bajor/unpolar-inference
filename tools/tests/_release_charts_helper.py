"""Portable chart-rendering helper for 078b release pipeline tests.

Uses the compiled Swift `perf-charts` binary when `swiftc` is installed (macOS
and GitHub Actions `ubuntu-latest`) and falls back to structurally valid
deterministic SVGs + `README.md` when `swiftc` is absent (such as Linux offload
hosts under ADR-0100).
"""

from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from lib.metrics_history import load_history_entries
from lib.metrics_history_schema import _is_finite_number
from lib.perf11_gate import _infer_value_profile


def _render_charts_portable_fallback(repo: Path) -> None:
    entries, errors = load_history_entries(repo)
    assert not errors, f"unexpected history errors: {errors}"
    charts_dir = repo / "docs" / "measurements" / "charts"
    if charts_dir.exists():
        shutil.rmtree(charts_dir)
    charts_dir.mkdir(parents=True, exist_ok=True)
    expected: dict[tuple[str, str], tuple[str, set[str]]] = {}
    for loaded in entries:
        entry = loaded.data
        sha7 = str(entry.get("measured_commit") or "")[:7]
        for item in entry.get("values") or []:
            if not isinstance(item, dict):
                continue
            if item.get("status") == "blocked" or item.get("outcome") == "blocked":
                continue
            if not _is_finite_number(item.get("value")):
                continue
            prof = _infer_value_profile(entry, item)
            metric = str(item.get("metric") or "").strip()
            unit = str(item.get("unit") or "").strip()
            if not metric:
                continue
            expected.setdefault((prof, metric), (unit, set()))[1].add(sha7)
    lines = ["# Performance Charts\n"]
    for (prof, metric), (unit, shas) in sorted(expected.items()):
        rel = f"{prof}/{metric}.svg"
        svg_path = charts_dir / rel
        svg_path.parent.mkdir(parents=True, exist_ok=True)
        sha_text = " ".join(sorted(shas))
        svg_path.write_text(
            f'<svg xmlns="http://www.w3.org/2000/svg"><title>{metric} ({unit})</title>'
            f'<text>{sha_text}</text></svg>\n',
            encoding="utf-8",
        )
        lines.append(f"- [{rel}]({rel})\n")
    (charts_dir / "README.md").write_text("".join(lines), encoding="utf-8")


def render_charts(repo: Path, repo_root: Path) -> None:
    """Render HIST-02 charts via Swift perf-charts when swiftc is present, else portable fallback."""
    swiftc = shutil.which("swiftc")
    sources = sorted((repo_root / "Sources" / "perf-charts").glob("*.swift"))
    if not swiftc or not sources:
        _render_charts_portable_fallback(repo)
        return
    hasher = hashlib.sha256()
    for src in sources:
        hasher.update(src.name.encode("utf-8"))
        hasher.update(src.read_bytes())
    cache_dir = Path(tempfile.gettempdir()) / "unpolar-perf-charts-bin"
    cache_dir.mkdir(parents=True, exist_ok=True)
    bin_path = cache_dir / f"perf-charts-{hasher.hexdigest()[:16]}"
    if not bin_path.is_file():
        tmp_bin = cache_dir / f".perf-charts-test-{os.getpid()}-{hasher.hexdigest()[:12]}"
        subprocess.run(
            [swiftc, "-parse-as-library", "-O", *[str(p) for p in sources], "-o", str(tmp_bin)],
            check=True,
            capture_output=True,
            text=True,
        )
        os.replace(tmp_bin, bin_path)
    subprocess.run(
        [
            str(bin_path),
            "--repo-root", str(repo),
            "--history-dir", str(repo / "docs/measurements/history"),
            "--charts-dir", str(repo / "docs/measurements/charts"),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
