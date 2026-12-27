"""Tests for task 068: TOK-01 tokenizer binding, parity corpus (A2), and B2/B5 refusals."""

from __future__ import annotations

import json
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib.fetch_model import sha256_file
from lib.tok01_fixtures import REQUIRED_FIXTURE_CLASSES
from lib.tok01_parity import (
    check_tokenizer_parity,
    mutate_tokenizer_id,
    mutate_tokenizer_vocab_entry,
)

REPO_ROOT = Path(__file__).resolve().parents[2]


class Tok01ParityTests(unittest.TestCase):
    def _copy_contract_fixture(self, dest: Path) -> None:
        shutil.copytree(REPO_ROOT / "contract", dest / "contract")

    def test_committed_tok01_corpus_covers_all_gate_catalog_classes(self) -> None:
        """@task-068 A2 committed parity corpus covers all 8 gate-catalog fixture classes."""
        errors = check_tokenizer_parity(REPO_ROOT, corpus_only=True)
        self.assertEqual(errors, [])

        manifest = json.loads(
            (REPO_ROOT / "contract" / "tok01-parity" / "manifest.json").read_text(encoding="utf-8")
        )
        self.assertEqual(set(manifest["required_fixture_classes"]), REQUIRED_FIXTURE_CLASSES)
        self.assertEqual(len(manifest["fixture_tokenizer"]["code_ids"]), 255)

    def test_seeded_deviation_missing_python_hf_side_fails_loudly(self) -> None:
        """@task-068 B2 seeded deviation: skipping/missing Python HF tokenizer fails check_tokenizer_parity."""
        with mock.patch(
            "lib.tok01_parity._load_hf_tokenizer",
            side_effect=RuntimeError(
                "TOK-01: Python 'tokenizers' library is required for Hugging Face parity checks"
            ),
        ):
            errors = check_tokenizer_parity(REPO_ROOT)
        self.assertTrue(
            any("tokenizers" in err for err in errors),
            f"Expected fail-closed Python HF requirement error, got: {errors}",
        )

    def test_seeded_deviation_dropping_special_tokens_fails_a2(self) -> None:
        """@task-068 A2 seeded deviation: dropping special-tokens from corpus fails parity check."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._copy_contract_fixture(root)
            parity_dir = root / "contract" / "tok01-parity"
            corpus_path = parity_dir / "corpus.jsonl"
            manifest_path = parity_dir / "manifest.json"

            rows = [
                json.loads(line)
                for line in corpus_path.read_text(encoding="utf-8").splitlines()
                if line.strip() and json.loads(line).get("fixture_class") != "special-tokens"
            ]
            corpus_path.write_text(
                "\n".join(json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in rows)
                + "\n",
                encoding="utf-8",
            )
            c_bytes, c_sha = sha256_file(corpus_path)
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["corpus_bytes"] = c_bytes
            manifest["corpus_sha256"] = c_sha
            manifest["case_count"] = len(rows)
            manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

            errors = check_tokenizer_parity(root, corpus_only=True)
            self.assertTrue(
                any("special-tokens" in err for err in errors),
                f"Expected A2 missing special-tokens error, got: {errors}",
            )

    def test_replaced_tokenizer_same_path_fails_digest_check(self) -> None:
        """@task-068 @REQ-MODEL-ATOMIC B3/B5 replacing fixture-tokenizer bytes fails digest binding."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._copy_contract_fixture(root)
            tok_path = root / "contract" / "tok01-parity" / "fixture-tokenizer.json"
            tok_path.write_text(tok_path.read_text(encoding="utf-8") + " ", encoding="utf-8")

            errors = check_tokenizer_parity(root, corpus_only=True)
            self.assertTrue(
                any("fixture-tokenizer.json bytes/sha256 mismatch" in err for err in errors),
                f"Expected digest mismatch error, got: {errors}",
            )

    def test_b2_mutation_helpers_alter_vocab_entry_and_token_id(self) -> None:
        """@task-068 B2 mutation helpers produce distinct vocab-entry and token-ID mutations."""
        tok_obj = json.loads(
            (REPO_ROOT / "contract" / "tok01-parity" / "fixture-tokenizer.json").read_text(
                encoding="utf-8"
            )
        )
        m_vocab = mutate_tokenizer_vocab_entry(tok_obj)
        self.assertNotIn("State", m_vocab["model"]["vocab"])
        self.assertIn("State_MUTATED", m_vocab["model"]["vocab"])

        m_id = mutate_tokenizer_id(tok_obj)
        self.assertNotEqual(m_id["model"]["vocab"]["A"], tok_obj["model"]["vocab"]["A"])

    def test_shipped_model_dir_with_wrong_tokenizer_bytes_refused(self) -> None:
        """@task-068 @REQ-MODEL-ATOMIC B5 shipped tokenizer replaced at same path is refused."""
        from lib.tok01_parity import _check_shipped_model_parity

        manifest = json.loads(
            (REPO_ROOT / "contract" / "tok01-parity" / "manifest.json").read_text(encoding="utf-8")
        )
        with tempfile.TemporaryDirectory() as tmp:
            fake_model_dir = Path(tmp)
            (fake_model_dir / "tokenizer.json").write_text('{"wrong": true}\n', encoding="utf-8")
            errors = _check_shipped_model_parity(
                repo_root=REPO_ROOT,
                manifest=manifest,
                corpus_rows=[],
                model_dir=fake_model_dir,
                decisions_bin=None,
                decisions_reference_bin=None,
            )
            self.assertTrue(
                any("shipped tokenizer digest mismatch" in err for err in errors),
                f"Expected shipped tokenizer digest mismatch, got: {errors}",
            )

    def test_require_shipped_3way_fails_loudly_and_scope_label_reports_skipped_legs(self) -> None:
        """@task-068 B1 partial runs never report full and --require-shipped-3way fails loudly."""
        from lib.tok01_parity import check_tokenizer_parity, describe_parity_scope

        partial_label = describe_parity_scope(decisions_bin=Path("/tmp/decisions"))
        self.assertNotIn("full", partial_label)
        self.assertIn("shipped-pico=SKIPPED", partial_label)
        self.assertIn("llama-tokenize=SKIPPED", partial_label)

        full_label = describe_parity_scope(
            model_dir=Path("/tmp/pico"),
            decisions_bin=Path("/tmp/decisions"),
            decisions_reference_bin=Path("/tmp/decisions-reference"),
        )
        self.assertIn("full-3way-shipped+fixture", full_label)
        self.assertNotIn("SKIPPED", full_label)

        errors = check_tokenizer_parity(REPO_ROOT, require_shipped_3way=True)
        self.assertTrue(
            any("--require-shipped-3way" in err and "--model-dir" in err for err in errors),
            f"Expected --require-shipped-3way refusal, got: {errors}",
        )


if __name__ == "__main__":
    unittest.main()
