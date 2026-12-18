#!/usr/bin/env python3
"""Verify inference contract, iOS Metal-free builds, core purity, envelope, and isolation."""

from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path, PurePosixPath
from typing import Any


def _load_rules_module() -> Any:
    rules_path = Path(__file__).resolve().parent / "contract_rules.py"
    spec = importlib.util.spec_from_file_location("contract_rules", rules_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load contract_rules.py from {rules_path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["contract_rules"] = mod
    spec.loader.exec_module(mod)
    return mod


R = _load_rules_module()


def check_doctor(repo_root: Path) -> Any:
    """Verify repository layout, git availability, and AGENTS.md hard-guardrails section."""
    errors: list[str] = []
    if not repo_root.is_dir():
        return R.CheckResult([f"doctor: repository root does not exist: {repo_root}"], [])
    if shutil.which("git") is None:
        errors.append("doctor: required tool 'git' not found on PATH")
    elif not R.is_git_worktree(repo_root):
        errors.append(f"doctor: {repo_root} is not a git working tree")
    agents_md = repo_root / "AGENTS.md"
    if not agents_md.is_file():
        errors.append("doctor: AGENTS.md is missing at repository root")
    elif "## Hard Inference Guardrails (NEVER VIOLATE)" not in agents_md.read_text(encoding="utf-8", errors="replace"):
        errors.append("doctor: AGENTS.md missing '## Hard Inference Guardrails (NEVER VIOLATE)' section")
    if not (repo_root / "Package.swift").is_file():
        errors.append("doctor: Package.swift is missing at repository root")
    for req_dir in ("Sources/DecisionContract", "Sources/ModelAdmission"):
        if not (repo_root / req_dir).is_dir():
            errors.append(f"doctor: required pure-core directory missing: {req_dir}")
    notes = [f"{r} not-yet-initialized (pre-066a)" for r in ("contract/VERSION", "contract/profiles.yaml") if not (repo_root / r).is_file()]
    return R.CheckResult(errors, notes)


def _resolve_base_ref(repo_root: Path, explicit_base: str | None) -> tuple[str | None, str | None]:
    if explicit_base:
        if R.run_cmd(["git", "rev-parse", "--verify", f"{explicit_base}^{{commit}}"], repo_root).returncode != 0:
            return None, f"MODEL-08: base ref '{explicit_base}' could not be resolved"
        return explicit_base, None
    if R.run_cmd(["git", "rev-parse", "--verify", "origin/main^{commit}"], repo_root).returncode == 0:
        return "origin/main", None
    if R.run_cmd(["git", "remote", "get-url", "origin"], repo_root).returncode == 0:
        return None, "MODEL-08: 'origin/main' not found locally; run 'git fetch origin'"
    branch = R.run_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"], repo_root).stdout.strip()
    if branch != "main" and R.run_cmd(["git", "rev-parse", "--verify", "main^{commit}"], repo_root).returncode == 0:
        return "main", None
    if R.run_cmd(["git", "rev-parse", "--verify", "HEAD^{commit}"], repo_root).returncode == 0:
        return "HEAD", None
    return None, "MODEL-08: repository has no commits to compare against"


def _is_format2_change(repo_root: Path, merge_base: str, rel: str, target_ref: str | None = None) -> bool:
    """Detect format-2 rule changes across any file under Sources/BasalRuntime/ (Swift or resources)."""
    if not rel.startswith("Sources/BasalRuntime/"):
        return False
    if any(tok in Path(rel).name.lower() for tok in R.FORMAT2_NAME_TOKENS):
        return True
    diff_args = (
        ["git", "diff", "--no-renames", f"{merge_base}..{target_ref}", "--", rel]
        if target_ref is not None
        else ["git", "diff", "--no-renames", merge_base, "--", rel]
    )
    diff = R.run_cmd(diff_args, repo_root)
    if diff.returncode == 0 and diff.stdout.strip():
        delta = "\n".join(
            ln[1:] for ln in diff.stdout.splitlines()
            if ln.startswith(("+", "-")) and not ln.startswith(("+++", "---"))
        )
        return bool(R.FORMAT2_CONTENT_RE.search(delta))
    text = (
        R.read_git_blob_text(repo_root, target_ref, rel)
        if target_ref is not None
        else (R.read_text(repo_root / rel) if (repo_root / rel).is_file() else None)
    )
    return bool(text and R.FORMAT2_CONTENT_RE.search(text))


def _check_contract_version_target(
    repo_root: Path,
    mb_ver: int | None,
    required_bump_base: int,
    merge_base: str,
    cur_raw: str | None,
    changed: set[str],
    target_ref: str | None,
) -> list[str]:
    scope = "HEAD" if target_ref else "working tree"
    triggers = [
        rel for rel in sorted(changed)
        if (rel.startswith("contract/") and rel != "contract/VERSION")
        or _is_format2_change(repo_root, merge_base, rel, target_ref=target_ref)
    ]
    if mb_ver is None:
        if cur_raw is not None:
            stripped = cur_raw.strip()
            if not R.MAJOR_VERSION_RE.match(stripped):
                return [f"MODEL-08: contract/VERSION invalid '{stripped}' in {scope} (expected positive integer)"]
            if triggers and required_bump_base > 0 and int(stripped) <= required_bump_base:
                return [f"MODEL-08: contract/VERSION in {scope} must be bumped above {required_bump_base} (currently {stripped}) for: {', '.join(triggers)}"]
        elif triggers and required_bump_base > 0:
            return [f"MODEL-08: contract/VERSION missing in {scope}; rebase and bump above {required_bump_base} for: {', '.join(triggers)}"]
        return []
    if cur_raw is None:
        return [f"MODEL-08: contract/VERSION was deleted in {scope}; never remove contract/VERSION"]
    stripped = cur_raw.strip()
    if not R.MAJOR_VERSION_RE.match(stripped):
        return [f"MODEL-08: contract/VERSION invalid '{stripped}' in {scope} (expected positive integer)"]
    cur_ver = int(stripped)
    if cur_ver < mb_ver:
        return [f"MODEL-08: contract/VERSION decreased in {scope} ({mb_ver} -> {cur_ver})"]
    if triggers and cur_ver <= required_bump_base:
        return [f"MODEL-08: contract/VERSION in {scope} must be bumped above {required_bump_base} (currently {cur_ver}) for: {', '.join(triggers)}"]
    return []


def check_contract_version(repo_root: Path, base: str | None = None) -> Any:
    """MODEL-08 / REL-02: require contract/VERSION bump on contract/** or BasalRuntime format-2 diffs."""
    resolved_base, base_err = _resolve_base_ref(repo_root, base)
    if base_err is not None or resolved_base is None:
        return R.CheckResult([base_err or "MODEL-08: unresolved base ref"], [])
    mb_proc = R.run_cmd(["git", "merge-base", resolved_base, "HEAD"], repo_root)
    if mb_proc.returncode != 0 or not mb_proc.stdout.strip():
        return R.CheckResult([f"MODEL-08: no merge-base between {resolved_base} and HEAD"], [])
    merge_base = mb_proc.stdout.strip()

    mb_raw = R.read_git_blob_text(repo_root, merge_base, "contract/VERSION")
    tip_raw = R.read_git_blob_text(repo_root, resolved_base, "contract/VERSION")
    mb_ver: int | None = None
    if mb_raw is not None:
        if not R.MAJOR_VERSION_RE.match(mb_raw.strip()):
            return R.CheckResult([f"MODEL-08: invalid merge-base contract/VERSION '{mb_raw.strip()}'"], [])
        mb_ver = int(mb_raw.strip())
    tip_ver = 0
    if tip_raw is not None:
        if not R.MAJOR_VERSION_RE.match(tip_raw.strip()):
            return R.CheckResult([f"MODEL-08: invalid base contract/VERSION '{tip_raw.strip()}' at {resolved_base}"], [])
        tip_ver = int(tip_raw.strip())
    required_bump_base = max(mb_ver or 0, tip_ver)

    head_proc = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", "-z", f"{merge_base}..HEAD"],
        cwd=str(repo_root), env=R.sanitized_env(), capture_output=True, check=False,
    )
    head_changed = {x.decode("utf-8", "replace") for x in head_proc.stdout.split(b"\x00") if x}
    wt_changed = set(head_changed)
    for args in (
        ["git", "diff", "--name-only", "--no-renames", "-z", merge_base],
        ["git", "diff", "--cached", "--name-only", "--no-renames", "-z", merge_base],
        ["git", "ls-files", "--others", "--exclude-standard", "-z"],
    ):
        proc = subprocess.run(args, cwd=str(repo_root), env=R.sanitized_env(), capture_output=True, check=False)
        if proc.returncode == 0:
            wt_changed.update(x.decode("utf-8", "replace") for x in proc.stdout.split(b"\x00") if x)

    cur_path = repo_root / "contract" / "VERSION"
    head_raw = R.read_git_blob_text(repo_root, "HEAD", "contract/VERSION")
    wt_raw = cur_path.read_text(encoding="utf-8", errors="replace") if cur_path.is_file() else None
    errors = _check_contract_version_target(repo_root, mb_ver, required_bump_base, merge_base, head_raw, head_changed, "HEAD")
    for err in _check_contract_version_target(repo_root, mb_ver, required_bump_base, merge_base, wt_raw, wt_changed, None):
        if err not in errors:
            errors.append(err)
    notes: list[str] = []
    if not errors and mb_ver is None:
        if wt_raw is not None:
            notes.append(f"contract/VERSION newly initialized ({wt_raw.strip()})")
        else:
            notes.append(f"not-yet-initialized: contract/VERSION absent on merge-base ({resolved_base}, pre-066a)")
    return R.CheckResult(errors, notes)


def _check_package_swift_no_ios_metal(repo_root: Path, source_checks: Any) -> list[str]:
    errors: list[str] = []
    targets: list[tuple[str, str]] = []
    pkg = repo_root / "Package.swift"
    if pkg.is_file():
        targets.append(("Package.swift", pkg.read_text(encoding="utf-8", errors="replace")))
    if "Package.swift" in R.dirty_head_paths(repo_root):
        head_pkg = R.read_git_blob_text(repo_root, "HEAD", "Package.swift")
        if head_pkg is not None:
            targets.append(("Package.swift (HEAD)", head_pkg))
    for label, text in targets:
        _, lex_err = source_checks.strip_swift_comments_and_strings(text)
        if lex_err is not None and "bare '/.../' regex literal" not in lex_err:
            errors.append(f"PERF-08: {label}: {lex_err} (fail-closed)")
            continue
        clean = R.strip_swift_comments_only(text)
        for m in re.finditer(r'\.linkedFramework\s*\(\s*"(Metal(?:Kit|PerformanceShaders)?)"((?:[^()]|\([^()]*\))*)\)', clean):
            if ".iOS" in m.group(2) or ".macOS" not in m.group(2) or ".when" not in m.group(2):
                line = clean.count("\n", 0, m.start()) + 1
                errors.append(f'PERF-08: {label}:{line}: linkedFramework("{m.group(1)}") must be gated to .when(platforms: [.macOS])')
        for m in re.finditer(r'\.define\s*\(\s*"(GGML_(?:USE_)?METAL\w*)"((?:[^()]|\([^()]*\))*)\)', clean):
            if ".iOS" in m.group(2) or ".macOS" not in m.group(2) or ".when" not in m.group(2):
                line = clean.count("\n", 0, m.start()) + 1
                errors.append(f'PERF-08: {label}:{line}: .define("{m.group(1)}") must never apply to iOS targets')
        for m in re.finditer(r"\.unsafeFlags\s*\(\s*\[([^\]]*)\]((?:[^()]|\([^()]*\))*)\)", clean, re.DOTALL):
            flags_str, tail = m.group(1), m.group(2)
            if re.search(r"(?:Metal(?:Kit|PerformanceShaders)?|GGML_(?:USE_)?METAL)", flags_str) and (
                ".iOS" in tail or ".macOS" not in tail or ".when" not in tail
            ):
                line = clean.count("\n", 0, m.start()) + 1
                errors.append(f"PERF-08: {label}:{line}: .unsafeFlags Metal linkage must be gated to .when(platforms: [.macOS])")
    return errors


def _scan_yaml_ios_metal(label: str, text: str) -> list[str]:
    errors: list[str] = []
    ios_indent: int | None = None
    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if ios_indent is not None and indent <= ios_indent:
            ios_indent = None
        key_m = re.match(r"^([A-Za-z0-9_.-]+)\s*:(.*)$", stripped)
        if key_m and R.IOS_WORD_RE.search(key_m.group(1)) and not R.MACOS_STMT_RE.search(key_m.group(1)):
            ios_indent = indent
            rest = key_m.group(2).strip()
            for pat_label, pat in R.METAL_ENABLE_PATTERNS:
                if rest and pat.search(rest):
                    errors.append(f"PERF-08: {label}:{line_no}: iOS profile enables '{pat_label}'")
            continue
        if ios_indent is not None:
            for pat_label, pat in R.METAL_ENABLE_PATTERNS:
                if pat.search(stripped):
                    errors.append(f"PERF-08: {label}:{line_no}: iOS profile enables '{pat_label}'")
        elif R.IOS_STMT_RE.search(stripped) and not R.MACOS_STMT_RE.search(stripped):
            for pat_label, pat in R.METAL_ENABLE_PATTERNS:
                if pat.search(stripped):
                    errors.append(f"PERF-08: {label}:{line_no}: iOS YAML command enables '{pat_label}'")
    for line_no, stmt in R.logical_lines(text):
        if R.IOS_STMT_RE.search(stmt) and not R.MACOS_STMT_RE.search(stmt):
            for pat_label, pat in R.METAL_ENABLE_PATTERNS:
                if pat.search(stmt):
                    msg = f"PERF-08: {label}:{line_no}: iOS YAML command enables '{pat_label}'"
                    if msg not in errors:
                        errors.append(msg)
    for msg in R.scan_yaml_workflow_jobs_ios_metal(label, text):
        if msg not in errors:
            errors.append(msg)
    return errors


def _scan_json_ios_metal(rel: str, label: str, text: str) -> list[str]:
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return _scan_script_ios_metal(rel, label, text)
    file_is_ios = bool(R.IOS_WORD_RE.search(rel))

    def _walk(node: Any, ios_ctx: bool, mac_ctx: bool) -> list[str]:
        errs: list[str] = []
        if isinstance(node, list):
            for item in node:
                errs.extend(_walk(item, ios_ctx, mac_ctx))
            return errs
        if not isinstance(node, dict):
            return errs
        blob = json.dumps(node)
        local_ios = ios_ctx or bool(R.IOS_STMT_RE.search(blob)) or (
            isinstance(node.get("name"), str) and bool(R.IOS_WORD_RE.search(node["name"]))
        )
        local_mac = mac_ctx or (isinstance(node.get("name"), str) and bool(R.MACOS_STMT_RE.search(node["name"])))
        if local_ios and not local_mac:
            for k, v in node.items():
                if str(k).upper() in ("GGML_METAL", "GGML_METAL_EMBED_LIBRARY", "GGML_METAL_ENABLED") and str(v).upper() in ("ON", "1", "TRUE", "YES"):
                    errs.append(f"PERF-08: {label}: iOS JSON config enables '{k}={v}'")
        for v in node.values():
            errs.extend(_walk(v, local_ios, local_mac))
        return errs

    return _walk(data, file_is_ios, False)


def _split_shell_clauses(stmt: str) -> list[str]:
    clauses: list[str] = []
    buf: list[str] = []
    quote = ""
    i = 0
    while i < len(stmt):
        ch = stmt[i]
        if quote:
            buf.append(ch)
            if ch == "\\" and quote == '"' and i + 1 < len(stmt):
                buf.append(stmt[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = ""
        elif ch in ("'", '"'):
            quote = ch
            buf.append(ch)
        elif ch == ";":
            if i + 1 < len(stmt) and stmt[i + 1] == ";":
                clauses.append("".join(buf))
                clauses.append(";;")
                buf = []
                i += 2
                continue
            clauses.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
        i += 1
    if buf:
        clauses.append("".join(buf))
    return clauses


def _scan_script_ios_metal(rel: str, label: str, text: str) -> list[str]:
    errors: list[str] = []
    if not (R.IOS_WORD_RE.search(rel) or R.IOS_STMT_RE.search(text)):
        return []
    in_macos_block = False
    for line_no, stmt in R.logical_lines(text):
        for clause in _split_shell_clauses(stmt):
            stripped = clause.strip()
            if not stripped:
                continue
            if in_macos_block and R.TOP_BLOCK_RESET_RE.match(stripped):
                in_macos_block = False
            if R.MACOS_BLOCK_HEADER_RE.match(stripped) and not R.IOS_WORD_RE.search(stripped):
                in_macos_block = True
                continue
            if (in_macos_block or bool(R.MACOS_STMT_RE.search(stripped))) and not bool(R.IOS_WORD_RE.search(stripped)):
                continue
            for pat_label, pat in R.METAL_ENABLE_PATTERNS:
                if pat.search(stripped):
                    errors.append(f"PERF-08: {label}:{line_no}: iOS build configuration enables forbidden '{pat_label}'")
    return errors


def _is_macho_or_archive_bytes(head: bytes) -> bool:
    return any(head.startswith(magic) for magic in R.MACHO_MAGICS)


def _inspect_binary_for_metal(repo_root: Path, binary_path: Path, label: str) -> list[str]:
    if shutil.which("nm") is None:
        return [f"PERF-08: {label}: 'nm' tool unavailable to inspect iOS XCFramework binary (fail-closed)"]
    nm = R.run_cmd(["nm", "-g", str(binary_path)], repo_root)
    if nm.returncode != 0:
        return [f"PERF-08: {label}: 'nm' failed inspecting iOS slice binary (fail-closed): {nm.stderr.strip()}"]
    if re.search(r"(?:ggml_backend_metal|MTLCreateSystemDefaultDevice)", nm.stdout):
        return [f"PERF-08: {label}: iOS XCFramework slice links forbidden Metal symbols"]
    return []


def check_ios_no_metal(repo_root: Path) -> Any:
    """PERF-08: verify iOS build scripts, Package.swift, Sources/**, and XCFramework slices stay Metal-free."""
    _, source_checks, _ = R.load_repo_libs(repo_root)
    errors = _check_package_swift_no_ios_metal(repo_root, source_checks)
    inspected = 0
    dirty_head = set(R.dirty_head_paths(repo_root))
    for rel in sorted(set(R.list_repo_files(repo_root)) | set(R.list_head_files(repo_root))):
        lower = rel.lower()
        if lower.endswith(".metallib") and (
            R.IOS_WORD_RE.search(rel) or ".xcframework/ios-" in lower or rel.startswith("Sources/")
        ):
            errors.append(f"PERF-08: {rel}: forbidden .metallib embedded in iOS path, slice, or SwiftPM Sources/")
            inspected += 1
            continue
        if ".xcframework/ios-" in lower:
            wt_file = repo_root / rel
            if wt_file.is_file():
                try:
                    head = wt_file.open("rb").read(8)
                except OSError:
                    head = b""
                if _is_macho_or_archive_bytes(head):
                    inspected += 1
                    errors.extend(_inspect_binary_for_metal(repo_root, wt_file, rel))
            if rel in dirty_head:
                head_bytes = R.read_git_blob_bytes(repo_root, "HEAD", rel)
                if head_bytes is not None and _is_macho_or_archive_bytes(head_bytes[:8]):
                    inspected += 1
                    with tempfile.NamedTemporaryFile(prefix="ios-slice-head-", delete=False) as tf:
                        tf.write(head_bytes)
                        tmp_bin = Path(tf.name)
                    try:
                        errors.extend(_inspect_binary_for_metal(repo_root, tmp_bin, f"{rel} (HEAD)"))
                    finally:
                        tmp_bin.unlink(missing_ok=True)

    for rel, label, text in R.iter_text_snapshots(repo_root):
        if rel.startswith((".agents/", ".claude/", "docs/", "Tests/", "tools/tests/")) or rel in (
            "licenses.yaml", "skills.lock.json", "Package.swift",
        ):
            continue
        p = PurePosixPath(rel)
        if p.name not in R.BUILD_NAMES and p.suffix.lower() not in R.BUILD_EXTS:
            continue
        if R.IOS_WORD_RE.search(rel) or R.IOS_STMT_RE.search(text):
            inspected += 1
        suffix = p.suffix.lower()
        if suffix in (".yml", ".yaml"):
            errors.extend(_scan_yaml_ios_metal(label, text))
            if R.IOS_WORD_RE.search(rel):
                errors.extend(_scan_script_ios_metal(rel, label, text))
        elif suffix == ".json":
            errors.extend(_scan_json_ios_metal(rel, label, text))
        else:
            errors.extend(_scan_script_ios_metal(rel, label, text))
    notes = ["not-yet-initialized: no iOS llama.cpp build scripts or XCFramework slices present (pre-069)"] if inspected == 0 else []
    return R.CheckResult(errors, notes)


def check_purity(repo_root: Path) -> Any:
    """PURE-01: verify DecisionContract and ModelAdmission stay free of impure imports and APIs."""
    _, source_checks, _ = R.load_repo_libs(repo_root)
    errors: list[str] = []
    pkg_targets: list[tuple[str, str]] = []
    if (repo_root / "Package.swift").is_file():
        pkg_targets.append(("Package.swift", (repo_root / "Package.swift").read_text(encoding="utf-8", errors="replace")))
    if "Package.swift" in R.dirty_head_paths(repo_root):
        head_pkg = R.read_git_blob_text(repo_root, "HEAD", "Package.swift")
        if head_pkg is not None:
            pkg_targets.append(("Package.swift (HEAD)", head_pkg))
    for label, text in pkg_targets:
        clean = R.strip_swift_comments_only(text)
        for target, allowed in (("DecisionContract", frozenset()), ("ModelAdmission", frozenset({"DecisionContract"}))):
            m = re.search(rf'\.target\s*\(\s*name\s*:\s*"{target}"\s*,\s*dependencies\s*:\s*\[([^\]]*)\]', clean, re.DOTALL)
            if m:
                bad = sorted(set(re.findall(r'"([^"]+)"', m.group(1))) - allowed)
                if bad:
                    line = clean.count("\n", 0, m.start()) + 1
                    errors.append(f"PURE-01: {label}:{line}: target '{target}' forbidden deps: {', '.join(bad)}")

    scanned = 0
    for rel, label, text in R.iter_text_snapshots(repo_root):
        if not rel.endswith(".swift") or not any(rel.startswith(p) for p in source_checks.PURE_CORE_ALLOWED_IMPORTS):
            continue
        scanned += 1
        for err in source_checks.check_swift_purity_source(rel, text):
            errors.append(err.replace(f"PURE-01: {rel}", f"PURE-01: {label}", 1))
    return R.CheckResult(errors, ["not-yet-initialized: no Swift sources under DecisionContract/ModelAdmission"] if scanned == 0 else [])


def _split_top_level(text: str, sep: str) -> list[str]:
    parts: list[str] = []
    buf: list[str] = []
    depth = 0
    for ch in text:
        if ch in "([{<":
            depth += 1
        elif ch in ")]}>":
            depth = max(0, depth - 1)
        if ch == sep and depth == 0:
            parts.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
    parts.append("".join(buf))
    return parts


def _is_computed_property_tail(tail: str) -> bool:
    if "{" not in tail:
        return False
    before_brace, after_brace = tail.split("{", 1)
    if "=" in before_brace:
        return False
    # Stored property observers (willSet/didSet without explicit get/set) remain stored fields.
    return not (re.search(r"\b(?:didSet|willSet)\b", after_brace) and not re.search(r"\b(?:get|set)\b", after_brace))


def _count_stored_properties(body: str) -> list[str]:
    """Count stored instance bindings across multiline, semicolon, comma, @attr, nonisolated(unsafe), and didSet decls."""
    stored: list[str] = []
    depth = 0
    decl_re = re.compile(
        r"^(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
        r"(?:(?:public|package|internal|fileprivate|private|nonisolated|lazy)(?:\s*\(\s*(?:set|unsafe)\s*\))?\s+)*"
        r"(?!static\b|class\b)(?:let|var)\s+(.+)$"
    )
    for raw in body.splitlines():
        if depth == 0:
            for stmt in _split_top_level(raw, ";"):
                m = decl_re.match(stmt.strip())
                if not m:
                    continue
                tail = m.group(1)
                if _is_computed_property_tail(tail):
                    continue
                for binding in _split_top_level(tail, ","):
                    name_m = re.match(r"^\s*(`?[A-Za-z_]\w*`?)", binding)
                    if name_m:
                        stored.append(name_m.group(1).strip("`"))
        depth += raw.count("{") - raw.count("}")
    return stored


def _check_preparation_stamp_swift(label: str, stripped: str) -> tuple[bool, list[str]]:
    errors: list[str] = []
    found = False
    for m in re.finditer(r"\b(?:struct|class|enum)\s+PreparationStamp\b[^{]*\{", stripped):
        found = True
        open_idx, depth, close_idx = m.end() - 1, 0, -1
        for idx in range(open_idx, len(stripped)):
            depth += (stripped[idx] == "{") - (stripped[idx] == "}")
            if depth == 0:
                close_idx = idx
                break
        if close_idx == -1:
            errors.append(f"MODEL-03: {label}: unclosed PreparationStamp declaration (fail-closed)")
            continue
        body = stripped[open_idx + 1 : close_idx]
        start_line = stripped.count("\n", 0, open_idx) + 1
        for off, raw in enumerate(body.splitlines()):
            bad = R.STAMP_FORBIDDEN_FIELD_RE.search(raw)
            if bad:
                errors.append(f"MODEL-03: {label}:{start_line + off}: PreparationStamp must omit '{bad.group(0)}' (ADR-0064)")
        stored = _count_stored_properties(body)
        if len(stored) > 5:
            errors.append(f"MODEL-03: {label}:{start_line}: PreparationStamp binds {len(stored)} stored fields ({', '.join(stored)}); max is 5")
    return found, errors


def _check_profiles_yaml_envelope(repo_root: Path) -> tuple[bool, list[str]]:
    targets: list[tuple[str, str]] = []
    profiles = repo_root / "contract" / "profiles.yaml"
    if profiles.is_file():
        targets.append(("contract/profiles.yaml", profiles.read_text(encoding="utf-8", errors="replace")))
    if "contract/profiles.yaml" in R.dirty_head_paths(repo_root):
        head_prof = R.read_git_blob_text(repo_root, "HEAD", "contract/profiles.yaml")
        if head_prof is not None:
            targets.append(("contract/profiles.yaml (HEAD)", head_prof))
    if not targets:
        return False, []
    rules = (
        ("load_mode", re.compile(r"^\s*load_mode\s*:\s*([^\s#]+)"), ("MMAP",)),
        ("use_extra_bufts", re.compile(r"^\s*use_extra_bufts\s*:\s*([^\s#]+)"), ("false",)),
        ("mlock", re.compile(r"^\s*(?:use_)?mlock\s*:\s*([^\s#]+)"), ("false",)),
        ("weight_repacking", re.compile(r"^\s*(?:weight_repacking|repack)\s*:\s*([^\s#]+)"), ("false",)),
        ("flash_attn_type", re.compile(r"^\s*flash_attn_type\s*:\s*([^\s#]+)"), ("disabled",)),
        ("lazy_mode", re.compile(r"^\s*lazy_mode\s*:\s*([^\s#]+)"), ("off",)),
        ("n_rs_seq", re.compile(r"^\s*n_rs_seq\s*:\s*([^\s#]+)"), ("0",)),
        ("n_seq_max", re.compile(r"^\s*n_seq_max\s*:\s*([^\s#]+)"), ("1", "2")),
        ("sequences_per_decode", re.compile(r"^\s*(?:max_)?sequences_per_decode\s*:\s*([^\s#]+)"), ("1",)),
    )
    errors: list[str] = []
    for label, text in targets:
        env_blocks: list[tuple[int, int, set[str]]] = []
        active_env: tuple[int, int, set[str]] | None = None
        for line_no, raw in enumerate(text.splitlines(), start=1):
            stripped = raw.strip()
            if not stripped or stripped.startswith("#"):
                continue
            if re.search(r"\benvelope\s*:\s*\{", stripped):
                errors.append(f"PERF-08: {label}:{line_no}: flow-style 'envelope: {{...}}' is forbidden (use block mapping)")
                continue
            indent = len(raw) - len(raw.lstrip(" "))
            if active_env is not None and indent <= active_env[0]:
                active_env = None
            if re.match(r"^envelope\s*:\s*$", stripped):
                active_env = (indent, line_no, set())
                env_blocks.append(active_env)
                continue
            key_m = re.match(r"^([A-Za-z0-9_.-]+)\s*:", stripped)
            if active_env is not None and key_m:
                active_env[2].add(key_m.group(1))
            for key, pat, allowed_vals in rules:
                m = pat.match(raw)
                if m:
                    val = m.group(1).strip().strip("\"'")
                    if val.lower() not in ("null", "~", *(v.lower() for v in allowed_vals)):
                        errors.append(f"PERF-08: {label}:{line_no}: '{key}' is '{val}' (allowed: {'/'.join(allowed_vals)})")
        for _, start_ln, seen_keys in env_blocks:
            for req_key in ("load_mode", "use_extra_bufts"):
                if req_key not in seen_keys:
                    errors.append(f"PERF-08: {label}:{start_ln}: envelope block missing mandatory '{req_key}' declaration")
    return True, errors


def check_envelope(repo_root: Path) -> Any:
    """MODEL-03 / PERF-08: protect 5-field PreparationStamp and MMAP/no-repack/single-seq RuntimeSettings."""
    _, source_checks, _ = R.load_repo_libs(repo_root)
    profiles_present, errors = _check_profiles_yaml_envelope(repo_root)
    saw_stamp, saw_runtime = False, False
    for rel, label, text in R.iter_text_snapshots(repo_root):
        if rel.startswith("Sources/") and rel.endswith(".swift"):
            stripped, lex_err = source_checks.strip_swift_comments_and_strings(text)
            if lex_err is not None:
                is_pure_path = any(rel.startswith(p) for p in source_checks.PURE_CORE_ALLOWED_IMPORTS)
                if not is_pure_path and "bare '/.../' regex literal" in lex_err:
                    stripped = R.strip_swift_comments_only(text)
                else:
                    errors.append(f"PERF-08: {label}: {lex_err} (fail-closed)")
            found_stamp, stamp_errs = _check_preparation_stamp_swift(label, stripped)
            saw_stamp = saw_stamp or found_stamp
            errors.extend(stamp_errs)
            if re.search(r"\b(?:RuntimeSettings|llama_decode|llama_model_params)\b", stripped):
                saw_runtime = True
            for line_no, line in enumerate(stripped.splitlines(), start=1):
                for pat_label, pat in R.RUNTIME_FORBIDDEN_SWIFT:
                    if pat.search(line):
                        errors.append(f"PERF-08: {label}:{line_no}: forbidden runtime setting '{pat_label}'")
        elif not rel.startswith((".agents/", ".claude/", "docs/", "Tests/", "tools/tests/")):
            p = PurePosixPath(rel)
            if p.name in R.BUILD_NAMES or p.suffix.lower() in (".sh", ".bash", ".cmake", ".xcconfig"):
                for line_no, stmt in R.logical_lines(text):
                    if R.REPACK_BUILD_FLAG_RE.search(stmt):
                        errors.append(f"PERF-08: {label}:{line_no}: forbidden GGML_CPU_REPACK=ON")
    notes: list[str] = []
    if not saw_stamp:
        notes.append("not-yet-initialized: PreparationStamp not yet defined (pre-070)")
    if not saw_runtime and not profiles_present:
        notes.append("not-yet-initialized: RuntimeSettings and contract/profiles.yaml not yet defined (pre-069)")
    return R.CheckResult(errors, notes)


def check_consumer_isolation(repo_root: Path) -> Any:
    """ADR-0052: verify zero references to consumer repositories (unpolar, unpolar-training)."""
    git_utils, source_checks, gov_checks = R.load_repo_libs(repo_root)
    consumer_patterns = (*gov_checks.FORBIDDEN_DEPENDENCY_PATTERNS, *R.EXTRA_CONSUMER_PATTERNS)
    errors: list[str] = []
    vendored = git_utils.load_vendored_patterns(repo_root)
    exempt_files = frozenset({"AGENTS.md", "CLAUDE.md", "tools/lib/governance_checks.py"})
    exempt_prefixes = (".agents/skills/", ".claude/", "tools/tests/")
    for rel, label, text in R.iter_text_snapshots(repo_root):
        if rel in exempt_files or rel.startswith(exempt_prefixes) or git_utils.is_vendored_or_generated(rel, vendored):
            continue
        if rel.startswith("Tests/"):
            if rel.endswith(".swift"):
                stripped, lex_err = source_checks.strip_swift_comments_and_strings(text)
                if lex_err is not None and "bare '/.../' regex literal" in lex_err:
                    stripped = R.strip_swift_comments_only(text)
                for m in R.CONSUMER_IMPORT_RE.finditer(stripped):
                    line = stripped.count("\n", 0, m.start()) + 1
                    errors.append(f"ADR-0052: {label}:{line}: forbidden consumer import '{m.group(0).strip()}'")
            continue
        for line_no, line in enumerate(text.splitlines(), start=1):
            for pat_label, pat in consumer_patterns:
                if pat.search(line):
                    errors.append(f"ADR-0052: {label}:{line_no}: forbidden consumer reference '{pat_label}'")
    return R.CheckResult(errors, [])


def _list_history_added_gguf(repo_root: Path, base: str | None = None) -> list[str]:
    if not R.is_git_worktree(repo_root):
        return []
    resolved_base, _ = _resolve_base_ref(repo_root, base)
    if resolved_base is None:
        return []
    mb = R.run_cmd(["git", "merge-base", resolved_base, "HEAD"], repo_root)
    if mb.returncode != 0 or not mb.stdout.strip():
        return []
    proc = subprocess.run(
        ["git", "log", "--diff-filter=A", "--name-only", "--format=", "-z", f"{mb.stdout.strip()}..HEAD"],
        cwd=str(repo_root), env=R.sanitized_env(), capture_output=True, check=False,
    )
    if proc.returncode != 0:
        return []
    return sorted({x.decode("utf-8", "replace") for x in proc.stdout.split(b"\x00") if x and x.decode("utf-8", "replace").lower().endswith(".gguf")})


def check_weights_and_hf_uploads(repo_root: Path, base: str | None = None) -> Any:
    """HYG-01 / ADR-0067: verify zero .gguf weights in git/HEAD/history and zero R1 Hugging Face uploads."""
    git_utils, _, _ = R.load_repo_libs(repo_root)
    errors: list[str] = []
    vendored = git_utils.load_vendored_patterns(repo_root)
    exempt_files = frozenset({"AGENTS.md", "CLAUDE.md"})
    exempt_prefixes = (".agents/skills/", ".claude/", "Tests/", "tools/tests/", "docs/")
    wt_files = set(R.list_repo_files(repo_root))
    head_files = set(R.list_head_files(repo_root))
    for rel in sorted(wt_files):
        if rel.lower().endswith(".gguf"):
            errors.append(f"HYG-01: {rel}: committed .gguf model weights are forbidden in git")
    for rel in sorted(head_files - wt_files):
        if rel.lower().endswith(".gguf"):
            errors.append(f"HYG-01: {rel} (HEAD): committed .gguf model weights are forbidden in git")
    for rel in _list_history_added_gguf(repo_root, base=base):
        if rel not in wt_files and rel not in head_files:
            errors.append(f"HYG-01: {rel} (commit history): .gguf model weights were added in unmerged commit history")

    for rel, label, text in R.iter_text_snapshots(repo_root):
        if rel.lower().endswith(".gguf") or rel in exempt_files or rel.startswith(exempt_prefixes) or git_utils.is_vendored_or_generated(rel, vendored):
            continue
        has_hf_import = bool(re.search(r"\b(?:huggingface_hub|HfApi)\b", text))
        for line_no, line in enumerate(text.splitlines(), start=1):
            stripped = line.strip()
            if not stripped or stripped.startswith(("#", "//")):
                continue
            for pat_label, pat in R.HF_UPLOAD_PATTERNS:
                if pat.search(line):
                    errors.append(f"ADR-0067: {label}:{line_no}: forbidden R1 Hugging Face upload '{pat_label}'")
            if has_hf_import and re.search(r"\b(?:upload_file|upload_folder|upload_large_folder|create_repo|create_commit)\s*\(", line):
                errors.append(f"ADR-0067: {label}:{line_no}: forbidden R1 Hugging Face upload call")
    return R.CheckResult(errors, [])


def _is_suppression_scannable(rel: str, text: str, source_checks: Any) -> bool:
    p = PurePosixPath(rel)
    if p.suffix.lower() in source_checks.SOURCE_EXTENSIONS or p.suffix.lower() == ".zsh":
        return True
    if p.name == "Makefile" or rel.startswith(".github/workflows/"):
        return True
    return p.suffix == "" and bool(text and source_checks.SHEBANG_INTERPRETER_RE.match(text.splitlines()[0]))


def check_no_suppressions(repo_root: Path) -> Any:
    """LINT-01: verify zero inline lint/type suppressions or git hook-bypass flags."""
    git_utils, source_checks, _ = R.load_repo_libs(repo_root)
    patterns = (*source_checks.SUPPRESSION_PATTERNS, *R.EXTRA_BYPASS_PATTERNS)
    errors: list[str] = []
    vendored = git_utils.load_vendored_patterns(repo_root)
    for rel, label, text in R.iter_text_snapshots(repo_root):
        if git_utils.is_vendored_or_generated(rel, vendored) or not _is_suppression_scannable(rel, text, source_checks):
            continue
        for line_no, line in enumerate(text.splitlines(), start=1):
            for pat_label, pat in patterns:
                if pat.search(line):
                    errors.append(f"LINT-01: {label}:{line_no}: forbidden suppression or bypass '{pat_label}'")
    return R.CheckResult(errors, [])


def check_isolation(repo_root: Path, base: str | None = None) -> Any:
    """ADR-0052 / ADR-0067 / HYG-01 / LINT-01: consumer isolation, no .gguf/HF uploads, no suppressions."""
    errors: list[str] = []
    notes: list[str] = []
    for res in (
        check_consumer_isolation(repo_root),
        check_weights_and_hf_uploads(repo_root, base=base),
        check_no_suppressions(repo_root),
    ):
        errors.extend(res.errors)
        notes.extend(res.notes)
    return R.CheckResult(errors, notes)


GuardrailFn = Callable[[Path], Any]
HARD_GUARDRAIL_CHECKS: dict[str, GuardrailFn] = {
    "Zero Metal on iOS": check_ios_no_metal,
    "Always bump contract/VERSION": check_contract_version,
    "Keep contract pure": check_purity,
    "Zero consumer coupling": check_consumer_isolation,
    "Protect the 5-field PreparationStamp and MMAP": check_envelope,
    "Zero weights in git & zero HF uploads in R1": check_weights_and_hf_uploads,
    "Zero suppressions": check_no_suppressions,
}


def parse_agents_hard_guardrails(agents_md: Path) -> list[str]:
    """Extract normalized bullet titles under `## Hard Inference Guardrails (NEVER VIOLATE)`."""
    if not agents_md.is_file():
        return []
    in_section, titles = False, []
    for raw in agents_md.read_text(encoding="utf-8", errors="replace").splitlines():
        if raw.startswith("## "):
            if raw.strip() == "## Hard Inference Guardrails (NEVER VIOLATE)":
                in_section = True
                continue
            if in_section:
                break
        if in_section:
            m = re.match(r"^\s*-\s+\*\*([^*]+?):\*\*", raw)
            if m:
                titles.append(m.group(1).replace("`", "").strip())
    return titles


def _run_fixture_git(path: Path, args: list[str]) -> None:
    proc = R.run_cmd(["git", "-c", "commit.gpgsign=false", "-c", "init.templateDir=", *args], path, isolated_git=True)
    if proc.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {proc.stderr.strip()}")


def _init_fixture_repo(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    _run_fixture_git(path, ["init", "-b", "main"])
    _run_fixture_git(path, ["config", "user.name", "SelfTest"])
    _run_fixture_git(path, ["config", "user.email", "selftest@unpolar.invalid"])
    files = {
        "AGENTS.md": "# AGENTS.md\n\n## Hard Inference Guardrails (NEVER VIOLATE)\n\n" + "\n".join(f"- **{t}:** rule." for t in HARD_GUARDRAIL_CHECKS) + "\n",
        "Package.swift": (
            '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "DecisionKit", targets: [\n'
            '  .target(name: "DecisionContract", dependencies: [], path: "Sources/DecisionContract"),\n'
            '  .target(name: "ModelAdmission", dependencies: ["DecisionContract"], path: "Sources/ModelAdmission"),\n'
            '  .target(name: "BasalRuntime", dependencies: ["DecisionContract"], path: "Sources/BasalRuntime",\n'
            '          linkerSettings: [.linkedFramework("Metal", .when(platforms: [.macOS]))]),\n])\n'
        ),
        "Sources/DecisionContract/Core.swift": "public struct DecisionInput: Sendable { public let text: String }\n",
        "Sources/ModelAdmission/Admission.swift": "import DecisionContract\npublic struct AdmissionResult: Sendable { public let ok: Bool }\n",
        "Sources/ModelPreparation/Stamp.swift": (
            "public struct PreparationStamp: Sendable {\n"
            "    public let artifactDigest: String\n    public let artifactValidationVersion: Int\n"
            "    public let runtimeBinaryDigest: String\n    public let tokenizerDigest: String\n"
            "    public let nUbatch: Int\n}\n"
        ),
        "Sources/BasalRuntime/RuntimeSettings.swift": (
            "public struct RuntimeSettings: Sendable {\n"
            "    public let useExtraBufts: Bool = false\n    public let useMlock: Bool = false\n"
            "    public let sequencesPerDecode: Int = 1\n}\n"
        ),
        "contract/VERSION": "1\n",
        "contract/profiles.yaml": (
            "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n"
            "      use_extra_bufts: false\n      ggml_metal: false\n      n_rs_seq: 0\n"
        ),
        "scripts/build-ios.sh": "#!/bin/sh\ncmake -B build-ios -DGGML_METAL=OFF -DGGML_BLAS=ON\n",
    }
    for rel, content in files.items():
        target = path / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    _run_fixture_git(path, ["add", "-A"])
    _run_fixture_git(path, ["commit", "-m", "init fixture"])
    _run_fixture_git(path, ["update-ref", "refs/remotes/origin/main", "HEAD"])


def run_self_test(repo_root: Path) -> int:
    """A1: verify 1:1 AGENTS.md guardrail mapping against positive and negative disposable fixtures."""
    R.load_repo_libs(repo_root)
    errors: list[str] = []
    agents_titles = parse_agents_hard_guardrails(repo_root / "AGENTS.md")
    if agents_titles != list(HARD_GUARDRAIL_CHECKS.keys()):
        errors.append(
            f"A1: AGENTS.md Hard Inference Guardrails mismatch: agents={agents_titles!r} vs registered={list(HARD_GUARDRAIL_CHECKS.keys())!r}"
        )
    mutators: dict[str, list[tuple[str, str, str]]] = {
        "Zero Metal on iOS": [
            ("scripts/build-ios.sh", '#!/bin/sh\ncmake -DGGML_METAL="ON"\n', "PERF-08:"),
            ("scripts/build-ios.sh", "#!/bin/sh\nclang -framework Metal foo.c\n", "PERF-08:"),
            ("scripts/build-ios.sh", "#!/bin/sh\ncmake -DGGML_METAL_EMBED_LIBRARY=ON\n", "PERF-08:"),
            ("Sources/BasalRuntime/default.metallib", "MTLB", "PERF-08:"),
        ],
        "Always bump contract/VERSION": [
            ("contract/profiles.yaml", "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      use_extra_bufts: false\n", "MODEL-08:"),
            ("Sources/BasalRuntime/Renderer.swift", "public let x = 1\n", "MODEL-08:"),
        ],
        "Keep contract pure": [
            ("Sources/DecisionContract/Core.swift", "import Foundation\npublic struct X {}\n", "PURE-01:"),
            ("Sources/DecisionContract/Core.swift", "import Metal\npublic struct X {}\n", "PURE-01:"),
            ("Sources/DecisionContract/Core.swift", "public func now() -> Int { _ = Date(); return 0 }\n", "PURE-01:"),
            ("Sources/DecisionContract/Core.swift", "public func rnd() -> Int { Int.random(in: 0...1) }\n", "PURE-01:"),
            ("Sources/DecisionContract/Core.swift", "public func net() { _ = URLSession.shared }\n", "PURE-01:"),
        ],
        "Zero consumer coupling": [
            ("Sources/BasalRuntime/RuntimeSettings.swift", "// https://github.com/bajor/unpolar\n", "ADR-0052:"),
            ("Package.swift", '// .package(path: "../unpolar")\n', "ADR-0052:"),
        ],
        "Protect the 5-field PreparationStamp and MMAP": [
            ("Sources/ModelPreparation/Stamp.swift", "public struct PreparationStamp {\n    let osBuildVersion: String\n}\n", "MODEL-03:"),
            ("Sources/ModelPreparation/Stamp.swift", "public struct PreparationStamp {\n    let appBuildNumber: String\n}\n", "MODEL-03:"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public struct RuntimeSettings { public let useExtraBufts: Bool = true }\n", "PERF-08:"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public struct RuntimeSettings { public let useMlock: Bool = true }\n", "PERF-08:"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public struct RuntimeSettings { public let weightRepacking: Bool = true }\n", "PERF-08:"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "params.load_mode = LLAMA_LOAD_MODE_AUTO\n", "PERF-08:"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "let b = llama_batch_init(512, 0, 2)\n", "PERF-08:"),
        ],
        "Zero weights in git & zero HF uploads in R1": [
            ("scripts/publish.sh", "#!/bin/sh\nhf upload org/model pico.gguf\n", "ADR-0067:"),
            ("scripts/publish.sh", "#!/bin/sh\nhuggingface-cli upload org/model pico.gguf\n", "ADR-0067:"),
            ("scripts/publish.sh", "#!/bin/sh\ngit push https://huggingface.co/bajor/pico main\n", "ADR-0067:"),
            ("fixtures/model.gguf", "GGUF", "HYG-01:"),
        ],
        "Zero suppressions": [
            ("Sources/BasalRuntime/RuntimeSettings.swift", "// " + "swiftlint" + ":disable line_length\n", "LINT-01:"),
            ("scripts/check.py", "x = 1  # " + "type: ignore\n", "LINT-01:"),
            ("scripts/check.py", "x = 1  # " + "noqa\n", "LINT-01:"),
            ("scripts/push.sh", "#!/bin/sh\ngit push --" + "no-verify\n", "LINT-01:"),
        ],
    }
    with tempfile.TemporaryDirectory(prefix="verify-inference-selftest-") as tmp:
        clean_fx = Path(tmp) / "clean"
        _init_fixture_repo(clean_fx)
        for title, fn in HARD_GUARDRAIL_CHECKS.items():
            pos = fn(clean_fx)
            if pos.errors:
                errors.append(f"self-test positive FAILED for '{title}': {pos.errors}")
        for idx, (title, fn) in enumerate(HARD_GUARDRAIL_CHECKS.items()):
            for sub_idx, (rel, content, expected_prefix) in enumerate(mutators[title]):
                neg_fx = Path(tmp) / f"neg-{idx}-{sub_idx}"
                _init_fixture_repo(neg_fx)
                target = neg_fx / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content, encoding="utf-8")
                neg_errs = fn(neg_fx).errors
                if not any(err.startswith(expected_prefix) for err in neg_errs):
                    errors.append(f"self-test negative FAILED for '{title}' ({rel}): expected '{expected_prefix}', got {neg_errs}")
    status = "PASS" if not errors else "FAIL"
    print(f"[self-test] {status} (guardrails={len(HARD_GUARDRAIL_CHECKS)}, errors={len(errors)})")
    for err in errors:
        print(f"  ERROR: {err}")
    print(f"Overall: {status} (total_errors={len(errors)})")
    return 0 if not errors else 1


def write_evidence(evidence_dir: Path, repo_root: Path, results: dict[str, Any]) -> None:
    evidence_dir.mkdir(parents=True, exist_ok=True)
    head = R.run_cmd(["git", "rev-parse", "HEAD"], repo_root).stdout.strip() or "unknown"
    utc_tz = getattr(dt, "UTC", dt.timezone(dt.timedelta(0)))
    total_errors = sum(len(res.errors) for res in results.values())
    payload: dict[str, Any] = {
        "generated_at_utc": dt.datetime.now(utc_tz).isoformat(),
        "repo_root": str(repo_root),
        "repo_head": head,
        "total_errors": total_errors,
        "checks": {
            k: {"status": "OK" if not v.errors else "FAIL", "error_count": len(v.errors), "errors": v.errors, "notes": v.notes}
            for k, v in results.items()
        },
    }
    (evidence_dir / "report.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    md = [
        "# verify-inference-contract report", "",
        f"- Generated UTC: `{payload['generated_at_utc']}`",
        f"- Repo HEAD: `{head}`",
        f"- Overall: `{'PASS' if total_errors == 0 else 'FAIL'}` (`total_errors={total_errors}`)", "",
    ]
    for name, res in results.items():
        md.append(f"## {name}: {'OK' if not res.errors else 'FAIL'} ({len(res.errors)} errors)")
        md.extend(f"- Note: {n}" for n in res.notes)
        md.extend(f"- ERROR: {e}" for e in res.errors)
        md.append("")
    (evidence_dir / "summary.md").write_text("\n".join(md), encoding="utf-8")


def _run_suite(suite: str, repo_root: Path, base: str | None) -> Any:
    if suite == "doctor":
        return check_doctor(repo_root)
    if suite == "contract-version":
        return check_contract_version(repo_root, base=base)
    if suite == "ios-no-metal":
        return check_ios_no_metal(repo_root)
    if suite == "purity":
        return check_purity(repo_root)
    if suite == "envelope":
        return check_envelope(repo_root)
    return check_isolation(repo_root, base=base)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command", nargs="?",
        choices=("doctor", "contract-version", "ios-no-metal", "purity", "envelope", "isolation", "all"),
        help="Verification check to run (omit only with --self-test)",
    )
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[4], help="Repository root")
    parser.add_argument("--base", default=None, help="Base git ref for contract-version diff (default: origin/main)")
    parser.add_argument("--evidence-dir", type=Path, default=None, help="Directory for report.json and summary.md")
    parser.add_argument("--self-test", action="store_true", help="Verify 1:1 AGENTS.md guardrail mapping")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    repo_root = args.repo_root.resolve()
    if args.self_test:
        return run_self_test(repo_root)
    if args.command is None:
        parser.error("a command is required unless --self-test is passed")
    suites = ("doctor", "contract-version", "ios-no-metal", "purity", "envelope", "isolation") if args.command == "all" else (args.command,)
    results: dict[str, Any] = {}
    for suite in suites:
        res = _run_suite(suite, repo_root, base=args.base)
        results[suite] = res
        print(f"[{suite}] {'OK' if not res.errors else 'FAIL'} (errors={len(res.errors)})")
        for note in res.notes:
            print(f"  NOTE: {note}")
        for err in res.errors:
            print(f"  ERROR: {err}")
    if args.evidence_dir is not None:
        write_evidence(args.evidence_dir.resolve(), repo_root, results)
    total = sum(len(res.errors) for res in results.values())
    print(f"Overall: {'PASS' if total == 0 else 'FAIL'} (total_errors={total})")
    return 0 if total == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
