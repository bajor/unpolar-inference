"""Tests for 067 DEC-01 golden prompt fixtures and A1 tamper rejection."""

from __future__ import annotations

import json
import shutil
import tempfile
import unittest
from pathlib import Path

from lib.format2_golden import check_format2_golden

REPO_ROOT = Path(__file__).resolve().parents[2]


class TestFormat2GoldenFixtures(unittest.TestCase):
    def test_committed_golden_fixtures_pass_integrity_check(self) -> None:
        errors = check_format2_golden(REPO_ROOT)
        self.assertEqual(errors, [])

    def test_a1_seeded_deviation_editing_one_golden_prompt_fails(self) -> None:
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


if __name__ == "__main__":
    unittest.main()
