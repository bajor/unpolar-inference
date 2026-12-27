#!/usr/bin/env python3
"""Apply deterministic 069p-verified patches to a scratch llama.cpp b12110 source tree.

Patches applied strictly to the macOS Metal backend (`ggml-metal`):
1. Compile-time `MTLResidencySet` opt-out (`UNPOLAR_DISABLE_METAL_RESIDENCY_SETS=1`)
   eliminating ~786-870 MiB of idle wired RAM measured in 069p (`report.json`).
2. `MTLCommandBuffer.GPUStartTime`/`GPUEndTime` bench/measurement C getters
   (`unpolar_metal_reset_gpu_stats`, `unpolar_metal_gpu_time_ms`,
   `unpolar_metal_cmd_buf_count`) selected by 069p for PERF-08 after
   `task_info(TASK_POWER_INFO_V2)` returned 0 inside sandboxed `.appex`/`ExtXPC`.
"""

from __future__ import annotations

import argparse
from pathlib import Path

RESIDENCY_TARGET = "#define GGML_METAL_HAS_RESIDENCY_SETS 1"
RESIDENCY_REPLACEMENT = (
    "#if !defined(UNPOLAR_DISABLE_METAL_RESIDENCY_SETS)\n"
    "#define GGML_METAL_HAS_RESIDENCY_SETS 1\n"
    "#endif"
)

RSETS_LOG_TARGET = (
    '    GGML_LOG_INFO("%s: creating a residency set collection (keep_alive = %d s)\\n", '
    "__func__, res->keep_alive_s);"
)
RSETS_LOG_REPLACEMENT = (
    "#if defined(GGML_METAL_HAS_RESIDENCY_SETS)\n"
    '    GGML_LOG_INFO("%s: creating a residency set collection (keep_alive = %d s)\\n", '
    "__func__, res->keep_alive_s);\n"
    "#else\n"
    '    GGML_LOG_INFO("%s: residency sets disabled by unpolar build opt-out\\n", __func__);\n'
    "#endif"
)

CONTEXT_IMPORT_TARGET = "#import <Metal/Metal.h>"
CONTEXT_IMPORT_REPLACEMENT = """#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdatomic.h>

static _Atomic uint64_t g_unpolar_metal_gpu_time_ns = 0;
static _Atomic uint64_t g_unpolar_metal_cmd_buf_count = 0;
static char g_unpolar_metal_counted_key = 0;

static void unpolar_metal_record_cmd_buf(id<MTLCommandBuffer> cmd_buf) {
    if (!cmd_buf) {
        return;
    }
    if (objc_getAssociatedObject(cmd_buf, &g_unpolar_metal_counted_key) != nil) {
        return;
    }
    objc_setAssociatedObject(
        cmd_buf,
        &g_unpolar_metal_counted_key,
        @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC
    );
    CFTimeInterval start_t = [cmd_buf GPUStartTime];
    CFTimeInterval end_t = [cmd_buf GPUEndTime];
    if (end_t > start_t) {
        uint64_t delta_ns = (uint64_t)((end_t - start_t) * 1.0e9);
        atomic_fetch_add_explicit(&g_unpolar_metal_gpu_time_ns, delta_ns, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&g_unpolar_metal_cmd_buf_count, 1, memory_order_relaxed);
}

void unpolar_metal_reset_gpu_stats(void) {
    atomic_store_explicit(&g_unpolar_metal_gpu_time_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&g_unpolar_metal_cmd_buf_count, 0, memory_order_relaxed);
}

double unpolar_metal_gpu_time_ms(void) {
    uint64_t ns = atomic_load_explicit(&g_unpolar_metal_gpu_time_ns, memory_order_relaxed);
    return (double)ns / 1.0e6;
}

uint64_t unpolar_metal_cmd_buf_count(void) {
    return atomic_load_explicit(&g_unpolar_metal_cmd_buf_count, memory_order_relaxed);
}"""

SYNC_MAIN_TARGET = """            MTLCommandBufferStatus status = [cmd_buf status];
            if (status != MTLCommandBufferStatusCompleted) {
                GGML_LOG_ERROR("%s: error: command buffer %d failed with status %d\\n", __func__, cb_idx, (int) status);
                if (status == MTLCommandBufferStatusError) {
                    GGML_LOG_ERROR("error: %s\\n", [[cmd_buf error].localizedDescription UTF8String]);
                }
                ctx->has_error = true;
                return;
            }"""

SYNC_MAIN_REPLACEMENT = SYNC_MAIN_TARGET + "\n            unpolar_metal_record_cmd_buf(cmd_buf);"

SYNC_EXT_TARGET = """            [cmd_buf release];
        }

        [ctx->cmd_bufs_ext removeAllObjects];"""

SYNC_EXT_REPLACEMENT = """            unpolar_metal_record_cmd_buf(cmd_buf);
            [cmd_buf release];
        }

        [ctx->cmd_bufs_ext removeAllObjects];"""


def _replace_once(path: Path, target: str, replacement: str) -> None:
    text = path.read_text(encoding="utf-8")
    count = text.count(target)
    if count != 1:
        raise RuntimeError(f"Expected 1 occurrence of patch target in {path}, found {count}")
    path.write_text(text.replace(target, replacement, 1), encoding="utf-8")


def patch_llama_b12110_source(llama_root: Path) -> None:
    """Apply residency-set opt-out guard and Metal GPU timing getter to scratch llama.cpp."""
    device_m = llama_root / "ggml" / "src" / "ggml-metal" / "ggml-metal-device.m"
    context_m = llama_root / "ggml" / "src" / "ggml-metal" / "ggml-metal-context.m"
    _replace_once(device_m, RESIDENCY_TARGET, RESIDENCY_REPLACEMENT)
    _replace_once(device_m, RSETS_LOG_TARGET, RSETS_LOG_REPLACEMENT)
    _replace_once(context_m, CONTEXT_IMPORT_TARGET, CONTEXT_IMPORT_REPLACEMENT)
    _replace_once(context_m, SYNC_MAIN_TARGET, SYNC_MAIN_REPLACEMENT)
    _replace_once(context_m, SYNC_EXT_TARGET, SYNC_EXT_REPLACEMENT)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="patch_llama_b12110.py")
    parser.add_argument("--llama-root", type=Path, required=True)
    args = parser.parse_args(argv)
    patch_llama_b12110_source(args.llama_root.resolve())
    print(f"patch_llama_b12110: patched {args.llama_root}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
