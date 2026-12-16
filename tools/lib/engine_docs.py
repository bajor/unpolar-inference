"""Engine documentation gate ENG-04: docs/engine is the single source of truth for the Rust engine."""

from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from lib.git_utils import match_glob, run_git

SCOPE_REL = "docs/engine/scope.json"
DOCS_DIR_REL = "docs/engine"
DIAGRAMS_DIR_REL = "docs/engine/diagrams"
GENERATOR_REL = "docs/engine/diagrams/generate.py"
DEFAULT_UPSTREAM = "origin/main"
MAX_LISTED_PATHS = 5

_LINK_RE = re.compile(r"\]\(([^)\s]+)\)")
_HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*$", re.MULTILINE)
_EXTERNAL_PREFIXES = ("http://", "https://", "mailto:")


def github_slug(heading: str) -> str:
    """Return the anchor GitHub generates for a Markdown heading."""
    text = re.sub(r"`", "", heading.strip().lower())
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def _load_scope(root: Path) -> tuple[dict | None, list[str]]:
    path = root / SCOPE_REL
    if not path.is_file():
        return None, [f"ENG-04: {SCOPE_REL} is missing"]
    try:
        scope = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return None, [f"ENG-04: {SCOPE_REL} is invalid JSON: {exc}"]
    for key in ("documentation", "watched", "required_files"):
        if not isinstance(scope.get(key), list) or not scope[key]:
            return None, [f"ENG-04: {SCOPE_REL} needs a non-empty list '{key}'"]
    return scope, []


def _check_required(root: Path, scope: dict) -> list[str]:
    return [
        f"ENG-04: required documentation file {rel} is missing"
        for rel in scope["required_files"]
        if not (root / rel).is_file()
    ]


def _headings(path: Path) -> set[str]:
    return {github_slug(h) for h in _HEADING_RE.findall(path.read_text(encoding="utf-8"))}


def _check_links(root: Path) -> tuple[list[str], set[Path]]:
    """Check relative links of every document; return errors and the linked files."""
    errors: list[str] = []
    linked: set[Path] = set()
    for doc in sorted((root / DOCS_DIR_REL).rglob("*.md")):
        rel_doc = doc.relative_to(root).as_posix()
        for target in _LINK_RE.findall(doc.read_text(encoding="utf-8")):
            if target.startswith(_EXTERNAL_PREFIXES):
                continue
            file_part, _, anchor = target.partition("#")
            resolved = (doc.parent / file_part).resolve() if file_part else doc.resolve()
            if not resolved.exists():
                errors.append(f"ENG-04: {rel_doc} links to {target}, which does not exist")
                continue
            linked.add(resolved)
            if anchor and resolved.suffix == ".md" and anchor not in _headings(resolved):
                errors.append(f"ENG-04: {rel_doc} links to {target}: no heading #{anchor}")
    return errors, linked


def _check_svgs(root: Path, linked: set[Path]) -> list[str]:
    errors: list[str] = []
    for svg in sorted((root / DIAGRAMS_DIR_REL).glob("*.svg")):
        rel = svg.relative_to(root).as_posix()
        if svg.resolve() not in linked:
            errors.append(f"ENG-04: {rel} is linked by no document")
        try:
            tree = ET.parse(svg)
        except ET.ParseError as exc:
            errors.append(f"ENG-04: {rel} is not valid XML: {exc}")
            continue
        node = tree.getroot()
        if not node.tag.endswith("svg") or "viewBox" not in node.attrib:
            errors.append(f"ENG-04: {rel} must be an <svg> with a viewBox")
    return errors


def _check_generator_drift(root: Path) -> list[str]:
    """The committed SVGs must equal what diagrams/generate.py writes."""
    generator = root / GENERATOR_REL
    if not generator.is_file():
        return []
    committed = {p.name: p.read_bytes() for p in (root / DIAGRAMS_DIR_REL).glob("*.svg")}
    with tempfile.TemporaryDirectory(prefix="engine-diagrams-") as tmp:
        proc = subprocess.run(
            [sys.executable, str(generator), tmp], cwd=root, capture_output=True, text=True
        )
        if proc.returncode != 0:
            return [f"ENG-04: {GENERATOR_REL} failed: {proc.stderr.strip()}"]
        generated = {p.name: p.read_bytes() for p in Path(tmp).glob("*.svg")}
    errors = [
        f"ENG-04: {DIAGRAMS_DIR_REL}/{name} differs from the output of {GENERATOR_REL}; "
        "edit the generator and regenerate"
        for name in sorted(set(committed) | set(generated))
        if committed.get(name) != generated.get(name)
    ]
    return errors


def _auto_base(root: Path) -> str | None:
    proc = run_git(root, ["merge-base", "HEAD", DEFAULT_UPSTREAM], check=False)
    return proc.stdout.decode("utf-8").strip() if proc.returncode == 0 else None


def _changed_paths(root: Path, base: str, include_worktree: bool) -> list[str]:
    """Paths added, modified, renamed or deleted since base (and in the working tree if asked)."""
    revision = [base] if include_worktree else [f"{base}...HEAD"]
    proc = run_git(root, ["diff", "--name-only", "--no-renames", "-z", *revision])
    return sorted(item.decode("utf-8") for item in proc.stdout.split(b"\x00") if item)


def _check_diff(root: Path, scope: dict, base: str, include_worktree: bool) -> list[str]:
    changed = _changed_paths(root, base, include_worktree)
    watched = [p for p in changed if any(match_glob(p, g) for g in scope["watched"])]
    documented = any(match_glob(p, g) for p in changed for g in scope["documentation"])
    if not watched or documented:
        return []
    listed = ", ".join(watched[:MAX_LISTED_PATHS])
    more = len(watched) - MAX_LISTED_PATHS
    suffix = f" and {more} more" if more > 0 else ""
    return [
        f"ENG-04: engine paths changed without a docs/engine change: {listed}{suffix}. "
        "Update the design or decisions in docs/engine in the same pull request."
    ]


def check_engine_docs(
    root: Path,
    staged: bool = False,
    base: str | None = None,
    auto_base: bool = True,
) -> list[str]:
    """Run ENG-04: structure, links, diagrams and, with a base, the changed-paths rule."""
    scope, errors = _load_scope(root)
    if scope is None:
        return errors
    errors = _check_required(root, scope)
    link_errors, linked = _check_links(root)
    errors += link_errors
    errors += _check_svgs(root, linked)
    errors += _check_generator_drift(root)
    if staged:
        return errors
    if base:
        return errors + _check_diff(root, scope, base, include_worktree=False)
    if auto_base:
        upstream = _auto_base(root)
        if upstream:
            errors += _check_diff(root, scope, upstream, include_worktree=True)
    return errors
