"""Unit and behavioral tests for 071 balanced vocab trim, GGUF slicing, sweep STOP, and fetch-model (B1, B2, B6, B7, A1, A2)."""

from __future__ import annotations

import hashlib
import http.server
import json
import socketserver
import struct
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any

from lib import fetch_model, gguf_rw, tok01_fixtures
import trim_vocab

REPO_ROOT = Path(__file__).resolve().parents[2]


def _write_synthetic_q8_gguf(
    path: Path,
    tok_obj: dict[str, Any],
    *,
    embd: int = 32,
) -> None:
    """Write a minimal valid GGUF v3 file with a Q8_0 token_embd.weight tensor for pure-Python tests."""
    vocab = tok_obj["model"]["vocab"]
    added = tok_obj.get("added_tokens", [])
    by_id: dict[int, tuple[str, int]] = {int(idx): (tok, 1) for tok, idx in vocab.items()}
    for entry in added:
        by_id[int(entry["id"])] = (str(entry["content"]), 3 if entry.get("special") else 4)
    count = max(by_id) + 1
    tokens = [by_id[i][0] if i in by_id else "" for i in range(count)]
    types = [by_id[i][1] if i in by_id else 1 for i in range(count)]
    merges = [f"{a} {b}" for a, b in tok_obj["model"]["merges"]]

    kv_entries = [
        gguf_rw.GGUFKVEntry("general.architecture", gguf_rw.GGUF_TYPE_STRING, "qwen35"),
        gguf_rw.GGUFKVEntry("general.name", gguf_rw.GGUF_TYPE_STRING, "synthetic-q8-parent"),
        gguf_rw.GGUFKVEntry("tokenizer.ggml.eos_token_id", gguf_rw.GGUF_TYPE_UINT32, max(by_id)),
        gguf_rw.GGUFKVEntry(
            "tokenizer.ggml.tokens",
            gguf_rw.GGUF_TYPE_ARRAY,
            tokens,
            gguf_rw.GGUF_TYPE_STRING,
        ),
        gguf_rw.GGUFKVEntry(
            "tokenizer.ggml.token_type",
            gguf_rw.GGUF_TYPE_ARRAY,
            types,
            gguf_rw.GGUF_TYPE_INT32,
        ),
        gguf_rw.GGUFKVEntry(
            "tokenizer.ggml.merges",
            gguf_rw.GGUF_TYPE_ARRAY,
            merges,
            gguf_rw.GGUF_TYPE_STRING,
        ),
    ]

    # Q8_0 row for embd=32 is 34 bytes; encode distinct deterministic byte pattern per token row.
    embd_payload = b"".join(
        struct.pack("<H", row_id & 0xFFFF) + bytes((row_id + j) & 0xFF for j in range(32))
        for row_id in range(count)
    )
    norm_payload = struct.pack(f"<{embd}f", *([1.0] * embd))
    norm_offset = gguf_rw.align_up(len(embd_payload), 32)

    with path.open("wb") as handle:
        handle.write(gguf_rw.GGUF_MAGIC)
        handle.write(struct.pack("<IQQ", gguf_rw.GGUF_VERSION_3, 2, len(kv_entries)))
        for entry in kv_entries:
            gguf_rw._write_kv_entry(handle, entry)
        # Tensor 0: token_embd.weight [embd, count] Q8_0 (type 8)
        gguf_rw._write_string(handle, "token_embd.weight")
        handle.write(struct.pack("<IQQIQ", 2, embd, count, 8, 0))
        # Tensor 1: output_norm.weight [embd] F32 (type 0)
        gguf_rw._write_string(handle, "output_norm.weight")
        handle.write(struct.pack("<IQIQ", 1, embd, 0, norm_offset))
        gguf_rw._pad_file(handle, 32)
        data_start = handle.tell()
        handle.write(embd_payload)
        gguf_rw._pad_file(handle, 32)
        assert handle.tell() == data_start + norm_offset
        handle.write(norm_payload)


def _write_parent_dir(parent_dir: Path) -> tuple[Path, dict[str, Any]]:
    parent_dir.mkdir(parents=True, exist_ok=True)
    tok_obj = tok01_fixtures.build_synthetic_fixture_tokenizer()
    (parent_dir / "tokenizer.json").write_text(
        json.dumps(tok_obj, ensure_ascii=False), encoding="utf-8"
    )
    (parent_dir / "basal.json").write_text('{"prompt":2,"architecture":"qwen35"}\n', encoding="utf-8")
    (parent_dir / "CALIBRATION.json").write_text(
        '{"prompt":2,"orders":1,"temperature_per_prim":{"choice":1.1}}\n', encoding="utf-8"
    )
    (parent_dir / "CALIBRATION.gguf.json").write_text(
        '{"prompt":2,"orders":1,"temperature_per_prim":{"choice":1.1}}\n', encoding="utf-8"
    )
    (parent_dir / "chat_template.jinja").write_text("{{ messages }}\n", encoding="utf-8")
    (parent_dir / "tokenizer_config.json").write_text("{}\n", encoding="utf-8")
    gguf_path = parent_dir / "parent-q8.gguf"
    _write_synthetic_q8_gguf(gguf_path, tok_obj)
    return gguf_path, tok_obj


class DerivationTrimAndFetchTests(unittest.TestCase):
    def test_b1_b2_deterministic_q8_row_slice_and_balanced_en_pl_selection(self) -> None:
        """@task-071 @REQ-ONE-TRAINING @REQ-BASAL-MODELS @REQ-MODEL-ATOMIC B1/B2 deterministic trim & Q8_0 row slicing."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            parent_dir = tmp_path / "parent"
            parent_gguf, _ = _write_parent_dir(parent_dir)

            out1 = tmp_path / "out1"
            out2 = tmp_path / "out2"
            common_args = [
                "--source", str(parent_gguf),
                "--reference-dir", str(parent_dir),
                "--target-tokens", "655",
                "--pl-quota-sweep", "10,25",
                "--n-ctx", "4096",
                "--max-post-tokens", "4096",
                "--max-empty-state-tokens", "4096",
                "--max-pl-inflation", "10.0",
                "--max-pl-byte-fallback", "1.0",
                "--repo-root", str(REPO_ROOT),
            ]
            self.assertEqual(trim_vocab.main([*common_args, "--out-dir", str(out1)]), 0)
            self.assertEqual(trim_vocab.main([*common_args, "--out-dir", str(out2)]), 0)

            rec1 = json.loads((out1 / "pico-t-derivation-record.prequal.json").read_text(encoding="utf-8"))
            rec2 = json.loads((out2 / "pico-t-derivation-record.prequal.json").read_text(encoding="utf-8"))
            self.assertEqual(rec1, rec2)
            self.assertLessEqual(rec1["kept_tokens"], 655)
            self.assertEqual(rec1["byte_tokens_kept"], 256)
            self.assertEqual(rec1["option_codes_kept"], 255)
            self.assertGreater(rec1["polish_diacritic_tokens_kept"], 0)
            self.assertIsNone(rec1["parent_tuple_sha256"])
            self.assertEqual(rec1["stage"], "pre-qualification")

            # Verify Q8_0 embedding rows in derived GGUF match exact source rows byte-for-byte.
            src_gguf = gguf_rw.read_gguf(parent_gguf)
            dst_gguf = gguf_rw.read_gguf(out1 / "pico-t-Q8_0.gguf")
            src_tokens = src_gguf.kv_map()["tokenizer.ggml.tokens"].value
            dst_tokens = dst_gguf.kv_map()["tokenizer.ggml.tokens"].value
            src_idx = {t: i for i, t in enumerate(src_tokens)}
            src_embd = next(t for t in src_gguf.tensors if t.name == "token_embd.weight")
            dst_embd = next(t for t in dst_gguf.tensors if t.name == "token_embd.weight")
            self.assertEqual(dst_embd.dims, (32, len(dst_tokens)))
            src_bytes = parent_gguf.read_bytes()
            dst_bytes = (out1 / "pico-t-Q8_0.gguf").read_bytes()
            for new_id, tok in enumerate(dst_tokens):
                old_id = src_idx[tok]
                old_row = src_bytes[
                    src_gguf.data_offset + src_embd.offset + old_id * 34 :
                    src_gguf.data_offset + src_embd.offset + (old_id + 1) * 34
                ]
                new_row = dst_bytes[
                    dst_gguf.data_offset + dst_embd.offset + new_id * 34 :
                    dst_gguf.data_offset + dst_embd.offset + (new_id + 1) * 34
                ]
                self.assertEqual(old_row, new_row)

            # Verify non-EN/PL CJK tokens were dropped by strict ADR-0053 filter.
            for tok in dst_tokens:
                dec = trim_vocab.decode_gpt2_piece(tok)
                if dec is not None and len(dec) > 1 and tok not in src_tokens[-12:]:
                    self.assertTrue(trim_vocab.is_en_pl_only(dec), f"Unexpected non-EN/PL token {dec!r}")

    def test_b7_sweep_stop_exits_3_with_full_table_and_no_global_rank_fallback(self) -> None:
        """@task-071 B7 Option A: failing sweep writes full sweep table, exits 3, and writes no GGUF."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            parent_dir = tmp_path / "parent"
            parent_gguf, _ = _write_parent_dir(parent_dir)
            out_dir = tmp_path / "stop-out"
            rc = trim_vocab.main(
                [
                    "--source", str(parent_gguf),
                    "--reference-dir", str(parent_dir),
                    "--out-dir", str(out_dir),
                    "--target-tokens", "655",
                    "--pl-quota-sweep", "10,25",
                    "--n-ctx", "16",
                    "--repo-root", str(REPO_ROOT),
                ]
            )
            self.assertEqual(rc, trim_vocab.STOP_EXIT_CODE)
            sweep = json.loads((out_dir / "pico-t-sweep-table.json").read_text(encoding="utf-8"))
            self.assertFalse(sweep["global_rank_fallback_allowed"])
            self.assertIsNone(sweep["selected_polish_quota"])
            self.assertEqual(len(sweep["rows"]), 2)
            self.assertFalse((out_dir / "pico-t-Q8_0.gguf").exists())

    def test_a2_rejects_dataset_or_gold_answer_inputs(self) -> None:
        """@task-071 A2 MODEL-04 rejects dataset and gold-answer flags and input JSON keys."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            parent_dir = tmp_path / "parent"
            parent_gguf, _ = _write_parent_dir(parent_dir)
            bad_input = tmp_path / "bad-input.json"
            bad_input.write_text(json.dumps({"gold_answers": ["A"]}), encoding="utf-8")

            rc_flag = trim_vocab.main(
                [
                    "--source", str(parent_gguf),
                    "--reference-dir", str(parent_dir),
                    "--out-dir", str(tmp_path / "out-flag"),
                    "--dataset", "/tmp/data.jsonl",
                ]
            )
            self.assertNotEqual(rc_flag, 0)

            rc_json = trim_vocab.main(
                [
                    "--source", str(parent_gguf),
                    "--reference-dir", str(parent_dir),
                    "--out-dir", str(tmp_path / "out-json"),
                    "--input-json", str(bad_input),
                ]
            )
            self.assertNotEqual(rc_json, 0)

    def test_b6_fetch_model_picot_github_release_and_checksum_mismatch(self) -> None:
        """@task-071 B6 fetch-model verifies pico-t GitHub Release + stock pico metadata twice and fails on 1-byte mismatch."""
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            serve_dir = tmp_path / "http-root"
            serve_dir.mkdir()

            payloads = {
                "pico-t-Q8_0.gguf": b"GGUF-picot-balanced-fixture-weights-v1",
                "pico-t-tokenizer.json": b'{"version":"1.0","model":{"vocab":{"A":0},"merges":[]}}\n',
                "pico-t-derivation-record.prequal.json": b'{"schema":1,"kind":"derivation-record"}\n',
                "basal.json": b'{"prompt":2,"architecture":"qwen35"}\n',
                "chat_template.jinja": b"{{ messages }}\n",
                "CALIBRATION.json": b'{"prompt":2,"orders":1}\n',
                "CALIBRATION.gguf.json": b'{"prompt":2,"orders":1}\n',
                "config.json": b'{"model_type":"qwen3_5"}\n',
                "tokenizer_config.json": b'{}\n',
            }
            for name, content in payloads.items():
                (serve_dir / name).write_bytes(content)

            class QuietHandler(http.server.SimpleHTTPRequestHandler):
                def __init__(self, *args: Any, **kwargs: Any) -> None:
                    super().__init__(*args, directory=str(serve_dir), **kwargs)

                def log_message(self, format: str, *args: Any) -> None:
                    return

            with socketserver.TCPServer(("127.0.0.1", 0), QuietHandler) as httpd:
                port = httpd.server_address[1]
                thread = threading.Thread(target=httpd.serve_forever, daemon=True)
                thread.start()
                try:
                    base_url = f"http://127.0.0.1:{port}"
                    manifest = {
                        "model_id": "pico-t-q8_0-balanced",
                        "release_tag": "picot-f13a8cd5-deadbeef-r1",
                        "assets": [
                            {
                                "filename": name,
                                "url": f"{base_url}/{name}",
                                "bytes": len(payloads[name]),
                                "sha256": hashlib.sha256(payloads[name]).hexdigest(),
                            }
                            for name in (
                                "pico-t-Q8_0.gguf",
                                "pico-t-tokenizer.json",
                                "pico-t-derivation-record.prequal.json",
                            )
                        ],
                        "stock_metadata_files": [
                            {
                                "filename": name,
                                "url": f"{base_url}/{name}",
                                "bytes": len(payloads[name]),
                                "sha256": hashlib.sha256(payloads[name]).hexdigest(),
                            }
                            for name in (
                                "basal.json",
                                "chat_template.jinja",
                                "CALIBRATION.json",
                                "CALIBRATION.gguf.json",
                                "config.json",
                                "tokenizer_config.json",
                            )
                        ],
                    }
                    manifest_path = tmp_path / "picot-release.json"
                    manifest_path.write_text(json.dumps(manifest), encoding="utf-8")

                    dest1 = tmp_path / "fetch-1"
                    dest2 = tmp_path / "fetch-2"
                    code1, sum1 = fetch_model.fetch_picot_release(
                        repo_root=REPO_ROOT,
                        dest_dir=dest1,
                        manifest_path=manifest_path,
                        allow_local_test_urls=True,
                    )
                    code2, sum2 = fetch_model.fetch_picot_release(
                        repo_root=REPO_ROOT,
                        dest_dir=dest2,
                        manifest_path=manifest_path,
                        allow_local_test_urls=True,
                    )
                    self.assertEqual(code1, 0, sum1)
                    self.assertEqual(code2, 0, sum2)
                    for fname in (
                        "pico-t-Q8_0.gguf",
                        "pico-t-tokenizer.json",
                        "tokenizer.json",
                        "basal.json",
                        "chat_template.jinja",
                        "CALIBRATION.json",
                        "CALIBRATION.gguf.json",
                    ):
                        self.assertEqual(
                            (dest1 / fname).read_bytes(),
                            (dest2 / fname).read_bytes(),
                            f"Fetch mismatch for {fname}",
                        )

                    # 1-byte corruption fails immediately and leaves no corrupted file behind.
                    corrupted = bytearray(payloads["pico-t-Q8_0.gguf"])
                    corrupted[0] ^= 0x01
                    (serve_dir / "pico-t-Q8_0.gguf").write_bytes(bytes(corrupted))
                    dest_bad = tmp_path / "fetch-bad"
                    code_bad, sum_bad = fetch_model.fetch_picot_release(
                        repo_root=REPO_ROOT,
                        dest_dir=dest_bad,
                        manifest_path=manifest_path,
                        allow_local_test_urls=True,
                    )
                    self.assertEqual(code_bad, 1)
                    self.assertTrue(any("digest mismatch" in e for e in sum_bad["errors"]))
                    self.assertFalse((dest_bad / "pico-t-Q8_0.gguf").exists())

                    # Production URL guard: reject Hugging Face URLs for pico-t assets in R1 (ADR-0067).
                    hf_manifest = json.loads(json.dumps(manifest))
                    hf_manifest["assets"][0]["url"] = (
                        "https://huggingface.co/bajor/pico-t/resolve/main/pico-t-Q8_0.gguf"
                    )
                    hf_manifest_path = tmp_path / "hf-bad.json"
                    hf_manifest_path.write_text(json.dumps(hf_manifest), encoding="utf-8")
                    code_hf, sum_hf = fetch_model.fetch_picot_release(
                        repo_root=REPO_ROOT,
                        dest_dir=tmp_path / "fetch-hf",
                        manifest_path=hf_manifest_path,
                        allow_local_test_urls=False,
                    )
                    self.assertEqual(code_hf, 1)
                    self.assertIn("ADR-0067", sum_hf["error"])

                    # Bool bytes guard: JSON `true` is an `int` subclass in Python and must be rejected.
                    bool_manifest = json.loads(json.dumps(manifest))
                    bool_manifest["assets"][0]["bytes"] = True
                    bool_manifest_path = tmp_path / "bool-bad.json"
                    bool_manifest_path.write_text(json.dumps(bool_manifest), encoding="utf-8")
                    code_bool, sum_bool = fetch_model.fetch_picot_release(
                        repo_root=REPO_ROOT,
                        dest_dir=tmp_path / "fetch-bool",
                        manifest_path=bool_manifest_path,
                        allow_local_test_urls=True,
                    )
                    self.assertEqual(code_bool, 1)
                    self.assertIn("malformed", sum_bool["error"])
                finally:
                    httpd.shutdown()

    def test_untied_output_weight_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="071-untied-guard-") as tmp:
            tmp_path = Path(tmp)
            src_path = tmp_path / "untied.gguf"
            vocab_size = 16
            dim = 32
            q8_0_type = 8
            row_bytes = gguf_rw.tensor_byte_size((dim, vocab_size), q8_0_type)
            with src_path.open("wb") as dst:
                dst.write(gguf_rw.GGUF_MAGIC)
                dst.write(struct.pack("<IQQ", gguf_rw.GGUF_VERSION_3, 2, 0))
                for name, offset in (("token_embd.weight", 0), ("output.weight", row_bytes)):
                    gguf_rw._write_string(dst, name)
                    dst.write(struct.pack("<I", 2))
                    dst.write(struct.pack("<2Q", dim, vocab_size))
                    dst.write(struct.pack("<IQ", q8_0_type, offset))
                gguf_rw._pad_file(dst, 32)
                dst.write(b"\x00" * (row_bytes * 2))
            src = gguf_rw.read_gguf(src_path)
            with self.assertRaisesRegex(ValueError, "Untied output.weight"):
                gguf_rw.write_trimmed_gguf(
                    source=src,
                    out_path=tmp_path / "out.gguf",
                    kv_entries=[],
                    kept_token_ids=[0, 1, 2, 3],
                )


if __name__ == "__main__":
    unittest.main()
