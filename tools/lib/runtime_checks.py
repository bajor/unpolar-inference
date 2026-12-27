"""PERF-08 runtime build checks: binary digests, no-Metal linkage, and Mac negative control."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any

from .contract_checks import _load_yaml_text

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
METAL_SYMBOL_RE = re.compile(
    r"(?:ggml_backend_metal|_?MTLCreateSystemDefaultDevice|_?OBJC_CLASS_\$_MTL)"
)
METAL_FRAMEWORK_STEMS = (
    "Metal",
    "MetalKit",
    "MetalPerformanceShaders",
)
FORBIDDEN_METAL_FRAMEWORKS = tuple(f"{stem}.{'framework'}" for stem in METAL_FRAMEWORK_STEMS)
METALLIB_SUFFIX = "." + "metallib"
MACHO_MAGICS = (
    b"\xcf\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xce",
)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _run_tool(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def _find_metal_symbols(binary_path: Path) -> tuple[list[str], str | None]:
    if not binary_path.is_file():
        return [], f"PERF-08: binary not found: {binary_path}"
    if shutil.which("nm") is None:
        return [], f"PERF-08: 'nm' tool unavailable to inspect {binary_path}"
    proc = _run_tool(["nm", str(binary_path)])
    if proc.returncode != 0:
        return [], f"PERF-08: 'nm' failed on {binary_path}: {proc.stderr.strip()}"
    hits: list[str] = []
    for line in proc.stdout.splitlines():
        if METAL_SYMBOL_RE.search(line):
            hits.append(line.strip())
            if len(hits) >= 8:
                break
    return hits, None


def check_slice_no_metal(slice_binary: Path, *, label: str | None = None) -> list[str]:
    """Verify an iOS (or CPU reference) static slice contains zero Metal symbols (`PERF-08`)."""
    display = label or str(slice_binary)
    hits, err = _find_metal_symbols(slice_binary)
    if err is not None:
        return [err]
    if hits:
        sample = ", ".join(hits[:3])
        return [f"PERF-08: {display}: forbidden Metal symbols found ({sample})"]
    return []


def check_macos_slice_metal_negative_control(
    slice_binary: Path, *, label: str | None = None
) -> list[str]:
    """Negative control (`069-bdd` B8): same symbol check on Mac Metal slice MUST see Metal."""
    display = label or str(slice_binary)
    hits, err = _find_metal_symbols(slice_binary)
    if err is not None:
        return [err]
    if not hits:
        return [
            f"PERF-08: {display}: negative control failed — Metal symbol check detected "
            "no Metal symbols on macOS Metal slice"
        ]
    return []


def _is_macho_file(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open("rb") as handle:
            head = handle.read(4)
    except OSError:
        return False
    return any(head.startswith(magic) for magic in MACHO_MAGICS)


def check_ios_bundle_no_metal(bundle_path: Path) -> list[str]:
    """Check an iOS bundle or Mach-O for forbidden Metal frameworks or compiled shader archives."""
    if not bundle_path.exists():
        return [f"PERF-08: bundle path does not exist: {bundle_path}"]

    errors: list[str] = []
    macho_files: list[Path] = []
    if bundle_path.is_file():
        if bundle_path.name.lower().endswith(METALLIB_SUFFIX):
            errors.append(f"PERF-08: {bundle_path}: forbidden {METALLIB_SUFFIX} file in iOS bundle")
        elif _is_macho_file(bundle_path):
            macho_files.append(bundle_path)
        else:
            errors.append(f"PERF-08: {bundle_path}: expected iOS Mach-O binary or bundle directory")
    else:
        for child in sorted(bundle_path.rglob("*")):
            if child.is_symlink():
                continue
            if child.is_file() and child.name.lower().endswith(METALLIB_SUFFIX):
                rel = child.relative_to(bundle_path).as_posix()
                errors.append(
                    f"PERF-08: {bundle_path.name}: forbidden {METALLIB_SUFFIX} file '{rel}'"
                )
            elif _is_macho_file(child):
                macho_files.append(child)

    if macho_files and shutil.which("otool") is None:
        return [*errors, "PERF-08: 'otool' tool unavailable to inspect iOS Mach-O linkage"]

    for binary in macho_files:
        proc = _run_tool(["otool", "-L", str(binary)])
        if proc.returncode != 0:
            errors.append(f"PERF-08: 'otool -L' failed on {binary}: {proc.stderr.strip()}")
            continue
        rel = binary.relative_to(bundle_path).as_posix() if bundle_path.is_dir() else binary.name
        for framework in FORBIDDEN_METAL_FRAMEWORKS:
            if framework in proc.stdout:
                errors.append(f"PERF-08: {rel}: forbidden linkage to {framework}")
    return errors


def load_expected_runtime_digests(root: Path) -> tuple[dict[str, str], str, list[str]]:
    """Read pinned llama.cpp tag and all 4 slice SHA-256 digests from contract/profiles.yaml."""
    profiles_path = root / "contract" / "profiles.yaml"
    if not profiles_path.is_file():
        return {}, "", ["PERF-08: contract/profiles.yaml is missing"]
    try:
        doc: Any = _load_yaml_text(profiles_path.read_text(encoding="utf-8"), "contract/profiles.yaml")
    except (OSError, ValueError) as exc:
        return {}, "", [f"PERF-08: failed to parse contract/profiles.yaml: {exc}"]

    profiles = doc.get("profiles") if isinstance(doc, dict) else None
    if not isinstance(profiles, dict):
        return {}, "", ["PERF-08: contract/profiles.yaml missing 'profiles' mapping"]

    errors: list[str] = []
    ios_env = (profiles.get("ios-decision") or {}).get("envelope") or {}
    mac_env = (profiles.get("macos-decision") or {}).get("envelope") or {}
    ios_ver = str(ios_env.get("runtime_version") or "")
    mac_ver = str(mac_env.get("runtime_version") or "")
    if not ios_ver or ios_ver != mac_ver:
        errors.append(
            f"PERF-08: runtime_version mismatch or missing (ios='{ios_ver}', mac='{mac_ver}')"
        )

    ios_bins = (ios_env.get("build") or {}).get("binary_sha256") or {}
    mac_bins = (mac_env.get("build") or {}).get("binary_sha256") or {}
    ref_bins = (mac_env.get("reference_build") or {}).get("binary_sha256") or {}

    raw_map = {
        "ios-arm64": ios_bins.get("ios-arm64"),
        "ios-arm64-simulator": ios_bins.get("ios-arm64-simulator"),
        "macos-arm64": mac_bins.get("macos-arm64"),
        "reference-macos-arm64": ref_bins.get("macos-arm64"),
    }
    digests: dict[str, str] = {}
    for slice_key, val in raw_map.items():
        if not isinstance(val, str) or not SHA256_RE.match(val):
            errors.append(
                f"PERF-08: contract/profiles.yaml missing valid 64-hex SHA-256 for '{slice_key}' "
                f"(found: {val!r})"
            )
        else:
            digests[slice_key] = val
    return digests, ios_ver, errors


def _apple_dev_artifacts_dir(root: Path) -> Path | None:
    if shutil.which("apple-dev") is None:
        return None
    proc = subprocess.run(
        ["apple-dev", "paths"],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    build_root = data.get("APPLE_DEV_BUILD_ROOT")
    if isinstance(build_root, str) and build_root:
        candidate = Path(build_root) / "swiftpm" / "artifacts"
        if candidate.is_dir():
            return candidate
    return None


def _swift_scratch_artifacts_dir(root: Path) -> Path | None:
    return _apple_dev_artifacts_dir(root)


def locate_xcframeworks(root: Path, explicit_dir: Path | None = None) -> tuple[Path | None, Path | None]:
    """Locate LlamaRuntime.xcframework and LlamaReference.xcframework in explicit, local, or SwiftPM dirs."""
    candidates: list[Path] = []
    if explicit_dir is not None:
        candidates.append(explicit_dir)
    env_dir = os.environ.get("UNPOLAR_LOCAL_XCFRAMEWORK_DIR", "").strip()
    if env_dir:
        candidates.append(Path(env_dir))
    scratch_artifacts = _swift_scratch_artifacts_dir(root)
    if scratch_artifacts is not None:
        candidates.append(scratch_artifacts)
    candidates.extend(
        [
            root / ".build" / "artifacts" / "unpolar-inference",
            root / ".build" / "artifacts",
            root / ".build" / "local-xcframeworks",
        ]
    )

    runtime_xcf: Path | None = None
    ref_xcf: Path | None = None
    for base in candidates:
        if not base.is_dir():
            continue
        if runtime_xcf is None:
            direct = base / "LlamaRuntime.xcframework"
            if direct.is_dir():
                runtime_xcf = direct
            else:
                found = sorted(base.rglob("LlamaRuntime.xcframework"))
                if found:
                    runtime_xcf = found[0]
        if ref_xcf is None:
            direct = base / "LlamaReference.xcframework"
            if direct.is_dir():
                ref_xcf = direct
            else:
                found = sorted(base.rglob("LlamaReference.xcframework"))
                if found:
                    ref_xcf = found[0]
        if runtime_xcf and ref_xcf:
            break
    return runtime_xcf, ref_xcf


def check_runtime_build(
    root: Path,
    *,
    xcframework_dir: Path | None = None,
    require_binaries: bool = False,
) -> list[str]:
    """Verify contract/profiles.yaml slice digests and, when present, binary digests and no-Metal."""
    digests, _, errors = load_expected_runtime_digests(root)
    if errors:
        return errors
    if not require_binaries and xcframework_dir is None:
        return []

    runtime_xcf, ref_xcf = locate_xcframeworks(root, explicit_dir=xcframework_dir)
    if runtime_xcf is None or ref_xcf is None:
        if require_binaries:
            return [
                "PERF-08: could not locate LlamaRuntime.xcframework and "
                "LlamaReference.xcframework (run swift build or pass --xcframework-dir)"
            ]
        return []

    slice_paths = {
        "ios-arm64": runtime_xcf / "ios-arm64" / "libLlamaRuntime.a",
        "ios-arm64-simulator": runtime_xcf / "ios-arm64-simulator" / "libLlamaRuntime.a",
        "macos-arm64": runtime_xcf / "macos-arm64" / "libLlamaRuntime.a",
        "reference-macos-arm64": ref_xcf / "macos-arm64" / "libLlamaReference.a",
    }

    for slice_key, bin_path in slice_paths.items():
        if not bin_path.is_file():
            errors.append(f"PERF-08: missing XCFramework slice binary '{bin_path}'")
            continue
        actual = sha256_file(bin_path)
        expected = digests[slice_key]
        if actual != expected:
            errors.append(
                f"PERF-08: binary digest mismatch for '{slice_key}': "
                f"expected {expected}, got {actual}"
            )

    if not errors:
        errors.extend(check_slice_no_metal(slice_paths["ios-arm64"], label="ios-arm64"))
        errors.extend(
            check_slice_no_metal(slice_paths["ios-arm64-simulator"], label="ios-arm64-simulator")
        )
        errors.extend(
            check_slice_no_metal(
                slice_paths["reference-macos-arm64"], label="reference-macos-arm64"
            )
        )
        errors.extend(
            check_macos_slice_metal_negative_control(
                slice_paths["macos-arm64"], label="macos-arm64"
            )
        )
    return errors
