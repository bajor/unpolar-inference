"""Unit tests for tools/generate_bundled_manifests.py (@task-078)."""

from __future__ import annotations

import json
import shutil
import tempfile
import unittest
from pathlib import Path

from generate_bundled_manifests import (
    canonical_json_bytes,
    generate_bundled_manifests,
    sha256_bytes,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
CONTRACT_DIR = REPO_ROOT / "contract"
QUAL_REPORT = REPO_ROOT / "docs/measurements/2026-12-29-decision-runtime-qualification/report.json"


def _write_file(path: Path, content: bytes) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    return sha256_bytes(content)


class BundledManifestGeneratorTests(unittest.TestCase):
    """Verify deterministic bundled manifest + qualified derivation record generation."""

    def _build_fixture_dirs(self, root: Path) -> tuple[Path, Path, Path, Path]:
        contract_copy = root / "contract"
        shutil.copytree(CONTRACT_DIR, contract_copy)
        mac_dir = root / "mac"
        ios_dir = root / "ios"

        mac_gguf = b"GGUF-synthetic-mac-parent-weights"
        ios_gguf = b"GGUF-synthetic-ios-picot-weights"
        base_sha = _write_file(mac_dir / "basal-omni-pico-Q8_0.gguf", mac_gguf)
        ios_sha = _write_file(ios_dir / "pico-t-Q8_0.gguf", ios_gguf)

        register_path = contract_copy / "basal-register.json"
        register = json.loads(register_path.read_text(encoding="utf-8"))
        register["entries"][0]["sha256"] = base_sha
        register["entries"][0]["bytes"] = len(mac_gguf)
        register_path.write_text(json.dumps(register, indent=2), encoding="utf-8")

        profiles_path = contract_copy / "profiles.yaml"
        profiles_text = profiles_path.read_text(encoding="utf-8").replace(
            "ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e",
            ios_sha,
            1,
        )
        profiles_path.write_text(profiles_text, encoding="utf-8")

        shared_files = {
            "basal.json": b'{"prompt":2,"architecture":"qwen35","readout":{"kind":"code logits","codes":255,"prefill":"{\\"answer\\": \\""}}\n',
            "chat_template.jinja": b"{{ messages }}\n",
            "CALIBRATION.gguf.json": b'{"prompt":2,"temperature_per_prim":{"choice":1.1}}\n',
            "tokenizer_config.json": b'{"tokenizer_class":"Qwen2Tokenizer"}\n',
        }
        stock_digests: dict[str, str] = {}
        for name, data in shared_files.items():
            digest = _write_file(mac_dir / name, data)
            _write_file(ios_dir / name, data)
            stock_digests[name] = digest

        mac_tok_sha = _write_file(mac_dir / "tokenizer.json", b'{"model":{"vocab":{"A":1}}}\n')
        stock_digests["tokenizer.json"] = mac_tok_sha
        ios_tok_bytes = b'{"model":{"vocab":{"A":1,"B":2}}}\n'
        ios_tok_sha = _write_file(ios_dir / "pico-t-tokenizer.json", ios_tok_bytes)

        recipe = {
            "en_pl_quota_params": {
                "alphabet_policy": "en-pl-latin-strict-adr-0053",
                "polish_diacritic_quota": 4000,
                "target_tokens": 40000,
            },
            "protected_tokens_sha256": sha256_bytes(b"protected"),
            "recipe_version": "en-pl-balanced-merge-closed-v1",
            "script_sha256": sha256_bytes(b"trim_vocab.py"),
        }
        recipe_sha = sha256_bytes(canonical_json_bytes(recipe))
        prequal_record = {
            "artifact_bytes": len(ios_gguf),
            "artifact_sha256": ios_sha,
            "ascii_tokens_kept": 37811,
            "byte_tokens_kept": 256,
            "calibration_bytes": len(shared_files["CALIBRATION.gguf.json"]),
            "calibration_sha256": stock_digests["CALIBRATION.gguf.json"],
            "control_tokens_kept": 33,
            "cutoff_merge_rank": 38236,
            "derivation": "trim",
            "derived_architecture": "qwen35",
            "kept_merges": 39442,
            "kept_tokens": 40000,
            "kind": "derivation-record",
            "model_05": {
                "corpus_divergence_en_max_abs_diff": "0.1105604",
                "corpus_divergence_max_abs_diff": "0.4488054",
                "corpus_divergence_mean_abs_diff": "0.1499264",
                "corpus_divergence_pl_max_abs_diff": "0.4488054",
                "corpus_divergence_prompt_count": 6,
                "corpus_divergence_status": "reported_for_owner_decision",
                "exact_pieces_max_abs_diff": "0.0000000",
                "exact_pieces_passed": True,
                "exact_pieces_prompt_count": 6,
                "exact_pieces_tolerance": "0.01",
            },
            "option_codes_kept": 255,
            "parent_architecture": "qwen35",
            "parent_base_sha256": base_sha,
            "parent_model_id": "basal-omni-pico-q8_0",
            "parent_stock_digests": stock_digests,
            "parent_tuple_sha256": None,
            "polish_diacritic_tokens_kept": 1671,
            "recipe": recipe,
            "recipe_sha256": recipe_sha,
            "schema": 1,
            "source_merges": 247587,
            "source_tokens": 248320,
            "stage": "pre-qualification",
            "token_embd_bytes_after": 43520000,
            "token_embd_bytes_before": 270172160,
            "tokenizer_bytes": len(ios_tok_bytes),
            "tokenizer_sha256": ios_tok_sha,
        }
        prequal_path = ios_dir / "pico-t-derivation-record.prequal.json"
        prequal_path.write_bytes(canonical_json_bytes(prequal_record))
        return contract_copy, mac_dir, ios_dir, prequal_path

    def test_generates_five_disjoint_deterministic_assets_and_breaks_lineage_cycle(self) -> None:
        """@task-078 Deliver 3: Mac tuple_sha256 binds pico-t-derivation-record.json and iOS manifest."""
        with tempfile.TemporaryDirectory(prefix="078-manifests-") as tmp:
            root = Path(tmp)
            contract_copy, mac_dir, ios_dir, prequal_path = self._build_fixture_dirs(root)
            out1 = root / "out1"
            out2 = root / "out2"
            rel = "docs/measurements/2026-12-29-decision-runtime-qualification/report.json"

            summary1 = generate_bundled_manifests(
                contract_dir=contract_copy,
                mac_model_dir=mac_dir,
                ios_model_dir=ios_dir,
                prequal_record_path=prequal_path,
                measurement_report_path=QUAL_REPORT,
                measurement_rel=rel,
                out_dir=out1,
            )
            summary2 = generate_bundled_manifests(
                contract_dir=contract_copy,
                mac_model_dir=mac_dir,
                ios_model_dir=ios_dir,
                prequal_record_path=prequal_path,
                measurement_report_path=QUAL_REPORT,
                measurement_rel=rel,
                out_dir=out2,
            )
            self.assertEqual(summary1, summary2)

            expected_assets = {
                "macos-decision.provenance.json",
                "macos-decision.release.json",
                "pico-t-derivation-record.json",
                "ios-decision.provenance.json",
                "ios-decision.release.json",
            }
            self.assertEqual({p.name for p in out1.iterdir()}, expected_assets)
            for name in expected_assets:
                self.assertEqual((out1 / name).read_bytes(), (out2 / name).read_bytes())

            mac_rel = json.loads((out1 / "macos-decision.release.json").read_text(encoding="utf-8"))
            ios_rel = json.loads((out1 / "ios-decision.release.json").read_text(encoding="utf-8"))
            record = json.loads((out1 / "pico-t-derivation-record.json").read_text(encoding="utf-8"))
            mac_prov_text = (out1 / "macos-decision.provenance.json").read_text(encoding="utf-8")
            ios_prov_text = (out1 / "ios-decision.provenance.json").read_text(encoding="utf-8")

            self.assertEqual(mac_rel["release_kind"], "bundled-default")
            self.assertEqual(mac_rel["audience"], "public")
            self.assertEqual(mac_rel["trained_filters"], [])
            self.assertNotIn("key_id", mac_rel)
            self.assertEqual(len(mac_rel["profiles"]), 1)
            mac_prof = mac_rel["profiles"][0]
            self.assertEqual(mac_prof["derivation"], "none")
            self.assertEqual(mac_prof["min_os_versions"], {"macos": "26.0"})
            self.assertEqual(mac_prof["ledger_load_increment"], 252707776)
            self.assertEqual(
                mac_prof["input_contract_sha256"],
                "119d926429096c52468a565b7c54838aea4823ffb57fefa9a688cf454ad1cce5",
            )
            self.assertEqual(
                mac_prof["runtime_envelope_sha256"],
                "fdd34c1732b35e958c1ee40eeea6572ba77178b66044ee1279f982bcc5ba2e6f",
            )
            self.assertNotIn("derived_from", mac_prof)
            self.assertNotIn("derivation_recipe_sha256", mac_prof)
            self.assertNotIn("derivation_record_sha256", mac_prof)
            self.assertNotIn(mac_prof["tuple_sha256"], mac_prov_text)

            self.assertEqual(record["stage"], "qualified")
            self.assertEqual(record["parent_tuple_sha256"], mac_prof["tuple_sha256"])
            record_file_sha = sha256_bytes((out1 / "pico-t-derivation-record.json").read_bytes())
            self.assertEqual(record_file_sha, sha256_bytes(canonical_json_bytes(record)))

            ios_prof = ios_rel["profiles"][0]
            self.assertEqual(ios_prof["derivation"], "trim")
            self.assertEqual(ios_prof["min_os_versions"], {"ios": "26.0", "ipados": "26.0"})
            self.assertEqual(ios_prof["ledger_load_increment"], 110690856)
            self.assertEqual(
                ios_prof["input_contract_sha256"],
                "739703c85e6206862dcb262f0c52516605011ce1f9ac4f1fdd3f162bbe56dbe6",
            )
            self.assertEqual(
                ios_prof["runtime_envelope_sha256"],
                "90b7108b7d7a4d7f7a6af9bfe9044ef2f46b1f09c312c670277201b3dda8de38",
            )
            self.assertEqual(ios_prof["derived_from"], mac_prof["tuple_sha256"])
            self.assertEqual(ios_prof["derivation_record_sha256"], record_file_sha)
            self.assertEqual(ios_prof["derivation_recipe_sha256"], record["recipe_sha256"])
            self.assertNotIn(ios_prof["tuple_sha256"], ios_prov_text)
            self.assertNotIn("training_dataset_sha256", ios_prof)

    def test_rejects_mismatched_mac_gguf_digest(self) -> None:
        """Generator fails closed if macOS model GGUF mismatches basal-register.json."""
        with tempfile.TemporaryDirectory(prefix="078-manifests-bad-") as tmp:
            root = Path(tmp)
            contract_copy, mac_dir, ios_dir, prequal_path = self._build_fixture_dirs(root)
            (mac_dir / "basal-omni-pico-Q8_0.gguf").write_bytes(b"tampered-bytes")
            with self.assertRaisesRegex(ValueError, "basal-register.json"):
                generate_bundled_manifests(
                    contract_dir=contract_copy,
                    mac_model_dir=mac_dir,
                    ios_model_dir=ios_dir,
                    prequal_record_path=prequal_path,
                    measurement_report_path=QUAL_REPORT,
                    measurement_rel="docs/measurements/2026-12-29-decision-runtime-qualification/report.json",
                    out_dir=root / "out",
                )

    def test_rejects_mismatched_ios_digest_tampered_recipe_and_bad_revision(self) -> None:
        """Generator fails closed on iOS model drift, tampered recipe_sha256, or revision < 1."""
        rel = "docs/measurements/2026-12-29-decision-runtime-qualification/report.json"
        with tempfile.TemporaryDirectory(prefix="078-manifests-neg-") as tmp:
            root = Path(tmp)
            contract_copy, mac_dir, ios_dir, prequal_path = self._build_fixture_dirs(root)
            with self.assertRaisesRegex(ValueError, "revision"):
                generate_bundled_manifests(
                    contract_dir=contract_copy,
                    mac_model_dir=mac_dir,
                    ios_model_dir=ios_dir,
                    prequal_record_path=prequal_path,
                    measurement_report_path=QUAL_REPORT,
                    measurement_rel=rel,
                    out_dir=root / "out",
                    revision=0,
                )

            tampered = json.loads(prequal_path.read_text(encoding="utf-8"))
            tampered["recipe_sha256"] = "0" * 64
            bad_record = root / "bad-record.json"
            bad_record.write_bytes(canonical_json_bytes(tampered))
            with self.assertRaisesRegex(ValueError, "recipe_sha256"):
                generate_bundled_manifests(
                    contract_dir=contract_copy,
                    mac_model_dir=mac_dir,
                    ios_model_dir=ios_dir,
                    prequal_record_path=bad_record,
                    measurement_report_path=QUAL_REPORT,
                    measurement_rel=rel,
                    out_dir=root / "out",
                )

            (ios_dir / "pico-t-Q8_0.gguf").write_bytes(b"tampered-ios-gguf")
            with self.assertRaisesRegex(ValueError, "ios-decision.model.sha256"):
                generate_bundled_manifests(
                    contract_dir=contract_copy,
                    mac_model_dir=mac_dir,
                    ios_model_dir=ios_dir,
                    prequal_record_path=prequal_path,
                    measurement_report_path=QUAL_REPORT,
                    measurement_rel=rel,
                    out_dir=root / "out",
                )


if __name__ == "__main__":
    unittest.main()
