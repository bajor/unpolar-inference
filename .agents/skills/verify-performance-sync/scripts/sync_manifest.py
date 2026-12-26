"""Shared helpers for reading ../unpolar-performance/data/sync-manifest.json and watched arch docs."""

from __future__ import annotations

import fnmatch
import json
from pathlib import Path
from typing import Any

ARCH_WATCHED_PATHS: tuple[str, ...] = (
    "docs/r2-engine-architecture.md",
    "docs/r2-model-requirements.md",
    "docs/diagrams/architecture.svg",
    "formal/hardware-tcb.yaml",
)


def is_arch_watched_path(norm: str) -> bool:
    for pattern in ARCH_WATCHED_PATHS:
        if pattern.endswith("/") and norm.startswith(pattern):
            return True
        if ("*" in pattern or "?" in pattern) and fnmatch.fnmatchcase(norm, pattern):
            return True
        if norm == pattern:
            return True
    return False


def _load_manifest(perf_root: Path) -> tuple[dict[str, Any] | None, str | None]:
    manifest_path = perf_root / "data" / "sync-manifest.json"
    if not manifest_path.exists():
        return None, None
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return None, f"{perf_root.name}/data/sync-manifest.json: expected a JSON object"
        return data, None
    except (json.JSONDecodeError, OSError) as exc:
        return None, f"{perf_root.name}/data/sync-manifest.json: invalid JSON: {exc}"


def manifest_guidance(perf_root: Path, repo_key: str, hits: list[str]) -> str:
    manifest, err = _load_manifest(perf_root=perf_root)
    if err or not manifest:
        return ""
    pages: list[str] = []
    diagrams: list[str] = []
    skills: list[str] = []
    hit_set = set(hits)
    for entry in manifest.get("entries", []):
        if not isinstance(entry, dict):
            continue
        sources = (entry.get("sources") or {}).get(repo_key, [])
        if any(src in hit_set for src in sources):
            page = entry.get("page")
            if isinstance(page, str) and page not in pages:
                pages.append(page)
            for diag in entry.get("diagrams", []):
                if isinstance(diag, str) and diag not in diagrams:
                    diagrams.append(diag)
            skill = entry.get("skill")
            if isinstance(skill, str) and skill not in skills:
                skills.append(skill)
    if not pages:
        return ""
    diag_part = f"; diagrams: {', '.join(diagrams)}" if diagrams else ""
    skill_part = ", ".join(skills) if skills else "sync-engine-architecture"
    return f" Manifest matches pages: {', '.join(pages)}{diag_part} (run {skill_part} -> bro-visual-review with bro-model)."


def format_unsynced_error(perf_root: Path, repo_key: str, baseline_label: str, hits: list[str]) -> str:
    joined = ", ".join(hits[:10])
    suffix = f" (+{len(hits) - 10} more)" if len(hits) > 10 else ""
    arch_hit = any(is_arch_watched_path(h) for h in hits)
    skill_hint = (
        "`.agents/skills/sync-engine-architecture/SKILL.md` (plus `refresh-limits`) and `bro-visual-review` (`bro-model`)"
        if arch_hit
        else "`.agents/skills/refresh-limits/SKILL.md` and `data/progress.json` (plus `bro-visual-review`)"
    )
    hint = manifest_guidance(perf_root=perf_root, repo_key=repo_key, hits=hits)
    return (
        f"{len(hits)} performance/architecture file(s) changed relative to {baseline_label} "
        f"(`{perf_root}/data/meta.json`): {joined}{suffix}.{hint} Update `unpolar-performance` using "
        f"{skill_hint}, run `make build && make check`, commit/push there, then re-run `verify_performance_sync.py all`."
    )


def check_manifest_links(repo_root: Path, perf_root: Path, repo_key: str) -> list[str]:
    manifest, err = _load_manifest(perf_root=perf_root)
    if err:
        return [err]
    if not manifest:
        return []
    errors: list[str] = []
    for entry in manifest.get("entries", []):
        if not isinstance(entry, dict):
            continue
        for rel_target in (entry.get("sources") or {}).get(repo_key, []):
            if isinstance(rel_target, str) and not (repo_root / rel_target).exists():
                errors.append(
                    f"{perf_root.name}/data/sync-manifest.json: broken {repo_key} source path `{rel_target}`"
                )
    return errors
