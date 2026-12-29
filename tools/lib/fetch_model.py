"""Digest-pinned read-only stock model fetcher for basal-omni-pico (069p, reused by 069/067/068)."""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

CHUNK_BYTES = 1024 * 1024
DEFAULT_TIMEOUT_SECONDS = 120
BASE_MODEL_REPO = "Remek/basal-omni-pico"
BASE_MODEL_REVISION = "f598459767ba6c7a1a911ba839011fe49f10957f"
GGUF_MODEL_REPO = "Remek/basal-omni-pico-GGUF"
GGUF_MODEL_REVISION = "f13a8cd528e446dc705131373371e0755e3ad1cf"


PICOT_GITHUB_RELEASE_PREFIX = "https://github.com/bajor/unpolar-inference/releases/download/"


@dataclass(frozen=True)
class PinnedModelFile:
    """One immutable file in a digest-pinned model directory."""

    filename: str
    repo_id: str
    revision: str
    expected_bytes: int
    sha256: str
    aliases: tuple[str, ...] = ()
    url: str | None = None

    @property
    def download_url(self) -> str:
        if self.url is not None:
            return self.url
        return f"https://huggingface.co/{self.repo_id}/resolve/{self.revision}/{self.filename}"


@dataclass(frozen=True)
class PinnedModelSpec:
    """Digest-pinned file manifest for one approved R1 stock model."""

    model_id: str
    gguf_filename: str
    files: tuple[PinnedModelFile, ...]


STOCK_PICO_SPEC = PinnedModelSpec(
    model_id="basal-omni-pico-q8_0",
    gguf_filename="basal-omni-pico-Q8_0.gguf",
    files=(
        PinnedModelFile(
            filename="basal.json",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=374,
            sha256="baf2997becf0d08f589a479d8aef1a2654f09ae8687f0aafd7f1fc83b4e65cf8",
        ),
        PinnedModelFile(
            filename="CALIBRATION.json",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=5672,
            sha256="37271567a03f819ea9529cf5930880ece5b6f03b858847cc3eeb6dc38792544b",
        ),
        PinnedModelFile(
            filename="chat_template.jinja",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=7755,
            sha256="273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80",
        ),
        PinnedModelFile(
            filename="config.json",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=1789,
            sha256="a59d8ef218b39137092511ee6340746641ac0c78351d0a43ece7f764aecfeb10",
        ),
        PinnedModelFile(
            filename="tokenizer.json",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=19989493,
            sha256="b6d27c11283798debbfbcb1bd3bbdbcebac6c9b20d0be0c5b79231c97de97501",
        ),
        PinnedModelFile(
            filename="tokenizer_config.json",
            repo_id=BASE_MODEL_REPO,
            revision=BASE_MODEL_REVISION,
            expected_bytes=1127,
            sha256="171ecbe7ddae98d11840698f7df2b8d5b4722139db0f0620d3bbf429bd656250",
        ),
        PinnedModelFile(
            filename="CALIBRATION.gguf.json",
            repo_id=GGUF_MODEL_REPO,
            revision=GGUF_MODEL_REVISION,
            expected_bytes=5680,
            sha256="b7c9ad8f3270ae9411eeba9f5f4f18594be843aa812f9c061efb2a6cdec81cd1",
            aliases=("pico-CALIBRATION.gguf.json",),
        ),
        PinnedModelFile(
            filename="basal-omni-pico-Q8_0.gguf",
            repo_id=GGUF_MODEL_REPO,
            revision=GGUF_MODEL_REVISION,
            expected_bytes=811843104,
            sha256="f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354",
        ),
    ),
)

PINNED_MODELS: dict[str, PinnedModelSpec] = {
    STOCK_PICO_SPEC.model_id: STOCK_PICO_SPEC,
}


def sha256_file(path: Path) -> tuple[int, str]:
    """Return (byte_count, lowercase_sha256) for a regular file."""
    digest = hashlib.sha256()
    total = 0
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(CHUNK_BYTES)
            if not chunk:
                break
            total += len(chunk)
            digest.update(chunk)
    return total, digest.hexdigest()


def verify_register_alignment(repo_root: Path, spec: PinnedModelSpec) -> list[str]:
    """Ensure the pinned GGUF file matches contract/basal-register.json (fail closed if missing)."""
    register_path = repo_root / "contract" / "basal-register.json"
    if not register_path.is_file():
        return [f"fetch-model: missing required contract register '{register_path}'"]
    try:
        register = json.loads(register_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [f"fetch-model: failed reading {register_path}: {exc}"]
    entries = register.get("entries", [])
    match = next((e for e in entries if isinstance(e, dict) and e.get("id") == spec.model_id), None)
    if match is None:
        return [f"fetch-model: model '{spec.model_id}' is absent from contract/basal-register.json"]
    gguf_spec = next(f for f in spec.files if f.filename == spec.gguf_filename)
    errors: list[str] = []
    if match.get("sha256") != gguf_spec.sha256:
        errors.append(
            f"fetch-model: GGUF sha256 mismatch with basal-register.json "
            f"({gguf_spec.sha256} != {match.get('sha256')})"
        )
    if match.get("bytes") != gguf_spec.expected_bytes:
        errors.append(
            f"fetch-model: GGUF bytes mismatch with basal-register.json "
            f"({gguf_spec.expected_bytes} != {match.get('bytes')})"
        )
    if match.get("revision") != gguf_spec.revision:
        errors.append(
            f"fetch-model: GGUF revision mismatch with basal-register.json "
            f"({gguf_spec.revision} != {match.get('revision')})"
        )
    return errors


def _is_inside_directory(path: Path, parent: Path) -> bool:
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def _matches_spec(path: Path, item: PinnedModelFile) -> bool:
    if not path.is_file():
        return False
    if path.stat().st_size != item.expected_bytes:
        return False
    size, digest = sha256_file(path)
    return size == item.expected_bytes and digest == item.sha256


def _find_cached_candidate(item: PinnedModelFile, source_dirs: list[Path]) -> Path | None:
    names = (item.filename, *item.aliases)
    for directory in source_dirs:
        for name in names:
            candidate = directory / name
            if candidate.is_file():
                return candidate
    return None


def _copy_and_verify(source: Path, dest: Path, item: PinnedModelFile) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{item.filename}.", dir=dest.parent)
    tmp_path = Path(tmp_name)
    try:
        digest = hashlib.sha256()
        total = 0
        with source.open("rb") as src, os.fdopen(fd, "wb") as dst:
            while True:
                chunk = src.read(CHUNK_BYTES)
                if not chunk:
                    break
                total += len(chunk)
                digest.update(chunk)
                dst.write(chunk)
        if total != item.expected_bytes or digest.hexdigest() != item.sha256:
            raise ValueError(
                f"digest mismatch for local cache '{source}': expected "
                f"{item.expected_bytes} B / {item.sha256}, got {total} B / {digest.hexdigest()}"
            )
        os.replace(tmp_path, dest)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def _download_and_verify(dest: Path, item: PinnedModelFile) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{item.filename}.", dir=dest.parent)
    tmp_path = Path(tmp_name)
    try:
        request = urllib.request.Request(
            item.download_url,
            headers={"User-Agent": "unpolar-inference-fetch-model/1"},
        )
        digest = hashlib.sha256()
        total = 0
        with urllib.request.urlopen(
            request, timeout=DEFAULT_TIMEOUT_SECONDS
        ) as response, os.fdopen(fd, "wb") as dst:
            while True:
                chunk = response.read(CHUNK_BYTES)
                if not chunk:
                    break
                total += len(chunk)
                digest.update(chunk)
                dst.write(chunk)
        if total != item.expected_bytes or digest.hexdigest() != item.sha256:
            raise ValueError(
                f"digest mismatch downloading '{item.download_url}': expected "
                f"{item.expected_bytes} B / {item.sha256}, got {total} B / {digest.hexdigest()}"
            )
        os.replace(tmp_path, dest)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def fetch_pinned_model(
    repo_root: Path,
    dest_dir: Path,
    model_id: str = STOCK_PICO_SPEC.model_id,
    source_dirs: list[Path] | None = None,
    verify_only: bool = False,
    offline: bool = False,
    gguf_only: bool = False,
) -> tuple[int, dict[str, Any]]:
    """Fetch or verify a digest-pinned stock model directory outside the git repository."""
    spec = PINNED_MODELS.get(model_id)
    if spec is None:
        return 2, {"error": f"Unknown model id '{model_id}'. Supported: {sorted(PINNED_MODELS)}"}

    if _is_inside_directory(dest_dir, repo_root):
        return 1, {
            "error": (
                f"HYG-01: refusing to write model files inside repository root '{repo_root}'. "
                f"Choose an external path (for example under apple-dev storage)."
            )
        }

    reg_errors = verify_register_alignment(repo_root=repo_root, spec=spec)
    if reg_errors:
        return 1, {"error": "; ".join(reg_errors)}

    selected_files = (
        tuple(f for f in spec.files if f.filename == spec.gguf_filename)
        if gguf_only
        else spec.files
    )
    resolved_sources = [d.resolve() for d in (source_dirs or []) if d.is_dir()]
    results: list[dict[str, Any]] = []
    errors: list[str] = []

    for item in selected_files:
        target = dest_dir / item.filename
        if _matches_spec(target, item):
            results.append(
                {
                    "filename": item.filename,
                    "status": "verified_existing",
                    "bytes": item.expected_bytes,
                    "sha256": item.sha256,
                }
            )
            continue

        if verify_only:
            if not target.is_file():
                errors.append(f"missing: {item.filename}")
            else:
                actual_bytes, actual_sha = sha256_file(target)
                errors.append(
                    f"mismatch: {item.filename} (expected {item.expected_bytes} B / {item.sha256}, "
                    f"got {actual_bytes} B / {actual_sha})"
                )
            continue

        cached = _find_cached_candidate(item, resolved_sources)
        if cached is not None:
            try:
                _copy_and_verify(source=cached, dest=target, item=item)
                results.append(
                    {
                        "filename": item.filename,
                        "status": "copied_local_cache",
                        "bytes": item.expected_bytes,
                        "sha256": item.sha256,
                    }
                )
                continue
            except ValueError as exc:
                errors.append(str(exc))
                continue

        if offline:
            errors.append(
                f"offline: '{item.filename}' not present in destination or --source-dir"
            )
            continue

        try:
            _download_and_verify(dest=target, item=item)
            results.append(
                {
                    "filename": item.filename,
                    "status": "downloaded",
                    "bytes": item.expected_bytes,
                    "sha256": item.sha256,
                }
            )
        except (urllib.error.URLError, OSError, ValueError) as exc:
            errors.append(f"download failed for '{item.filename}': {exc}")

    summary = {
        "model_id": spec.model_id,
        "base_repo": f"{BASE_MODEL_REPO}@{BASE_MODEL_REVISION}",
        "gguf_repo": f"{GGUF_MODEL_REPO}@{GGUF_MODEL_REVISION}",
        "file_count": len(selected_files),
        "verified_count": len(results),
        "files": results,
        "errors": errors,
    }
    return (0 if not errors else 1), summary


def _validate_picot_asset_url(url: str, *, allow_local_test_urls: bool) -> str | None:
    if url.startswith(PICOT_GITHUB_RELEASE_PREFIX):
        return None
    if allow_local_test_urls and (
        url.startswith("http://127.0.0.1:") or url.startswith("http://localhost:")
    ):
        return None
    return (
        f"ADR-0067: pico-t R1 release asset URL '{url}' must live under "
        f"'{PICOT_GITHUB_RELEASE_PREFIX}' (zero Hugging Face upload in R1)"
    )


def build_picot_release_spec(
    manifest_path: Path,
    *,
    allow_local_test_urls: bool = False,
) -> tuple[PinnedModelSpec | None, list[str]]:
    """Build a digest-pinned spec combining a 071b GitHub Release for pico-t with stock pico metadata."""
    try:
        raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return None, [f"fetch-model: invalid pico-t release manifest '{manifest_path}': {exc}"]

    if not isinstance(raw, dict):
        return None, ["fetch-model: pico-t release manifest must be a JSON object"]

    release_tag = str(raw.get("release_tag") or "")
    if not (release_tag.startswith("picot-") and release_tag.endswith("-r1")):
        return None, [
            f"fetch-model: invalid pico-t release_tag '{release_tag}' "
            "(expected 'picot-<base-rev>-<recipe-short-sha>-r1')"
        ]

    raw_assets = raw.get("assets")
    if not isinstance(raw_assets, list) or not raw_assets:
        return None, ["fetch-model: pico-t release manifest must declare non-empty 'assets' list"]

    errors: list[str] = []
    pinned_files: list[PinnedModelFile] = []
    gguf_filename: str | None = None

    for entry in raw_assets:
        if not isinstance(entry, dict):
            errors.append("fetch-model: pico-t asset entry must be a JSON object")
            continue
        filename = str(entry.get("filename") or "")
        url = str(entry.get("url") or "")
        expected_bytes = entry.get("bytes")
        sha256 = str(entry.get("sha256") or "")
        if not filename or not url or not isinstance(expected_bytes, int) or len(sha256) != 64:
            errors.append(f"fetch-model: malformed pico-t asset entry '{filename or '?'}'")
            continue
        url_err = _validate_picot_asset_url(url, allow_local_test_urls=allow_local_test_urls)
        if url_err is not None:
            errors.append(url_err)
            continue
        if filename.endswith(".gguf"):
            gguf_filename = filename
        pinned_files.append(
            PinnedModelFile(
                filename=filename,
                repo_id="github.com/bajor/unpolar-inference",
                revision=release_tag,
                expected_bytes=expected_bytes,
                sha256=sha256,
                url=url,
            )
        )
        if filename == "pico-t-tokenizer.json":
            pinned_files.append(
                PinnedModelFile(
                    filename="tokenizer.json",
                    repo_id="github.com/bajor/unpolar-inference",
                    revision=release_tag,
                    expected_bytes=expected_bytes,
                    sha256=sha256,
                    aliases=("pico-t-tokenizer.json",),
                    url=url,
                )
            )

    if gguf_filename is None:
        errors.append("fetch-model: pico-t release manifest missing a '.gguf' asset")

    metadata_base_urls = raw.get("stock_metadata_urls") if allow_local_test_urls else None
    stock_metadata_overrides = raw.get("stock_metadata_files") if allow_local_test_urls else None
    if isinstance(stock_metadata_overrides, list):
        for entry in stock_metadata_overrides:
            pinned_files.append(
                PinnedModelFile(
                    filename=str(entry["filename"]),
                    repo_id=str(entry.get("repo_id") or BASE_MODEL_REPO),
                    revision=str(entry.get("revision") or BASE_MODEL_REVISION),
                    expected_bytes=int(entry["bytes"]),
                    sha256=str(entry["sha256"]),
                    url=str(entry["url"]),
                )
            )
    else:
        for stock_item in STOCK_PICO_SPEC.files:
            if stock_item.filename in (STOCK_PICO_SPEC.gguf_filename, "tokenizer.json"):
                continue
            override_url = (
                str(metadata_base_urls[stock_item.filename])
                if isinstance(metadata_base_urls, dict) and stock_item.filename in metadata_base_urls
                else None
            )
            pinned_files.append(
                PinnedModelFile(
                    filename=stock_item.filename,
                    repo_id=stock_item.repo_id,
                    revision=stock_item.revision,
                    expected_bytes=stock_item.expected_bytes,
                    sha256=stock_item.sha256,
                    aliases=stock_item.aliases,
                    url=override_url,
                )
            )

    if errors:
        return None, errors
    assert gguf_filename is not None
    return (
        PinnedModelSpec(
            model_id=str(raw.get("model_id") or f"pico-t-{release_tag}"),
            gguf_filename=gguf_filename,
            files=tuple(pinned_files),
        ),
        [],
    )


def fetch_picot_release(
    repo_root: Path,
    dest_dir: Path,
    manifest_path: Path,
    source_dirs: list[Path] | None = None,
    verify_only: bool = False,
    offline: bool = False,
    allow_local_test_urls: bool = False,
) -> tuple[int, dict[str, Any]]:
    """Fetch and digest-verify a 071b pico-t GitHub Release + read-only stock pico metadata (071, B6)."""
    if _is_inside_directory(dest_dir, repo_root):
        return 1, {
            "error": (
                f"HYG-01: refusing to write model files inside repository root '{repo_root}'. "
                "Choose an external path."
            )
        }

    spec, spec_errors = build_picot_release_spec(
        manifest_path, allow_local_test_urls=allow_local_test_urls
    )
    if spec_errors or spec is None:
        return 1, {"error": "; ".join(spec_errors)}

    resolved_sources = [d.resolve() for d in (source_dirs or []) if d.is_dir()]
    results: list[dict[str, Any]] = []
    errors: list[str] = []

    for item in spec.files:
        target = dest_dir / item.filename
        if _matches_spec(target, item):
            results.append(
                {
                    "filename": item.filename,
                    "status": "verified_existing",
                    "bytes": item.expected_bytes,
                    "sha256": item.sha256,
                }
            )
            continue

        if verify_only:
            if not target.is_file():
                errors.append(f"missing: {item.filename}")
            else:
                actual_bytes, actual_sha = sha256_file(target)
                errors.append(
                    f"mismatch: {item.filename} (expected {item.expected_bytes} B / {item.sha256}, "
                    f"got {actual_bytes} B / {actual_sha})"
                )
            continue

        cached = _find_cached_candidate(item, resolved_sources)
        if cached is not None:
            try:
                _copy_and_verify(source=cached, dest=target, item=item)
                results.append(
                    {
                        "filename": item.filename,
                        "status": "copied_local_cache",
                        "bytes": item.expected_bytes,
                        "sha256": item.sha256,
                    }
                )
                continue
            except ValueError as exc:
                errors.append(str(exc))
                continue

        if offline:
            errors.append(f"offline: '{item.filename}' not present in destination or --source-dir")
            continue

        try:
            _download_and_verify(dest=target, item=item)
            results.append(
                {
                    "filename": item.filename,
                    "status": "downloaded",
                    "bytes": item.expected_bytes,
                    "sha256": item.sha256,
                }
            )
        except (urllib.error.URLError, OSError, ValueError) as exc:
            errors.append(f"download failed for '{item.filename}': {exc}")

    summary = {
        "model_id": spec.model_id,
        "gguf_filename": spec.gguf_filename,
        "base_repo": f"{BASE_MODEL_REPO}@{BASE_MODEL_REVISION}",
        "gguf_repo": f"{GGUF_MODEL_REPO}@{GGUF_MODEL_REVISION}",
        "file_count": len(spec.files),
        "verified_count": len(results),
        "files": results,
        "errors": errors,
    }
    return (0 if not errors else 1), summary
