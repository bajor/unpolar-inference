"""Canonical DecisionKit release.json builder and Package.swift .binaryTarget verification (078b)."""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .contract_checks import _load_yaml_text
from .git_utils import run_git
from .metrics_history_git import (
    HISTORY_DIR_REL,
    compute_code_tree_hash,
    resolve_effective_measured_commit,
    resolve_entry_commit,
)
from .metrics_history_record import FULL_PACKAGE_BUILD_STEP
from .perf11_gate import CHARTS_DIR_REL, MOBILE_FLOOR_CLASSES, check_perf11

RELEASE_TAG_RE = re.compile(r"^v([1-9][0-9]*)\.(0|[1-9][0-9]*)\.0$")
NONCANONICAL_RELEASE_TAG_RE = re.compile(
    r"^v(?:0[0-9]*\.[0-9]+\.0+|[1-9][0-9]*\.0[0-9]+\.0+|[1-9][0-9]*\.(?:0|[1-9][0-9]*)\.0{2,})$"
)
MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
LLAMACPP_ASSET_URL_RE = re.compile(
    r"^https://github\.com/bajor/unpolar-inference/releases/download/"
    r"(llamacpp-[A-Za-z0-9._-]+-[0-9a-f]{8,})/([A-Za-z0-9._-]+\.xcframework\.zip)$"
)
REQUIRED_BINARY_TARGETS: tuple[str, ...] = ("LlamaRuntime", "LlamaReference")


@dataclass(frozen=True)
class BinaryTargetRecord:
    url: str
    checksum: str
    release_tag: str


def parse_release_tag(tag: str) -> tuple[int, int] | None:
    """Parse a vMAJOR.MINOR.0 SwiftPM release tag; return None for asset or non-release tags."""
    match = RELEASE_TAG_RE.match(tag.strip())
    if not match:
        return None
    return int(match.group(1)), int(match.group(2))


def read_git_bytes(root: Path, ref: str, rel_path: str) -> bytes | None:
    proc = run_git(root, ["show", f"{ref}:{rel_path}"], check=False)
    return proc.stdout if proc.returncode == 0 else None


def read_git_text(root: Path, ref: str, rel_path: str) -> str | None:
    raw = read_git_bytes(root, ref, rel_path)
    return raw.decode("utf-8", errors="replace") if raw is not None else None


def read_contract_version(root: Path, ref: str) -> tuple[int | None, str | None]:
    raw = read_git_text(root, ref, "contract/VERSION")
    if raw is None:
        return None, f"REL-02: contract/VERSION missing at {ref}"
    stripped = raw.strip()
    if not MAJOR_VERSION_RE.match(stripped):
        return None, f"REL-02: invalid contract/VERSION '{stripped}' at {ref}"
    return int(stripped), None


def _strip_swift_comments(text: str) -> str:
    """Remove // line comments and /* ... */ block comments while preserving string literals."""
    out: list[str] = []
    idx = 0
    length = len(text)
    in_string = False
    while idx < length:
        ch = text[idx]
        nxt = text[idx + 1] if idx + 1 < length else ""
        if in_string:
            out.append(ch)
            if ch == "\\" and idx + 1 < length:
                out.append(nxt)
                idx += 2
                continue
            if ch == '"':
                in_string = False
            idx += 1
        elif ch == '"':
            in_string = True
            out.append(ch)
            idx += 1
        elif ch == "/" and nxt == "/":
            idx += 2
            while idx < length and text[idx] != "\n":
                idx += 1
        elif ch == "/" and nxt == "*":
            idx += 2
            while idx + 1 < length and not (text[idx] == "*" and text[idx + 1] == "/"):
                idx += 1
            idx += 2
        else:
            out.append(ch)
            idx += 1
    return "".join(out)


def _extract_balanced_call(text: str, open_paren_idx: int) -> str | None:
    depth = 0
    in_string = False
    idx = open_paren_idx
    while idx < len(text):
        ch = text[idx]
        if in_string:
            if ch == "\\" and idx + 1 < len(text):
                idx += 2
                continue
            if ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_idx + 1 : idx]
        idx += 1
    return None


def _parse_swift_string_concat(expr: str) -> str | None:
    tokens = re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"', expr)
    if not tokens:
        return None
    remainder = re.sub(r'"([^"\\]*(?:\\.[^"\\]*)*)"', "", expr)
    if remainder.replace("+", "").strip():
        return None
    return "".join(tokens)


def parse_package_binary_targets(
    package_text: str,
) -> tuple[dict[str, BinaryTargetRecord], list[str]]:
    """Parse every URL-backed .binaryTarget(name:url:checksum:) entry in Package.swift."""
    clean = _strip_swift_comments(package_text)
    targets: dict[str, BinaryTargetRecord] = {}
    errors: list[str] = []
    for match in re.finditer(r"\.binaryTarget\s*\(", clean):
        body = _extract_balanced_call(clean, match.end() - 1)
        if body is None:
            errors.append("REL-02: unclosed .binaryTarget(...) block in Package.swift")
            continue
        if "url:" not in body and "checksum:" not in body:
            continue
        name_m = re.search(r'\bname\s*:\s*"([^"]+)"', body)
        url_m = re.search(r"\burl\s*:\s*(.*?),\s*checksum\s*:", body, re.DOTALL)
        checksum_m = re.search(r'\bchecksum\s*:\s*"([^"]+)"', body)
        if not name_m or not url_m or not checksum_m:
            errors.append("REL-02: malformed .binaryTarget(name:url:checksum:) in Package.swift")
            continue
        name = name_m.group(1).strip()
        url = _parse_swift_string_concat(url_m.group(1).strip())
        checksum = checksum_m.group(1).strip().lower()
        if not url:
            errors.append(f"REL-02: .binaryTarget '{name}' has unparseable url expression")
            continue
        url_match = LLAMACPP_ASSET_URL_RE.match(url)
        if not url_match:
            errors.append(
                f"REL-02: .binaryTarget '{name}' url '{url}' must point to an immutable "
                "llamacpp-* XCFramework asset on github.com/bajor/unpolar-inference Releases"
            )
            continue
        if not SHA256_RE.match(checksum):
            errors.append(
                f"REL-02: .binaryTarget '{name}' checksum '{checksum}' is not a valid SHA-256"
            )
            continue
        targets[name] = BinaryTargetRecord(
            url=url,
            checksum=checksum,
            release_tag=url_match.group(1),
        )
    return targets, errors


def _default_check_remote_asset(url: str, expected_sha256: str) -> tuple[bool, str]:
    """Verify remote XCFramework asset exists AND its SHA-256 matches Package.swift checksum."""
    match = LLAMACPP_ASSET_URL_RE.match(url)
    if not match:
        return False, "invalid XCFramework release asset URL"
    tag, asset_name = match.group(1), match.group(2)
    api_url = f"https://api.github.com/repos/bajor/unpolar-inference/releases/tags/{tag}"
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "unpolar-inference-rel02",
    }
    token = (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "").strip()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    try:
        with urllib.request.urlopen(urllib.request.Request(api_url, headers=headers), timeout=20) as resp:
            rel_doc = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return False, f"GitHub Releases API HTTP {exc.code}"
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError) as exc:
        return False, f"GitHub Releases API error: {exc}"

    assets = rel_doc.get("assets") if isinstance(rel_doc, dict) else None
    asset = next(
        (a for a in (assets or []) if isinstance(a, dict) and a.get("name") == asset_name),
        None,
    )
    if asset is None:
        return False, f"asset '{asset_name}' not found on release '{tag}'"
    digest = str(asset.get("digest") or "").strip().lower()
    if digest.startswith("sha256:"):
        actual = digest[len("sha256:") :]
        if actual != expected_sha256.lower():
            return False, f"asset digest mismatch (expected {expected_sha256}, got {actual})"
        return True, f"sha256 verified via GitHub Releases API ({tag}/{asset_name})"

    # Fallback: stream-download asset bytes and hash directly if API omitted digest.
    dl_req = urllib.request.Request(url, headers={"User-Agent": "unpolar-inference-rel02"})
    try:
        hasher = hashlib.sha256()
        with urllib.request.urlopen(dl_req, timeout=60) as resp:
            for chunk in iter(lambda: resp.read(1024 * 1024), b""):
                hasher.update(chunk)
        actual = hasher.hexdigest()
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return False, f"failed to download asset for checksum verification: {exc}"
    if actual != expected_sha256.lower():
        return False, f"downloaded asset SHA-256 mismatch (expected {expected_sha256}, got {actual})"
    return True, f"sha256 verified via download ({tag}/{asset_name})"


def _extract_profiles_binary_facts(
    profiles: dict[str, Any],
) -> tuple[dict[str, str], dict[str, dict[str, str]], dict[str, tuple[str, str]], list[str]]:
    errors: list[str] = []
    ios_prof = profiles.get("ios-decision") or {}
    mac_prof = profiles.get("macos-decision") or {}
    ios_build = (ios_prof.get("envelope") or {}).get("build") or {}
    mac_env = mac_prof.get("envelope") or {}
    mac_build = mac_env.get("build") or {}
    mac_ref = mac_env.get("reference_build") or {}

    raw_slices = {
        "ios-arm64": (ios_build.get("binary_sha256") or {}).get("ios-arm64"),
        "ios-arm64-simulator": (ios_build.get("binary_sha256") or {}).get("ios-arm64-simulator"),
        "macos-arm64": (mac_build.get("binary_sha256") or {}).get("macos-arm64"),
        "reference-macos-arm64": (mac_ref.get("binary_sha256") or {}).get("macos-arm64"),
    }
    slices: dict[str, str] = {}
    for key, val in raw_slices.items():
        if not isinstance(val, str) or not SHA256_RE.match(val):
            errors.append(f"REL-02: contract/profiles.yaml missing valid binary_sha256 '{key}'")
        else:
            slices[key] = val

    models: dict[str, dict[str, str]] = {}
    for prof_name, prof_doc in (("ios-decision", ios_prof), ("macos-decision", mac_prof)):
        model_node = prof_doc.get("model") or {}
        m_val = str(model_node.get("value") or "").strip()
        m_sha = str(model_node.get("sha256") or "").strip().lower()
        if not m_val or not SHA256_RE.match(m_sha):
            errors.append(
                f"REL-02: contract/profiles.yaml missing model value/sha256 for '{prof_name}'"
            )
        else:
            models[prof_name] = {"model": m_val, "sha256": m_sha}

    ios_tag = str(ios_build.get("xcframework_release_tag") or "").strip()
    ios_zip = str(ios_build.get("xcframework_zip_sha256") or "").strip().lower()
    mac_tag = str(mac_build.get("xcframework_release_tag") or "").strip()
    mac_zip = str(mac_build.get("xcframework_zip_sha256") or "").strip().lower()
    ref_tag = str(mac_ref.get("xcframework_release_tag") or "").strip()
    ref_zip = str(mac_ref.get("xcframework_zip_sha256") or "").strip().lower()
    xcf_expected: dict[str, tuple[str, str]] = {"LlamaReference": (ref_tag, ref_zip)}
    if ios_tag != mac_tag or ios_zip != mac_zip:
        errors.append("REL-02: ios-decision and macos-decision LlamaRuntime xcframework metadata differ")
    else:
        xcf_expected["LlamaRuntime"] = (ios_tag, ios_zip)
    return slices, models, xcf_expected, errors


def _load_and_verify_binary_facts_at_ref(
    root: Path,
    ref: str,
    *,
    label: str | None = None,
) -> tuple[dict[str, BinaryTargetRecord], dict[str, str], dict[str, dict[str, str]], list[str]]:
    ref_label = label or ref
    pkg_text = read_git_text(root, ref, "Package.swift")
    if pkg_text is None:
        return {}, {}, {}, [f"REL-02: Package.swift missing at {ref_label}"]
    targets, errors = parse_package_binary_targets(pkg_text)
    for req in REQUIRED_BINARY_TARGETS:
        if req not in targets:
            errors.append(
                f"REL-02: Package.swift at {ref_label} missing required .binaryTarget '{req}'"
            )

    prof_text = read_git_text(root, ref, "contract/profiles.yaml")
    if prof_text is None:
        return targets, {}, {}, [*errors, f"REL-02: contract/profiles.yaml missing at {ref_label}"]
    try:
        parsed = _load_yaml_text(prof_text, "contract/profiles.yaml")
    except ValueError as exc:
        return (
            targets,
            {},
            {},
            [*errors, f"REL-02: invalid contract/profiles.yaml at {ref_label}: {exc}"],
        )
    profiles = parsed.get("profiles") if isinstance(parsed, dict) else None
    if not isinstance(profiles, dict):
        return (
            targets,
            {},
            {},
            [*errors, f"REL-02: contract/profiles.yaml at {ref_label} missing 'profiles'"],
        )

    slices, models, xcf_expected, prof_errors = _extract_profiles_binary_facts(profiles)
    errors.extend(prof_errors)
    for name, rec in sorted(targets.items()):
        if name in xcf_expected:
            exp_tag, exp_sha = xcf_expected[name]
            if exp_tag and rec.release_tag != exp_tag:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' release tag '{rec.release_tag}' != "
                    f"contract/profiles.yaml '{exp_tag}'"
                )
            if exp_sha and rec.checksum != exp_sha:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' checksum '{rec.checksum}' != "
                    f"contract/profiles.yaml '{exp_sha}'"
                )
    return targets, slices, models, errors


def verify_binary_targets_at_ref(
    root: Path,
    ref: str,
    *,
    verify_remote_assets: bool = False,
    asset_checker: Callable[[str, str], tuple[bool, str]] | None = None,
) -> tuple[dict[str, BinaryTargetRecord], list[str]]:
    """Verify committed .binaryTarget URLs/checksums match contract/profiles.yaml and exist."""
    targets, _, _, errors = _load_and_verify_binary_facts_at_ref(root, ref)
    if verify_remote_assets:
        checker = asset_checker or _default_check_remote_asset
        for name, rec in sorted(targets.items()):
            ok, detail = checker(rec.url, rec.checksum)
            if not ok:
                errors.append(
                    f"REL-02: .binaryTarget '{name}' asset verification failed ({detail}): {rec.url}"
                )
    return targets, errors


def _collect_history_entries_at_ref(
    root: Path,
    source_commit: str,
) -> tuple[list[dict[str, str]], list[str]]:
    eff_sha, eff_err = resolve_effective_measured_commit(root, head=source_commit)
    if eff_err is not None or eff_sha is None:
        return [], [eff_err or f"REL-02: cannot resolve effective measured commit for {source_commit}"]
    expected_tree_hash = compute_code_tree_hash(root, ref=eff_sha)

    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", source_commit, "--", HISTORY_DIR_REL], check=False
    )
    if ls_proc.returncode != 0:
        return [], []
    matched: list[dict[str, str]] = []
    for raw_path in ls_proc.stdout.split(b"\x00"):
        if not raw_path:
            continue
        rel = raw_path.decode("utf-8", errors="replace")
        name = Path(rel).name
        if name.startswith(".") or Path(rel).suffix.lower() != ".json":
            continue
        blob = read_git_bytes(root, source_commit, rel)
        if blob is None:
            continue
        try:
            data = json.loads(blob.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            continue
        if not isinstance(data, dict):
            continue
        entry_tree = str(data.get("code_tree_hash") or "")
        resolved = resolve_entry_commit(root, rel, data, anchor_ref=source_commit)
        if resolved != eff_sha and entry_tree != expected_tree_hash:
            continue
        matched.append(
            {
                "build": str(data.get("build") or ""),
                "code_tree_hash": entry_tree,
                "device_or_host": str(data.get("device_or_host") or ""),
                "outcome": str(data.get("outcome") or ""),
                "path": rel,
                "record_id": str(data.get("record_id") or Path(rel).stem),
                "sha256": hashlib.sha256(blob).hexdigest(),
            }
        )
    matched.sort(key=lambda item: item["path"])
    return matched, []


def _collect_chart_index_at_ref(root: Path, ref: str) -> tuple[dict[str, Any] | None, str | None]:
    index_rel = f"{CHARTS_DIR_REL}/README.md"
    index_blob = read_git_bytes(root, ref, index_rel)
    if index_blob is None:
        return None, f"REL-02: missing chart index '{index_rel}' at {ref}"
    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", ref, "--", CHARTS_DIR_REL], check=False
    )
    svg_count = 0
    if ls_proc.returncode == 0:
        for raw_path in ls_proc.stdout.split(b"\x00"):
            if raw_path and raw_path.decode("utf-8", errors="replace").lower().endswith(".svg"):
                svg_count += 1
    return (
        {
            "chart_count": svg_count,
            "path": index_rel,
            "sha256": hashlib.sha256(index_blob).hexdigest(),
        },
        None,
    )


def format_canonical_json(payload: dict[str, Any]) -> str:
    """Serialize payload identically to DecisionContract CanonicalJSONValue.canonicalString()."""
    return json.dumps(payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def check_decisions_check_evidence_at_ref(root: Path, source_commit: str) -> list[str]:
    """Verify the commit-bound floor-mac (macos-metal) entry carries full passing decisions check + DEC-01 readouts."""
    eff_sha, eff_err = resolve_effective_measured_commit(root, head=source_commit)
    if eff_err is not None or eff_sha is None:
        return [eff_err or f"REL-02: cannot resolve effective measured commit for {source_commit}"]
    expected_tree_hash = compute_code_tree_hash(root, ref=eff_sha)
    ls_proc = run_git(
        root, ["ls-tree", "-r", "--name-only", "-z", source_commit, "--", HISTORY_DIR_REL], check=False
    )
    if ls_proc.returncode != 0:
        return [f"REL-02: missing decisions check fixture evidence at {source_commit[:12]}"]

    required_bools: set[tuple[str, str]] = {
        ("decisions-check:macos-decision", "dec01_golden_pass"),
        ("decisions-check:macos-decision", "full_package_build_pass"),
        ("decisions-check:macos-decision", "readout_all_finite"),
        ("decisions-check:ios-decision", "dec01_golden_pass"),
        ("decisions-check:ios-decision", "full_package_build_pass"),
        ("decisions-check:ios-decision", "readout_all_finite"),
    }
    required_nums: set[tuple[str, str]] = {
        ("decisions-check:macos-decision", "state_reuse_delta"),
        ("decisions-check:macos-decision", "reference_delta"),
        ("decisions-check:ios-decision", "state_reuse_delta"),
        ("decisions-check:ios-decision", "trim_divergence"),
    }
    seen: set[tuple[str, str]] = set()
    found_metal_record = False
    for raw_path in ls_proc.stdout.split(b"\x00"):
        if not raw_path:
            continue
        rel = raw_path.decode("utf-8", errors="replace")
        if Path(rel).name.startswith(".") or Path(rel).suffix.lower() != ".json":
            continue
        blob = read_git_bytes(root, source_commit, rel)
        if blob is None:
            continue
        try:
            data = json.loads(blob.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            continue
        if (
            not isinstance(data, dict)
            or data.get("outcome") != "pass"
            or data.get("device_or_host") != "floor-mac"
            or data.get("build") != "macos-metal"
            or str(data.get("code_tree_hash") or "") != expected_tree_hash
        ):
            continue
        found_metal_record = True
        for item in data.get("values") or []:
            if not isinstance(item, dict) or item.get("outcome") != "pass":
                continue
            key = (str(item.get("workload") or ""), str(item.get("metric") or ""))
            val = item.get("value")
            if key in required_bools and val is True:
                if key[1] == "full_package_build_pass":
                    setup_steps = [part.strip() for part in str(item.get("command") or "").split("&&")[:-1]]
                    if FULL_PACKAGE_BUILD_STEP not in setup_steps:
                        continue
                seen.add(key)
            elif (
                key in required_nums
                and not isinstance(val, bool)
                and isinstance(val, (int, float))
                and math.isfinite(float(val))
            ):
                seen.add(key)

    if not found_metal_record:
        return [
            "REL-02: missing passing commit-bound floor-mac (macos-metal) record carrying "
            "decisions check / DEC-01 fixture evidence"
        ]
    missing = sorted((required_bools | required_nums) - seen)
    if missing:
        formatted = ", ".join(f"{w}:{m}" for w, m in missing)
        return [
            "REL-02: floor-mac (macos-metal) record missing passing commit-bound "
            f"'decisions check' / DEC-01 readout(s): {formatted}"
        ]
    return []


def validate_perf11_artifact(
    root: Path,
    artifact_path: Path,
    *,
    source_commit: str,
) -> tuple[list[dict[str, str]], list[str]]:
    """Validate PERF-11 artifact provenance against source_commit, code_tree_hash, and committed blobs."""
    if not artifact_path.is_file():
        return [], [f"REL-02: perf11 artifact not found: {artifact_path.name}"]
    try:
        doc = json.loads(artifact_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        return [], [f"REL-02: invalid perf11 artifact JSON: {exc}"]
    if not isinstance(doc, dict):
        return [], ["REL-02: perf11 artifact must be a JSON object"]
    if doc.get("outcome") != "pass":
        return [], ["REL-02: perf11 artifact must record outcome == 'pass'"]

    eff_sha, eff_err = resolve_effective_measured_commit(root, head=source_commit)
    if eff_err is not None or eff_sha is None:
        return [], [eff_err or f"REL-02: cannot resolve effective measured commit for {source_commit}"]
    expected_tree = compute_code_tree_hash(root, ref=eff_sha)

    errors: list[str] = []
    art_tree = str(doc.get("code_tree_hash") or "")
    if art_tree != expected_tree:
        errors.append(
            f"REL-02: perf11 artifact code_tree_hash '{art_tree}' != tagged tree '{expected_tree}'"
        )
    art_head = str(doc.get("head_commit") or "")
    art_measured = str(doc.get("measured_commit") or "")
    if art_head != source_commit or art_measured != eff_sha:
        errors.append(
            f"REL-02: perf11 artifact commit (head='{art_head[:12]}', measured='{art_measured[:12]}') "
            f"!= tagged commit (head='{source_commit[:12]}', measured='{eff_sha[:12]}')"
        )
    raw_entries = doc.get("history_entries")
    if not isinstance(raw_entries, list) or not raw_entries:
        errors.append("REL-02: perf11 artifact must contain non-empty 'history_entries'")
        return [], errors

    committed_entries, _ = _collect_history_entries_at_ref(root, source_commit)
    committed_by_path = {row["path"]: row for row in committed_entries}

    normalized: list[dict[str, str]] = []
    seen_builds: set[tuple[str, str]] = set()
    for item in raw_entries:
        if not isinstance(item, dict):
            errors.append("REL-02: perf11 artifact history_entries item must be an object")
            continue
        dev = str(item.get("device_or_host") or "")
        bld = str(item.get("build") or "")
        outcome = str(item.get("outcome") or "")
        entry_tree = str(item.get("code_tree_hash") or "")
        path = str(item.get("path") or "")
        record_id = str(item.get("record_id") or "")
        sha = str(item.get("sha256") or "").lower()
        if not path.startswith(f"{HISTORY_DIR_REL}/") or not record_id or not SHA256_RE.match(sha):
            errors.append(
                f"REL-02: perf11 artifact entry for {dev} ({bld}) missing valid path, record_id, or sha256"
            )
            continue
        if outcome != "pass":
            errors.append(f"REL-02: perf11 artifact entry for {dev} ({bld}) has outcome '{outcome}'")
        if entry_tree != expected_tree:
            errors.append(f"REL-02: perf11 artifact entry for {dev} ({bld}) has mismatched code_tree_hash")
        committed = committed_by_path.get(path)
        if committed is None:
            errors.append(
                f"REL-02: perf11 artifact path '{path}' does not match any committed floor record at {source_commit[:12]}"
            )
        elif (
            committed["sha256"] != sha
            or committed["outcome"] != "pass"
            or committed["device_or_host"] != dev
            or committed["build"] != bld
            or committed["record_id"] != record_id
        ):
            errors.append(
                f"REL-02: perf11 artifact entry '{path}' digest, outcome, or metadata mismatches committed blob"
            )
        seen_builds.add((dev, bld))
        normalized.append(
            {
                "build": bld,
                "code_tree_hash": entry_tree,
                "device_or_host": dev,
                "outcome": outcome,
                "path": path,
                "record_id": record_id,
                "sha256": sha,
            }
        )
    if ("floor-mac", "macos-metal") not in seen_builds:
        errors.append("REL-02: perf11 artifact missing required floor-mac (macos-metal) record")
    if ("floor-mac", "macos-cpu-ref") not in seen_builds:
        errors.append("REL-02: perf11 artifact missing required floor-mac (macos-cpu-ref) record")
    if not any(dev in MOBILE_FLOOR_CLASSES and bld == "ios-cpu-blas" for dev, bld in seen_builds):
        errors.append("REL-02: perf11 artifact missing required floor-mobile (ios-cpu-blas) record")
    normalized.sort(key=lambda row: row["path"])
    return normalized, errors


def build_release_info(
    root: Path,
    tag: str,
    *,
    perf11_artifact: Path | None = None,
) -> tuple[dict[str, Any] | None, list[str]]:
    """Build deterministic canonical release.json facts from a tagged git commit (and optional validated artifact)."""
    if parse_release_tag(tag) is None:
        return None, [f"REL-02: invalid release tag '{tag}' (expected vMAJOR.MINOR.0)"]
    rev = run_git(root, ["rev-parse", "--verify", f"refs/tags/{tag}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return None, [f"REL-02: tag '{tag}' does not exist in git"]
    source_commit = rev.stdout.decode("utf-8", errors="replace").strip()

    contract_ver, ver_err = read_contract_version(root, source_commit)
    if ver_err is not None or contract_ver is None:
        return None, [ver_err or f"REL-02: contract/VERSION missing at {tag}"]

    targets, slices, models, errors = _load_and_verify_binary_facts_at_ref(
        root, source_commit, label=tag
    )

    history_entries, hist_errs = _collect_history_entries_at_ref(root, source_commit)
    errors.extend(hist_errs)

    if perf11_artifact is not None:
        art_entries, art_errs = validate_perf11_artifact(
            root, perf11_artifact, source_commit=source_commit
        )
        errors.extend(art_errs)
        if not history_entries and not art_errs:
            history_entries = art_entries

    if not history_entries:
        errors.append(
            f"REL-02: no matching PERF-11 measurement history entry found for {tag} ({source_commit[:12]})"
        )

    chart_index, chart_err = _collect_chart_index_at_ref(root, source_commit)
    if chart_err is not None or chart_index is None:
        errors.append(chart_err or f"REL-02: missing chart index at {tag}")

    if errors:
        return None, errors

    xcf_map = {
        name: {"checksum": rec.checksum, "release_tag": rec.release_tag, "url": rec.url}
        for name, rec in sorted(targets.items())
    }
    payload: dict[str, Any] = {
        "binary_digests": {"models": models, "slices": slices, "xcframeworks": xcf_map},
        "chart_index": chart_index,
        "contract_version": contract_ver,
        "history_entries": history_entries,
        "schema": 1,
        "source_commit": source_commit,
        "tag": tag,
    }
    return payload, []


def write_perf11_evidence(root: Path, *, head: str, out_path: Path) -> tuple[int, str]:
    """Verify PERF-11 on head and write a deterministic PERF-11 evidence summary JSON."""
    rev = run_git(root, ["rev-parse", "--verify", f"{head}^{{commit}}"], check=False)
    if rev.returncode != 0:
        return 1, f"PERF-11: cannot resolve head '{head}'"
    head_sha = rev.stdout.decode("utf-8", errors="replace").strip()
    errors = check_perf11(
        root, head=head_sha, branch="main", committed_only=True, require_floor_devices=True
    )
    if errors:
        return 1, "\n".join(errors)
    eff_sha, _ = resolve_effective_measured_commit(root, head=head_sha)
    target_sha = eff_sha or head_sha
    entries, entry_errs = _collect_history_entries_at_ref(root, head_sha)
    if entry_errs:
        return 1, "\n".join(entry_errs)
    payload = {
        "code_tree_hash": compute_code_tree_hash(root, ref=target_sha),
        "head_commit": head_sha,
        "history_entries": entries,
        "measured_commit": target_sha,
        "outcome": "pass",
        "schema": 1,
    }
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(format_canonical_json(payload) + "\n", encoding="utf-8")
    return 0, f"PERF-11: wrote evidence artifact {out_path}"
