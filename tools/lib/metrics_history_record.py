"""Append-only HIST-01 metrics history recorder and noise-band calculator (069a)."""

from __future__ import annotations

import datetime as dt
import json
import os
import platform
import shlex
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

from .contract_checks import (
    MEASURED_ENVELOPE_KEYS,
    MEASURED_PROFILE_KEYS,
    REQUIRED_PROFILES,
    _load_yaml_text,
)
from .git_utils import run_git
from .metrics_history import (
    HISTORY_DIR_REL,
    _dirty_measured_paths,
    load_history_entries,
    validate_history_entry,
)
from .metrics_history_git import (
    SHA40_RE,
    resolve_effective_measured_commit,
    resolve_main_ref_for_check,
)
from .metrics_history_schema import (
    compute_code_tree_hash,
    find_newest_comparable_baseline,
)

HOST_MAC_CLASSES = frozenset({"floor-mac", "host-mac", "ci-macos"})
HOST_LINUX_CLASSES = frozenset({"host-linux", "ci-ubuntu"})


def compute_noise_band_pct(samples: list[float]) -> float | str:
    """Compute 069a noise band: max percent deviation from median across >= 3 runs."""
    if len(samples) < 3:
        raise ValueError("Noise band requires at least 3 samples on one commit")
    med = statistics.median(samples)
    if med == 0.0:
        return 0.0 if all(val == 0.0 for val in samples) else "none"
    max_dev = max(abs(val - med) / abs(med) * 100.0 for val in samples)
    return round(max_dev, 2)


def extract_envelope_snapshot(root: Path, ref: str) -> dict[str, Any]:
    """Read contract/profiles.yaml and extract every BUDGET-03 cited envelope value."""
    proc = run_git(root, ["show", f"{ref}:contract/profiles.yaml"], check=False)
    raw = (
        proc.stdout.decode("utf-8", errors="replace")
        if proc.returncode == 0
        else (root / "contract" / "profiles.yaml").read_text(encoding="utf-8")
    )
    profiles_doc = _load_yaml_text(raw, "contract/profiles.yaml")
    profiles = profiles_doc["profiles"]
    out_profiles: dict[str, Any] = {}
    for prof_name in REQUIRED_PROFILES:
        spec = profiles[prof_name]
        prof_out: dict[str, Any] = {}
        for key in MEASURED_PROFILE_KEYS:
            node = spec[key]
            prof_out[key] = {"value": node["value"], "source": node["cites"]}
        env = spec["envelope"]
        build = env["build"]
        env_out: dict[str, Any] = {
            "build": {
                "xcframework_release_tag": build["xcframework_release_tag"],
                "binary_sha256": dict(build["binary_sha256"]),
                "source": build["cites"],
            }
        }
        for env_key in MEASURED_ENVELOPE_KEYS:
            node = env.get(env_key)
            if isinstance(node, dict) and "value" in node:
                env_out[env_key] = {"value": node["value"], "source": node["cites"]}
        prof_out["envelope"] = env_out
        out_profiles[prof_name] = prof_out

    return {
        "contract_version": int(profiles_doc["contract_version"]),
        "profiles": out_profiles,
    }


def _run_short_cmd(cmd: list[str]) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        return "unavailable"
    return " ".join(proc.stdout.strip().splitlines())


def detect_host_environment() -> tuple[str, dict[str, str], dict[str, str]]:
    """Detect hardware model, OS version, and tool versions without personal identifiers."""
    system = platform.system()
    python_ver = f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"
    if system == "Darwin":
        hw_model = _run_short_cmd(["sysctl", "-n", "hw.model"])
        os_ver = {
            "name": _run_short_cmd(["sw_vers", "-productName"]),
            "version": _run_short_cmd(["sw_vers", "-productVersion"]),
            "build": _run_short_cmd(["sw_vers", "-buildVersion"]),
        }
        swift_raw = _run_short_cmd(["swift", "--version"])
        swift_ver = swift_raw.split(" (", 1)[0] if swift_raw != "unavailable" else "unavailable"
        xcode_ver = _run_short_cmd(["xcodebuild", "-version"])
        tools = {"swift": swift_ver, "xcode": xcode_ver, "python": python_ver}
        return hw_model, os_ver, tools
    os_ver = {
        "name": system or "Linux",
        "version": platform.release() or "unknown",
        "build": platform.machine() or "unknown",
    }
    return platform.machine() or "unknown", os_ver, {"python": python_ver}


def _find_profile_device_checks(
    profile: str,
    report_data: dict[str, Any],
) -> dict[str, Any]:
    """Locate device_checks for profile in `decisions check --report` JSON."""
    profiles = report_data.get("profiles")
    if isinstance(profiles, list):
        for entry in profiles:
            if isinstance(entry, dict) and entry.get("profile") == profile:
                checks = entry.get("device_checks")
                if isinstance(checks, dict):
                    return checks
    device_checks = report_data.get("device_checks")
    if isinstance(device_checks, dict):
        nested = device_checks.get(profile)
        if isinstance(nested, dict):
            return nested
    return {}


def validate_decisions_check_command(profile: str, command: str) -> None:
    """Validate that a decisions-check source command builds/invokes decisions check for profile."""
    text = command.strip()
    if not text or "<" in text or ">" in text:
        raise ValueError(
            f"HIST-01: invalid --decisions-check-command for '{profile}': must be a runnable command without placeholders"
        )
    parts = [part.strip() for part in text.split("&&")]
    allowed_setup_steps = {
        "swift build --disable-keychain --product decisions",
        "swift build --disable-keychain --product decisions-reference",
        'BIN_DIR="$(swift build --disable-keychain --show-bin-path)"',
        "BIN_DIR=$(swift build --disable-keychain --show-bin-path)",
    }
    if not parts or len(parts) > 4:
        raise ValueError(
            f"HIST-01: --decisions-check-command for '{profile}' must be a clean build + decisions check invocation"
        )
    for setup in parts[:-1]:
        if setup not in allowed_setup_steps:
            raise ValueError(
                f"HIST-01: unsupported setup step in --decisions-check-command for '{profile}': '{setup}'"
            )
    exec_part = parts[-1]
    try:
        tokens = shlex.split(exec_part)
    except ValueError as exc:
        raise ValueError(f"HIST-01: unparseable --decisions-check-command for '{profile}': {exc}") from exc

    setup_set = set(parts[:-1])
    required_builds = (
        "swift build --disable-keychain --product decisions",
        "swift build --disable-keychain --product decisions-reference",
    )
    has_bin_dir = (
        'BIN_DIR="$(swift build --disable-keychain --show-bin-path)"' in setup_set
        or "BIN_DIR=$(swift build --disable-keychain --show-bin-path)" in setup_set
    )
    if len(tokens) >= 4 and tokens[:4] == ["swift", "run", "decisions", "check"]:
        if not all(step in setup_set for step in required_builds) or not has_bin_dir:
            raise ValueError(
                f"HIST-01: --decisions-check-command for '{profile}' must build both 'decisions' and "
                "'decisions-reference' and resolve BIN_DIR before invoking decisions check"
            )
        rest = tokens[4:]
    elif len(tokens) >= 2 and tokens[1] == "check" and (
        tokens[0] in ("decisions", "$BIN_DIR/decisions") or tokens[0].endswith("/decisions")
    ):
        if not all(step in setup_set for step in required_builds) or not has_bin_dir:
            raise ValueError(
                f"HIST-01: --decisions-check-command for '{profile}' must build both 'decisions' and "
                "'decisions-reference' and resolve BIN_DIR before invoking decisions check"
            )
        rest = tokens[2:]
    else:
        raise ValueError(
            f"HIST-01: --decisions-check-command for '{profile}' must invoke 'decisions check' directly (not '{tokens[0] if tokens else ''}')"
        )

    flags: dict[str, str] = {}
    idx = 0
    while idx < len(rest):
        tok = rest[idx]
        if tok.startswith("--"):
            if idx + 1 >= len(rest) or rest[idx + 1].startswith("--") or not rest[idx + 1].strip():
                raise ValueError(
                    f"HIST-01: --decisions-check-command for '{profile}' missing value for flag '{tok}'"
                )
            flags[tok] = rest[idx + 1].strip()
            idx += 2
        else:
            raise ValueError(
                f"HIST-01: unexpected positional argument '{tok}' in --decisions-check-command for '{profile}'"
            )

    if flags.get("--profile") != profile:
        raise ValueError(
            f"HIST-01: --decisions-check-command --profile ('{flags.get('--profile')}') != '{profile}'"
        )
    required_flags = ("--manifest", "--contract-dir", "--reference-bin")
    if profile == "ios-decision":
        required_flags = (*required_flags, "--derivation-record", "--parent-model")
    for req in required_flags:
        if req not in flags:
            raise ValueError(
                f"HIST-01: --decisions-check-command for '{profile}' missing required flag '{req}'"
            )


def _portable_arg_path(root: Path, path: Path, env_var: str) -> str:
    """Format a path as repo-relative if inside root, else $<env_var>/<basename> without machine paths."""
    resolved_root = root.resolve()
    resolved_path = path.resolve()
    if resolved_root in resolved_path.parents:
        return resolved_path.relative_to(resolved_root).as_posix()
    return f"${env_var}/{path.name}"


def run_decisions_check_with_provenance(
    root: Path,
    *,
    profile: str,
    manifest: Path,
    report_out: Path,
    derivation_record: Path | None = None,
    parent_model: Path | None = None,
) -> tuple[Path, str, int]:
    """Build fresh binaries on a clean pinned HEAD, run decisions check, and stamp source_commit."""
    dirty = _dirty_measured_paths(root)
    if dirty:
        raise ValueError(
            "HIST-01: uncommitted changes on measured path(s) block commit-bound decisions check: "
            + ", ".join(dirty)
        )
    head_before = (
        run_git(root, ["rev-parse", "--verify", "HEAD^{commit}"]).stdout.decode("utf-8").strip()
    )
    commit_sha, walk_err = resolve_effective_measured_commit(root, head=head_before)
    if walk_err is not None or commit_sha is None:
        raise ValueError(walk_err or "HIST-01: failed to resolve effective measured commit")
    tree_before = compute_code_tree_hash(root, ref=commit_sha)
    build_proc = subprocess.run(
        ["swift", "build", "--disable-keychain", "-Xswiftc", "-warnings-as-errors"],
        cwd=root, capture_output=True, text=True, check=False,
    )
    if build_proc.returncode != 0:
        raise ValueError(
            f"HIST-01: full-package swift build failed (exit {build_proc.returncode}): "
            f"{build_proc.stderr.strip() or build_proc.stdout.strip()}"
        )
    bin_proc = subprocess.run(
        ["swift", "build", "--disable-keychain", "--show-bin-path"],
        cwd=root,
        capture_output=True,
        text=True,
        check=True,
    )
    bin_dir = Path(bin_proc.stdout.strip().splitlines()[-1])
    with tempfile.TemporaryDirectory(prefix="decisions-check-out-") as tmp_dir:
        fresh_report = Path(tmp_dir) / "report.json"
        cmd = [
            str(bin_dir / "decisions"),
            "check",
            "--manifest",
            str(manifest),
            "--profile",
            profile,
            "--contract-dir",
            str(root / "contract"),
            "--reference-bin",
            str(bin_dir / "decisions-reference"),
            "--report",
            str(fresh_report),
        ]
        if derivation_record is not None:
            cmd.extend(["--derivation-record", str(derivation_record)])
        if parent_model is not None:
            cmd.extend(["--parent-model", str(parent_model)])
        run_proc = subprocess.run(cmd, cwd=root, capture_output=True, text=True, check=False)
        # Verify checkout stayed pinned on the exact same commit and clean measured tree before stamping.
        head_after = (
            run_git(root, ["rev-parse", "--verify", "HEAD^{commit}"]).stdout.decode("utf-8").strip()
        )
        dirty_after = _dirty_measured_paths(root)
        eff_after, _ = resolve_effective_measured_commit(root, head=head_after)
        if (
            head_after != head_before
            or eff_after != commit_sha
            or dirty_after
            or compute_code_tree_hash(root, ref=commit_sha) != tree_before
        ):
            raise ValueError(
                "HIST-01: checkout changed during run-decisions-check; refusing to stamp source_commit"
            )
        # Preserve only a report freshly written by this invocation (never a pre-existing file at report_out).
        data: dict[str, Any] | None = None
        if fresh_report.is_file():
            try:
                parsed = json.loads(fresh_report.read_text(encoding="utf-8"))
                if isinstance(parsed, dict) and _find_profile_device_checks(profile, parsed):
                    data = parsed
            except (OSError, json.JSONDecodeError):
                data = None
        if data is None:
            raise ValueError(
                f"HIST-01: decisions check failed for '{profile}' without writing fresh device_checks "
                f"(exit {run_proc.returncode}): {run_proc.stderr.strip() or run_proc.stdout.strip()}"
            )
    report_out.parent.mkdir(parents=True, exist_ok=True)
    data["source_commit"] = commit_sha
    data["full_package_build"] = "pass"
    model_env = "IOS_MODEL_DIR" if profile == "ios-decision" else "MAC_MODEL_DIR"
    manifest_arg = _portable_arg_path(root, manifest, model_env)
    repro_parts = [
        "swift build --disable-keychain --product decisions &&",
        "swift build --disable-keychain --product decisions-reference &&",
        'BIN_DIR="$(swift build --disable-keychain --show-bin-path)" &&',
        f'"$BIN_DIR/decisions" check --manifest "{manifest_arg}"',
        f"--profile {profile} --contract-dir contract",
        '--reference-bin "$BIN_DIR/decisions-reference"',
    ]
    if derivation_record is not None:
        repro_parts.append(
            f'--derivation-record "{_portable_arg_path(root, derivation_record, "MANIFESTS_DIR")}"'
        )
    if parent_model is not None:
        repro_parts.append(
            f'--parent-model "{_portable_arg_path(root, parent_model, "MAC_MODEL_DIR")}"'
        )
    data["reproducible_command"] = " ".join(repro_parts)
    report_out.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    return report_out, commit_sha, run_proc.returncode


def extract_decisions_check_values(
    profile: str,
    report_data: dict[str, Any],
    command: str,
    *,
    expected_commit: str,
) -> list[dict[str, Any]]:
    """Extract HIST-01 fixture readout values from a commit-bound decisions check --report JSON."""
    validate_decisions_check_command(profile, command)
    report_commit = str(report_data.get("source_commit") or "").strip()
    if not report_commit or report_commit != expected_commit:
        raise ValueError(
            f"HIST-01: decisions check report for '{profile}' has source_commit "
            f"('{report_commit or 'missing'}') != --measured-commit '{expected_commit}' "
            "(generate the report via 'python3 tools/inference run-decisions-check')"
        )
    prof_checks = _find_profile_device_checks(profile, report_data)
    if not prof_checks:
        raise ValueError(
            f"HIST-01: decisions check report contains no 'device_checks' for profile '{profile}'"
        )
    model05 = prof_checks.get("model_05") or {}
    workload = f"decisions-check:{profile}"
    out: list[dict[str, Any]] = []

    dec01 = prof_checks.get("dec_01")
    if isinstance(dec01, dict):
        dec01_ok = (
            dec01.get("status") == "pass"
            and int(dec01.get("option_codes_validated") or 0) == 255
            and int(dec01.get("golden_request_count") or 0) > 0
        )
        out.append({
            "metric": "dec01_golden_pass", "statistic": "exact", "unit": "boolean",
            "value": dec01_ok, "workload": workload, "command": command,
            "threshold_pct": 0, "outcome": "pass" if dec01_ok else "fail",
        })
    if "full_package_build" in report_data:
        build_ok = report_data.get("full_package_build") == "pass"
        out.append({
            "metric": "full_package_build_pass", "statistic": "exact", "unit": "boolean",
            "value": build_ok, "workload": workload, "command": command,
            "threshold_pct": 0, "outcome": "pass" if build_ok else "fail",
        })
    if "all_finite" in model05:
        all_finite_raw = model05["all_finite"]
        if not isinstance(all_finite_raw, bool):
            raise ValueError(
                f"HIST-01: decisions check report for profile '{profile}' has non-boolean "
                f"model_05.all_finite ({all_finite_raw!r})"
            )
        out.append(
            {
                "metric": "readout_all_finite",
                "statistic": "exact",
                "unit": "boolean",
                "value": all_finite_raw,
                "workload": workload,
                "command": command,
                "threshold_pct": 0,
                "outcome": "pass" if all_finite_raw else "fail",
            }
        )
    m05_outcome = "pass" if model05.get("status") == "pass" else "fail"
    for report_key, metric_name in (
        ("max_abs_diff", "state_reuse_delta"),
        ("max_abs_diff_vs_cpu_reference", "reference_delta"),
    ):
        if report_key in model05:
            out.append(
                {
                    "metric": metric_name,
                    "statistic": "max",
                    "unit": "prob",
                    "value": float(model05[report_key]),
                    "workload": workload,
                    "command": command,
                    "threshold_pct": 0,
                    "outcome": m05_outcome,
                }
            )
    derivation = prof_checks.get("derivation") or {}
    m05_deriv = derivation.get("model_05_derivation") or {}
    exact_pieces = m05_deriv.get("exact_pieces") or {}
    if "max_abs_diff" in exact_pieces:
        out.append(
            {
                "metric": "trim_divergence",
                "statistic": "max",
                "unit": "prob",
                "value": float(exact_pieces["max_abs_diff"]),
                "workload": workload,
                "command": command,
                "threshold_pct": 0,
                "outcome": "pass" if exact_pieces.get("passed") else "fail",
            }
        )
    REQUIRED_PROFILE_READOUTS: dict[str, tuple[str, ...]] = {
        "macos-decision": ("readout_all_finite", "state_reuse_delta", "reference_delta"),
        "ios-decision": ("readout_all_finite", "state_reuse_delta", "trim_divergence"),
    }
    present = {row["metric"] for row in out}
    expected = REQUIRED_PROFILE_READOUTS.get(profile, ("readout_all_finite", "state_reuse_delta"))
    missing = [name for name in expected if name not in present]
    if missing:
        raise ValueError(
            f"HIST-01: decisions check report for profile '{profile}' is missing required "
            f"069a readout(s): {', '.join(missing)}"
        )
    return out


def _noise_or_none(samples: list[float]) -> tuple[float | str, str | None]:
    if len(samples) >= 3:
        band = compute_noise_band_pct(samples)
        if band == "none":
            return "none", "median is 0 across runs"
        return band, None
    return "none", "fewer than 3 runs available for noise band"


def _blocked_telemetry_row(
    metric: str, stat: str, unit: str, workload: str, command: str, field_name: str
) -> dict[str, Any]:
    reason = f"telemetry field '{field_name}' unavailable in bench report"
    return {
        "metric": metric,
        "statistic": stat,
        "unit": unit,
        "value": None,
        "workload": workload,
        "command": command,
        "threshold_pct": "none",
        "threshold_reason": reason,
        "status": "blocked",
        "blocked_reason": reason,
        "outcome": "blocked",
    }


def _parse_int_range(raw: str, name: str) -> tuple[int, int]:
    lo_s, sep, hi_s = raw.strip().partition("-")
    try:
        lo = int(lo_s)
        hi = int(hi_s) if sep else lo
    except ValueError as exc:
        raise ValueError(f"HIST-01: invalid --{name} value '{raw}'") from exc
    if lo <= 0 or hi < lo:
        raise ValueError(f"HIST-01: invalid --{name} range '{raw}'")
    return lo, hi


def _resolve_ios_real_load_command(
    report_data: dict[str, Any], command: str | None
) -> str:
    """Derive or parse-validate that the iOS real-load source command reproduces the report's workload."""
    tabs = report_data.get("safari_tabs_open")
    posts = report_data.get("post_count")
    fmin = report_data.get("min_filter_count")
    fmax = report_data.get("max_filter_count")
    runs_list = report_data.get("fresh_pid_runs") or []
    derived_parts = ['bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR"']
    if tabs is not None:
        derived_parts.append(f"--tabs {tabs}")
    if posts is not None:
        derived_parts.append(f"--posts {posts}")
    if fmin is not None and fmax is not None:
        derived_parts.append(f"--filters {fmin}-{fmax}")
    if isinstance(runs_list, list) and runs_list:
        derived_parts.append(f"--runs {len(runs_list)}")
    derived_cmd = " ".join(derived_parts)
    if not command or not command.strip():
        return derived_cmd
    cmd = command.strip()
    try:
        tokens = shlex.split(cmd)
    except ValueError as exc:
        raise ValueError(f"HIST-01: unparseable --ios-real-load-command: {exc}") from exc
    if len(tokens) >= 1 and tokens[0].endswith("bench/scripts/run-ios-real-load-qualification.sh"):
        arg_tokens = tokens[1:]
    elif len(tokens) >= 2 and Path(tokens[0]).name.startswith("python") and tokens[1].endswith(
        "bench/qualification/ios/run_ios_real_load_qualification.py"
    ):
        arg_tokens = tokens[2:]
    else:
        raise ValueError(
            "HIST-01: --ios-real-load-command must invoke bench/scripts/run-ios-real-load-qualification.sh"
        )
    # Parse runner flags strictly (no abbreviations, no --evaluate-only, no unknown flags).
    allowed_value_flags = frozenset(
        {"--tabs", "--posts", "--filters", "--runs", "--model-dir", "--build-dir", "--raw-out-dir", "--out-dir"}
    )
    parsed: dict[str, str] = {"--tabs": "12-15", "--posts": "20", "--filters": "3-5", "--runs": "3"}
    idx = 0
    while idx < len(arg_tokens):
        tok = arg_tokens[idx]
        if tok == "--skip-build":
            idx += 1
            continue
        if tok.startswith("--") and "=" in tok:
            k, v = tok.split("=", 1)
            if k not in allowed_value_flags:
                raise ValueError(f"HIST-01: unsupported or abbreviated flag '{k}' in --ios-real-load-command")
            if not v.strip() or v.strip().startswith("-"):
                raise ValueError(f"HIST-01: invalid value '{v}' for '{k}' in --ios-real-load-command")
            parsed[k] = v
            idx += 1
        elif tok.startswith("--"):
            if tok not in allowed_value_flags:
                raise ValueError(f"HIST-01: unsupported or abbreviated flag '{tok}' in --ios-real-load-command")
            if (
                idx + 1 >= len(arg_tokens)
                or arg_tokens[idx + 1].startswith("-")
                or not arg_tokens[idx + 1].strip()
            ):
                raise ValueError(f"HIST-01: --ios-real-load-command missing value for '{tok}'")
            parsed[tok] = arg_tokens[idx + 1]
            idx += 2
        else:
            raise ValueError(f"HIST-01: unexpected positional arg '{tok}' in --ios-real-load-command")

    eff_posts = int(parsed["--posts"])
    eff_runs = int(parsed["--runs"])
    eff_t_lo, eff_t_hi = _parse_int_range(parsed["--tabs"], "tabs")
    eff_target_tabs = min(eff_t_hi, max(eff_t_lo, 14))
    eff_f_lo, eff_f_hi = _parse_int_range(parsed["--filters"], "filters")

    if posts is not None and eff_posts != int(posts):
        raise ValueError(
            f"HIST-01: --ios-real-load-command effective --posts ({eff_posts}) != report post_count ({posts})"
        )
    if fmin is not None and fmax is not None and (eff_f_lo, eff_f_hi) != (int(fmin), int(fmax)):
        raise ValueError(
            f"HIST-01: --ios-real-load-command effective --filters ({eff_f_lo}-{eff_f_hi}) != report filters ({fmin}-{fmax})"
        )
    if tabs is not None and eff_target_tabs != int(tabs):
        raise ValueError(
            f"HIST-01: --ios-real-load-command effective target tabs ({eff_target_tabs}) != report safari_tabs_open ({tabs})"
        )
    runs_list = report_data.get("fresh_pid_runs") or []
    if isinstance(runs_list, list) and runs_list and eff_runs != len(runs_list):
        raise ValueError(
            f"HIST-01: --ios-real-load-command effective --runs ({eff_runs}) != report fresh_pid_runs ({len(runs_list)})"
        )
    return cmd


def extract_ios_real_load_values(
    report_data: dict[str, Any],
    command: str | None,
    *,
    expected_commit: str,
    expected_device_or_host: str,
    root: Path | None = None,
) -> tuple[list[dict[str, Any]], str | None, dict[str, str]]:
    """Extract 078p metrics, verifying commit/device/command provenance and preserving partial telemetry."""
    report_commit = str(report_data.get("source_commit") or "").strip()
    if not SHA40_RE.match(report_commit):
        raise ValueError(
            f"HIST-01: ios-real-load report source_commit ('{report_commit or 'missing'}') "
            "must be a full 40-char lowercase git SHA"
        )
    eff_report_commit = report_commit
    if report_commit != expected_commit and root is not None:
        resolved, _ = resolve_effective_measured_commit(root, head=report_commit)
        if resolved is not None:
            eff_report_commit = resolved
    if eff_report_commit != expected_commit:
        raise ValueError(
            f"HIST-01: ios-real-load report source_commit ('{report_commit}') "
            f"does not match --measured-commit '{expected_commit}'"
        )
    report_device = str(report_data.get("device_class") or "").strip()
    if not report_device or report_device != expected_device_or_host:
        raise ValueError(
            f"HIST-01: ios-real-load report device_class ('{report_device or 'missing'}') "
            f"does not match --device-or-host '{expected_device_or_host}' "
            "(record floor-mobile and floor-mac in separate history entries)"
        )
    resolved_command = _resolve_ios_real_load_command(report_data, command)
    hw_raw = str(report_data.get("hardware_model") or "").strip()
    hw_model: str | None = hw_raw or None
    if hw_model and hw_model.startswith("iPad"):
        os_name = "iPadOS"
    elif hw_model and hw_model.startswith("iPhone"):
        os_name = "iOS"
    else:
        os_name = "iPadOS" if expected_device_or_host in ("floor-mobile", "floor-ipad") else "iOS"
    os_ver = {
        "name": os_name,
        "version": str(report_data.get("os_version") or "unknown").strip(),
        "build": str(report_data.get("os_build") or "unknown").strip(),
    }

    runs = report_data.get("fresh_pid_runs") or []
    workload_parts: list[str] = []
    if report_data.get("safari_tabs_open") is not None:
        workload_parts.append(f"tabs={report_data['safari_tabs_open']}")
    if report_data.get("post_count") is not None:
        workload_parts.append(f"posts={report_data['post_count']}")
    if (
        report_data.get("min_filter_count") is not None
        or report_data.get("max_filter_count") is not None
    ):
        workload_parts.append(
            f"filters={report_data.get('min_filter_count', '?')}-{report_data.get('max_filter_count', '?')}"
        )
    workload = (
        f"bench:ios-real-load:{','.join(workload_parts)}"
        if workload_parts
        else "bench:ios-real-load"
    )
    outcome = "pass" if report_data.get("gate_passed") else "fail"

    peak_samples = [
        float(r["phys_footprint_peak_mib"])
        for r in runs
        if isinstance(r, dict) and r.get("phys_footprint_peak_mib") is not None
    ]
    prefill_samples = [
        float(r["prefill_p95_ms"])
        for r in runs
        if isinstance(r, dict) and r.get("prefill_p95_ms") is not None
    ]
    per_q_samples = [
        float(r["per_question_p95_ms"])
        for r in runs
        if isinstance(r, dict) and r.get("per_question_p95_ms") is not None
    ]

    metrics_spec: list[tuple[str, str, str, str, bool, list[float] | None]] = [
        ("phys_footprint_peak_mib", "peak", "MiB", "phys_footprint_peak_mib", False, peak_samples),
        ("cap_headroom_mib", "min", "MiB", "cap_headroom_mib", False, None),
        ("jetsam_headroom_mib", "min", "MiB", "jetsam_headroom_mib", False, None),
        ("state_prefill_p95_ms", "p95", "ms", "prefill_p95_ms", False, prefill_samples),
        ("decode_ms", "p95", "ms", "per_question_p95_ms", False, per_q_samples),
        ("ru_majflt", "max", "count", "during_posts_ru_majflt_delta", True, None),
        ("terminations", "exact", "count", "jetsam_kills", True, None),
    ]
    values: list[dict[str, Any]] = []
    for metric, stat, unit, raw_key, is_int, samples in metrics_spec:
        raw_val = report_data.get(raw_key)
        if raw_val is None:
            values.append(_blocked_telemetry_row(metric, stat, unit, workload, resolved_command, raw_key))
            continue
        row: dict[str, Any] = {
            "metric": metric,
            "statistic": stat,
            "unit": unit,
            "value": int(raw_val) if is_int else float(raw_val),
            "workload": workload,
            "command": resolved_command,
            "outcome": outcome,
        }
        if samples is not None:
            band, reason = _noise_or_none(samples)
            row["threshold_pct"] = band
            if reason is not None:
                row["threshold_reason"] = reason
        elif metric in ("terminations", "ru_majflt"):
            row["threshold_pct"] = 0
        else:
            row["threshold_pct"] = "none"
            row["threshold_reason"] = "derived headroom from peak footprint"
        values.append(row)
    return values, hw_model, os_ver


def default_blocked_workload(device_class: str) -> str:
    if device_class in ("floor-mobile", "floor-ipad", "floor-iphone"):
        return "ios-real-load"
    if device_class in HOST_MAC_CLASSES:
        return "decisions-check"
    return "bench"


def default_blocked_command(device_class: str, blocked_workload: str) -> str:
    if blocked_workload == "ios-real-load":
        return 'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --tabs 12-15 --posts 20 --filters 3-5'
    if blocked_workload == "decisions-check":
        return (
            "swift build --disable-keychain --product decisions && "
            "swift build --disable-keychain --product decisions-reference && "
            'BIN_DIR="$(swift build --disable-keychain --show-bin-path)" && '
            '"$BIN_DIR/decisions" check --manifest "$MAC_MODEL_DIR/macos-decision.release.json" '
            '--profile macos-decision --contract-dir contract --reference-bin "$BIN_DIR/decisions-reference"'
        )
    return f"python3 tools/inference check-device-perf # unavailable {device_class}"


def build_blocked_device_values(
    device_class: str,
    reason: str,
    command: str | None = None,
    *,
    blocked_workload: str | None = None,
) -> list[dict[str, Any]]:
    """Build blocked HIST-01 values for the unavailable workload's metrics (never inventing numbers, B5)."""
    kind = blocked_workload or default_blocked_workload(device_class)
    cmd = (command or "").strip() or default_blocked_command(device_class, kind)
    if kind == "ios-real-load":
        workload = "bench:ios-real-load"
        specs = (
            ("phys_footprint_peak_mib", "peak", "MiB"),
            ("cap_headroom_mib", "min", "MiB"),
            ("jetsam_headroom_mib", "min", "MiB"),
            ("state_prefill_p95_ms", "p95", "ms"),
            ("decode_ms", "p95", "ms"),
            ("ru_majflt", "max", "count"),
            ("terminations", "exact", "count"),
        )
    elif kind == "decisions-check":
        workload = "decisions-check:macos-decision"
        specs = (
            ("readout_all_finite", "exact", "boolean"),
            ("state_reuse_delta", "max", "prob"),
            ("reference_delta", "max", "prob"),
        )
    else:
        workload = f"bench:{device_class}"
        specs = (
            ("engine_peak_mib", "peak", "MiB"),
            ("cap_headroom_mib", "min", "MiB"),
            ("item_latency_p95_ms", "p95", "ms"),
        )
    return [
        {
            "metric": metric,
            "statistic": stat,
            "unit": unit,
            "value": None,
            "workload": workload,
            "command": cmd,
            "threshold_pct": "none",
            "threshold_reason": f"device unavailable: {reason}",
            "status": "blocked",
            "blocked_reason": reason,
            "outcome": "blocked",
        }
        for metric, stat, unit in specs
    ]


def attach_baselines(
    root: Path,
    *,
    entry_rel: str,
    entry_probe: dict[str, Any],
    values: list[dict[str, Any]],
) -> dict[str, dict[str, Any]]:
    """Attach baseline_record and baseline_value from the newest comparable entry on main's ancestry."""
    existing, _ = load_history_entries(root)
    entries_by_rel = {loaded.rel_path: loaded.data for loaded in existing}
    for item in values:
        if item.get("status") == "blocked" or item.get("outcome") == "blocked":
            continue
        key = (
            str(item.get("metric") or ""),
            str(item.get("statistic") or ""),
            str(item.get("workload") or ""),
        )
        matched = find_newest_comparable_baseline(
            root, entry_rel, entry_probe, key, entries_by_rel=entries_by_rel
        )
        if matched is not None:
            item["baseline_record"], item["baseline_value"] = matched
    return entries_by_rel


def _default_device_metadata(
    device_or_host: str,
    detected_hw: str,
    detected_os: dict[str, str],
    *,
    is_blocked: bool = False,
) -> tuple[str | None, dict[str, str]]:
    """Use host hardware/OS only when measuring the matching live local host; else mark target OS unknown."""
    system = platform.system()
    matches_local = (not is_blocked) and (
        (system == "Darwin" and device_or_host in HOST_MAC_CLASSES)
        or (system == "Linux" and device_or_host in HOST_LINUX_CLASSES)
    )
    if matches_local:
        return detected_hw, detected_os
    if device_or_host in ("floor-mobile", "floor-ipad"):
        os_name = "iPadOS"
    elif device_or_host == "floor-iphone":
        os_name = "iOS"
    elif device_or_host in HOST_MAC_CLASSES:
        os_name = "macOS"
    elif device_or_host in HOST_LINUX_CLASSES:
        os_name = "Linux"
    else:
        os_name = "unknown"
    return None, {"name": os_name, "version": "unknown", "build": "unknown"}


def _write_exclusive_append_only(
    root: Path,
    *,
    history_dir: Path,
    utc_stamp_file: str,
    device_or_host: str,
    short_sha: str,
    entry_template: dict[str, Any],
    entries_by_rel: dict[str, dict[str, Any]],
) -> Path:
    """Atomically create a unique history JSON file via O_CREAT|O_EXCL so concurrent runs never overwrite."""
    build_tag = f"-{entry_template['build']}" if entry_template.get("build") else ""
    base_stem = f"{utc_stamp_file}-{device_or_host}{build_tag}-{short_sha}"
    suffix = 1
    while True:
        stem = base_stem if suffix == 1 else f"{base_stem}-{suffix}"
        candidate = history_dir / f"{stem}.json"
        entry = dict(entry_template)
        entry["record_id"] = stem
        rel_label = candidate.relative_to(root).as_posix()
        errors = validate_history_entry(root, entry, rel_label, entries_by_rel=entries_by_rel)
        if errors:
            raise ValueError("\n".join(errors))
        payload = (json.dumps(entry, indent=2, sort_keys=False) + "\n").encode("utf-8")
        try:
            fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        except FileExistsError:
            suffix += 1
            continue
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
        return candidate


def write_history_entry(
    root: Path,
    *,
    measured_commit: str,
    device_or_host: str,
    values: list[dict[str, Any]],
    build: str | None = None,
    experiment: bool = False,
    experiment_envelope: dict[str, Any] | None = None,
    observed_envelope: dict[str, Any] | None = None,
    observed_binary_sha256: dict[str, str] | None = None,
    hardware_model: str | None = None,
    os_version: dict[str, str] | None = None,
    tool_versions: dict[str, str] | None = None,
    recorded_at: dt.datetime | None = None,
) -> Path:
    """Validate and atomically append one new JSON entry under docs/measurements/history/."""
    now_utc = (recorded_at or dt.datetime.now(dt.UTC)).astimezone(dt.UTC)
    recorded_iso = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    file_stamp = now_utc.strftime("%Y-%m-%d-%H%M%SZ")

    detected_hw, detected_os, detected_tools = detect_host_environment()
    all_blocked = bool(values) and all(
        item.get("status") == "blocked" or item.get("outcome") == "blocked" for item in values
    )
    default_hw, default_os = _default_device_metadata(
        device_or_host, detected_hw, detected_os, is_blocked=all_blocked
    )
    final_hw = hardware_model if hardware_model is not None else default_hw
    final_os = os_version or default_os
    final_tools = tool_versions or detected_tools

    commit_sha, walk_err = resolve_effective_measured_commit(root, head=measured_commit)
    if walk_err is not None or commit_sha is None:
        raise ValueError(walk_err or f"HIST-01: cannot resolve measured commit '{measured_commit}'")
    main_tip = resolve_main_ref_for_check(root, commit_sha)
    mb_proc = run_git(root, ["merge-base", commit_sha, main_tip], check=False)
    baseline_main_commit = (
        mb_proc.stdout.decode("utf-8", errors="replace").strip() if mb_proc.returncode == 0 else commit_sha
    )
    tree_hash = compute_code_tree_hash(root, ref=commit_sha)
    probe_entry = {
        "recorded_at_utc": recorded_iso,
        "measured_commit": commit_sha,
        "baseline_main_commit": baseline_main_commit,
        "code_tree_hash": tree_hash,
        "device_or_host": device_or_host,
        "os_version": final_os,
        "tool_versions": final_tools,
    }
    if build is not None:
        probe_entry["build"] = build
    build_tag = f"-{build}" if build else ""
    entries_by_rel = attach_baselines(
        root,
        entry_rel=f"{HISTORY_DIR_REL}/{file_stamp}-{device_or_host}{build_tag}-{commit_sha[:7]}.json",
        entry_probe=probe_entry,
        values=values,
    )

    outcomes = {str(item.get("outcome") or "none") for item in values}
    if "fail" in outcomes:
        overall = "fail"
    elif "pass" in outcomes:
        overall = "pass"
    elif "blocked" in outcomes:
        overall = "blocked"
    else:
        overall = "none"

    history_dir = root / HISTORY_DIR_REL
    history_dir.mkdir(parents=True, exist_ok=True)
    entry_template: dict[str, Any] = {
        "schema": 1,
        "record_id": "",
        "recorded_at_utc": recorded_iso,
        "measured_commit": commit_sha,
        "baseline_main_commit": baseline_main_commit,
        "code_tree_hash": tree_hash,
        "device_or_host": device_or_host,
        "os_version": final_os,
        "tool_versions": final_tools,
        "workload": "inference-metrics-history",
        "outcome": overall,
        "envelope_snapshot": extract_envelope_snapshot(root, ref=commit_sha),
        "values": values,
    }
    if build is not None:
        entry_template["build"] = build
    if experiment:
        entry_template["experiment"] = True
    if experiment_envelope is not None:
        entry_template["experiment_envelope"] = experiment_envelope
    if observed_envelope is not None:
        entry_template["observed_envelope"] = observed_envelope
    if observed_binary_sha256 is not None:
        entry_template["observed_binary_sha256"] = observed_binary_sha256
    if final_hw is not None:
        entry_template["hardware_model"] = final_hw
    return _write_exclusive_append_only(
        root,
        history_dir=history_dir,
        utc_stamp_file=file_stamp,
        device_or_host=device_or_host,
        short_sha=commit_sha[:7],
        entry_template=entry_template,
        entries_by_rel=entries_by_rel,
    )
