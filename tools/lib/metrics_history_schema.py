"""HIST-01 metrics history schema, A1/A2/BUDGET-03, and P01a baseline/cause validation."""

from __future__ import annotations

import math
import re
from pathlib import Path
from typing import Any

from .contract_checks import (
    LOCAL_MEASUREMENT_PATH_RE,
    MEASURED_ENVELOPE_KEYS,
    MEASURED_PROFILE_KEYS,
    REQUIRED_PROFILES,
    _load_yaml_text,
)
from .git_utils import run_git
from .metrics_history_git import (
    HISTORY_DIR_REL,
    SHA40_RE,
    SHA256_TAGGED_RE,
    compute_code_tree_hash,
    load_baseline_data,
    load_committed_history_map,
    resolve_baseline_anchor,
    resolve_entry_commit,
)

ALLOWED_DEVICE_OR_HOST_CLASSES = frozenset({
    "floor-mobile", "floor-ipad", "floor-iphone", "floor-mac",
    "host-mac", "host-linux", "ci-macos", "ci-ubuntu",
})
ALLOWED_HISTORY_METRICS = frozenset({
    "dec01_golden_pass", "full_package_build_pass", "readout_all_finite",
    "state_reuse_delta", "trim_divergence", "reference_delta",
    "max_prob_delta", "max_dp", "engine_peak_mib", "engine_load_increment_bytes",
    "phys_footprint_peak_mib",
    "cap_headroom_mib", "jetsam_headroom_mib", "peak_mib", "peak_handler_footprint_mib",
    "peak_service_footprint_mib", "wired_memory_delta_mib", "artifact_bytes",
    "item_latency_ms", "item_latency_p50_ms", "item_latency_p95_ms", "item_latency_p99_ms",
    "state_prefill_p95_ms", "prefill_ms", "decode_ms", "model_load_ms",
    "model_load_cold_ms", "model_load_warm_ms", "cold_load_ms", "warm_load_ms",
    "throughput_tok_s", "prefill_tok_s", "decode_tok_s", "ru_majflt",
    "terminations", "memorystatus_terminations",
})
VALID_OUTCOMES = frozenset({"pass", "fail", "blocked", "none"})
ALLOWED_BUILD_KINDS = frozenset({"ios-cpu-blas", "macos-metal", "macos-cpu-ref", "host-check"})
ALLOWED_TOP_LEVEL_KEYS = frozenset({
    "schema", "record_id", "recorded_at_utc", "measured_commit", "code_tree_hash",
    "baseline_main_commit", "device_or_host", "build", "hardware_model", "os_version",
    "tool_versions", "workload", "outcome", "experiment", "experiment_envelope",
    "observed_envelope", "observed_binary_sha256", "envelope_snapshot", "values", "cause",
})
ALLOWED_VALUE_KEYS = frozenset({
    "metric", "statistic", "unit", "value", "min_value", "max_value", "profile",
    "workload", "command", "threshold_pct", "threshold_reason", "baseline_record",
    "baseline_value", "outcome", "status", "blocked_reason", "cause",
})
ALLOWED_OS_VERSION_KEYS = frozenset({"name", "version", "build"})
ALLOWED_ENVELOPE_SNAPSHOT_KEYS = frozenset({"contract_version", "profiles"})
ALLOWED_PROFILE_SNAPSHOT_KEYS = frozenset({"envelope", *MEASURED_PROFILE_KEYS})
ALLOWED_ENVELOPE_NODE_KEYS = frozenset({"build", *MEASURED_ENVELOPE_KEYS})
ALLOWED_BUILD_SNAPSHOT_KEYS = frozenset({"xcframework_release_tag", "binary_sha256", "source"})
ALLOWED_SCALAR_SNAPSHOT_KEYS = frozenset({"value", "source"})
ALLOWED_CAUSE_KEYS = frozenset({"attribution", "method", "finding", "profile_path", "tried"})
PLACEHOLDER_CAUSE_VALUES = frozenset({
    "unknown", "none", "n/a", "na", "tbd", "todo", "pending", "commit", "change", "ok", "true", "false",
})
NOT_INVESTIGATED_RE = re.compile(
    r"(?:^|[^A-Za-z0-9])(?:pending|todo|tbd|not[\s_-]+investigated|uninvestigated|no[\s_-]+investigation|skipped|none)(?:$|[^A-Za-z0-9])",
    re.IGNORECASE,
)
CAUSE_EVIDENCE_RE = re.compile(
    r"\b(?:rerun|reran|profile|profiled|bisect|bisected|diff|verified|measured|isolated|tried|checked|sampled|reproduced|inspected|compared)\b",
    re.IGNORECASE,
)
CAUSE_TARGET_RE = re.compile(
    r"\b(?:parent|commit|pin|instruments|trace|traces|log|logs|thermal|memory|footprint|cpu|gpu|metal|kernel|allocation|baseline|branch|xcode|swift|os|buffer|cache|token|tokenizer|vocab|mmap|pagein|jetsam|quant|gguf)\b",
    re.IGNORECASE,
)
ALLOWED_FILE_EXTENSIONS = frozenset({"json", "yaml", "yml", "gguf", "jinja", "xcframework"})
THREE_LABEL_HOST_RE = re.compile(r"\b[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9][A-Za-z0-9-]*){2,}\b")
WORKLOAD_RE = re.compile(
    r"^(?:"
    r"decisions-check:(?:macos-decision|ios-decision)|"
    r"bench:(?:ios-real-load(?::[a-z0-9_=,-]+)?|ios-qualification(?::[a-z0-9_=,-]+)?|"
    r"macos-metal-qualification(?::[a-z0-9_=,-]+)?|macos-cpu-ref-qualification(?::[a-z0-9_=,-]+)?|"
    r"floor-mobile|floor-ipad|floor-iphone|floor-mac|host-mac|host-linux|ci-macos|ci-ubuntu)|"
    r"inference-metrics-history"
    r")$"
)
HARDWARE_MODEL_RE = re.compile(r"^(?:(?:Mac|iPad|iPhone)[0-9]+,[0-9]+|arm64|x86_64|aarch64)$")
UTC_TIMESTAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

FORBIDDEN_IDENTIFIER_KEYS = frozenset({
    "udid", "device_udid", "device_uuid", "device_identifier", "serial_number",
    "ecid", "coredevice_id", "hostname", "device_name", "mac_address",
})
IDENTIFIER_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("email address", re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")),
    ("home directory path", re.compile(r"(?:/Users/|/home/)[^\s'\"`)]+")),
    (
        "UUID",
        re.compile(
            r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"
        ),
    ),
    ("Apple device identifier", re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{16}\b")),
    (
        "device identifier flag",
        re.compile(
            r"(?:--serial|--device-serial|--serial-number|--udid|--device-udid|--device-uuid|--device-id|--ecid|--coredevice-id)\b",
            re.IGNORECASE,
        ),
    ),
    (
        "device serial identifier",
        re.compile(r"\b(?:serial(?:_number)?|udid|ecid)\s*[=:]\s*[A-Za-z0-9-]{6,}\b", re.IGNORECASE),
    ),
    (
        "hostname",
        re.compile(
            r"(?:--host(?:name)?\s+\S+|\b[A-Za-z0-9][A-Za-z0-9-]*\.(?:local|lan|home|internal|corp)\b)",
            re.IGNORECASE,
        ),
    ),
)
HEX_UDID_40_RE = re.compile(r"\b[0-9a-fA-F]{40}\b")
SHA40_ALLOWED_KEY_NAMES = frozenset(
    {"measured_commit", "baseline_main_commit", "source_commit", "commit", "commit_sha"}
)

FORBIDDEN_QUALITY_OR_COMPARISON_RE = re.compile(
    r"(?:^|[^A-Za-z0-9])("
    r"accuracy|exact[\s_-]+match|f1|f1[\s_-]+score|precision|recall|auc|auroc|roc[\s_-]+auc|top1|top5|"
    r"ece|delta[\s_-]+ece|brier|brier[\s_-]+score|flip[\s_-]+rate|answer[\s_-]+quality|"
    r"quality[\s_-]+score|model[\s_-]+quality|perplexity|eval[\s_-]+loss|benchmark[\s_-]+score|"
    r"mmlu|win[\s_-]+rate|judge[\s_-]+score|human[\s_-]+eval|correctness[\s_-]+rate|"
    r"model[\s_-]+comparison|compare[\s_-]+models|(?:vs\.?|versus)[\s_-]+model|model[\s_-]+a|model[\s_-]+b|"
    r"winner[\s_-]+model|better[\s_-]+model|model[\s_-]+ranking|compared[\s_-]+models|"
    r"outperform(?:ed|s|ing)?|better[\s_-]+than|worse[\s_-]+than|"
    r"(?:pico(?:-t)?[\w.-]*|basal[\w.-]*|qwen[\w.-]*)[\s_-]+(?:vs\.?|versus|compared[\s_-]+(?:to|with|against)|against)[\s_-]+[A-Za-z0-9_.-]+|"
    r"drift[\s_-]+(?:vs\.?|versus)[\s_-]+pico|drift[\s_-]+(?:vs\.?|versus)[\s_-]+picot|"
    r"(?:vs\.?|versus|compared[\s_-]+(?:to|with|against)|against)[\s_-]+(?:pico(?:-t)?[\w.-]*|basal[\w.-]*|qwen[\w.-]*)"
    r")(?:$|[^A-Za-z0-9])",
    re.IGNORECASE,
)


def _is_finite_number(val: Any) -> bool:
    return isinstance(val, (int, float)) and not isinstance(val, bool) and math.isfinite(val)


def _is_non_empty_str(val: Any) -> bool:
    return isinstance(val, str) and bool(val.strip())


def _check_text_for_identifiers(
    text: str, location: str, entry_label: str, *, allow_sha40: bool, errors: list[str]
) -> None:
    for kind, pattern in IDENTIFIER_PATTERNS:
        if pattern.search(text):
            errors.append(f"HIST-01: {entry_label}: '{location}' contains forbidden {kind}")
    for m_host in THREE_LABEL_HOST_RE.finditer(text):
        cand = m_host.group(0)
        if not any(ch.isalpha() for ch in cand):
            continue
        tld = cand.rsplit(".", 1)[-1].lower()
        is_valid_tld = (tld.isalpha() and len(tld) >= 2) or (
            tld.startswith("xn--") and len(tld) >= 6 and tld[4:].isalnum()
        )
        if tld not in ALLOWED_FILE_EXTENSIONS and is_valid_tld:
            errors.append(f"HIST-01: {entry_label}: '{location}' contains forbidden hostname '{cand}'")
            break
    if not allow_sha40 and HEX_UDID_40_RE.search(text) and not SHA256_TAGGED_RE.match(text):
        errors.append(
            f"HIST-01: {entry_label}: '{location}' contains 40-hex identifier outside commit field"
        )


def _scan_identifiers(node: Any, path_label: str, entry_label: str, errors: list[str]) -> None:
    if isinstance(node, dict):
        for key, val in node.items():
            key_str = str(key)
            child_path = f"{path_label}.{key_str}" if path_label else key_str
            if key_str.lower() in FORBIDDEN_IDENTIFIER_KEYS:
                errors.append(
                    f"HIST-01: {entry_label}: forbidden device identifier field '{child_path}'"
                )
            if FORBIDDEN_QUALITY_OR_COMPARISON_RE.search(key_str):
                errors.append(
                    f"HIST-01: {entry_label}: forbidden quality/comparison field '{child_path}'"
                )
            _check_text_for_identifiers(
                key_str, f"key:{child_path}", entry_label, allow_sha40=False, errors=errors
            )
            _scan_identifiers(val, child_path, entry_label, errors)
        return
    if isinstance(node, list):
        for idx, item in enumerate(node):
            _scan_identifiers(item, f"{path_label}[{idx}]", entry_label, errors)
        return
    if not isinstance(node, str):
        return
    leaf_key = path_label.rsplit(".", 1)[-1].split("[", 1)[0]
    allow_sha40 = leaf_key in SHA40_ALLOWED_KEY_NAMES or "sha256" in leaf_key.lower()
    _check_text_for_identifiers(
        node, path_label, entry_label, allow_sha40=allow_sha40, errors=errors
    )
    if FORBIDDEN_QUALITY_OR_COMPARISON_RE.search(re.sub(r"[`'\"]+", "", node)):
        errors.append(
            f"HIST-01: {entry_label}: '{path_label}' contains forbidden quality/comparison text"
        )


def _load_profiles_yaml_for_commit(
    root: Path,
    entry_label: str,
    entry: dict[str, Any],
    *,
    git_ref: str | None = None,
) -> tuple[dict[str, Any] | None, str | None]:
    measured_commit = str(entry.get("measured_commit") or "")
    raw: str | None = None
    target_ref = resolve_entry_commit(root, entry_label, entry, anchor_ref=git_ref)
    if target_ref is not None:
        proc = run_git(root, ["show", f"{target_ref}:contract/profiles.yaml"], check=False)
        if proc.returncode == 0:
            raw = proc.stdout.decode("utf-8", errors="replace")
    if raw is None:
        return None, f"contract/profiles.yaml not found at commit '{measured_commit}'"
    try:
        parsed = _load_yaml_text(raw, "contract/profiles.yaml")
    except ValueError as exc:
        return None, str(exc)
    if not isinstance(parsed, dict) or not isinstance(parsed.get("profiles"), dict):
        return None, "contract/profiles.yaml must contain a 'profiles' mapping"
    return parsed, None


def _citation_exists(root: Path, rel_rec: str, *, git_ref: str | None) -> bool:
    if (
        rel_rec.startswith("/")
        or ".." in Path(rel_rec).parts
        or not rel_rec.startswith("docs/measurements/")
    ):
        return False
    if git_ref is not None:
        return run_git(root, ["cat-file", "-e", f"{git_ref}:{rel_rec}"], check=False).returncode == 0
    resolved_root = root.resolve()
    measurements_dir = (resolved_root / "docs" / "measurements").resolve()
    candidate = (resolved_root / rel_rec).resolve()
    return measurements_dir in candidate.parents and candidate.is_file()


def _check_envelope_citation(
    root: Path,
    *,
    entry_label: str,
    field_path: str,
    recorded_node: Any,
    spec_node: Any,
    is_build: bool,
    git_ref: str | None,
    errors: list[str],
) -> None:
    if not isinstance(recorded_node, dict):
        errors.append(
            f"HIST-01: {entry_label}: field '{field_path}' must be a mapping with 'source'"
        )
        return
    allowed_node_keys = ALLOWED_BUILD_SNAPSHOT_KEYS if is_build else ALLOWED_SCALAR_SNAPSHOT_KEYS
    extra_node_keys = sorted(set(recorded_node.keys()) - allowed_node_keys)
    if extra_node_keys:
        errors.append(
            f"HIST-01: {entry_label}: field '{field_path}' contains unexpected field(s): "
            f"{', '.join(extra_node_keys)}"
        )
    source = recorded_node.get("source")
    if not _is_non_empty_str(source):
        errors.append(
            f"HIST-01: {entry_label}: field '{field_path}.source' missing required BUDGET-03 citation"
        )
        return
    expected_cites = spec_node.get("cites") if isinstance(spec_node, dict) else None
    if expected_cites is not None and source.strip() != str(expected_cites).strip():
        errors.append(
            f"BUDGET-03: {entry_label}: field '{field_path}.source' ('{source}') does not match "
            f"contract/profiles.yaml cites ('{expected_cites}')"
        )
    if isinstance(spec_node, dict):
        if is_build:
            for build_key in ("xcframework_release_tag", "binary_sha256"):
                if recorded_node.get(build_key) != spec_node.get(build_key):
                    errors.append(
                        f"BUDGET-03: {entry_label}: field '{field_path}.{build_key}' does not match "
                        "contract/profiles.yaml"
                    )
        elif "value" in spec_node and (
            "value" not in recorded_node
            or type(recorded_node.get("value")) is not type(spec_node.get("value"))
            or recorded_node.get("value") != spec_node.get("value")
        ):
            errors.append(
                f"BUDGET-03: {entry_label}: field '{field_path}.value' "
                f"({recorded_node.get('value')!r}) does not match contract/profiles.yaml "
                f"({spec_node.get('value')!r})"
            )
    for match in LOCAL_MEASUREMENT_PATH_RE.finditer(source):
        rel_rec = match.group(1).rstrip(".,);:")
        if not _citation_exists(root, rel_rec, git_ref=git_ref):
            errors.append(
                f"BUDGET-03: {entry_label}: field '{field_path}.source' cites missing record '{rel_rec}'"
            )


def _validate_envelope_snapshot(
    root: Path,
    entry: dict[str, Any],
    entry_label: str,
    *,
    git_ref: str | None,
    errors: list[str],
) -> None:
    snapshot = entry.get("envelope_snapshot")
    if not isinstance(snapshot, dict) or not isinstance(snapshot.get("profiles"), dict):
        errors.append(f"HIST-01: {entry_label}: missing required 'envelope_snapshot.profiles'")
        return
    extra_snap = sorted(set(snapshot.keys()) - ALLOWED_ENVELOPE_SNAPSHOT_KEYS)
    if extra_snap:
        errors.append(
            f"HIST-01: {entry_label}: 'envelope_snapshot' contains unexpected field(s): "
            f"{', '.join(extra_snap)}"
        )
    profiles_map = snapshot["profiles"]
    extra_profiles = sorted(set(profiles_map.keys()) - set(REQUIRED_PROFILES))
    if extra_profiles:
        errors.append(
            f"HIST-01: {entry_label}: 'envelope_snapshot.profiles' contains unexpected profile(s): "
            f"{', '.join(extra_profiles)}"
        )
    contract_doc, load_err = _load_profiles_yaml_for_commit(
        root, entry_label, entry, git_ref=git_ref
    )
    if load_err is not None or contract_doc is None:
        errors.append(f"BUDGET-03: {entry_label}: {load_err}")
        return
    if (
        type(snapshot.get("contract_version")) is not type(contract_doc.get("contract_version"))
        or snapshot.get("contract_version") != contract_doc.get("contract_version")
    ):
        errors.append(
            f"BUDGET-03: {entry_label}: field 'envelope_snapshot.contract_version' "
            f"({snapshot.get('contract_version')!r}) != contract/profiles.yaml "
            f"({contract_doc.get('contract_version')!r})"
        )
    contract_profiles = contract_doc["profiles"]
    for prof_name in REQUIRED_PROFILES:
        rec_prof = profiles_map.get(prof_name)
        spec_prof = contract_profiles.get(prof_name)
        if not isinstance(rec_prof, dict) or not isinstance(spec_prof, dict):
            errors.append(
                f"HIST-01: {entry_label}: 'envelope_snapshot.profiles.{prof_name}' missing or invalid"
            )
            continue
        extra_prof_keys = sorted(set(rec_prof.keys()) - ALLOWED_PROFILE_SNAPSHOT_KEYS)
        if extra_prof_keys:
            errors.append(
                f"HIST-01: {entry_label}: 'envelope_snapshot.profiles.{prof_name}' contains "
                f"unexpected field(s): {', '.join(extra_prof_keys)}"
            )
        for key in MEASURED_PROFILE_KEYS:
            _check_envelope_citation(
                root,
                entry_label=entry_label,
                field_path=f"envelope_snapshot.profiles.{prof_name}.{key}",
                recorded_node=rec_prof.get(key),
                spec_node=spec_prof.get(key),
                is_build=False,
                git_ref=git_ref,
                errors=errors,
            )
        rec_env = rec_prof.get("envelope")
        spec_env = spec_prof.get("envelope")
        if not isinstance(rec_env, dict) or not isinstance(spec_env, dict):
            errors.append(
                f"HIST-01: {entry_label}: 'envelope_snapshot.profiles.{prof_name}.envelope' invalid"
            )
            continue
        extra_env_keys = sorted(set(rec_env.keys()) - ALLOWED_ENVELOPE_NODE_KEYS)
        if extra_env_keys:
            errors.append(
                f"HIST-01: {entry_label}: 'envelope_snapshot.profiles.{prof_name}.envelope' "
                f"contains unexpected field(s): {', '.join(extra_env_keys)}"
            )
        for env_key in ("build", *MEASURED_ENVELOPE_KEYS):
            spec_node = spec_env.get(env_key)
            if env_key != "build" and not isinstance(spec_node, dict):
                continue
            _check_envelope_citation(
                root,
                entry_label=entry_label,
                field_path=f"envelope_snapshot.profiles.{prof_name}.envelope.{env_key}",
                recorded_node=rec_env.get(env_key),
                spec_node=spec_node,
                is_build=(env_key == "build"),
                git_ref=git_ref,
                errors=errors,
            )


def _validate_threshold_field(item: dict[str, Any], value_label: str, errors: list[str]) -> None:
    if "threshold_pct" not in item or item["threshold_pct"] is None:
        errors.append(f"HIST-01: {value_label}: missing required field 'threshold_pct'")
        return
    thr = item["threshold_pct"]
    if isinstance(thr, str):
        if thr.strip().lower() == "none":
            if not _is_non_empty_str(item.get("threshold_reason")):
                errors.append(
                    f"HIST-01: {value_label}: field 'threshold_pct' is 'none' without 'threshold_reason'"
                )
            return
        errors.append(
            f"HIST-01: {value_label}: invalid field 'threshold_pct' value '{thr}' "
            "(expected non-negative number or 'none')"
        )
        return
    if not _is_finite_number(thr) or float(thr) < 0.0:
        errors.append(
            f"HIST-01: {value_label}: field 'threshold_pct' must be a non-negative finite number"
        )


def _validate_cause_shape(cause: Any, label: str, errors: list[str]) -> bool:
    if isinstance(cause, str):
        if not cause.strip():
            errors.append(f"HIST-01: {label}: field 'cause' must not be empty")
            return False
        return True
    if isinstance(cause, dict):
        extra = sorted(set(cause.keys()) - ALLOWED_CAUSE_KEYS)
        if extra:
            errors.append(f"HIST-01: {label}: 'cause' contains unexpected field(s): {', '.join(extra)}")
            return False
        if not cause or not all(_is_non_empty_str(v) for v in cause.values()):
            errors.append(f"HIST-01: {label}: 'cause' mapping values must all be non-empty strings")
            return False
        return True
    errors.append(f"HIST-01: {label}: field 'cause' must be a non-empty string or mapping")
    return False


def _is_substantive_cause_text(val: Any, min_len: int = 8) -> bool:
    if not _is_non_empty_str(val):
        return False
    norm = val.strip().lower()
    return (
        len(norm) >= min_len
        and norm not in PLACEHOLDER_CAUSE_VALUES
        and not NOT_INVESTIGATED_RE.search(norm)
    )


def _validate_cause_evidence(cause: Any, value_label: str, errors: list[str]) -> None:
    if cause is None:
        errors.append(f"HIST-01: {value_label}: missing required P01a field 'cause' with attribution and evidence")
        return
    if not _validate_cause_shape(cause, value_label, errors):
        return
    if isinstance(cause, dict):
        attr = str(cause.get("attribution") or "").strip()
        if not attr:
            errors.append(f"HIST-01: {value_label}: 'cause' mapping requires non-empty 'attribution'")
            return
        if attr.lower() == "unknown":
            tried_val = cause.get("tried")
            tried_str = str(tried_val or "")
            if (
                not _is_substantive_cause_text(tried_val, min_len=15)
                or not CAUSE_EVIDENCE_RE.search(tried_str)
                or not CAUSE_TARGET_RE.search(tried_str)
            ):
                errors.append(
                    f"HIST-01: {value_label}: 'cause' with attribution 'unknown' must name concrete investigation and target in 'tried'"
                )
        else:
            if (
                attr.lower() in PLACEHOLDER_CAUSE_VALUES
                or NOT_INVESTIGATED_RE.search(attr)
                or not (
                    _is_substantive_cause_text(cause.get("method"))
                    and _is_substantive_cause_text(cause.get("finding"))
                )
            ):
                errors.append(
                    f"HIST-01: {value_label}: 'cause' mapping requires non-placeholder 'attribution', 'method', and 'finding'"
                )
        return
    text = cause.strip()
    if text.lower() in PLACEHOLDER_CAUSE_VALUES or NOT_INVESTIGATED_RE.search(text):
        errors.append(
            f"HIST-01: {value_label}: 'cause' must cite attribution + evidence, or 'unknown' with what was tried"
        )
        return
    if text.lower().startswith("unknown"):
        rest = text[len("unknown") :].lstrip(" :;-")
        if (
            not _is_substantive_cause_text(rest, min_len=15)
            or not CAUSE_EVIDENCE_RE.search(rest)
            or not CAUSE_TARGET_RE.search(rest)
        ):
            errors.append(
                f"HIST-01: {value_label}: 'cause' starting with 'unknown' must name concrete investigation and target"
            )
        return
    if len(text) < 15 or not CAUSE_EVIDENCE_RE.search(text):
        errors.append(
            f"HIST-01: {value_label}: 'cause' must state how the attribution was shown (e.g. rerun at parent, profile, bisect)"
        )


def find_newest_comparable_baseline(
    root: Path,
    entry_rel: str,
    entry: dict[str, Any],
    key: tuple[str, str, str],
    *,
    entries_by_rel: dict[str, dict[str, Any]] | None = None,
    git_ref: str | None = None,
) -> tuple[str, Any] | None:
    """Return (rel_path, value) for the newest strictly-earlier comparable baseline committed in anchor_tip."""
    measured_commit = resolve_entry_commit(root, entry_rel, entry, anchor_ref=git_ref)
    if measured_commit is None:
        return None
    anchor_tip, _ = resolve_baseline_anchor(root, entry, measured_commit)
    # Always read candidate baselines from the pinned main anchor tree (never uncommitted/other-branch entries).
    committed_pool = load_committed_history_map(root, anchor_tip)
    if not committed_pool:
        return None
    entry_ts = str(entry.get("recorded_at_utc") or "")
    ordered = sorted(
        committed_pool.items(),
        key=lambda pair: (str(pair[1].get("recorded_at_utc") or ""), pair[0]),
        reverse=True,
    )
    for cand_rel, cand_data in ordered:
        if cand_rel == entry_rel:
            continue
        cand_ts = str(cand_data.get("recorded_at_utc") or "")
        if entry_ts and (not cand_ts or cand_ts >= entry_ts):
            continue
        if any(
            cand_data.get(field) != entry.get(field)
            for field in ("device_or_host", "build", "os_version", "tool_versions")
        ):
            continue
        cand_commit = resolve_entry_commit(root, cand_rel, cand_data, anchor_ref=anchor_tip)
        if (
            cand_commit is None
            or cand_commit == measured_commit
            or run_git(root, ["merge-base", "--is-ancestor", cand_commit, measured_commit], check=False).returncode != 0
            or run_git(root, ["merge-base", "--is-ancestor", cand_commit, anchor_tip], check=False).returncode != 0
        ):
            continue
        for prev in cand_data.get("values") or []:
            if (
                isinstance(prev, dict)
                and prev.get("status") != "blocked"
                and (prev.get("metric"), prev.get("statistic"), prev.get("workload")) == key
                and prev.get("value") is not None
            ):
                return cand_rel, prev["value"]
    return None


def _validate_baseline_and_cause(
    root: Path,
    entry: dict[str, Any],
    item: dict[str, Any],
    value_label: str,
    *,
    entries_by_rel: dict[str, dict[str, Any]] | None,
    git_ref: str | None,
    errors: list[str],
) -> None:
    entry_rel = value_label.split(": values[", 1)[0]
    key = (str(item.get("metric") or ""), str(item.get("statistic") or ""), str(item.get("workload") or ""))
    newest_base = find_newest_comparable_baseline(
        root, entry_rel, entry, key, entries_by_rel=entries_by_rel, git_ref=git_ref
    )
    base_rec_raw = item.get("baseline_record")
    has_base_rec = _is_non_empty_str(base_rec_raw) and base_rec_raw.strip().lower() != "none"
    if not has_base_rec:
        if newest_base is not None:
            errors.append(
                f"HIST-01: {value_label}: missing required 'baseline_record' '{newest_base[0]}' "
                "(newest comparable entry on main's ancestry)"
            )
        return
    base_rec = base_rec_raw.strip()
    if not base_rec.startswith(f"{HISTORY_DIR_REL}/"):
        errors.append(
            f"HIST-01: {value_label}: field 'baseline_record' must point under '{HISTORY_DIR_REL}/'"
        )
        return
    base_val = item.get("baseline_value")
    if base_val is None:
        errors.append(
            f"HIST-01: {value_label}: field 'baseline_record' set without 'baseline_value'"
        )
        return
    measured_commit = resolve_entry_commit(root, entry_rel, entry, anchor_ref=git_ref)
    if measured_commit is None:
        errors.append(f"HIST-01: {value_label}: cannot resolve measured_commit for baseline ancestry check")
        return
    anchor_tip, anchor_err = resolve_baseline_anchor(root, entry, measured_commit)
    if anchor_err is not None:
        errors.append(f"HIST-01: {value_label}: {anchor_err}")
        return
    # Always load the cited baseline from the pinned main anchor blob (never working-tree edits).
    base_data = load_baseline_data(root, base_rec, entries_by_rel=None, git_ref=anchor_tip)
    if base_data is None:
        errors.append(
            f"HIST-01: {value_label}: field 'baseline_record' ('{base_rec}') does not exist in history at main anchor '{anchor_tip}'"
        )
        return
    entry_ts = str(entry.get("recorded_at_utc") or "")
    base_ts = str(base_data.get("recorded_at_utc") or "")
    if entry_ts and (not base_ts or base_ts >= entry_ts):
        errors.append(
            f"HIST-01: {value_label}: 'baseline_record' ('{base_rec}') was recorded at or after this entry"
        )
        return

    for compat_field in ("device_or_host", "build", "os_version", "tool_versions"):
        if base_data.get(compat_field) != entry.get(compat_field):
            errors.append(
                f"HIST-01: {value_label}: 'baseline_record' ('{base_rec}') does not match "
                f"entry '{compat_field}' (P01a requires comparable host, OS, and tool versions)"
            )
            return

    base_commit = resolve_entry_commit(root, base_rec, base_data, anchor_ref=anchor_tip)
    if (
        base_commit is None
        or base_commit == measured_commit
        or run_git(root, ["merge-base", "--is-ancestor", base_commit, measured_commit], check=False).returncode != 0
        or run_git(root, ["merge-base", "--is-ancestor", base_commit, anchor_tip], check=False).returncode != 0
    ):
        errors.append(
            f"HIST-01: {value_label}: 'baseline_record' ('{base_rec}') commit "
            f"'{base_data.get('measured_commit')}' is not an earlier commit on main's ancestry"
        )
        return

    if newest_base is not None and base_rec != newest_base[0]:
        errors.append(
            f"HIST-01: {value_label}: 'baseline_record' ('{base_rec}') is not the newest "
            f"comparable baseline ('{newest_base[0]}') on main's ancestry"
        )
        return

    matched_row = next(
        (
            prev
            for prev in (base_data.get("values") or [])
            if isinstance(prev, dict)
            and prev.get("status") != "blocked"
            and (prev.get("metric"), prev.get("statistic"), prev.get("workload")) == key
            and prev.get("value") is not None
        ),
        None,
    )
    if matched_row is None:
        errors.append(
            f"HIST-01: {value_label}: 'baseline_record' ('{base_rec}') has no matching non-blocked row for {key}"
        )
        return
    actual_base = matched_row["value"]
    if type(base_val) is not type(actual_base) or base_val != actual_base:
        errors.append(
            f"HIST-01: {value_label}: field 'baseline_value' ({base_val!r}) does not match "
            f"'{base_rec}' ({actual_base!r})"
        )
        return

    val = item.get("value")
    thr = item.get("threshold_pct")
    if _is_finite_number(val) and _is_finite_number(actual_base) and _is_finite_number(thr):
        if float(actual_base) != 0.0:
            delta_pct = abs((float(val) - float(actual_base)) / abs(float(actual_base)) * 100.0)
            if delta_pct > float(thr):
                _validate_cause_evidence(item.get("cause"), value_label, errors)
        elif float(val) != 0.0 and float(thr) == 0.0:
            _validate_cause_evidence(item.get("cause"), value_label, errors)


def _validate_value_item(
    root: Path,
    entry: dict[str, Any],
    item: Any,
    idx: int,
    entry_label: str,
    seen_keys: set[tuple[str, str, str]],
    *,
    entries_by_rel: dict[str, dict[str, Any]] | None,
    git_ref: str | None,
    errors: list[str],
) -> None:
    if not isinstance(item, dict):
        errors.append(f"HIST-01: {entry_label}: values[{idx}] must be a mapping")
        return
    extra_keys = sorted(set(item.keys()) - ALLOWED_VALUE_KEYS)
    if extra_keys:
        errors.append(
            f"HIST-01: {entry_label}: values[{idx}] contains unexpected field(s): {', '.join(extra_keys)}"
        )
    raw_metric = item.get("metric")
    raw_stat = item.get("statistic")
    raw_unit = item.get("unit")
    raw_workload = item.get("workload")
    metric = raw_metric.strip() if isinstance(raw_metric, str) else ""
    statistic = raw_stat.strip() if isinstance(raw_stat, str) else ""
    unit = raw_unit.strip() if isinstance(raw_unit, str) else ""
    workload = raw_workload.strip() if isinstance(raw_workload, str) else ""
    value_label = f"{entry_label}: values[{idx}] ({metric or 'unnamed'})"

    meta_valid = True
    for field_name, raw_val, field_val in (
        ("metric", raw_metric, metric),
        ("statistic", raw_stat, statistic),
        ("unit", raw_unit, unit),
        ("workload", raw_workload, workload),
    ):
        if not isinstance(raw_val, str) or not field_val:
            errors.append(f"HIST-01: {value_label}: field '{field_name}' must be a non-empty string")
            meta_valid = False
        elif FORBIDDEN_QUALITY_OR_COMPARISON_RE.search(field_val):
            errors.append(
                f"HIST-01: {value_label}: field '{field_name}' ('{field_val}') violates "
                "runnability/performance-only rule (no quality scores or model comparisons)"
            )
    if metric and metric not in ALLOWED_HISTORY_METRICS:
        errors.append(
            f"HIST-01: {value_label}: metric '{metric}' is outside the allowed "
            "runnability and performance metric vocabulary"
        )
    if meta_valid and not WORKLOAD_RE.match(workload):
        errors.append(
            f"HIST-01: {value_label}: field 'workload' ('{workload}') must match allowed workload grammar"
        )
    if meta_valid:
        key = (metric, statistic, workload)
        if key in seen_keys:
            errors.append(
                f"HIST-01: {value_label}: duplicate (metric, statistic, workload) key {key}"
            )
        seen_keys.add(key)
    if not _is_non_empty_str(item.get("command")):
        errors.append(f"HIST-01: {value_label}: missing required source field 'command'")
    _validate_threshold_field(item, value_label, errors)

    if item.get("cause") is not None:
        _validate_cause_evidence(item.get("cause"), value_label, errors)
    if item.get("profile") is not None and item.get("profile") not in REQUIRED_PROFILES:
        errors.append(f"HIST-01: {value_label}: invalid field 'profile' ('{item.get('profile')}')")
    for bound_key in ("min_value", "max_value"):
        if item.get(bound_key) is not None and not _is_finite_number(item.get(bound_key)):
            errors.append(f"HIST-01: {value_label}: field '{bound_key}' must be a finite number")
    for opt_str_field in ("status", "outcome", "blocked_reason", "threshold_reason", "baseline_record"):
        opt_val = item.get(opt_str_field)
        if opt_val is not None and not isinstance(opt_val, str):
            errors.append(f"HIST-01: {value_label}: field '{opt_str_field}' must be a string")
    if not meta_valid:
        return

    status_str = item.get("status").strip() if isinstance(item.get("status"), str) else ""
    outcome_str = item.get("outcome").strip() if isinstance(item.get("outcome"), str) else ""
    is_blocked = (
        status_str == "blocked"
        or outcome_str == "blocked"
        or _is_non_empty_str(item.get("blocked_reason"))
    )
    if is_blocked:
        if not _is_non_empty_str(item.get("blocked_reason")):
            errors.append(
                f"HIST-01: {value_label}: blocked value missing required field 'blocked_reason'"
            )
        if item.get("value") is not None:
            errors.append(
                f"HIST-01: {value_label}: blocked value must set 'value' to null (never invent a number)"
            )
        if outcome_str != "blocked":
            errors.append(f"HIST-01: {value_label}: blocked value must set 'outcome' to 'blocked'")
        return

    val = item.get("value")
    if unit == "boolean":
        if not isinstance(val, bool):
            errors.append(f"HIST-01: {value_label}: boolean metric must have boolean 'value'")
    elif not _is_finite_number(val):
        errors.append(f"HIST-01: {value_label}: field 'value' must be a finite number")

    if item.get("outcome") is not None and outcome_str not in VALID_OUTCOMES:
        errors.append(f"HIST-01: {value_label}: invalid field 'outcome' ('{item.get('outcome')}')")
    _validate_baseline_and_cause(
        root,
        entry,
        item,
        value_label,
        entries_by_rel=entries_by_rel,
        git_ref=git_ref,
        errors=errors,
    )


def _validate_top_level_metadata(
    entry: dict[str, Any], entry_label: str, errors: list[str]
) -> None:
    extra_top = sorted(set(entry.keys()) - ALLOWED_TOP_LEVEL_KEYS)
    if extra_top:
        errors.append(
            f"HIST-01: {entry_label}: unexpected top-level field(s) outside schema: {', '.join(extra_top)}"
        )
    if entry.get("schema") != 1:
        errors.append(f"HIST-01: {entry_label}: field 'schema' must be 1")
    if not _is_non_empty_str(entry.get("record_id")):
        errors.append(f"HIST-01: {entry_label}: missing required field 'record_id'")
    recorded_at = entry.get("recorded_at_utc")
    if not _is_non_empty_str(recorded_at) or not UTC_TIMESTAMP_RE.match(recorded_at):
        errors.append(
            f"HIST-01: {entry_label}: field 'recorded_at_utc' must be UTC ISO-8601 YYYY-MM-DDTHH:MM:SSZ"
        )
    measured_commit = entry.get("measured_commit")
    if not _is_non_empty_str(measured_commit) or not SHA40_RE.match(measured_commit):
        errors.append(
            f"HIST-01: {entry_label}: field 'measured_commit' must be a 40-char lowercase git SHA"
        )
    tree_hash = entry.get("code_tree_hash")
    if not _is_non_empty_str(tree_hash) or not SHA256_TAGGED_RE.match(tree_hash):
        errors.append(
            f"HIST-01: {entry_label}: field 'code_tree_hash' must match sha256:<64-hex>"
        )
    device_class = entry.get("device_or_host")
    if not _is_non_empty_str(device_class) or device_class not in ALLOWED_DEVICE_OR_HOST_CLASSES:
        errors.append(
            f"HIST-01: {entry_label}: field 'device_or_host' ('{device_class}') must be an allowed "
            "host or device class without device identifiers"
        )
    build_kind = entry.get("build")
    if build_kind is not None and (
        not _is_non_empty_str(build_kind) or build_kind not in ALLOWED_BUILD_KINDS
    ):
        errors.append(
            f"HIST-01: {entry_label}: field 'build' ('{build_kind}') must be one of {sorted(ALLOWED_BUILD_KINDS)}"
        )
    if entry.get("experiment") is not None and not isinstance(entry.get("experiment"), bool):
        errors.append(f"HIST-01: {entry_label}: field 'experiment' must be a boolean")
    if entry.get("experiment_envelope") is not None and not isinstance(entry.get("experiment_envelope"), dict):
        errors.append(f"HIST-01: {entry_label}: field 'experiment_envelope' must be a mapping")
    hw_model = entry.get("hardware_model")
    if hw_model is not None and (
        not _is_non_empty_str(hw_model) or not HARDWARE_MODEL_RE.match(hw_model.strip())
    ):
        errors.append(
            f"HIST-01: {entry_label}: field 'hardware_model' ('{hw_model}') must be a hardware class "
            "identifier (e.g. Mac16,12 or iPad15,3), never a hostname or device name"
        )
    os_ver = entry.get("os_version")
    if (
        not isinstance(os_ver, dict)
        or set(os_ver.keys()) != ALLOWED_OS_VERSION_KEYS
        or not all(_is_non_empty_str(os_ver.get(k)) for k in ALLOWED_OS_VERSION_KEYS)
    ):
        errors.append(
            f"HIST-01: {entry_label}: field 'os_version' must specify only non-empty name, version, and build"
        )
    tools = entry.get("tool_versions")
    if not isinstance(tools, dict) or not tools or not all(
        _is_non_empty_str(k) and _is_non_empty_str(v) for k, v in tools.items()
    ):
        errors.append(
            f"HIST-01: {entry_label}: field 'tool_versions' must be a non-empty string mapping"
        )
    outcome = entry.get("outcome")
    if not _is_non_empty_str(outcome) or outcome not in VALID_OUTCOMES:
        errors.append(
            f"HIST-01: {entry_label}: field 'outcome' must be one of {sorted(VALID_OUTCOMES)}"
        )
    if (
        outcome == "blocked"
        and isinstance(os_ver, dict)
        and (os_ver.get("version") != "unknown" or os_ver.get("build") != "unknown")
    ):
        errors.append(
            f"HIST-01: {entry_label}: blocked entry must record os_version.version and build as 'unknown'"
        )
    top_workload = entry.get("workload")
    if top_workload is not None and (
        not _is_non_empty_str(top_workload) or not WORKLOAD_RE.match(top_workload.strip())
    ):
        errors.append(f"HIST-01: {entry_label}: field 'workload' must match allowed workload grammar")
    if entry.get("cause") is not None:
        _validate_cause_evidence(entry.get("cause"), entry_label, errors)


def validate_history_entry(
    root: Path,
    entry: dict[str, Any],
    entry_label: str,
    *,
    entries_by_rel: dict[str, dict[str, Any]] | None = None,
    git_ref: str | None = None,
) -> list[str]:
    """Validate one metrics history entry dict against HIST-01, A1, A2, and P01a record fields."""
    if not isinstance(entry, dict):
        return [f"HIST-01: {entry_label}: entry root must be a JSON object"]
    errors: list[str] = []
    _validate_top_level_metadata(entry, entry_label, errors)
    resolved_for_anchor = resolve_entry_commit(root, entry_label, entry, anchor_ref=git_ref)
    if resolved_for_anchor is not None and entry.get("baseline_main_commit") is not None:
        _, anchor_err = resolve_baseline_anchor(root, entry, resolved_for_anchor)
        if anchor_err is not None:
            errors.append(f"HIST-01: {entry_label}: {anchor_err}")
    measured_commit = entry.get("measured_commit")
    tree_hash = entry.get("code_tree_hash")
    if (
        isinstance(measured_commit, str)
        and SHA40_RE.match(measured_commit)
        and isinstance(tree_hash, str)
        and SHA256_TAGGED_RE.match(tree_hash)
        and run_git(root, ["cat-file", "-e", f"{measured_commit}^{{commit}}"], check=False).returncode == 0
    ):
        actual_hash = compute_code_tree_hash(root, ref=measured_commit)
        if tree_hash != actual_hash:
            errors.append(
                f"HIST-01: {entry_label}: field 'code_tree_hash' ('{tree_hash}') does not match "
                f"measured_commit '{measured_commit}' ('{actual_hash}')"
            )
    _scan_identifiers(entry, "", entry_label, errors)
    _validate_envelope_snapshot(root, entry, entry_label, git_ref=git_ref, errors=errors)

    values = entry.get("values")
    if not isinstance(values, list) or not values:
        errors.append(f"HIST-01: {entry_label}: field 'values' must be a non-empty list")
        return errors

    seen_keys: set[tuple[str, str, str]] = set()
    for idx, item in enumerate(values):
        _validate_value_item(
            root,
            entry,
            item,
            idx,
            entry_label,
            seen_keys,
            entries_by_rel=entries_by_rel,
            git_ref=git_ref,
            errors=errors,
        )
    return errors
