"""Anti-drift and modularity documentation guards for R2 engine architecture docs."""

from __future__ import annotations

import re
from pathlib import Path

R2_ARCH_DOC = "docs/r2-engine-architecture.md"
R2_MODEL_DOC = "docs/r2-model-requirements.md"
MAX_TEXT_BLOCK_WIDTH = 80

REQUIRED_ARCH_MARKERS: tuple[str, ...] = (
    "MOD-01",
    "cargo xtask check-modularity",
    "crates/unpolar-arena",
    "formal/hardware-tcb.yaml",
    "AtomicU8",
    "covered_tree_sha256",
    "UnpolarTokenizerScratch",
)

FORBIDDEN_R2_DRIFT_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("stale contract/hardware-tcb.yaml path", re.compile(r"contract/hardware-tcb\.yaml")),
    ("unstable #[thread_local] attribute", re.compile(r"#\[thread_local\]")),
    ("stale Option<SessionInner> wrapper", re.compile(r"Option<SessionInner")),
    ("stale monotonic slope <= 0 claim", re.compile(r"monotonic\s+slope\s*<=\s*0", re.IGNORECASE)),
    ("stale sync_commit formal metadata key", re.compile(r"\bsync_commit\b")),
    ("stale unpolar_engine_create_from_path ABI", re.compile(r"\bunpolar_engine_create_from_path\b")),
    ("invalid ld -r partial relink recommendation", re.compile(r"hidden via `ld -r")),
    ("non-canonical UNPOLAR_STATUS_ALLOC_FORBIDDEN code", re.compile(r"\bUNPOLAR_STATUS_ALLOC_FORBIDDEN\b")),
    ("wrong AtomicU8 2=Poisoned state (canonical: FREE=0, LEASED=1, DESTROYING=2)", re.compile(r"2=Poisoned")),
    ("wrong max-centered logit formula (canonical: logit_k - mean_j)", re.compile(r"logit_i\s*-\s*max_j")),
    ("GlobalAlloc returning null_mut() (SIGABRT risk)", re.compile(r"it returns `null_mut\(\)`")),
    ("non-schema malloc_zones_delta_bytes key (canonical: *_kib)", re.compile(r"\bmalloc_zones_delta_bytes\b")),
    ("non-canonical native-alloc-audit feature (canonical: bench/telemetry)", re.compile(r"\bnative-alloc-audit\b")),
    ("UnpolarRuntimeInfo _pad[5] implicit padding bug", re.compile(r"_pad\[5\]")),
)


def _check_text_block_widths(rel_path: str, text: str) -> list[str]:
    errors: list[str] = []
    in_text_block = False
    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not in_text_block and stripped == "```text":
            in_text_block = True
            continue
        if in_text_block and stripped == "```":
            in_text_block = False
            continue
        if in_text_block and len(raw) > MAX_TEXT_BLOCK_WIDTH:
            errors.append(
                f"R2-DOC: {rel_path}:{line_no}: ```text block line is {len(raw)} chars "
                f"(max {MAX_TEXT_BLOCK_WIDTH})"
            )
    return errors


def check_r2_doc_guards(root: Path) -> list[str]:
    """Fail if R2 architecture/model docs drift from MOD-01 or reintroduce retired R2 patterns."""
    arch_path = root / R2_ARCH_DOC
    model_path = root / R2_MODEL_DOC
    if not arch_path.is_file() and not model_path.is_file():
        return []

    errors: list[str] = []
    if arch_path.is_file():
        arch_text = arch_path.read_text(encoding="utf-8", errors="replace")
        for marker in REQUIRED_ARCH_MARKERS:
            if marker not in arch_text:
                errors.append(f"R2-DOC: {R2_ARCH_DOC}: missing required R2/MOD-01 marker '{marker}'")
        for label, pattern in FORBIDDEN_R2_DRIFT_PATTERNS:
            if pattern.search(arch_text):
                errors.append(f"R2-DOC: {R2_ARCH_DOC}: forbidden drifted pattern ({label})")
        errors.extend(_check_text_block_widths(R2_ARCH_DOC, arch_text))

    if model_path.is_file():
        model_text = model_path.read_text(encoding="utf-8", errors="replace")
        for label, pattern in FORBIDDEN_R2_DRIFT_PATTERNS:
            if pattern.search(model_text):
                errors.append(f"R2-DOC: {R2_MODEL_DOC}: forbidden drifted pattern ({label})")
        errors.extend(_check_text_block_widths(R2_MODEL_DOC, model_text))

    return errors
