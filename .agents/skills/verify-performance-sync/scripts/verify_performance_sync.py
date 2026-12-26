#!/usr/bin/env python3
"""Verify that ../unpolar-performance is in sync with github.com/bajor/unpolar-inference."""

from __future__ import annotations

import argparse
import datetime as dt
import fnmatch
import importlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path, PurePosixPath
from typing import Any, NamedTuple

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)
from sync_manifest import (
    check_manifest_links,
    format_unsynced_error,
    is_arch_watched_path,
)

REPO_KEY = "unpolar-inference"
PERF_WATCHED_PATHS: tuple[str, ...] = (
    "contract/profiles.yaml",
    "contract/VERSION",
    "bench/",
    "docs/measurements/",
    "licenses.yaml",
)
INITIALIZED_PERF_MARKERS: tuple[str, ...] = (
    "contract/profiles.yaml",
    "contract/VERSION",
    "docs/measurements",
)
EXCLUDED_PREFIXES: tuple[str, ...] = ("Sources/", "Tests/", "tools/tests/", ".agents/", ".claude/")
LLAMA_ALWAYS_FLAG_SUFFIXES: frozenset[str] = frozenset({".cmake", ".xcconfig", ".pin"})
LLAMA_CONFIG_SCRIPT_SUFFIXES: frozenset[str] = frozenset({".sh", ".json", ".yaml", ".yml", ".lock"})
LLAMA_PIN_NAME_TOKENS: tuple[str, ...] = ("pin", "flag", "build", "xcframework", "version")

INFERENCE_FILE_LINK_RE = re.compile(
    r"https://github\.com/bajor/unpolar-inference/(?:blob|tree)/main/([^\"#?\s<>]+)"
)
LEGACY_FORGE_PREFIX = "https://entire.com/" + "et/" + "unpolar/"
LEGACY_LINK_RE = re.compile(re.escape(LEGACY_FORGE_PREFIX), re.IGNORECASE)
EXTERNAL_URL_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*://")

SCRUBBED_GIT_ENV_VARS: tuple[str, ...] = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)


class SyncState(NamedTuple):
    """Cached change-detection result relative to `source_commits["unpolar-inference"]`."""

    src_commit: str | None
    watched_hits: list[str]
    errors: list[str]
    initialized: bool


def sanitized_subprocess_env(base_env: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    for var in SCRUBBED_GIT_ENV_VARS:
        env.pop(var, None)
    return env


def run_cmd(cmd: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd),
        env=sanitized_subprocess_env(),
        capture_output=True,
        text=True,
        check=False,
    )


def _normalize_rel_path(value: str) -> str:
    norm = value
    while norm.startswith("./"):
        norm = norm[2:]
    return norm.lstrip("/")


def _is_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def _is_number(val: Any) -> bool:
    return isinstance(val, (int, float)) and not isinstance(val, bool)


def _has_pyyaml() -> bool:
    return importlib.util.find_spec("yaml") is not None


def load_yaml_text(raw: str, label: str) -> Any:
    """Parse YAML using PyYAML when installed, falling back to `ruby -ryaml`."""
    if _has_pyyaml():
        yaml_mod = importlib.import_module("yaml")
        try:
            return yaml_mod.safe_load(raw)
        except Exception as exc:
            raise RuntimeError(f"YAML parse error in {label}: {exc}") from exc
    try:
        proc = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                "puts JSON.generate(YAML.safe_load(STDIN.read, aliases: true))",
            ],
            input=raw,
            env=sanitized_subprocess_env(),
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        raise RuntimeError(
            f"YAML parse error in {label}: failed to execute `ruby` ({exc}); install PyYAML or ruby"
        ) from exc
    if proc.returncode != 0:
        raise RuntimeError(f"YAML parse error in {label}: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def load_yaml(path: Path) -> Any:
    return load_yaml_text(raw=path.read_text(encoding="utf-8"), label=str(path))


def format_num_variants(val: int) -> tuple[str, ...]:
    s = str(val)
    if val >= 1000 and len(s) == 4:
        return (s, f"{s[0]}&#8239;{s[1:]}", f"{s[0]} {s[1:]}", f"{s[0]},{s[1:]}")
    return (s,)


def load_json_object(path: Path) -> dict[str, Any]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise TypeError("expected a JSON object")
    return data


def _validate_source_commits(source_commits: Any, meta_path: Path) -> list[str]:
    if source_commits is None:
        return []
    if not isinstance(source_commits, dict):
        return [f"{meta_path}: `source_commits` must be a JSON object"]
    raw_sha = source_commits.get(REPO_KEY)
    if raw_sha is None:
        return []
    if not isinstance(raw_sha, str) or not raw_sha.strip():
        return [f'{meta_path}: `source_commits["{REPO_KEY}"]` must be a non-empty string']
    return []


def _validate_meta_schema(meta: dict[str, Any], meta_path: Path) -> list[str]:
    errors: list[str] = []
    if not isinstance(meta.get("source_commit"), str) or not meta["source_commit"].strip():
        errors.append(f"{meta_path}: missing non-empty `source_commit`")
    if not isinstance(meta.get("as_of"), str) or not meta["as_of"].strip():
        errors.append(f"{meta_path}: missing non-empty `as_of`")
    errors.extend(_validate_source_commits(meta.get("source_commits"), meta_path))
    return errors


def _validate_progress_schema(perf_root: Path) -> tuple[dict[str, Any] | None, list[str]]:
    progress_path = perf_root / "data" / "progress.json"
    if not progress_path.exists():
        return None, [f"{progress_path}: missing required unpolar-performance file"]
    try:
        progress = load_json_object(progress_path)
    except (json.JSONDecodeError, TypeError, ValueError, OSError) as exc:
        return None, [f"{progress_path}: invalid JSON: {exc}"]
    steps = progress.get("steps")
    if not isinstance(steps, list):
        return None, [f"{progress_path}: `steps` must be a JSON array"]
    return progress, []


def _check_yaml_runtime(repo_root: Path) -> str | None:
    if _has_pyyaml():
        return None
    if shutil.which("ruby") is None:
        return "missing YAML parser: install PyYAML or ensure `ruby -ryaml` is on PATH"
    proc = run_cmd(cmd=["ruby", "-ryaml", "-e", "puts :ok"], cwd=repo_root)
    return None if proc.returncode == 0 else f"`ruby -ryaml` failed: {proc.stderr.strip()}"


def _check_perf_checkout(perf_root: Path) -> list[str]:
    if not perf_root.exists():
        return [
            (
                f"unpolar-performance checkout not found at `{perf_root}` "
                "(set --perf-root or UNPOLAR_PERFORMANCE_REPO)"
            )
        ]
    required = (
        "data/meta.json",
        "data/progress.json",
        "data/charts.json",
        "scripts/build.py",
        "scripts/check_site.py",
        "Makefile",
    )
    errors = [
        f"{perf_root / rel}: missing required unpolar-performance file"
        for rel in required
        if not (perf_root / rel).exists()
    ]
    meta_path = perf_root / "data" / "meta.json"
    if meta_path.exists():
        try:
            errors.extend(_validate_meta_schema(load_json_object(meta_path), meta_path))
        except (json.JSONDecodeError, TypeError, ValueError, OSError) as exc:
            errors.append(f"{meta_path}: invalid JSON: {exc}")
    if (perf_root / "data" / "progress.json").exists():
        _, prog_errors = _validate_progress_schema(perf_root)
        errors.extend(prog_errors)
    charts_path = perf_root / "data" / "charts.json"
    if charts_path.exists():
        try:
            load_json_object(charts_path)
        except (json.JSONDecodeError, TypeError, ValueError, OSError) as exc:
            errors.append(f"{charts_path}: invalid JSON: {exc}")
    return errors


def check_doctor(repo_root: Path, perf_root: Path) -> list[str]:
    errors = [
        f"missing required executable `{tool}` on PATH"
        for tool in ("python3", "git", "make")
        if shutil.which(tool) is None
    ]
    yaml_err = _check_yaml_runtime(repo_root=repo_root)
    if yaml_err:
        errors.append(yaml_err)
    if not (repo_root / ".git").exists():
        errors.append(f"repo root `{repo_root}` is not a git repository")
    errors.extend(_check_perf_checkout(perf_root=perf_root))
    return errors


def current_branch_name(repo_root: Path) -> str:
    proc = run_cmd(cmd=["git", "symbolic-ref", "--short", "HEAD"], cwd=repo_root)
    return proc.stdout.strip() if proc.returncode == 0 and proc.stdout.strip() else "HEAD"


def _pattern_matches(norm: str, pattern: str) -> bool:
    if pattern.endswith("/"):
        return norm.startswith(pattern)
    if "*" in pattern or "?" in pattern:
        return fnmatch.fnmatchcase(norm, pattern)
    return norm == pattern


def _is_excluded_path(norm: str) -> bool:
    return norm.startswith(EXCLUDED_PREFIXES)


def _is_llama_pin_or_flags_path(norm: str) -> bool:
    if norm.startswith("docs/"):
        return False
    posix = PurePosixPath(norm)
    name_lower = posix.name.lower()
    if "llama" not in name_lower:
        return False
    suffix = posix.suffix.lower()
    if suffix in LLAMA_ALWAYS_FLAG_SUFFIXES:
        return True
    return suffix in LLAMA_CONFIG_SCRIPT_SUFFIXES and any(
        token in name_lower for token in LLAMA_PIN_NAME_TOKENS
    )


def _read_git_text(repo_root: Path, ref: str, rel_path: str) -> str | None:
    proc = run_cmd(cmd=["git", "show", f"{ref}:{rel_path}"], cwd=repo_root)
    return proc.stdout if proc.returncode == 0 else None


def _read_worktree_text(repo_root: Path, rel_path: str) -> str | None:
    target = repo_root / rel_path
    return target.read_text(encoding="utf-8", errors="replace") if target.is_file() else None


def _extract_llama_license_entry(raw: str | None) -> str:
    if raw is None:
        return ""
    try:
        parsed = load_yaml_text(raw=raw, label="licenses.yaml")
    except RuntimeError:
        return f"unparseable:{raw}"
    if not isinstance(parsed, dict):
        return f"non-object:{raw}"
    inputs = parsed.get("inputs")
    if not isinstance(inputs, list):
        return ""
    for item in inputs:
        if isinstance(item, dict) and item.get("id") == "llama-cpp":
            return json.dumps(item, sort_keys=True)
    return ""


def _llama_license_pin_changed(repo_root: Path, base_ref: str | None) -> bool:
    base_raw = _read_git_text(repo_root=repo_root, ref=base_ref or "HEAD", rel_path="licenses.yaml")
    cur_raw = _read_worktree_text(repo_root=repo_root, rel_path="licenses.yaml")
    return _extract_llama_license_entry(base_raw) != _extract_llama_license_entry(cur_raw)


def _is_watched_change(repo_root: Path, norm: str, diff_base: str | None) -> bool:
    if _is_excluded_path(norm):
        return False
    if norm == "licenses.yaml":
        return _llama_license_pin_changed(repo_root=repo_root, base_ref=diff_base)
    if any(_pattern_matches(norm=norm, pattern=pattern) for pattern in PERF_WATCHED_PATHS):
        return True
    return is_arch_watched_path(norm) or _is_llama_pin_or_flags_path(norm)


def _verify_commit_ancestry(repo_root: Path, src_commit: str, meta_path: Path) -> list[str]:
    verify_rev = run_cmd(cmd=["git", "rev-parse", "--verify", f"{src_commit}^{{commit}}"], cwd=repo_root)
    if verify_rev.returncode != 0:
        return [
            (
                f'`source_commits["{REPO_KEY}"]` (`{src_commit}`) from `{meta_path}` does not resolve '
                f"in `{repo_root}`: {verify_rev.stderr.strip()}"
            )
        ]
    anc = run_cmd(cmd=["git", "merge-base", "--is-ancestor", src_commit, "HEAD"], cwd=repo_root)
    if anc.returncode != 0:
        return [
            (
                f'`source_commits["{REPO_KEY}"]` (`{src_commit}`) from `{meta_path}` is not an ancestor '
                f"of `HEAD` in `{repo_root}`; sync or rebase before verifying performance parity"
            )
        ]
    return []


def _resolve_sync_base(repo_root: Path, perf_root: Path) -> tuple[str | None, list[str]]:
    meta_path = perf_root / "data" / "meta.json"
    if not meta_path.exists():
        return None, [f"missing `{meta_path}` (run doctor first)"]
    try:
        meta = load_json_object(meta_path)
    except (json.JSONDecodeError, TypeError, ValueError, OSError) as exc:
        return None, [f"{meta_path}: invalid JSON: {exc}"]
    schema_errors = _validate_source_commits(meta.get("source_commits"), meta_path)
    if schema_errors:
        return None, schema_errors
    source_commits = meta.get("source_commits")
    raw_sha = source_commits.get(REPO_KEY) if isinstance(source_commits, dict) else None
    if not isinstance(raw_sha, str) or not raw_sha.strip():
        return None, []
    src_commit = raw_sha.strip()
    return src_commit, _verify_commit_ancestry(repo_root, src_commit, meta_path)


def _resolve_unseeded_diff_base(repo_root: Path) -> str | None:
    """Use `origin/main` as an optional unpushed-diff base only when reachable and an ancestor."""
    verify = run_cmd(cmd=["git", "rev-parse", "--verify", "origin/main^{commit}"], cwd=repo_root)
    if verify.returncode != 0:
        return None
    anc = run_cmd(cmd=["git", "merge-base", "--is-ancestor", "origin/main", "HEAD"], cwd=repo_root)
    return "origin/main" if anc.returncode == 0 else None


def _parse_porcelain_z(stdout: str) -> set[str]:
    changed: set[str] = set()
    tokens = stdout.split("\0")
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        idx += 1
        if len(tok) < 4:
            continue
        changed.add(tok[3:])
        is_rename_or_copy = tok[0] in ("R", "C") or tok[1] in ("R", "C")
        if is_rename_or_copy and idx < len(tokens):
            if tokens[idx]:
                changed.add(tokens[idx])
            idx += 1
    return changed


def _collect_changed_paths(repo_root: Path, diff_base: str | None) -> tuple[set[str], list[str]]:
    changed: set[str] = set()
    if diff_base is not None:
        diff_proc = run_cmd(
            cmd=["git", "diff", "--name-only", "--no-renames", "-z", f"{diff_base}..HEAD"],
            cwd=repo_root,
        )
        if diff_proc.returncode != 0:
            return changed, [f"git diff {diff_base}..HEAD failed: {diff_proc.stderr.strip()}"]
        changed.update(p for p in diff_proc.stdout.split("\0") if p)
    status_proc = run_cmd(cmd=["git", "status", "--porcelain", "-uall", "-z"], cwd=repo_root)
    if status_proc.returncode != 0:
        return changed, [f"git status --porcelain failed: {status_proc.stderr.strip()}"]
    changed.update(_parse_porcelain_z(stdout=status_proc.stdout))
    return changed, []


def _has_initialized_perf_files(repo_root: Path) -> bool:
    return any((repo_root / marker).exists() for marker in INITIALIZED_PERF_MARKERS)


def detect_watched_changes(repo_root: Path, perf_root: Path) -> SyncState:
    """Detect watched inference performance edits relative to `source_commits["unpolar-inference"]`."""
    initialized = _has_initialized_perf_files(repo_root=repo_root)
    src_commit, base_errors = _resolve_sync_base(repo_root=repo_root, perf_root=perf_root)
    if base_errors:
        return SyncState(src_commit=src_commit, watched_hits=[], errors=base_errors, initialized=initialized)
    diff_base = src_commit if src_commit is not None else _resolve_unseeded_diff_base(repo_root=repo_root)
    changed, diff_errors = _collect_changed_paths(repo_root=repo_root, diff_base=diff_base)
    if diff_errors:
        return SyncState(src_commit=src_commit, watched_hits=[], errors=diff_errors, initialized=initialized)
    watched_hits = [
        norm
        for norm in sorted({_normalize_rel_path(p) for p in changed})
        if _is_watched_change(repo_root=repo_root, norm=norm, diff_base=diff_base)
    ]
    return SyncState(src_commit=src_commit, watched_hits=watched_hits, errors=[], initialized=initialized)


def _format_unsynced_error(perf_root: Path, baseline_label: str, hits: list[str]) -> str:
    return format_unsynced_error(perf_root=perf_root, repo_key=REPO_KEY, baseline_label=baseline_label, hits=hits)


def check_detect(
    perf_root: Path,
    sync_state: SyncState,
    feature_branch: bool = False,
    branch_name: str = "main",
) -> list[str]:
    if sync_state.errors:
        return sync_state.errors
    baseline_label = sync_state.src_commit or f'unseeded `source_commits["{REPO_KEY}"]`'
    if sync_state.watched_hits:
        if feature_branch:
            print(
                f"[detect] INFO: feature branch '{branch_name}' has {len(sync_state.watched_hits)} "
                f"watched change(s) relative to {baseline_label} — deferring detect gate until "
                "post-merge on main; run refresh-limits after merge"
            )
            return []
        return [_format_unsynced_error(perf_root, baseline_label, sync_state.watched_hits)]
    if sync_state.src_commit is None:
        note = (
            "not-yet-initialized (no contract/profiles.yaml, contract/VERSION, or "
            f'docs/measurements/ yet; source_commits["{REPO_KEY}"] not seeded)'
            if not sync_state.initialized
            else f'source_commits["{REPO_KEY}"] not yet seeded in data/meta.json; '
            "falling back to contract/profiles.yaml and data/progress.json parity check"
        )
        print(f"[detect] INFO: {note}")
    return []


def check_links(
    repo_root: Path,
    perf_root: Path,
    feature_branch: bool = False,
    branch_name: str = "main",
) -> list[str]:
    if feature_branch:
        print(f"[links] INFO: feature branch '{branch_name}' — deferring link check until post-merge on main")
        return []
    src_dir = perf_root / "src"
    if not src_dir.exists():
        return [f"missing `{src_dir}`"]
    errors: list[str] = []
    for html_path in sorted(src_dir.glob("*.html")):
        text = html_path.read_text(encoding="utf-8")
        if LEGACY_LINK_RE.search(text):
            errors.append(
                f"{perf_root.name}/src/{html_path.name}: forbidden legacy "
                f"`{LEGACY_FORGE_PREFIX}` link (ADR-0070)"
            )
        for match in INFERENCE_FILE_LINK_RE.finditer(text):
            rel_target = match.group(1)
            if not (repo_root / rel_target).exists():
                errors.append(
                    f"{perf_root.name}/src/{html_path.name}: broken unpolar-inference file link `{rel_target}`"
                )
    errors.extend(check_manifest_links(repo_root=repo_root, perf_root=perf_root, repo_key=REPO_KEY))
    return errors


def _extract_cite_strings(value: Any) -> list[str]:
    if isinstance(value, str) and value.strip():
        return [value.strip()]
    if isinstance(value, list):
        return [item.strip() for item in value if isinstance(item, str) and item.strip()]
    return []


def _collect_citations(node: Any) -> list[str]:
    if isinstance(node, list):
        return [cite for item in node for cite in _collect_citations(item)]
    if not isinstance(node, dict):
        return []
    found: list[str] = []
    for key, value in node.items():
        if key in ("cites", "measurement"):
            found.extend(_extract_cite_strings(value))
        else:
            found.extend(_collect_citations(value))
    return found


def _check_profile_citations(repo_root: Path, profiles_doc: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    for raw_cite in sorted(set(_collect_citations(profiles_doc))):
        if EXTERNAL_URL_RE.match(raw_cite):
            continue
        rel_part = raw_cite.split("#", 1)[0].strip()
        if rel_part and not (repo_root / rel_part).exists():
            errors.append(
                f"contract/profiles.yaml: broken measurement citation `{raw_cite}` "
                f"(file `{rel_part}` not found; run refresh-limits / update docs/measurements/)"
            )
    return errors


def _check_progress_records(repo_root: Path, perf_root: Path, progress: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    steps = progress.get("steps", [])
    for idx, step in enumerate(steps):
        if not isinstance(step, dict):
            errors.append(f"{perf_root.name}/data/progress.json: step[{idx}] must be a JSON object")
            continue
        raw_rec = step.get("record")
        if raw_rec is None:
            continue
        if not isinstance(raw_rec, str) or not raw_rec.strip():
            errors.append(f"{perf_root.name}/data/progress.json: step `{step.get('id', idx)}` has invalid `record`")
            continue
        clean_rec = raw_rec.strip().split("#", 1)[0].split("?", 1)[0]
        match = INFERENCE_FILE_LINK_RE.fullmatch(clean_rec)
        if match is None:
            continue
        rel_part = match.group(1)
        if not (repo_root / rel_part).exists():
            errors.append(
                f"{perf_root.name}/data/progress.json: step `{step.get('id', idx)}` cites missing "
                f"record `{rel_part}` in `{REPO_KEY}` (update data/progress.json via refresh-limits)"
            )
    return errors


def _chart_dict_list(
    charts_data: dict[str, Any],
    perf_name: str,
    section: str,
    field: str,
) -> tuple[list[dict[str, Any]], list[str]]:
    sec = charts_data.get(section)
    if not isinstance(sec, dict):
        return [], [f"{perf_name}/data/charts.json: `{section}` must be a JSON object"]
    items = sec.get(field)
    if not isinstance(items, list) or not all(isinstance(item, dict) for item in items):
        return [], [f"{perf_name}/data/charts.json: `{section}.{field}` must be an array of objects"]
    return items, []


def _find_chart_row_limit(rows: list[dict[str, Any]], token: str) -> Any:
    for row in rows:
        if token in str(row.get("title", "")):
            limit = row.get("limit")
            return limit.get("value") if isinstance(limit, dict) else None
    return None


def _check_model_artifact_caps(
    profiles: dict[str, Any],
    perf_name: str,
    charts_data: dict[str, Any],
    model_corpus: str,
) -> list[str]:
    model_rows, errors = _chart_dict_list(charts_data, perf_name, "model-file", "rows")
    if errors:
        return errors
    checks = (
        ("ios-decision", "iOS", "iOS model artifact cap"),
        ("macos-decision", "Mac", "macOS model artifact cap"),
    )
    for prof_key, row_token, label in checks:
        prof = profiles.get(prof_key)
        if not isinstance(prof, dict):
            errors.append(f"contract/profiles.yaml: missing `{prof_key}` profile")
            continue
        expected = prof.get("model_artifact_mib")
        if not _is_int(expected):
            errors.append(f"contract/profiles.yaml: `{prof_key}.model_artifact_mib` must be an integer")
            continue
        actual = _find_chart_row_limit(rows=model_rows, token=row_token)
        if actual != expected:
            errors.append(
                f"{perf_name}/data/charts.json: {label} mismatch "
                f"(expected `{expected}` MiB from contract/profiles.yaml, got `{actual}`; run refresh-limits)"
            )
        if not any(v in model_corpus for v in format_num_variants(expected)):
            errors.append(
                f"{perf_name}/src: missing {label} `{expected}` MiB from contract/profiles.yaml "
                "(run refresh-limits)"
            )
    return errors


def _check_runtime_version_parity(
    profiles: dict[str, Any],
    perf_name: str,
    progress_text: str,
    src_corpus: str,
) -> list[str]:
    errors: list[str] = []
    versions: set[str] = set()
    for prof_key in ("ios-decision", "macos-decision"):
        prof = profiles.get(prof_key)
        env = prof.get("envelope") if isinstance(prof, dict) else None
        ver = env.get("runtime_version") if isinstance(env, dict) else None
        if isinstance(ver, str) and ver.strip():
            versions.add(ver.strip())
    for ver in sorted(versions):
        if ver not in progress_text:
            errors.append(
                f"{perf_name}/data/progress.json: missing runtime_version `{ver}` from "
                "contract/profiles.yaml (update data/progress.json via refresh-limits)"
            )
        if ver not in src_corpus:
            errors.append(
                f"{perf_name}/src: missing runtime_version `{ver}` from contract/profiles.yaml "
                "(run refresh-limits)"
            )
    return errors


def _extract_engine_bound_mib(prof: dict[str, Any]) -> float | None:
    peak = prof.get("engine_peak_mib")
    if isinstance(peak, dict):
        if _is_number(peak.get("value")):
            return float(peak["value"])
        if _is_number(peak.get("ledger_sum_mib")):
            return float(peak["ledger_sum_mib"])
    if _is_number(peak):
        return float(peak)
    return None


def _check_engine_peak_bounds(
    profiles: dict[str, Any],
    perf_name: str,
    charts_data: dict[str, Any],
) -> list[str]:
    mem_rows, errors = _chart_dict_list(charts_data, perf_name, "mem-budgets", "rows")
    if errors:
        return errors
    bound_checks = (
        ("ios-decision", "iPad Air M3", "iOS engine peak bound"),
        ("macos-decision", "Mac M4", "macOS engine peak bound"),
    )
    for prof_key, row_token, label in bound_checks:
        prof = profiles.get(prof_key)
        if not isinstance(prof, dict):
            continue
        bound = _extract_engine_bound_mib(prof)
        if bound is None:
            continue
        published_cap = _find_chart_row_limit(rows=mem_rows, token=row_token)
        if not _is_number(published_cap):
            errors.append(
                f"{perf_name}/data/charts.json: mem-budgets row `{row_token}` missing or non-numeric cap "
                "(run refresh-limits)"
            )
            continue
        if bound > float(published_cap):
            errors.append(
                f"{perf_name}/data/charts.json: {label} `{bound}` MiB in contract/profiles.yaml "
                f"exceeds published floor cap `{published_cap}` MiB (run refresh-limits / update data/progress.json)"
            )
    return errors


def _extract_ios_n_ctx(profiles: dict[str, Any]) -> int | None:
    ios_prof = profiles.get("ios-decision")
    env = ios_prof.get("envelope") if isinstance(ios_prof, dict) else None
    if not isinstance(env, dict):
        return None
    n_ctx_node = env.get("n_ctx")
    n_ctx = n_ctx_node.get("value") if isinstance(n_ctx_node, dict) else n_ctx_node
    if _is_int(n_ctx):
        return int(n_ctx)
    feas = env.get("feasibility")
    feas_ctx = feas.get("n_ctx") if isinstance(feas, dict) else None
    return int(feas_ctx) if _is_int(feas_ctx) else None


def _check_ios_n_ctx_parity(
    profiles: dict[str, Any],
    perf_name: str,
    charts_data: dict[str, Any],
) -> list[str]:
    n_ctx = _extract_ios_n_ctx(profiles)
    if n_ctx is None:
        return []
    marks, errors = _chart_dict_list(charts_data, perf_name, "context-split", "marks")
    if errors:
        return errors
    mark_vals = {m.get("value") for m in marks}
    if n_ctx in mark_vals:
        return []
    return [
        (
            f"{perf_name}/data/charts.json: context-split missing ios-decision n_ctx `{n_ctx}` "
            "from contract/profiles.yaml (run refresh-limits)"
        )
    ]


def _load_perf_parity_inputs(perf_root: Path) -> tuple[dict[str, str], dict[str, Any], list[str]]:
    rel_paths = ("src/model.html", "src/mapa.html", "data/charts.json", "data/progress.json")
    missing = [perf_root / rel for rel in rel_paths if not (perf_root / rel).exists()]
    if missing:
        return {}, {}, [f"missing `{p}` (run doctor first or verify UNPOLAR_PERFORMANCE_REPO)" for p in missing]
    texts = {rel: (perf_root / rel).read_text(encoding="utf-8") for rel in rel_paths}
    texts["all_src"] = "\n".join(p.read_text(encoding="utf-8") for p in sorted((perf_root / "src").glob("*.html")))
    charts_path = perf_root / "data" / "charts.json"
    try:
        charts_data = load_json_object(charts_path)
    except (json.JSONDecodeError, TypeError, ValueError, OSError) as exc:
        return {}, {}, [f"{charts_path}: invalid JSON: {exc}"]
    return texts, charts_data, []


def check_parity(
    repo_root: Path,
    perf_root: Path,
    feature_branch: bool = False,
    branch_name: str = "main",
) -> list[str]:
    if feature_branch:
        print(
            f"[parity] INFO: feature branch '{branch_name}' — "
            "deferring unmerged-branch parity check until post-merge on main"
        )
        return []
    progress, prog_errors = _validate_progress_schema(perf_root)
    if prog_errors or progress is None:
        return prog_errors
    errors = _check_progress_records(repo_root=repo_root, perf_root=perf_root, progress=progress)

    profiles_path = repo_root / "contract" / "profiles.yaml"
    if not profiles_path.exists():
        print("[parity] INFO: not-yet-initialized (contract/profiles.yaml not created yet; skipping engine cap parity)")
        return errors
    try:
        profiles_doc = load_yaml(path=profiles_path)
    except RuntimeError as exc:
        return [*errors, str(exc)]
    if not isinstance(profiles_doc, dict) or not isinstance(profiles_doc.get("profiles"), dict):
        return [*errors, "contract/profiles.yaml: expected a YAML mapping with a `profiles` mapping"]

    texts, charts_data, missing_errors = _load_perf_parity_inputs(perf_root=perf_root)
    if missing_errors:
        return [*errors, *missing_errors]

    profiles: dict[str, Any] = profiles_doc["profiles"]
    model_corpus = f"{texts['src/model.html']}\n{texts['src/mapa.html']}"
    return [
        *errors,
        *_check_profile_citations(repo_root=repo_root, profiles_doc=profiles_doc),
        *_check_model_artifact_caps(
            profiles=profiles,
            perf_name=perf_root.name,
            charts_data=charts_data,
            model_corpus=model_corpus,
        ),
        *_check_runtime_version_parity(
            profiles=profiles,
            perf_name=perf_root.name,
            progress_text=texts["data/progress.json"],
            src_corpus=texts["all_src"],
        ),
        *_check_engine_peak_bounds(profiles=profiles, perf_name=perf_root.name, charts_data=charts_data),
        *_check_ios_n_ctx_parity(profiles=profiles, perf_name=perf_root.name, charts_data=charts_data),
    ]


def _check_perf_ahead(perf_root: Path, feature_branch: bool) -> list[str]:
    ahead = run_cmd(cmd=["git", "rev-list", "--count", "origin/main..HEAD"], cwd=perf_root)
    if ahead.returncode != 0:
        ahead = run_cmd(cmd=["git", "rev-list", "--count", "@{u}..HEAD"], cwd=perf_root)
    if ahead.returncode != 0:
        print(f"[site] WARN: `{perf_root}` has no `origin/main` or upstream tracking ref; skipping unpushed commit check")
        return []
    try:
        count = int(ahead.stdout.strip())
    except ValueError:
        return []
    if count <= 0:
        return []
    msg = f"`{perf_root}` has {count} unpushed commit(s) ahead of upstream"
    if feature_branch:
        print(f"[site] INFO: {msg}")
        return []
    return [msg]


def _check_perf_dirty(perf_root: Path, feature_branch: bool) -> list[str]:
    st = run_cmd(cmd=["git", "status", "--porcelain"], cwd=perf_root)
    if st.returncode != 0:
        return [f"`git status` in `{perf_root}` failed: {st.stderr.strip()}"]
    if not st.stdout.strip():
        return []
    dirty = ", ".join(line.strip() for line in st.stdout.splitlines()[:8])
    msg = f"`{perf_root}` working tree is dirty: {dirty}"
    if feature_branch:
        print(f"[site] WARN: {msg}")
        return []
    return [msg]


def check_site(perf_root: Path, feature_branch: bool = False) -> list[str]:
    if not perf_root.exists():
        return [f"missing `{perf_root}` (run doctor first)"]
    errors: list[str] = []
    mk = run_cmd(cmd=["make", "check"], cwd=perf_root)
    if mk.returncode != 0:
        msg = (mk.stdout + "\n" + mk.stderr).strip()
        errors.append(f"`make check` in `{perf_root}` failed (exit {mk.returncode}): {msg}")
    errors.extend(_check_perf_dirty(perf_root=perf_root, feature_branch=feature_branch))
    errors.extend(_check_perf_ahead(perf_root=perf_root, feature_branch=feature_branch))
    return errors


def _format_evidence_markdown(payload: dict[str, Any], results: dict[str, list[str]]) -> str:
    lines = [
        "# verify-performance-sync evidence (unpolar-inference)",
        "",
        f"- Inference HEAD: `{payload['repo_head']}`",
        f"- Performance HEAD: `{payload['perf_head']}`",
        f"- Generated UTC: `{payload['generated_at_utc']}`",
        f"- Total errors: `{payload['total_errors']}`",
        "",
    ]
    for name, errs in results.items():
        lines.append(f"- `{name}`: **{'OK' if not errs else 'FAIL'}** ({len(errs)} errors)")
        lines.extend(f"  - {err}" for err in errs)
    return "\n".join(lines) + "\n"


def write_evidence(
    evidence_dir: Path,
    repo_root: Path,
    perf_root: Path,
    results: dict[str, list[str]],
) -> None:
    evidence_dir.mkdir(parents=True, exist_ok=True)
    head = run_cmd(cmd=["git", "rev-parse", "--short", "HEAD"], cwd=repo_root).stdout.strip()
    perf_head = (
        run_cmd(cmd=["git", "rev-parse", "--short", "HEAD"], cwd=perf_root).stdout.strip()
        if perf_root.exists()
        else "missing"
    )
    utc_tz = getattr(dt, "UTC", dt.timezone(dt.timedelta(0)))
    payload: dict[str, Any] = {
        "generated_at_utc": dt.datetime.now(utc_tz).isoformat(),
        "repo_root": str(repo_root),
        "repo_head": head,
        "perf_root": str(perf_root),
        "perf_head": perf_head,
        "total_errors": sum(len(v) for v in results.values()),
        "checks": {
            k: {"status": "OK" if not v else "FAIL", "error_count": len(v), "errors": v}
            for k, v in results.items()
        },
    }
    (evidence_dir / "report.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    (evidence_dir / "summary.md").write_text(
        _format_evidence_markdown(payload=payload, results=results), encoding="utf-8"
    )


def resolve_default_perf_root(repo_root: Path) -> Path:
    sibling = (repo_root.parent / "unpolar-performance").resolve()
    if sibling.exists():
        return sibling
    common_proc = run_cmd(cmd=["git", "rev-parse", "--git-common-dir"], cwd=repo_root)
    if common_proc.returncode == 0 and common_proc.stdout.strip():
        common_dir = Path(common_proc.stdout.strip())
        resolved_common = common_dir.resolve() if common_dir.is_absolute() else (repo_root / common_dir).resolve()
        worktree_sibling = (resolved_common.parent.parent / "unpolar-performance").resolve()
        if worktree_sibling.exists():
            return worktree_sibling
    return sibling


def _resolve_perf_root(repo_root: Path, perf_root_arg: Path | None) -> Path:
    if perf_root_arg is not None:
        return perf_root_arg.resolve()
    env_override = os.environ.get("UNPOLAR_PERFORMANCE_REPO")
    if env_override:
        return Path(env_override).expanduser().resolve()
    return resolve_default_perf_root(repo_root=repo_root)


def _run_suite(
    suite: str,
    repo_root: Path,
    perf_root: Path,
    feature_branch: bool,
    branch_name: str,
) -> list[str]:
    if suite == "doctor":
        return check_doctor(repo_root=repo_root, perf_root=perf_root)
    if suite == "detect":
        sync_state = detect_watched_changes(repo_root=repo_root, perf_root=perf_root)
        return check_detect(perf_root, sync_state, feature_branch=feature_branch, branch_name=branch_name)
    if suite == "links":
        return check_links(repo_root, perf_root, feature_branch=feature_branch, branch_name=branch_name)
    if suite == "parity":
        return check_parity(repo_root, perf_root, feature_branch=feature_branch, branch_name=branch_name)
    return check_site(perf_root=perf_root, feature_branch=feature_branch)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("doctor", "detect", "links", "parity", "site", "all"), help="Verification check to run")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[4], help="Path to unpolar-inference checkout")
    parser.add_argument("--perf-root", type=Path, default=None, help="Path to unpolar-performance checkout")
    parser.add_argument("--evidence-dir", type=Path, default=None, help="Directory to write report.json and summary.md evidence")
    parser.add_argument("--branch-safe", action="store_true", help="Defer watched-path detect, links, and parity on non-main branches")
    parser.add_argument("--allow-missing-sibling-in-ci", action="store_true", help="Exit 0 with warning when CI has no sibling perf repo")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    repo_root = args.repo_root.resolve()
    perf_root = _resolve_perf_root(repo_root=repo_root, perf_root_arg=args.perf_root)
    in_ci = os.environ.get("CI", "").strip().lower() in {"1", "true", "yes"}
    if args.allow_missing_sibling_in_ci and in_ci and not perf_root.exists():
        print(f"[perf-sync] WARN: skipping in CI because sibling `{perf_root}` is absent (--allow-missing-sibling-in-ci)")
        return 0
    branch_name = current_branch_name(repo_root=repo_root)
    feature_branch = args.branch_safe and branch_name != "main"
    suites = ("doctor", "detect", "links", "parity", "site") if args.command == "all" else (args.command,)
    results: dict[str, list[str]] = {}
    for suite in suites:
        errs = _run_suite(suite, repo_root, perf_root, feature_branch=feature_branch, branch_name=branch_name)
        results[suite] = errs
        print(f"[{suite}] {'OK' if not errs else 'FAIL'} (errors={len(errs)})")
        for err in errs:
            print(f"  ERROR: {err}")
    if args.evidence_dir is not None:
        write_evidence(args.evidence_dir.resolve(), repo_root, perf_root, results)
    total = sum(len(v) for v in results.values())
    print(f"Overall: {'PASS' if total == 0 else 'FAIL'} (total_errors={total})")
    return 0 if total == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
