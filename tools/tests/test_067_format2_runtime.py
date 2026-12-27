"""Tests for 067 DEC-01 golden prompt fixtures and A1 tamper rejection."""

from __future__ import annotations

import hashlib
import json
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.format2_golden import check_format2_golden

REPO_ROOT = Path(__file__).resolve().parents[2]


class TestFormat2GoldenFixtures(unittest.TestCase):
    def test_committed_golden_fixtures_pass_integrity_check(self) -> None:
        errors = check_format2_golden(REPO_ROOT)
        self.assertEqual(errors, [])

    def test_a1_seeded_deviation_editing_one_golden_prompt_fails_digest_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            temp_root = Path(tmp) / "repo"
            shutil.copytree(REPO_ROOT / "contract", temp_root / "contract")
            vectors_path = temp_root / "contract" / "basal-format2" / "pico-golden-prompts.jsonl"
            lines = vectors_path.read_text(encoding="utf-8").splitlines()
            first = json.loads(lines[0])
            first["prompts"][0]["prompt"] = first["prompts"][0]["prompt"] + " "
            lines[0] = json.dumps(first, ensure_ascii=False, separators=(",", ":"))
            vectors_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

            errors = check_format2_golden(temp_root)
            self.assertTrue(
                any("vectors_sha256 mismatch" in err for err in errors),
                f"Expected vectors_sha256 mismatch error, got: {errors}",
            )

    def test_a1_seeded_deviation_with_recomputed_sha_still_fails_upstream_renderer_check(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            temp_root = Path(tmp) / "repo"
            shutil.copytree(REPO_ROOT / "contract", temp_root / "contract")
            vectors_path = temp_root / "contract" / "basal-format2" / "pico-golden-prompts.jsonl"
            meta_path = temp_root / "contract" / "basal-format2" / "pico-tokenizer-metadata.json"
            conformance_path = temp_root / "contract" / "format-2-conformance.json"

            original_records = [
                json.loads(line)
                for line in vectors_path.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            original_meta = json.loads(meta_path.read_text(encoding="utf-8"))

            tampered_records = json.loads(json.dumps(original_records))
            tampered_records[0]["prompts"][0]["prompt"] += " "
            tampered_text = (
                "\n".join(
                    json.dumps(rec, ensure_ascii=False, separators=(",", ":"))
                    for rec in tampered_records
                )
                + "\n"
            )
            vectors_path.write_text(tampered_text, encoding="utf-8")

            # Also update vectors_sha256 to simulate adjusting both golden file and digest.
            conformance = json.loads(conformance_path.read_text(encoding="utf-8"))
            conformance["fixture_sets"][0]["vectors_sha256"] = hashlib.sha256(
                tampered_text.encode("utf-8")
            ).hexdigest()
            conformance_path.write_text(
                json.dumps(conformance, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )

            with mock.patch(
                "lib.format2_golden.render_from_pinned_basal",
                return_value=(original_meta, original_records),
            ):
                errors = check_format2_golden(
                    temp_root,
                    basal_repo=Path(tmp),
                    tokenizer_dir=Path(tmp),
                )
            self.assertTrue(
                any("DEC-01 (A1): pico-golden-prompts.jsonl differs" in err for err in errors),
                f"Expected A1 upstream renderer diff error, got: {errors}",
            )


if __name__ == "__main__":
    unittest.main()
