"""Native Python behavioral and architecture tests for 069 (@task-069, @REQ-EFFICIENCY)."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from lib.runtime_checks import (
    check_ios_bundle_no_metal,
    check_macos_slice_metal_negative_control,
    check_runtime_build,
    check_slice_no_metal,
    load_expected_runtime_digests,
    locate_xcframeworks,
)

REPO_ROOT = Path(__file__).resolve().parents[2]


class RuntimeBuildAndEnvelopeTests(unittest.TestCase):
    def test_a1_contract_profiles_names_pinned_tag_and_all_four_digests(self) -> None:
        """@task-069 A1 contract/profiles.yaml names pinned tag and all 4 slice digests."""
        digests, version, errors = load_expected_runtime_digests(REPO_ROOT)
        self.assertEqual(errors, [], errors)
        self.assertEqual(version, "b12110")
        self.assertEqual(
            set(digests.keys()),
            {"ios-arm64", "ios-arm64-simulator", "macos-arm64", "reference-macos-arm64"},
        )
        self.assertEqual(len(set(digests.values())), 4)

    def test_b4_mismatched_slice_digest_fails_perf08(self) -> None:
        """@task-069 @REQ-EFFICIENCY B4 binary whose digest differs from contract fails PERF-08."""
        runtime_xcf, ref_xcf = locate_xcframeworks(REPO_ROOT)
        if runtime_xcf is None or ref_xcf is None:
            # Portable CI without downloaded XCFrameworks still verifies digest mismatch via fixture.
            with tempfile.TemporaryDirectory(prefix="069-b4-portable-") as tmp:
                tmp_path = Path(tmp)
                for rel in (
                    "LlamaRuntime.xcframework/ios-arm64/libLlamaRuntime.a",
                    "LlamaRuntime.xcframework/ios-arm64-simulator/libLlamaRuntime.a",
                    "LlamaRuntime.xcframework/macos-arm64/libLlamaRuntime.a",
                    "LlamaReference.xcframework/macos-arm64/libLlamaReference.a",
                ):
                    target = tmp_path / rel
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(b"tampered-slice-payload")
                errors = check_runtime_build(
                    REPO_ROOT, xcframework_dir=tmp_path, require_binaries=True
                )
                self.assertTrue(any("binary digest mismatch" in e for e in errors), errors)
            return

        with tempfile.TemporaryDirectory(prefix="069-b4-") as tmp:
            tmp_path = Path(tmp)
            shutil.copytree(runtime_xcf, tmp_path / "LlamaRuntime.xcframework")
            shutil.copytree(ref_xcf, tmp_path / "LlamaReference.xcframework")
            self.assertEqual(
                check_runtime_build(REPO_ROOT, xcframework_dir=tmp_path, require_binaries=True),
                [],
            )
            tampered = tmp_path / "LlamaRuntime.xcframework/ios-arm64/libLlamaRuntime.a"
            with tampered.open("ab") as fh:
                fh.write(b"\x00")
            errors = check_runtime_build(REPO_ROOT, xcframework_dir=tmp_path, require_binaries=True)
            self.assertTrue(
                any("ios-arm64" in e and "binary digest mismatch" in e for e in errors),
                errors,
            )

    def test_b8_no_metal_linkage_check_and_macos_negative_control(self) -> None:
        """@task-069 @REQ-EFFICIENCY B8 checks iOS slices, Metal/metallib fixtures, and Mac control."""
        with tempfile.TemporaryDirectory(prefix="069-b8-") as tmp:
            tmp_path = Path(tmp)

            # Fixture bundle containing a .metallib file must fail naming the file.
            metallib_bundle = tmp_path / "BadMetallib.appex"
            metallib_bundle.mkdir()
            (metallib_bundle / "default.metallib").write_bytes(b"MTLB")
            metallib_errors = check_ios_bundle_no_metal(metallib_bundle)
            self.assertTrue(
                any("default.metallib" in e for e in metallib_errors),
                metallib_errors,
            )

            # On macOS hosts with clang/otool, build a tiny Mach-O linking Metal.framework.
            if shutil.which("clang") and shutil.which("otool"):
                src = tmp_path / "metal_stub.c"
                src.write_text("int main(void) { return 0; }\n", encoding="utf-8")
                metal_bundle = tmp_path / "BadMetalLink.appex"
                metal_bundle.mkdir()
                out_bin = metal_bundle / "BadMetalLink"
                proc = subprocess.run(
                    ["clang", str(src), "-framework", "Metal", "-o", str(out_bin)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                link_errors = check_ios_bundle_no_metal(metal_bundle)
                self.assertTrue(
                    any("Metal.framework" in e for e in link_errors),
                    link_errors,
                )

                clean_bundle = tmp_path / "CleanIOS.appex"
                clean_bundle.mkdir()
                clean_bin = clean_bundle / "CleanIOS"
                clean_proc = subprocess.run(
                    ["clang", str(src), "-framework", "Accelerate", "-o", str(clean_bin)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(clean_proc.returncode, 0, clean_proc.stderr)
                self.assertEqual(check_ios_bundle_no_metal(clean_bundle), [])

        # When XCFrameworks are present locally, verify both iOS slices pass and Mac slice fails
        # the iOS symbol check (proving the check detects Metal).
        runtime_xcf, ref_xcf = locate_xcframeworks(REPO_ROOT)
        if runtime_xcf is not None and ref_xcf is not None:
            ios_dev = runtime_xcf / "ios-arm64" / "libLlamaRuntime.a"
            ios_sim = runtime_xcf / "ios-arm64-simulator" / "libLlamaRuntime.a"
            mac_rt = runtime_xcf / "macos-arm64" / "libLlamaRuntime.a"
            mac_ref = ref_xcf / "macos-arm64" / "libLlamaReference.a"

            self.assertEqual(check_slice_no_metal(ios_dev, label="ios-arm64"), [])
            self.assertEqual(check_slice_no_metal(ios_sim, label="ios-arm64-simulator"), [])
            self.assertEqual(check_slice_no_metal(mac_ref, label="reference-macos-arm64"), [])
            # Same check run on Mac Metal slice MUST fail (negative control).
            mac_as_ios_errors = check_slice_no_metal(mac_rt, label="macos-arm64")
            self.assertTrue(
                any("forbidden Metal symbols" in e for e in mac_as_ios_errors),
                mac_as_ios_errors,
            )
            self.assertEqual(
                check_macos_slice_metal_negative_control(mac_rt, label="macos-arm64"),
                [],
            )


if __name__ == "__main__":
    unittest.main()
