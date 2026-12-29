"""Pure-stdlib GGUF v3 reader, streaming tensor copier, and byte-exact embedding row slicer (071)."""

from __future__ import annotations

import math
import mmap
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Any, BinaryIO

GGUF_MAGIC = b"GGUF"
GGUF_VERSION_3 = 3
DEFAULT_ALIGNMENT = 32
COPY_CHUNK_BYTES = 4 * 1024 * 1024

GGUF_TYPE_UINT8 = 0
GGUF_TYPE_INT8 = 1
GGUF_TYPE_UINT16 = 2
GGUF_TYPE_INT16 = 3
GGUF_TYPE_UINT32 = 4
GGUF_TYPE_INT32 = 5
GGUF_TYPE_FLOAT32 = 6
GGUF_TYPE_BOOL = 7
GGUF_TYPE_STRING = 8
GGUF_TYPE_ARRAY = 9
GGUF_TYPE_UINT64 = 10
GGUF_TYPE_INT64 = 11
GGUF_TYPE_FLOAT64 = 12

SCALAR_FORMATS: dict[int, str] = {
    GGUF_TYPE_UINT8: "<B",
    GGUF_TYPE_INT8: "<b",
    GGUF_TYPE_UINT16: "<H",
    GGUF_TYPE_INT16: "<h",
    GGUF_TYPE_UINT32: "<I",
    GGUF_TYPE_INT32: "<i",
    GGUF_TYPE_FLOAT32: "<f",
    GGUF_TYPE_BOOL: "<B",
    GGUF_TYPE_UINT64: "<Q",
    GGUF_TYPE_INT64: "<q",
    GGUF_TYPE_FLOAT64: "<d",
}

# GGML quantization type -> (block_elements, block_bytes).
GGML_QUANT_SPECS: dict[int, tuple[int, int]] = {
    0: (1, 4),      # F32
    1: (1, 2),      # F16
    2: (32, 18),    # Q4_0
    3: (32, 20),    # Q4_1
    6: (32, 22),    # Q5_0
    7: (32, 24),    # Q5_1
    8: (32, 34),    # Q8_0
    9: (32, 36),    # Q8_1
    10: (256, 84),  # Q2_K
    11: (256, 110), # Q3_K
    12: (256, 144), # Q4_K
    13: (256, 176), # Q5_K
    14: (256, 210), # Q6_K
    15: (256, 292), # Q8_K
    16: (256, 66),  # IQ2_XXS
    17: (256, 74),  # IQ2_XS
    18: (256, 98),  # IQ3_XXS
    19: (256, 50),  # IQ1_S
    20: (32, 18),   # IQ4_NL
    21: (256, 110), # IQ3_S
    22: (256, 82),  # IQ2_S
    23: (256, 136), # IQ4_XS
    24: (1, 1),     # I8
    25: (1, 2),     # I16
    26: (1, 4),     # I32
    27: (1, 8),     # I64
    28: (1, 8),     # F64
    29: (256, 56),  # IQ1_M
    30: (1, 2),     # BF16
}

ROW_SLICEABLE_TYPES = frozenset({0, 1, 8, 30})  # F32, F16, Q8_0, BF16


@dataclass(frozen=True)
class GGUFKVEntry:
    """One ordered GGUF metadata key-value entry."""

    key: str
    value_type: int
    value: Any
    array_elem_type: int | None = None


@dataclass(frozen=True)
class GGUFTensorInfo:
    """One tensor entry parsed from a GGUF v3 header."""

    name: str
    dims: tuple[int, ...]
    ggml_type: int
    offset: int
    nbytes: int


@dataclass(frozen=True)
class GGUFFile:
    """Parsed GGUF v3 header metadata and tensor table."""

    path: Path
    alignment: int
    data_offset: int
    kv_entries: tuple[GGUFKVEntry, ...]
    tensors: tuple[GGUFTensorInfo, ...]

    def kv_map(self) -> dict[str, GGUFKVEntry]:
        return {entry.key: entry for entry in self.kv_entries}


def align_up(value: int, alignment: int) -> int:
    rem = value % alignment
    return value if rem == 0 else value + (alignment - rem)


def tensor_byte_size(dims: tuple[int, ...], ggml_type: int) -> int:
    """Compute exact unpadded byte size of a GGML tensor from dims and quant type."""
    if not dims:
        raise ValueError("GGUF tensor has empty dimensions")
    spec = GGML_QUANT_SPECS.get(ggml_type)
    if spec is None:
        raise ValueError(f"Unsupported GGML tensor type {ggml_type}")
    block_elems, block_bytes = spec
    inner = dims[0]
    if inner % block_elems != 0:
        raise ValueError(
            f"Tensor innermost dim {inner} is not divisible by block size {block_elems} "
            f"for ggml_type={ggml_type}"
        )
    row_bytes = (inner // block_elems) * block_bytes
    n_rows = math.prod(dims[1:]) if len(dims) > 1 else 1
    return row_bytes * n_rows


def _read_exact(handle: BinaryIO, count: int) -> bytes:
    data = handle.read(count)
    if len(data) != count:
        raise ValueError(f"Unexpected EOF reading GGUF (expected {count} B, got {len(data)} B)")
    return data


def _read_string(handle: BinaryIO) -> str:
    (length,) = struct.unpack("<Q", _read_exact(handle, 8))
    return _read_exact(handle, length).decode("utf-8")


def _read_scalar(handle: BinaryIO, value_type: int) -> Any:
    if value_type == GGUF_TYPE_STRING:
        return _read_string(handle)
    fmt = SCALAR_FORMATS.get(value_type)
    if fmt is None:
        raise ValueError(f"Unsupported GGUF scalar value type {value_type}")
    size = struct.calcsize(fmt)
    (val,) = struct.unpack(fmt, _read_exact(handle, size))
    return bool(val) if value_type == GGUF_TYPE_BOOL else val


def _read_value(handle: BinaryIO, value_type: int) -> tuple[Any, int | None]:
    if value_type != GGUF_TYPE_ARRAY:
        return _read_scalar(handle, value_type), None
    elem_type, count = struct.unpack("<IQ", _read_exact(handle, 12))
    if elem_type == GGUF_TYPE_STRING:
        return [_read_string(handle) for _ in range(count)], elem_type
    fmt = SCALAR_FORMATS.get(elem_type)
    if fmt is None:
        raise ValueError(f"Unsupported GGUF array element type {elem_type}")
    if elem_type == GGUF_TYPE_BOOL:
        raw = _read_exact(handle, count)
        return [bool(b) for b in raw], elem_type
    elem_size = struct.calcsize(fmt)
    raw = _read_exact(handle, count * elem_size)
    return list(struct.unpack(f"<{count}{fmt[1:]}", raw)), elem_type


def read_gguf(path: Path) -> GGUFFile:
    """Parse a GGUF v3 file header and validate all tensor byte spans."""
    file_size = path.stat().st_size
    with path.open("rb") as handle:
        magic = _read_exact(handle, 4)
        if magic != GGUF_MAGIC:
            raise ValueError(f"Invalid GGUF magic {magic!r} in '{path}'")
        version, tensor_count, kv_count = struct.unpack("<IQQ", _read_exact(handle, 20))
        if version != GGUF_VERSION_3:
            raise ValueError(f"Unsupported GGUF version {version} (expected 3)")

        kv_entries: list[GGUFKVEntry] = []
        alignment = DEFAULT_ALIGNMENT
        for _ in range(kv_count):
            key = _read_string(handle)
            (vtype,) = struct.unpack("<I", _read_exact(handle, 4))
            val, elem_type = _read_value(handle, vtype)
            kv_entries.append(GGUFKVEntry(key=key, value_type=vtype, value=val, array_elem_type=elem_type))
            if key == "general.alignment":
                alignment = int(val)

        tensors: list[GGUFTensorInfo] = []
        for _ in range(tensor_count):
            name = _read_string(handle)
            (n_dims,) = struct.unpack("<I", _read_exact(handle, 4))
            dims = struct.unpack(f"<{n_dims}Q", _read_exact(handle, 8 * n_dims))
            ggml_type, offset = struct.unpack("<IQ", _read_exact(handle, 12))
            nbytes = tensor_byte_size(dims, ggml_type)
            tensors.append(
                GGUFTensorInfo(
                    name=name,
                    dims=dims,
                    ggml_type=ggml_type,
                    offset=offset,
                    nbytes=nbytes,
                )
            )
        data_offset = align_up(handle.tell(), alignment)

    ordered = sorted(tensors, key=lambda t: t.offset)
    for idx, tensor in enumerate(ordered):
        abs_start = data_offset + tensor.offset
        if abs_start + tensor.nbytes > file_size:
            raise ValueError(f"Tensor '{tensor.name}' extends past EOF of '{path}'")
        if idx + 1 < len(ordered):
            next_start = data_offset + ordered[idx + 1].offset
            if abs_start + tensor.nbytes > next_start:
                raise ValueError(f"Tensor '{tensor.name}' overlaps next tensor in '{path}'")

    return GGUFFile(
        path=path,
        alignment=alignment,
        data_offset=data_offset,
        kv_entries=tuple(kv_entries),
        tensors=tuple(tensors),
    )


def _write_string(handle: BinaryIO, text: str) -> None:
    encoded = text.encode("utf-8")
    handle.write(struct.pack("<Q", len(encoded)))
    handle.write(encoded)


def _write_kv_entry(handle: BinaryIO, entry: GGUFKVEntry) -> None:
    _write_string(handle, entry.key)
    handle.write(struct.pack("<I", entry.value_type))
    if entry.value_type == GGUF_TYPE_STRING:
        _write_string(handle, str(entry.value))
        return
    if entry.value_type != GGUF_TYPE_ARRAY:
        fmt = SCALAR_FORMATS[entry.value_type]
        val = int(bool(entry.value)) if entry.value_type == GGUF_TYPE_BOOL else entry.value
        handle.write(struct.pack(fmt, val))
        return
    assert entry.array_elem_type is not None
    elem_type = entry.array_elem_type
    items = entry.value
    handle.write(struct.pack("<IQ", elem_type, len(items)))
    if elem_type == GGUF_TYPE_STRING:
        for item in items:
            _write_string(handle, str(item))
    elif elem_type == GGUF_TYPE_BOOL:
        handle.write(bytes(1 if item else 0 for item in items))
    else:
        fmt = SCALAR_FORMATS[elem_type]
        handle.write(struct.pack(f"<{len(items)}{fmt[1:]}", *items))


def _pad_file(handle: BinaryIO, alignment: int) -> None:
    pos = handle.tell()
    target = align_up(pos, alignment)
    if target > pos:
        handle.write(b"\x00" * (target - pos))


def write_trimmed_gguf(
    source: GGUFFile,
    out_path: Path,
    kv_entries: list[GGUFKVEntry],
    kept_token_ids: list[int],
    embedding_tensor_name: str = "token_embd.weight",
) -> tuple[int, int]:
    """Write a GGUF v3 file with `token_embd.weight` sliced byte-exactly to `kept_token_ids`.

    Returns `(token_embd_bytes_before, token_embd_bytes_after)`.
    """
    embd_before = 0
    embd_after = 0
    source_vocab_size: int | None = None
    for tensor in source.tensors:
        if tensor.name == embedding_tensor_name and len(tensor.dims) == 2:
            source_vocab_size = tensor.dims[1]
            break

    out_specs: list[tuple[GGUFTensorInfo, tuple[int, ...], int, int]] = []
    running_offset = 0

    for tensor in source.tensors:
        running_offset = align_up(running_offset, source.alignment)
        if tensor.name == embedding_tensor_name:
            if tensor.ggml_type not in ROW_SLICEABLE_TYPES:
                raise ValueError(
                    f"Unsupported {embedding_tensor_name} type {tensor.ggml_type} "
                    f"(expected Q8_0/F32/F16/BF16)"
                )
            if len(tensor.dims) != 2:
                raise ValueError(f"{embedding_tensor_name} must be 2D, got {tensor.dims}")
            new_dims = (tensor.dims[0], len(kept_token_ids))
            new_nbytes = tensor_byte_size(new_dims, tensor.ggml_type)
            embd_before = tensor.nbytes
            embd_after = new_nbytes
            out_specs.append((tensor, new_dims, new_nbytes, running_offset))
            running_offset += new_nbytes
        else:
            if (
                tensor.name == "output.weight"
                and source_vocab_size is not None
                and len(tensor.dims) == 2
                and tensor.dims[1] == source_vocab_size
            ):
                raise ValueError(
                    "Untied output.weight tensor detected; only tied-embedding models are "
                    "supported by vocabulary trimming"
                )
            out_specs.append((tensor, tensor.dims, tensor.nbytes, running_offset))
            running_offset += tensor.nbytes

    if embd_before == 0:
        raise ValueError(f"Source GGUF missing required tensor '{embedding_tensor_name}'")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with source.path.open("rb") as src_file, out_path.open("wb") as dst:
        dst.write(GGUF_MAGIC)
        dst.write(struct.pack("<IQQ", GGUF_VERSION_3, len(out_specs), len(kv_entries)))
        for entry in kv_entries:
            _write_kv_entry(dst, entry)
        for tensor, new_dims, _new_nbytes, new_offset in out_specs:
            _write_string(dst, tensor.name)
            dst.write(struct.pack("<I", len(new_dims)))
            dst.write(struct.pack(f"<{len(new_dims)}Q", *new_dims))
            dst.write(struct.pack("<IQ", tensor.ggml_type, new_offset))
        _pad_file(dst, source.alignment)
        out_data_start = dst.tell()

        with mmap.mmap(src_file.fileno(), 0, access=mmap.ACCESS_READ) as src_mm:
            for tensor, _new_dims, _new_nbytes, new_offset in out_specs:
                expected_pos = out_data_start + new_offset
                cur_pos = dst.tell()
                if expected_pos > cur_pos:
                    dst.write(b"\x00" * (expected_pos - cur_pos))
                src_base = source.data_offset + tensor.offset
                if tensor.name == embedding_tensor_name:
                    row_bytes = tensor.nbytes // tensor.dims[1]
                    for old_id in kept_token_ids:
                        row_start = src_base + old_id * row_bytes
                        dst.write(src_mm[row_start : row_start + row_bytes])
                else:
                    remaining = tensor.nbytes
                    cursor = src_base
                    while remaining > 0:
                        chunk_len = min(remaining, COPY_CHUNK_BYTES)
                        dst.write(src_mm[cursor : cursor + chunk_len])
                        cursor += chunk_len
                        remaining -= chunk_len

    return embd_before, embd_after
