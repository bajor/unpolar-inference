# 069p Measurement Report: Sandboxed macOS XPC / `.appex` Metal Residency-Set and GPU-Signal Probe

Date: `2026-12-27T10:58:09Z`
Hardware: `Mac16,12` (`floor-mac`)
OS: `macOS 26.5.2 (25F84)`
Toolchain: `Xcode 26.6 Build version 17F113`
Probe harness commit: `207348dbacf32f8423e22b5bf778a21640e0bd59` (`probe_git_dirty: false`; raw hardware runs were captured from this commit, and post-review fail-closed evaluator fields were projected directly from those unedited raw JSON records without changing any measured values)
Inference source: `llama.cpp b12110` (`442a8ec2c5e8b8895175abfcede851964572370f0a56b33166c94905260da008`, `GGML_METAL=ON`, `GGML_METAL_EMBED_LIBRARY=ON`, `GGML_BLAS=ON`)
Static `libllama_probe.a` SHA-256:
- `default`: `6da465c57d66891895b1c2a9f1ccb272014542be2427e832396adc6c678d390e`
- `no-residency`: `d85d002e55ca8f0cb6533ee85e7ed344ab8a3a28ef923c88fb46905bb909829a`
Model: `basal-omni-pico-q8_0` (`f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354`, `774.23 MiB`)
Machine-readable artifact: [`report.json`](report.json)

## 1. Handoff Verdicts for `069`, `078`, and `072m`

| Decision | Verdict | Basis (measured in sandboxed Safari `.appex` -> `ExtXPC`) |
| --- | --- | --- |
| `069` `MTLResidencySet` opt-out | **Required (`no-residency`)** | Default `MTLResidencySet` (`residency_sets_created: true`) held **`+869.78 MiB`** wired at `t = 200 s` idle (`+786.48 MiB` after load, `+796.83 MiB` after decode), exceeding the `272.29 MiB` steady ledger budget. Opt-out (`residency_sets_disabled_opt_out: true`) wired **`+0.14 MiB`** at load, dropped to **`+34.92 MiB`** by `t = 10 s`, and measured **`-4.91 MiB`** at `t = 200 s`. |
| `069` & `078` `PERF-08` GPU signal | **`mtl_command_buffer_gpu_time`** | `task_info(TASK_POWER_INFO_V2)` returned `0` during Metal decode in `default` `ExtXPC`, `no-residency` `ExtXPC`, and direct `.appex`. `MTLCommandBuffer.GPUStartTime`/`GPUEndTime` reported **`214.257 ms`** (`default`) and **`219.408 ms`** (`no-residency`) across `12` command buffers during decode, and **`0.0 ms`** during pre- and post-decode idle windows. |
| `069` Plan B precompiled shaders (`newLibraryWithData:`) | **Not required (`false`)** | Gated on end-to-end warm restart (`shader_compile_ms + load_ms < 500.0 ms`): across `3` fresh `ExtXPC` restarts, `no-residency` end-to-end totals were **`[238.89, 279.49, 272.09] ms`** (median **`272.09 ms`**, max **`279.49 ms`**; shader **`19.0 ms`**, load **`253.09 ms`**). Pristine-cache cold compile (once per app/OS update) is recorded separately at **`4576.0 ms`** in `ExtXPC` (`5460.0 ms` in `.appex`). |
| `069` `model_params.devices = [metal, NULL]` | **Supported (`true`)** | Finite logits, zero CPU fallback for `MUL_MAT` (`199/199` on `MTL0`) and Gated DeltaNet (`36/36` on `MTL0`), identical `1459/1461` `MTL0` node placement to `devices = NULL` (`n_gpu_layers = -1`) and `no-residency`. |
| `072m` `NSXPCConnection` App Sandbox topology | **Embed XPC in `.appex/Contents/XPCServices/` (`ext_xpc`)** | With full Xcode Mac Development provisioning entitlements preserved, `NSXPCConnection(serviceName:)` from `.appex` to `App/Contents/XPCServices/` failed (`xpc_invalidated`), whereas `.appex/Contents/XPCServices/` connected cleanly (`com.apple.security.app-sandbox = true`) and persisted one PID across all `200 s`. |

## 2. Sandbox Execution Topology

```text
Safari (127.0.0.1:41975) -> MacOSMetalProbeExtension.appex [app-sandbox = true]
  |-- NSXPCConnection(AppXPC) -> xpc_invalidated (App/Contents/XPCServices)
  `-- NSXPCConnection(ExtXPC) -> MacOSMetalProbeExtXPC.xpc [sandboxed, 200 s]
```

Legend: `AppXPC` resides in `MacOSMetalProbe.app/Contents/XPCServices/`; `ExtXPC` resides in `MacOSMetalProbeExtension.appex/Contents/XPCServices/`.

Because Safari MV3 background pages suspend single native-messaging calls around `30 s`, the `200 s` idle-hold sessions run in three short `NSXPCConnection` calls against the same persistent `ExtXPC` process (`session_start` with `placement = false` so no second `llama_context` perturbs peak footprint or idle timings, host-timed `session_sample` every `20 s` performing `task_info`/`host_statistics64` reads with zero Metal calls, and `session_unload`). Both `default` (PID `93310`, `residency_sets_created: true`) and `no-residency` (PID `18141`, `residency_sets_disabled_opt_out: true`) persisted a single `ExtXPC` PID across all `200 s` (`default_xpc_pid_persisted_200s: true`, `opt_out_xpc_pid_persisted_200s: true`).

## 3. Wired Memory (`host_statistics64`) vs. `272.29 MiB` Steady Budget

| Checkpoint | `default` wired delta (MiB) | `default` `phys_footprint` (MiB) | `no-residency` wired delta (MiB) | `no-residency` `phys_footprint` (MiB) |
| --- | ---: | ---: | ---: | ---: |
| After load | `+786.48` | — | `+0.14` | — |
| After first decode (3 questions) | `+796.83` | `220.60` (peak) | `+812.33` | `217.92` (peak) |
| `10 s` idle | `+815.73` | `180.66` | `+34.92` | `177.89` |
| `20 s` idle | `+907.30` | `180.66` | `+19.12` | `177.92` |
| `40 s` idle | `+832.61` | `180.66` | `+58.91` | `177.91` |
| `60 s` idle | `+843.47` | `180.67` | `+35.31` | `177.92` |
| `120 s` idle | `+845.06` | `180.69` | `+115.84` | `177.92` |
| `180 s` idle | `+798.41` | `180.64` | `+31.50` | `177.92` |
| `200 s` idle | **`+869.78`** | `180.64` | **`-4.91`** | `177.92` |
| Immediately after `session_unload` | `+820.69` (`-49.09` immediate drop) | — | `+20.14` (`+25.05` noise) | — |

Observations and handoff notes for `069` and `078`:

- `host_statistics64` reports host-wide wired pages, so background macOS activity introduces tens of MiB of noise over `200 s` (visible as `+11.81` to `+147.05 MiB` transient bumps during `no-residency` idle). Even accounting for that noise floor, the separation between the two variants is ~`800 MiB`: `default` stayed continuously at `+798.41` to `+907.30 MiB` (`3384.55`–`3493.44 MiB` total host wired vs. `2586.14 MiB` pre-load baseline), whereas `no-residency` stayed near baseline (`2531.97`–`2683.92 MiB` total host wired vs. `2536.88 MiB` pre-load baseline, ending at `-4.91 MiB` at `t = 200 s`).
- Immediately after `llama_model_free` (`session_unload`), `default` showed a `-49.09 MiB` synchronous drop (`default_unload_wired_release_mib: 49.09`) while remaining Metal residency-set wired pages were reclaimed asynchronously after `ExtXPC` process exit (returning host wired to `2536.88 MiB` before the `no-residency` run).
- Both variants stayed well below the `730.0 MiB` macOS XPC hard cap (`220.60 MiB` and `217.92 MiB` peak `phys_footprint`, verified across decode and all idle samples).
- Session 3-question decode latency: `231.39 ms` (`default`) vs. `264.77 ms` (`no-residency`), a `+33.38 ms` trade-off to eliminate `~786–870 MiB` of steady idle wired RAM.
- Handoff note for `069`: `llama.cpp b12110` also checks a runtime `GGML_METAL_NO_RESIDENCY` environment toggle in `ggml-metal-device.m`; `069p` verified the compile-time opt-out only, so `069` should either bake the compile-time opt-out or explicitly verify runtime-toggle equivalence before relying on the env var.
- Handoff note for `078`: even with `no-residency`, host wired pages rise transiently during active decode (`+812.33 MiB` immediately after decode, dropping to `+34.92 MiB` within `10 s`); `078`'s steady ledger check applies to steady idle memory while peak process footprint stays `217.92 MiB` (`<= 730.0 MiB`).

## 4. Per-Process GPU Execution Signal (`PERF-08`, `B2`)

| Context | Pre-decode idle (`1 s`) | 3-question Metal decode | Post-decode idle (`1 s`) |
| --- | --- | --- | --- |
| `ExtXPC` (`default`) `TASK_POWER_INFO_V2` delta | `0` | `0` | `0` |
| `ExtXPC` (`default`) `MTLCommandBuffer` GPU time (`cmd_bufs`) | `0.0 ms` (`0`) | **`214.257 ms` (`12`)** | `0.0 ms` (`0`) |
| `ExtXPC` (`no-residency`) `TASK_POWER_INFO_V2` delta | `0` | `0` | `0` |
| `ExtXPC` (`no-residency`) `MTLCommandBuffer` GPU time (`cmd_bufs`) | `0.0 ms` (`0`) | **`219.408 ms` (`12`)** | `0.0 ms` (`0`) |
| Direct `.appex` `TASK_POWER_INFO_V2` delta | `0` | `0` | `0` |
| Direct `.appex` `MTLCommandBuffer` GPU time | `0.0 ms` | **`251.550 ms`** | `0.0 ms` |

`task_info(TASK_POWER_INFO_V2)` succeeded with `KERN_SUCCESS` (`0`) inside the App Sandbox but reported `task_gpu_utilisation = 0` during Metal decode in every context. `MTLCommandBuffer.GPUStartTime`/`GPUEndTime` rose deterministically during decode for both `default` and `no-residency` and remained `0.0 ms` during both pre- and post-decode idle intervals. `069` therefore bakes the `MTLCommandBuffer` GPU-time getter into the bench/measurement instrumentation path so `078` enforces `PERF-08` deterministically.

## 5. Shader Compilation (`newLibraryWithSource:`) and Warm Restart

In `llama.cpp b12110` with `GGML_METAL_EMBED_LIBRARY=ON`, `ggml_metal_library_init` executes during `ggml_backend_load_all()` before `llama_model_load_from_file`, so end-to-end warm restart latency is `shader_compile_ms + load_ms`.

- Pristine-cache cold compile (after deleting `com.apple.metal`, `com.apple.metalfe`, and `com.apple.gpuarchiver` under `DARWIN_USER_CACHE_DIR`):
  - `ExtXPC`: **`4576.0 ms`** (`cold_pristine_cache_shader_compile_ms`)
  - Direct `.appex`: **`5460.0 ms`** (`appex_direct_shader_compile_ms`, `decode_total_ms = 709.26 ms`, `peak_footprint_mib = 196.45 MiB`)
- 3 consecutive warm restarts in fresh `ExtXPC` processes (`default`):
  - `shader_compile_ms`: `[18.0, 18.0, 18.0]` ms (median **`18.0 ms`**)
  - `load_ms`: `[289.53, 528.89, 303.12]` ms (median **`303.12 ms`**)
  - end-to-end (`shader + load`): `[307.53, 546.89, 321.12]` ms (median **`321.12 ms`**)
- 3 consecutive warm restarts in fresh `ExtXPC` processes (`no-residency`, selected for `069`):
  - `shader_compile_ms`: `[19.0, 21.0, 19.0]` ms (median **`19.0 ms`**)
  - `load_ms`: `[219.89, 258.49, 253.09]` ms (median **`253.09 ms`**)
  - end-to-end (`shader + load`): `[238.89, 279.49, 272.09]` ms (median **`272.09 ms`**, max **`279.49 ms`**; every sample `< 500.0 ms`)
- Plan B verdict: per `069p`, Plan B precompiled `.metallib` shaders (`newLibraryWithData:`) are gated on warm restart latency (`< 500.0 ms`). Because `no-residency` end-to-end warm restart median (`272.09 ms`) and max (`279.49 ms`) are both well under `500.0 ms`, `plan_b_precompiled_shaders_required = false`. The one-time `4576.0 ms` pristine-cache cold compile occurs only after app install or macOS update and is recorded in `report.json` for `069` visibility.

## 6. Device-List and Operator Placement (`cb_eval`)

Placement passes ran in dedicated short `run_probe` invocations separate from the `200 s` idle-hold sessions so `peak_footprint_mib` and idle wired readings stayed unperturbed. The 3-question decode timings below come directly from those placement-pass runs.

| Configuration | Status & finite logits | `total_nodes` | `MTL0` nodes | `MUL_MAT` (`MTL0` / CPU) | DeltaNet (`MTL0` / CPU) | `GET_ROWS` (`MTL0` / CPU) | Placement-run 3-Q decode (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `default` + `devices = [metal, NULL]` | `ok`, finite | `1461` | `1459` | `199 / 0` | `36 / 0` | `38 / 2` | `240.91` |
| `default` + `devices = NULL` (`n_gpu_layers = -1`) | `ok`, finite | `1461` | `1459` | `199 / 0` | `36 / 0` | `38 / 2` | `248.93` |
| `no-residency` + `devices = [metal, NULL]` | `ok`, finite | `1461` | `1459` | `199 / 0` | `36 / 0` | `38 / 2` | `254.57` |

Explicit `model_params.devices = [metal, NULL]` executes identically to `devices = NULL` on Qwen3.5 Gated DeltaNet and embedding graphs with zero `MUL_MAT` or DeltaNet CPU fallback.

## 7. Reproduction and Seeded Deviations

- Offline evaluator + seeded-deviation tests (rejecting unsandboxed CLI runs in `B1`, all-zero GPU signals in `B2`, missing fields, variant mismatch, failed placement, and forged `A1` reports):
  `PYTHONPATH=tools python3 -m unittest discover -s tools/tests -p 'test_069p_*.py'`
- Committed handoff validation (`A1`):
  `python3 bench/macos-metal-probe/evaluate_probe.py --report docs/measurements/2026-12-27-macos-appex-metal-probe/report.json`
- Live hardware suite on `floor-mac`: see [`bench/macos-metal-probe/README.md`](../../../bench/macos-metal-probe/README.md).
