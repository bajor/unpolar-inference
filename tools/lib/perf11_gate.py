"""PERF-11 floor-device limit/threshold enforcement, pre-push ref gating, and portable HIST-02 checks (078a)."""

from __future__ import annotations

import hashlib
import math
import os
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

from .contract_checks import _load_yaml_text
from .git_utils import run_git
from .metrics_history import (
    LoadedHistoryEntry,
    _dirty_measured_paths,
    _validate_loaded_entries,
    load_history_entries,
)
from .metrics_history_git import (
    HISTORY_DIR_REL,
    is_measured_path,
    resolve_effective_measured_commit,
    resolve_entry_commit,
)
from .metrics_history_schema import (
    _is_finite_number,
    _validate_cause_evidence,
    find_newest_comparable_baseline,
)

CHARTS_DIR_REL = "docs/measurements/charts"
MOBILE_FLOOR_CLASSES = frozenset({"floor-mobile", "floor-ipad", "floor-iphone"})
QUALIFICATION_BUILDS = frozenset({"ios-cpu-blas", "macos-metal", "macos-cpu-ref"})
PROFILE_BY_BUILD = {
    "ios-cpu-blas": "ios-decision",
    "macos-metal": "macos-decision",
    "macos-cpu-ref": "macos-decision",
}
ENVELOPE_INT_KEYS = ("n_ctx", "n_batch", "n_ubatch", "n_threads", "n_seq_max", "n_outputs_max")
ENVELOPE_ALL_KEYS = (*ENVELOPE_INT_KEYS, "state_reuse")
ALLOWED_STATE_REUSE = frozenset({"sequence_copy", "saved_sequence_state", "none"})
PEAK_METRICS = frozenset({
    "engine_peak_mib",
    "phys_footprint_peak_mib",
    "peak_mib",
    "peak_handler_footprint_mib",
    "peak_service_footprint_mib",
})
MIB_BYTES = 1024 * 1024
ZERO_SHA = "0" * 40
GATED_REF_PREFIXES = ("refs/heads/perf/", "refs/heads/bump/", "refs/tags/v")
GATED_EXACT_REFS = frozenset({"refs/heads/main"})
TIMESTAMP_PATTERN = re.compile(r"\b20\d{2}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\b")
PRODUCT_BUDGET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("iOS handler cap 124 MiB", re.compile(r"\b124(?:\.0+)?\s*MiB\b")),
    ("iOS real-load cap 115 MiB", re.compile(r"\b115(?:\.0+)?\s*MiB\b")),
    ("iOS Jetsam limit 180 MiB", re.compile(r"\b180(?:\.0+)?\s*MiB\b")),
    ("macOS XPC cap 730 MiB", re.compile(r"\b730(?:\.0+)?\s*MiB\b")),
    ("product latency budget 5,000 ms", re.compile(r"\b5,?000(?:\.0+)?\s*ms\b")),
)


def _peel_to_commit(root: Path, ref_or_sha: str) -> str:
    if not ref_or_sha or ref_or_sha == ZERO_SHA:
        return ref_or_sha
    proc = run_git(root, ["rev-parse", "--verify", f"{ref_or_sha}^{{commit}}"], check=False)
    if proc.returncode == 0:
        peeled = proc.stdout.decode("utf-8", errors="replace").strip()
        if peeled:
            return peeled
    return ref_or_sha


def _detect_branch_name(root: Path, explicit_branch: str | None = None) -> str:
    if explicit_branch and explicit_branch.strip():
        return explicit_branch.strip()
    for env_key in ("GITHUB_HEAD_REF", "GITHUB_REF_NAME"):
        val = os.environ.get(env_key, "").strip()
        if val:
            return val
    proc = run_git(root, ["symbolic-ref", "--short", "HEAD"], check=False)
    if proc.returncode == 0 and proc.stdout.strip():
        return proc.stdout.decode("utf-8", errors="replace").strip()
    return "HEAD"


def _infer_value_profile(entry: dict[str, Any], item: dict[str, Any]) -> str:
    explicit = str(item.get("profile") or "").strip()
    if explicit in ("ios-decision", "macos-decision"):
        return explicit
    workload = str(item.get("workload") or "").strip()
    if "ios-decision" in workload or ":ios-" in workload:
        return "ios-decision"
    if "macos-decision" in workload or ":macos-" in workload:
        return "macos-decision"
    device = str(entry.get("device_or_host") or "").strip()
    if device in MOBILE_FLOOR_CLASSES:
        return "ios-decision"
    return "macos-decision"


def _load_profiles_at_commit(root: Path, commit_sha: str) -> tuple[dict[str, Any] | None, str | None]:
    proc = run_git(root, ["show", f"{commit_sha}:contract/profiles.yaml"], check=False)
    if proc.returncode != 0:
        return None, f"PERF-11: contract/profiles.yaml not found at commit {commit_sha}"
    try:
        parsed = _load_yaml_text(proc.stdout.decode("utf-8", errors="replace"), "contract/profiles.yaml")
    except ValueError as exc:
        return None, f"PERF-11: invalid contract/profiles.yaml at {commit_sha}: {exc}"
    if not isinstance(parsed, dict) or not isinstance(parsed.get("profiles"), dict):
        return None, f"PERF-11: contract/profiles.yaml at {commit_sha} missing 'profiles' mapping"
    return parsed["profiles"], None


def _scalar_value(node: Any) -> Any:
    return node.get("value") if isinstance(node, dict) and "value" in node else node


def _validate_experiment_envelope(exp_env: Any, rel: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(exp_env, dict) or not exp_env:
        return [f"PERF-11: {rel}: 'experiment_envelope' must be a non-empty object"]
    extra = sorted(set(exp_env.keys()) - set(ENVELOPE_ALL_KEYS))
    if extra:
        errors.append(
            f"PERF-11: {rel}: 'experiment_envelope' contains disallowed key(s): {', '.join(extra)}"
        )
    for key in ENVELOPE_INT_KEYS:
        if key in exp_env:
            val = exp_env[key]
            if isinstance(val, bool) or not isinstance(val, int) or val <= 0:
                errors.append(
                    f"PERF-11: {rel}: 'experiment_envelope.{key}' must be a positive integer"
                )
    if "state_reuse" in exp_env and str(exp_env["state_reuse"]) not in ALLOWED_STATE_REUSE:
        errors.append(
            f"PERF-11: {rel}: 'experiment_envelope.state_reuse' must be one of {sorted(ALLOWED_STATE_REUSE)}"
        )
    return errors


def _check_observed_contract_fields(
    entry: dict[str, Any],
    *,
    rel: str,
    build: str,
    contract_profiles: dict[str, Any],
    is_experiment: bool,
) -> list[str]:
    errors: list[str] = []
    profile = PROFILE_BY_BUILD.get(build)
    if profile is None or entry.get("outcome") == "blocked":
        return errors
    prof_spec = contract_profiles.get(profile)
    if not isinstance(prof_spec, dict):
        return [f"PERF-11: {rel}: missing profile '{profile}' in contract/profiles.yaml"]
    env_spec = prof_spec.get("envelope") or {}

    exp_env = entry.get("experiment_envelope")
    if exp_env is not None:
        errors.extend(_validate_experiment_envelope(exp_env, rel))

    obs_env = entry.get("observed_envelope")
    if not isinstance(obs_env, dict) or not obs_env:
        errors.append(
            f"PERF-11: {rel}: qualification build '{build}' missing 'observed_envelope' runtime evidence"
        )
    else:
        for key in ENVELOPE_ALL_KEYS:
            expected = _scalar_value(env_spec.get(key))
            if expected is None:
                continue
            if key not in obs_env:
                errors.append(
                    f"PERF-11: {rel}: observed_envelope missing required field '{key}' for '{profile}'"
                )
                continue
            observed = obs_env[key]
            if observed != expected:
                override = exp_env.get(key) if (is_experiment and isinstance(exp_env, dict)) else None
                if not (is_experiment and override == observed):
                    errors.append(
                        f"PERF-11: {rel}: observed_envelope.{key}={observed!r} != "
                        f"declared contract/profiles.yaml {profile}.{key}={expected!r}"
                    )

    build_node_key = "reference_build" if build == "macos-cpu-ref" else "build"
    expected_digests = (env_spec.get(build_node_key) or {}).get("binary_sha256") or {}
    obs_digests = entry.get("observed_binary_sha256")
    if not isinstance(obs_digests, dict) or not obs_digests:
        errors.append(
            f"PERF-11: {rel}: qualification build '{build}' missing 'observed_binary_sha256' evidence"
        )
    else:
        for slice_name, obs_sha in obs_digests.items():
            exp_sha = expected_digests.get(slice_name)
            if not exp_sha:
                errors.append(
                    f"PERF-11: {rel}: observed_binary_sha256 slice '{slice_name}' not declared "
                    f"in contract/profiles.yaml {profile}.{build_node_key}.binary_sha256"
                )
            elif str(obs_sha).strip().lower() != str(exp_sha).strip().lower():
                errors.append(
                    f"PERF-11: {rel}: observed_binary_sha256[{slice_name}]='{obs_sha}' != "
                    f"declared contract/profiles.yaml '{exp_sha}'"
                )

    has_artifact_bytes = any(
        isinstance(item, dict)
        and item.get("metric") == "artifact_bytes"
        and _is_finite_number(item.get("value"))
        for item in (entry.get("values") or [])
    )
    if not has_artifact_bytes:
        errors.append(
            f"PERF-11: {rel}: qualification build '{build}' missing 'artifact_bytes' value "
            f"for contract/profiles.yaml {profile}.model_artifact_mib check"
        )
    return errors


def _check_entry_limits_and_thresholds(
    root: Path,
    loaded: LoadedHistoryEntry,
    *,
    contract_profiles: dict[str, Any],
    entries_by_rel: dict[str, dict[str, Any]],
    head_sha: str,
    branch_name: str,
) -> list[str]:
    errors: list[str] = []
    entry = loaded.data
    rel = loaded.rel_path
    device = str(entry.get("device_or_host") or "unknown")
    build = str(entry.get("build") or "").strip()
    is_experiment = entry.get("experiment") is True
    is_perf_branch = branch_name.startswith("perf/")

    if is_experiment and not is_perf_branch:
        errors.append(
            f"PERF-11: {rel}: 'experiment: true' (ExperimentalEnvelopeOverride) is allowed "
            f"exclusively on perf/* branches (current branch: '{branch_name}')"
        )
    if entry.get("experiment_envelope") is not None and not is_experiment:
        errors.append(
            f"PERF-11: {rel}: 'experiment_envelope' requires 'experiment: true' on a perf/* branch"
        )
    top_outcome = str(entry.get("outcome") or "").strip()
    if top_outcome == "blocked":
        errors.append(
            f"PERF-11: {rel}: device '{device}' recorded blocked for commit {head_sha[:7]}; "
            "unavailable device fails perf-gated run"
        )
    elif top_outcome != "pass":
        errors.append(
            f"PERF-11: {rel}: device '{device}' ({build or 'unknown'}) recorded top-level "
            f"outcome '{top_outcome or 'missing'}' for commit {head_sha[:7]}"
        )

    if build in QUALIFICATION_BUILDS:
        errors.extend(
            _check_observed_contract_fields(
                entry,
                rel=rel,
                build=build,
                contract_profiles=contract_profiles,
                is_experiment=is_experiment,
            )
        )

    for idx, item in enumerate(entry.get("values") or []):
        if not isinstance(item, dict):
            continue
        metric = str(item.get("metric") or "unnamed")
        stat = str(item.get("statistic") or "")
        workload = str(item.get("workload") or "")
        val = item.get("value")
        profile = _infer_value_profile(entry, item)
        prof_spec = contract_profiles.get(profile) if isinstance(contract_profiles, dict) else None

        if item.get("status") == "blocked" or item.get("outcome") == "blocked":
            reason = str(item.get("blocked_reason") or "device unavailable")
            errors.append(
                f"PERF-11: {rel}: device '{device}' value '{metric}' is blocked ({reason}); "
                "unavailable device fails perf-gated run"
            )
            continue

        if item.get("outcome") == "fail":
            errors.append(
                f"PERF-11: {rel}: device '{device}' {profile} '{metric}'={val} recorded failing outcome"
            )

        if metric in PEAK_METRICS and _is_finite_number(val) and isinstance(prof_spec, dict):
            peak_node = prof_spec.get("engine_peak_mib")
            bound = peak_node.get("value") if isinstance(peak_node, dict) else peak_node
            max_val = item.get("max_value")
            observed_peak = (
                max(float(val), float(max_val)) if _is_finite_number(max_val) else float(val)
            )
            if _is_finite_number(bound) and observed_peak > float(bound):
                detail = (
                    f"{observed_peak:.2f} MiB (max_value={float(max_val):.2f}, median={float(val):.2f})"
                    if _is_finite_number(max_val) and float(max_val) > float(val)
                    else f"{observed_peak:.2f} MiB"
                )
                errors.append(
                    f"PERF-11: {rel}: device '{device}' {profile} {metric}={detail} "
                    f"exceeds declared contract/profiles.yaml bound {float(bound):.2f} MiB"
                )

        if metric == "artifact_bytes" and _is_finite_number(val) and isinstance(prof_spec, dict):
            cap_mib = prof_spec.get("model_artifact_mib")
            if _is_finite_number(cap_mib):
                cap_bytes = int(cap_mib) * MIB_BYTES
                if float(val) > float(cap_bytes):
                    errors.append(
                        f"PERF-11: {rel}: device '{device}' {profile} artifact_bytes={int(val)} "
                        f"exceeds declared contract/profiles.yaml cap {cap_bytes} bytes ({int(cap_mib)} MiB)"
                    )

        thr = item.get("threshold_pct")
        if _is_finite_number(val) and _is_finite_number(thr):
            key = (metric, stat, workload)
            base_match = find_newest_comparable_baseline(
                root, rel, entry, key, entries_by_rel=entries_by_rel, git_ref=head_sha
            )
            if base_match is not None and _is_finite_number(base_match[1]):
                base_val = float(base_match[1])
                exceeded = False
                delta_pct = 0.0
                if base_val != 0.0:
                    delta_pct = abs((float(val) - base_val) / abs(base_val) * 100.0)
                    exceeded = delta_pct > float(thr)
                elif float(val) != 0.0:
                    delta_pct = math.inf
                    exceeded = True
                if exceeded:
                    cause_errs: list[str] = []
                    _validate_cause_evidence(item.get("cause"), f"{rel}: values[{idx}] ({metric})", cause_errs)
                    if cause_errs:
                        delta_str = "inf%" if math.isinf(delta_pct) else f"{delta_pct:.2f}%"
                        errors.append(
                            f"PERF-11: {rel}: device '{device}' {metric}={val} moved {delta_str} vs "
                            f"baseline {base_val} (threshold_pct={thr}%) with no valid 'cause'"
                        )
    return errors


def check_perf11(
    root: Path,
    *,
    head: str = "HEAD",
    branch: str | None = None,
    committed_only: bool = False,
    require_floor_devices: bool = True,
) -> list[str]:
    """Run commit-freshness HIST-01 + PERF-11 (all 3 floor builds, declared limits, threshold/cause)."""
    head_proc = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if head_proc.returncode != 0:
        return [f"PERF-11: cannot resolve ref '{head}'"]
    head_sha = head_proc.stdout.decode("utf-8", errors="replace").strip()

    expected_sha, walk_err = resolve_effective_measured_commit(root, head=head_sha)
    if walk_err is not None or expected_sha is None:
        return [walk_err or "PERF-11: failed to resolve effective measured commit"]

    errors: list[str] = []
    if head == "HEAD" and not committed_only:
        dirty = _dirty_measured_paths(root)
        if dirty:
            errors.append(
                "HIST-01: uncommitted changes to measured path(s) block device perf check: "
                + ", ".join(dirty)
            )

    committed_entries, load_errors = load_history_entries(root, ref=head_sha)
    errors.extend(load_errors)
    errors.extend(_validate_loaded_entries(root, committed_entries, git_ref=head_sha))

    if not committed_entries:
        errors.append(
            f"HIST-01: missing history entry under '{HISTORY_DIR_REL}/' for measured commit {expected_sha}"
        )
        return errors

    entries_for_commit: list[LoadedHistoryEntry] = []
    for loaded in committed_entries:
        resolved = resolve_entry_commit(root, loaded.rel_path, loaded.data, anchor_ref=head_sha)
        if resolved == expected_sha:
            entries_for_commit.append(loaded)

    if not entries_for_commit:
        newest = committed_entries[-1]
        newest_commit = str(newest.data.get("measured_commit") or "")
        errors.append(
            f"HIST-01: {newest.rel_path}: field 'measured_commit' names {newest_commit}, "
            f"expected current measured commit {expected_sha}"
        )
        return errors

    if require_floor_devices:
        device_builds = {
            (str(e.data.get("device_or_host") or ""), str(e.data.get("build") or ""))
            for e in entries_for_commit
            if str(e.data.get("outcome") or "") == "pass"
        }
        has_mac_metal = ("floor-mac", "macos-metal") in device_builds
        has_mac_cpu = ("floor-mac", "macos-cpu-ref") in device_builds
        has_mobile = any(
            dev in MOBILE_FLOOR_CLASSES and bld == "ios-cpu-blas"
            for dev, bld in device_builds
        )
        if not has_mac_metal:
            errors.append(
                f"PERF-11: missing required floor device/build 'floor-mac' ('macos-metal') "
                f"for measured commit {expected_sha}"
            )
        if not has_mac_cpu:
            errors.append(
                f"PERF-11: missing required floor device/build 'floor-mac' ('macos-cpu-ref') "
                f"for measured commit {expected_sha}"
            )
        if not has_mobile:
            errors.append(
                "PERF-11: missing required floor device/build 'floor-mobile' ('ios-cpu-blas'; "
                f"floor-ipad or floor-iphone, ADR-0065) for measured commit {expected_sha}"
            )

    contract_profiles, prof_err = _load_profiles_at_commit(root, expected_sha)
    if prof_err is not None or contract_profiles is None:
        errors.append(prof_err or "PERF-11: failed to load contract/profiles.yaml")
        return errors

    branch_name = _detect_branch_name(root, explicit_branch=branch)
    entries_by_rel = {e.rel_path: e.data for e in committed_entries}
    for loaded in entries_for_commit:
        errors.extend(
            _check_entry_limits_and_thresholds(
                root,
                loaded,
                contract_profiles=contract_profiles,
                entries_by_rel=entries_by_rel,
                head_sha=head_sha,
                branch_name=branch_name,
            )
        )
    return errors


def is_perf_gated_ref(remote_ref: str) -> bool:
    """Return True for main, perf/*, bump/*, and release tags v* (078a Deliver 1)."""
    return remote_ref in GATED_EXACT_REFS or remote_ref.startswith(GATED_REF_PREFIXES)


def _branch_from_ref(ref_name: str) -> str:
    if ref_name.startswith("refs/heads/"):
        return ref_name[len("refs/heads/") :]
    if ref_name.startswith("refs/tags/"):
        return ref_name[len("refs/tags/") :]
    return ref_name


def has_measured_path_changes(root: Path, *, base_sha: str | None, head_sha: str) -> bool:
    """Return True if any measured engine path changed between base_sha and head_sha."""
    head_commit = _peel_to_commit(root, head_sha)
    base_commit = _peel_to_commit(root, base_sha) if base_sha else None
    if base_commit and base_commit != ZERO_SHA:
        proc = run_git(root, ["diff", "--name-only", "-z", f"{base_commit}..{head_commit}"], check=False)
        if proc.returncode == 0:
            changed = [p.decode("utf-8", errors="replace") for p in proc.stdout.split(b"\x00") if p]
            return any(is_measured_path(path) for path in changed)
    mb = run_git(root, ["merge-base", "origin/main", head_commit], check=False)
    if mb.returncode == 0:
        mb_sha = mb.stdout.decode("utf-8", errors="replace").strip()
        if mb_sha and mb_sha != head_commit:
            proc = run_git(root, ["diff", "--name-only", "-z", f"{mb_sha}..{head_commit}"], check=False)
            if proc.returncode == 0:
                changed = [p.decode("utf-8", errors="replace") for p in proc.stdout.split(b"\x00") if p]
                return any(is_measured_path(path) for path in changed)
    eff_sha, _ = resolve_effective_measured_commit(root, head=head_commit)
    target = eff_sha or head_commit
    dt_proc = run_git(
        root, ["diff-tree", "--no-commit-id", "--name-only", "-r", "--root", "-z", target], check=False
    )
    if dt_proc.returncode != 0:
        return True
    changed = [p.decode("utf-8", errors="replace") for p in dt_proc.stdout.split(b"\x00") if p]
    return any(is_measured_path(path) for path in changed)


def check_pre_push_perf(
    root: Path,
    ref_lines: list[str],
    *,
    require_all_refs: bool = False,
) -> tuple[list[str], list[str]]:
    """Evaluate pre-push stdin ref lines and enforce PERF-11 on gated measured pushes (078a)."""
    errors: list[str] = []
    notes: list[str] = []
    for raw in ref_lines:
        parts = raw.strip().split()
        if len(parts) < 4:
            continue
        _local_ref, local_sha, remote_ref, remote_sha = parts[0], parts[1], parts[2], parts[3]
        if local_sha == ZERO_SHA:
            continue
        if not require_all_refs and not is_perf_gated_ref(remote_ref):
            continue
        peeled_local = _peel_to_commit(root, local_sha)
        peeled_remote = _peel_to_commit(root, remote_sha)
        if not has_measured_path_changes(root, base_sha=peeled_remote, head_sha=peeled_local):
            notes.append(f"PERF-11: skipping docs-only push to {remote_ref} ({peeled_local[:7]})")
            continue
        branch_name = _branch_from_ref(remote_ref)
        ref_errors = check_perf11(
            root,
            head=peeled_local,
            branch=branch_name,
            committed_only=True,
            require_floor_devices=True,
        )
        if ref_errors:
            errors.extend(ref_errors)
        else:
            notes.append(f"PERF-11: verified {remote_ref} ({peeled_local[:7]})")
    return errors, notes


def _run_swift_perf_charts_check(root: Path, charts_dir_rel: str) -> list[str] | None:
    """Compile stdlib-only Sources/perf-charts/*.swift with swiftc and run exact --check."""
    swiftc = shutil.which("swiftc")
    sources_dir = root / "Sources" / "perf-charts"
    if not swiftc or not sources_dir.is_dir():
        return None
    swift_files = sorted(sources_dir.glob("*.swift"))
    if not swift_files:
        return None

    hasher = hashlib.sha256()
    for path in swift_files:
        hasher.update(path.name.encode("utf-8"))
        hasher.update(path.read_bytes())
    cache_dir = Path(tempfile.gettempdir()) / "unpolar-perf-charts-bin"
    cache_dir.mkdir(parents=True, exist_ok=True)
    bin_path = cache_dir / f"perf-charts-{hasher.hexdigest()[:16]}"
    if not bin_path.is_file():
        tmp_bin = cache_dir / f".perf-charts-{os.getpid()}-{hasher.hexdigest()[:12]}"
        build_proc = subprocess.run(
            [swiftc, "-parse-as-library", "-O", *[str(p) for p in swift_files], "-o", str(tmp_bin)],
            capture_output=True,
            text=True,
            check=False,
        )
        if build_proc.returncode != 0:
            tmp_bin.unlink(missing_ok=True)
            return [f"HIST-02: failed to compile Sources/perf-charts via swiftc: {build_proc.stderr.strip()}"]
        os.replace(tmp_bin, bin_path)

    check_proc = subprocess.run(
        [
            str(bin_path),
            "--repo-root",
            str(root),
            "--charts-dir",
            str(root / charts_dir_rel),
            "--check",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if check_proc.returncode == 0:
        return []
    lines = [ln.strip() for ln in (check_proc.stderr or check_proc.stdout).splitlines() if ln.strip()]
    return lines or ["HIST-02: perf-charts --check failed"]


def check_perf_charts_portable(
    root: Path,
    *,
    charts_dir_rel: str = CHARTS_DIR_REL,
) -> list[str]:
    """Portable HIST-02 check: exact Swift byte-parity when swiftc exists plus XML/A1 hygiene."""
    entries, errors = load_history_entries(root)
    if errors:
        return errors
    charts_dir = root / charts_dir_rel
    if not entries:
        return []
    if not charts_dir.is_dir():
        return [
            f"HIST-02: missing charts directory '{charts_dir_rel}/' (run 'make perf-charts')"
        ]

    swift_parity = _run_swift_perf_charts_check(root, charts_dir_rel)
    if swift_parity is not None:
        errors.extend(swift_parity)

    expected_charts: dict[tuple[str, str], tuple[str, set[str]]] = {}
    for loaded in entries:
        entry = loaded.data
        short_sha = str(entry.get("measured_commit") or "")[:7]
        for item in entry.get("values") or []:
            if not isinstance(item, dict):
                continue
            if item.get("status") == "blocked" or item.get("outcome") == "blocked":
                continue
            val = item.get("value")
            if not _is_finite_number(val):
                continue
            profile = _infer_value_profile(entry, item)
            metric = str(item.get("metric") or "").strip()
            unit = str(item.get("unit") or "").strip()
            if not metric:
                continue
            key = (profile, metric)
            if key not in expected_charts:
                expected_charts[key] = (unit, set())
            expected_charts[key][1].add(short_sha)

    index_path = charts_dir / "README.md"
    if not index_path.is_file():
        errors.append(f"HIST-02: missing chart index '{charts_dir_rel}/README.md'")
        index_text = ""
    else:
        index_text = index_path.read_text(encoding="utf-8", errors="replace")
        if TIMESTAMP_PATTERN.search(index_text):
            errors.append(f"HIST-02: '{charts_dir_rel}/README.md' contains forbidden render timestamp")

    expected_rel_svgs = {f"{prof}/{metric}.svg" for prof, metric in expected_charts}
    actual_rel_svgs = {
        p.relative_to(charts_dir).as_posix()
        for p in charts_dir.rglob("*.svg")
        if p.is_file()
    }
    for missing in sorted(expected_rel_svgs - actual_rel_svgs):
        errors.append(f"HIST-02: missing chart '{charts_dir_rel}/{missing}' (run 'make perf-charts')")
    for extra in sorted(actual_rel_svgs - expected_rel_svgs):
        errors.append(f"HIST-02: stale/unexpected chart '{charts_dir_rel}/{extra}' (run 'make perf-charts')")

    for (profile, metric), (unit, shas) in sorted(expected_charts.items()):
        rel_svg = f"{profile}/{metric}.svg"
        svg_path = charts_dir / rel_svg
        if not svg_path.is_file():
            continue
        if rel_svg not in index_text:
            errors.append(f"HIST-02: '{charts_dir_rel}/README.md' missing link to '{rel_svg}'")
        svg_text = svg_path.read_text(encoding="utf-8", errors="replace")
        try:
            root_el = ET.fromstring(svg_text)
        except ET.ParseError as exc:
            errors.append(f"HIST-02: '{charts_dir_rel}/{rel_svg}' is invalid SVG XML: {exc}")
            continue
        if not root_el.tag.endswith("svg"):
            errors.append(f"HIST-02: '{charts_dir_rel}/{rel_svg}' root element is not <svg>")
        if TIMESTAMP_PATTERN.search(svg_text):
            errors.append(f"HIST-02: '{charts_dir_rel}/{rel_svg}' contains forbidden render timestamp")
        for label, pat in PRODUCT_BUDGET_PATTERNS:
            if pat.search(svg_text):
                errors.append(
                    f"HIST-02/A1: '{charts_dir_rel}/{rel_svg}' must not display product budget ({label})"
                )
        if unit and unit not in svg_text:
            errors.append(f"HIST-02: '{charts_dir_rel}/{rel_svg}' missing unit '{unit}'")
        for sha7 in sorted(shas):
            if sha7 and sha7 not in svg_text:
                errors.append(f"HIST-02: '{charts_dir_rel}/{rel_svg}' missing measured commit '{sha7}'")
    return errors
