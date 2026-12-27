"""Offline tests for digest-pinned stock pico fetch-model helper (069p)."""

from __future__ import annotations

import hashlib
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from lib import fetch_model


def _make_fake_spec(payloads: dict[str, bytes]) -> fetch_model.PinnedModelSpec:
    files = tuple(
        fetch_model.PinnedModelFile(
            filename=name,
            repo_id="Remek/basal-omni-pico",
            revision="f598459767ba6c7a1a911ba839011fe49f10957f",
            expected_bytes=len(data),
            sha256=hashlib.sha256(data).hexdigest(),
        )
        for name, data in payloads.items()
    )
    return fetch_model.PinnedModelSpec(
        model_id="test-pico",
        gguf_filename="test.gguf",
        files=files,
    )


class FetchModelTests(unittest.TestCase):
    def test_stock_pico_matches_contract_basal_register(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        errors = fetch_model.verify_register_alignment(
            repo_root=repo_root,
            spec=fetch_model.STOCK_PICO_SPEC,
        )
        self.assertEqual(errors, [])

    def test_refuses_destination_inside_repository_root(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        code, summary = fetch_model.fetch_pinned_model(
            repo_root=repo_root,
            dest_dir=repo_root / "tmp-models",
            offline=True,
        )
        self.assertEqual(code, 1)
        self.assertIn("HYG-01", summary["error"])

    def test_copies_verifies_and_rejects_digest_mismatch(self) -> None:
        payloads = {
            "basal.json": b'{"prompt": 2}\n',
            "test.gguf": b"GGUF-synthetic-payload",
        }
        fake_spec = _make_fake_spec(payloads)
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_repo = tmp_path / "repo"
            fake_repo.mkdir()
            cache_dir = tmp_path / "cache"
            cache_dir.mkdir()
            for name, data in payloads.items():
                (cache_dir / name).write_bytes(data)
            dest_dir = tmp_path / "dest"

            with mock.patch.dict(fetch_model.PINNED_MODELS, {"test-pico": fake_spec}):
                code, summary = fetch_model.fetch_pinned_model(
                    repo_root=fake_repo,
                    dest_dir=dest_dir,
                    model_id="test-pico",
                    source_dirs=[cache_dir],
                    offline=True,
                )
                self.assertEqual(code, 0, summary)
                self.assertEqual(summary["verified_count"], 2)

                # Second run verifies existing files idempotently.
                code_verify, summary_verify = fetch_model.fetch_pinned_model(
                    repo_root=fake_repo,
                    dest_dir=dest_dir,
                    model_id="test-pico",
                    verify_only=True,
                )
                self.assertEqual(code_verify, 0, summary_verify)
                self.assertTrue(
                    all(f["status"] == "verified_existing" for f in summary_verify["files"])
                )

                # Corrupted cache file fails closed and leaves no corrupted target.
                bad_dest = tmp_path / "bad_dest"
                (cache_dir / "test.gguf").write_bytes(b"corrupted-bytes-123456")
                code_bad, summary_bad = fetch_model.fetch_pinned_model(
                    repo_root=fake_repo,
                    dest_dir=bad_dest,
                    model_id="test-pico",
                    source_dirs=[cache_dir],
                    offline=True,
                )
                self.assertEqual(code_bad, 1)
                self.assertTrue(any("digest mismatch" in err for err in summary_bad["errors"]))
                self.assertFalse((bad_dest / "test.gguf").exists())


if __name__ == "__main__":
    unittest.main()
