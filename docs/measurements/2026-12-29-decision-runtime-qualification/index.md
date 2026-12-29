# 078 Measurement Record: Qualifying Tier of the Decision-Runtime Spike

Date: `2026-12-29` (`floor-mobile`: `2026-12-29T21:02:19Z`; `floor-mac`: `2026-12-29T21:54:22Z`)
Ticket: `078` (*Run the qualifying tier of the decision-runtime spike*)
Runtime: production Swift `BasalRuntime` + `LlamaRuntime` (`llama.cpp b12110`, release `llamacpp-b12110-54c34245c6b8`)
Reference build (macOS): `LlamaReference` (`GGML_METAL=OFF`, `GGML_BLAS=ON`)
Machine-readable artifacts: [`report.json`](report.json) and [`bundle.json`](bundle.json)
Memory unit: **binary MiB** (`1 MiB = 1,048,576 bytes`, ADR-0072)

## 1. Qualification Verdicts

Evaluated through `bench evaluate-qualification --input docs/measurements/2026-12-29-decision-runtime-qualification/bundle.json` (exit code `0`):

| Profile | Device & OS | Process | Model | Peak (MiB) | Cap (MiB) | Cap Headroom (MiB) | Kernel Limit (MiB) | Jetsam Headroom (MiB) | `engine_load_increment_bytes` | Verdict |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ios-decision` | `iPad Air 11-inch (M3)` (`iPad15,3`, `iPadOS 27.2.1`, `24B156`) | Mobile Safari `SafariWebExtensionHandler` | `pico-t-Q8_0.gguf` (`548.96 MiB`) | `108.41` | `124.00` | `15.59` | `180.00` | `71.59` | `110,690,856` (`105.56 MiB`) | **QUALIFIED** |
| `macos-decision` | `Mac16,12` (`macOS 26.5.2`, `25F84`, AC power, `Xcode 26.6 17F113`) | Safari `.appex` -> sandboxed `ExtXPC` (`app-sandbox = true`) | `basal-omni-pico-Q8_0.gguf` (`774.23 MiB`) | `245.19` | `730.00` | `484.81` | `1,000.00` (probe ceiling) | `754.81` | `252,707,776` (`241.00 MiB`) | **QUALIFIED** |

Selected qualifying envelopes (written into `contract/profiles.yaml` in the follow-up reviewed contract change):

| Field | `ios-decision` (`floor-mobile`) | `macos-decision` (`floor-mac`) |
| --- | --- | --- |
| `model` | `pico-t` (`pico-t-Q8_0.gguf`) | `basal-omni-pico-Q8_0` (`basal-omni-pico-Q8_0.gguf`) |
| `backend` / `metal` | `cpu` (`GGML_METAL=OFF`, `check-no-metal: PASS`) | `metal` (`devices: [metal]`, `no-residency` opt-out) |
| `n_seq_max` / `n_outputs_max` | `2` / `2` | `2` / `2` |
| `n_ctx` / `n_batch` / `n_ubatch` | `1024` / `512` / `64` | `2048` / `512` / `128` |
| `n_threads` | `4` | `4` |
| `state_reuse` | `sequence_copy` | `sequence_copy` |

## 2. Execution Topology

```text
floor-mobile (iPad15,3, iPadOS 27.2.1):
  Mobile Safari (https://example.com)
    -> HandlerMemoryProbeExtension.appex [SafariWebExtensionHandler, no Metal]
    -> BasalRuntime -> LlamaRuntime (ios-arm64 CPU+BLAS) + pico-t-Q8_0.gguf
    -> App Group -> containing app Documents/export/qualify-078/ (appDataContainer)

floor-mac (Mac16,12, macOS 26.5.2):
  macOS Safari (http://127.0.0.1:41975)
    -> MacOSMetalProbeExtension.appex [com.apple.security.app-sandbox = true]
    -> NSXPCConnection -> MacOSMetalProbeExtXPC.xpc [app-sandbox = true]
    -> BasalRuntime -> LlamaRuntime (Metal) / LlamaReference (CPU ref)
```

Legend: `->` denotes IPC or in-process call boundary. Telemetry on `floor-mobile` was exported via `.xcresult` attachments and containing-app `Documents/export/qualify-078/` via `devicectl device copy from --domain-type appDataContainer` (never `appGroupDataContainer`).

## 3. Section 30.10 Harness Defect Fixes

All four section 30.10 harness defects are fixed and unit-tested in `QualificationFixtureLoader` (`Sources/QualificationHarness/QualificationFixtureLoader.swift`) and exposed via `bench validate-fixtures`:

1. Missing or unreadable fixture files fail with typed `QualificationFixtureError.missingFixtureFile` / `QualificationFixtureError.unreadableFixtureFile` instead of silently succeeding with zero rows.
2. Short rows (`< 12` fields) fail with `QualificationFixtureError.shortRow(line:expectedMinFields:12,actualFields:)`.
3. Rows beyond 64 load cleanly without a fixed static array cap, and truncated files fail with `QualificationFixtureError.truncatedFixture`.
4. Zero static mutable fixture buffers exist; repeated in-process loads are pure and isolated (`QualificationHarnessBehaviorTests.fixtureLoaderRejectsMissingShortAndTruncatedFiles` and `QualificationHarnessBehaviorTests.fixtureLoaderUnboundedRowsAndZeroStaticAccumulation`).

## 4. `floor-mobile` (`iPad Air M3`) Detailed Measurements

### 4.1 Step-by-Step Footprint Across 3 Consecutive Fresh PIDs

| Run | PID | `load_ms` | `idle_handler_baseline` (MiB) | `after_model_load` (MiB) | `after_decode_peak` (MiB) | `ledger_phys_footprint_peak` (MiB) | `after_unload` (MiB) | `ru_majflt` / `pageins` |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | `5000` | `701.03` | `2.80` | `69.71` | `107.96` | `108.22` | `5.97` | `35,071` / `35,071` |
| 2 | `5015` | `706.33` | `2.85` | `69.69` | `108.00` | `108.41` | `6.02` | `35,070` / `35,070` |
| 3 | `5033` | `572.70` | `2.78` | `69.63` | `107.88` | `108.17` | `5.91` | `27,787` / `27,787` |

- Maximum `ledger_phys_footprint_peak`: **`108.41 MiB`** (`113,674,392` bytes); `Cap Headroom (MiB)` = **`15.59 MiB`** (`124.00 - 108.41`); `Jetsam Headroom (MiB)` = **`71.59 MiB`** (`180.00 - 108.41`).
- Maximum bare engine delta `engine_load_increment_bytes` (`peak - idle`): **`110,690,856` bytes (`105.56 MiB`)**.
- Maximum post-unload Swift handler footprint: **`6.02 MiB`** (reclaiming `~102 MiB` on `engine.unload()`, informing task `072a`).
- Static Metal check (`PERF-08`): `python3 tools/inference check-no-metal --ios-bundle <HandlerMemoryProbe.app>` -> **`PASS`**.

### 4.2 Per-Item Latency (`0, 1, 3` Questions, Typical and Worst-Case Polish 5-Answer at `1,200` Chars)

| Fixture profile | State length | Questions | Item `p50` (ms) | Item max `p95` (ms) | Prefill `p50` (ms) | Prefill max `p95` (ms) | Per-question `p50` (ms) | Per-question max `p95` (ms) | `PERF-10` (`<= 5,000 ms`) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `typical` | `median_en` (475 chars, 83 tok) | `0` | `0.14` | `0.31` | `0.00` | `0.00` | `0.00` | `0.00` | PASS |
| `typical` | `median_en` (475 chars, 83 tok) | `1` | `520.87` | `581.11` | `520.54` | `580.60` | `520.54` | `580.60` | PASS |
| `typical` | `median_en` (475 chars, 83 tok) | `3` | `886.56` | `1,078.94` | `344.70` | `461.40` | `181.73` | `226.32` | PASS |
| `typical` | `median_pl` (518 chars, 176 tok) | `0` | `0.14` | `0.35` | `0.00` | `0.00` | `0.00` | `0.00` | PASS |
| `typical` | `median_pl` (518 chars, 176 tok) | `1` | `787.08` | `827.33` | `786.75` | `827.15` | `786.75` | `827.15` | PASS |
| `typical` | `median_pl` (518 chars, 176 tok) | `3` | `1,092.29` | `1,168.38` | `564.49` | `590.31` | `178.40` | `197.30` | PASS |
| `typical` | `window_en` (1,198 chars, 218 tok) | `0` | `0.37` | `0.68` | `0.00` | `0.00` | `0.00` | `0.00` | PASS |
| `typical` | `window_en` (1,198 chars, 218 tok) | `1` | `875.36` | `1,105.66` | `874.98` | `1,105.23` | `874.98` | `1,105.23` | PASS |
| `typical` | `window_en` (1,198 chars, 218 tok) | `3` | `1,580.61` | `1,754.65` | `866.02` | `951.42` | `236.49` | `269.10` | PASS |
| `typical` | `window_pl` (1,186 chars, 414 tok) | `0` | `0.29` | `0.54` | `0.00` | `0.00` | `0.00` | `0.00` | PASS |
| `typical` | `window_pl` (1,186 chars, 414 tok) | `1` | `1,302.02` | `1,349.20` | `1,301.45` | `1,348.92` | `1,301.45` | `1,348.92` | PASS |
| `typical` | `window_pl` (1,186 chars, 414 tok) | `3` | `1,675.08` | `1,718.88` | `1,143.82` | `1,169.04` | `176.96` | `191.67` | PASS (`3,281.12 ms` headroom) |
| `worst_case_pl_5ans` | `window_pl` (1,186 chars, 414 tok) | `1` | `2,355.07` | `2,639.35` | `2,354.28` | `2,638.59` | `2,354.28` | `2,638.59` | PASS (`2,360.65 ms` headroom) |
| `worst_case_pl_5ans` | `window_pl` (1,186 chars, 414 tok) | `3` | `3,508.34` | `4,359.87` | `1,320.31` | `1,833.08` | `732.02` | `855.75` | PASS (`640.13 ms` headroom) |

- State reuse (`B7`, `sequence_copy` vs `none`, PID `4986`): `6/6` prompts finite, max abs probability diff **`0.001323 <= 0.01`**.
- Tokenizer mismatch refusal (`B6`, PID `4975`): refused with `TOK-01: tokenizerDigestMismatch` against `pico-t-tokenizer.json` (`09cd1dc3...`).
- Tokenizer parity (`TOK-01`): `5/5` rows (`median_pl`, `window_pl`, `median_en`, `window_en`, `special_token_neutralization`) matched Hugging Face `tokenizers` identically.

## 5. `floor-mac` (`MacBook Air M4`) Detailed Measurements

### 5.1 Step-by-Step Footprint, GPU Signals, and Warm Shader-Cache Restarts

Metal build (`LlamaRuntime`, `no-residency` opt-out, 3 consecutive fresh `ExtXPC` PIDs):

| Run | PID | `load_ms` | Sandbox shader check (ms) | Warm restart total (ms) | `idle` (MiB) | `after_load` (MiB) | `peak` (MiB) | `after_unload` (MiB) | `ru_majflt` / `pageins` | `MTLCommandBuffer` GPU decode / pre / post (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 1 | `88921` | `615.13` | `0.50` | `615.63` (first run) | `4.19` | `195.24` | `245.19` | `74.25` | `17,805` / `17,805` | `29,172.093` / `0.0` / `0.0` |
| 2 | `90425` | `208.42` | `0.51` | **`208.93`** | `4.16` | `194.85` | `216.13` | `74.14` | `29` / `29` | `29,052.329` / `0.0` / `0.0` |
| 3 | `91671` | `311.39` | `1.06` | **`312.45`** | `4.19` | `195.22` | `244.89` | `74.69` | `5,072` / `5,072` | `29,268.223` / `0.0` / `0.0` |

- Warm shader-cache restarts (runs 2–3): max **`312.45 ms < 500.0 ms`**; `MTLCreateSystemDefaultDevice()` + `makeLibrary(source:)` succeeded in every sandboxed XPC run (`0.50–1.06 ms`).
- Maximum Metal peak: **`245.19 MiB`** (`257,099,168` bytes; `Cap Headroom (MiB)` = **`484.81 MiB`** vs `730.00 MiB` cap).
- Maximum Metal `engine_load_increment_bytes` (`peak - idle`): **`252,707,776` bytes (`241.00 MiB`)**.
- Dedicated `cb_eval` placement pass (`B8`, isolated from timed runs):
  - Metal (`Apple M4`): `totalNodes = 4,383`, `metalNodes = 4,377`, `cpuNodes = 6`, `mulMatMetal = 597`, `mulMatCPU = 0`, `deltaNetMetal = 108`, `deltaNetCPU = 0`, `getRowsMetal = 114`, `getRowsCPU = 6`.
  - CPU reference (`GGML_METAL=OFF`): `totalNodes = 2,922`, `metalNodes = 0`, `cpuNodes = 2,922`, `mulMatMetal = 0`, `mulMatCPU = 398`; `MTLCommandBuffer` GPU time `0.0 ms` in all 3 fresh PIDs (`17276`, `22089`, `28360`, max peak `184.83 MiB`).

### 5.2 Persistent XPC, `section 33.13` Memory-Pressure Probe, and 200 s Wired-Memory Hold

Persistent sandboxed `ExtXPC` PID `94476` (`wired_before_load_mib = 2,941.55 MiB`):

| Checkpoint | PID | `phys_footprint` (MiB) | Peak (MiB) | Host wired (MiB) | Wired delta vs pre-load (MiB) | Notes |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| After load + first item | `94476` | `244.35` | `244.35` | `3,803.64` | `+862.09` | Transient active decode wiring |
| Subsequent `.appex` request (`t = 5 s`) | `94476` | `235.31` | `244.39` | `3,803.59` | `+862.05` | Same XPC PID, zero cold reload (`decode_ms = 224.18 ms`) |
| During `memory_pressure -S -l warn` (`t = 10 s`) | `94476` | `216.83` | `244.39` | `3,801.02` | `+859.47` | Survived without kill (`decode_ms = 220.78 ms`) |
| `40 s` idle | `94476` | `177.47` | `244.39` | `2,839.31` | `-102.23` | `no-residency` released transient wired pages |
| `80 s` idle | `94476` | `177.60` | `244.39` | `2,903.00` | `-38.55` | Steady footprint |
| `120 s` idle | `94476` | `177.64` | `244.39` | `2,932.05` | `-9.50` | Steady footprint |
| `160 s` idle | `94476` | `177.64` | `244.39` | `2,906.00` | `-35.55` | Steady footprint |
| `200 s` idle | `94476` | `177.64` | `244.39` | `2,935.38` | **`-6.17`** | Steady wired delta <= 0 MiB (`<= 272.29 MiB` steady budget) |
| `session_unload` | `94476` | `73.95` | `244.39` | `3,120.11` | `+178.56` | Clean unload (`~104 MiB` process footprint reclaimed) |

### 5.3 Metal vs. CPU Reference Latency (`0, 1, 3, 9` Questions) and Agreement (`B9`, `MODEL-05`)

| Fixture profile | State length | Questions | Metal `p50` (ms) | Metal max `p95` (ms) | CPU ref `p50` (ms) | CPU ref max `p95` (ms) | Metal speedup (`p95`) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `typical` | `median_en` | `0` | `0.41` | `1.03` | N/A (no-op) | N/A (no-op) | — (zero decode) |
| `typical` | `median_en` | `1` | `142.96` | `201.33` | `700.44` | `852.66` | `4.24x` |
| `typical` | `median_en` | `3` | `273.36` | `276.47` | `1,336.24` | `1,588.50` | `5.75x` |
| `typical` | `median_en` | `9` | `797.49` | `946.58` | `3,215.92` | `3,529.15` | `3.73x` |
| `typical` | `median_pl` | `0` | `0.43` | `0.99` | N/A (no-op) | N/A (no-op) | — (zero decode) |
| `typical` | `median_pl` | `1` | `197.06` | `248.69` | `1,024.90` | `1,110.65` | `4.47x` |
| `typical` | `median_pl` | `3` | `307.80` | `346.20` | `1,539.04` | `1,750.73` | `5.06x` |
| `typical` | `median_pl` | `9` | `720.93` | `863.00` | `3,220.19` | `3,375.09` | `3.91x` |
| `typical` | `window_en` | `0` | `0.93` | `3.22` | N/A (no-op) | N/A (no-op) | — (zero decode) |
| `typical` | `window_en` | `1` | `247.21` | `280.96` | `1,082.81` | `1,294.87` | `4.61x` |
| `typical` | `window_en` | `3` | `364.26` | `430.53` | `1,936.03` | `2,654.19` | `6.16x` |
| `typical` | `window_en` | `9` | `1,082.55` | `1,228.45` | `3,823.51` | `4,473.27` | `3.64x` |
| `typical` | `window_pl` | `0` | `0.79` | `2.24` | N/A (no-op) | N/A (no-op) | — (zero decode) |
| `typical` | `window_pl` | `1` | `335.80` | `389.14` | `1,549.28` | `2,932.86` | `7.54x` |
| `typical` | `window_pl` | `3` | `487.86` | `621.35` | `2,086.26` | `2,437.66` | `3.92x` |
| `typical` | `window_pl` | `9` | `934.57` | `1,084.51` | `3,769.83` | `4,838.87` | `4.46x` |
| `worst_case_pl_5ans` | `window_pl` | `1` | `442.12` | `531.30` | `1,932.53` | `2,011.24` | `3.79x` |
| `worst_case_pl_5ans` | `window_pl` | `3` | `982.03` | `1,163.32` | `3,359.22` | `4,524.91` | `3.89x` |
| `worst_case_pl_5ans` | `window_pl` | `9` | `2,301.88` | `2,497.27` | `7,916.17` | `8,710.09` | `3.49x` |

- `MODEL-05` probability agreement (`15/15` prompts: 9 typical + 6 format-2 `noul`/`choice`/`score` PL+EN): max abs probability diff **`0.001342 <= 0.01`**, `15/15` argmax matches, `15/15` `FilterGate` `0.5` threshold decision matches.
- State reuse (`B7`): `6/6` prompts bit-identical (`max_abs_diff = 0.000000`) on both Metal and CPU reference.
- Tokenizer mismatch refusal (`B6`): refused on both Metal and CPU reference (`TOK-01: tokenizerDigestMismatch`).
- Tokenizer parity (`TOK-01`): `5/5` rows matched Hugging Face `tokenizers` identically on both Metal and CPU reference.

## 6. Per-Item Cost Summary for Task `079`

| Profile | State (`window_pl`, `1,186` chars) | `0` filters `p50` / `p95` (ms) | `1` filter `p50` / `p95` (ms) | `3` filters `p50` / `p95` (ms) | `9` filters `p50` / `p95` (ms) | Marginal per-filter `p50` (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `ios-decision` (typical) | `window_pl` | `0.29` / `0.54` | `1,302.02` / `1,349.20` | `1,675.08` / `1,718.88` | N/A (max 3) | `~177 ms` (`sequence_copy`) |
| `ios-decision` (`worst_case_pl_5ans`) | `window_pl` | — | `2,355.07` / `2,639.35` | `3,508.34` / `4,359.87` | N/A (max 3) | `~732 ms` (`sequence_copy`) |
| `macos-decision` (typical, Metal) | `window_pl` | `0.79` / `2.24` | `335.80` / `389.14` | `487.86` / `621.35` | `934.57` / `1,084.51` | `~68 ms` (`sequence_copy`) |
| `macos-decision` (`worst_case_pl_5ans`, Metal) | `window_pl` | — | `442.12` / `531.30` | `982.03` / `1,163.32` | `2,301.88` / `2,497.27` | `~224 ms` (`sequence_copy`) |

## 7. Failures and Operational Notes

- No qualifying configuration failed any stop condition (`locked_device`, `missing_kernel_record`, `watchdog_timeout`, `process_killed`, or `cap_breach`).
- During harness bring-up before the clean qualifying runs, two harness-only issues were identified and fixed:
  1. `floor-mobile` (`iPad Air M3`): iPadOS Auto-Lock suspended an unattended multi-minute XCUITest session; splitting into per-PID `xcodebuild test-without-building` invocations with a 20 s keep-alive tap and containing-app `devicectl` export resolved this cleanly.
  2. `floor-mac` (`MacBook Air M4`): Safari MV3 suspended the non-persistent `background.js` page mid-`sendNativeMessage`; adding a lightweight JS-only `content.js` <-> `background.js` keepalive heartbeat and per-shape driver resolved this without touching `.appex` or `ExtXPC` measurement paths.

## 8. Pinned Artifact SHA-256 Inventory and Reproduction

- `pico-t-Q8_0.gguf` (`floor-mobile`, release `picot-f13a8cd5-e2c70b02ac52-r1`): `ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e`
- `pico-t-tokenizer.json` (`floor-mobile`): `09cd1dc3b7e0505f49b131995b459c7426f91c0cae0a9a606a766a6b9d21ce72`
- `basal-omni-pico-Q8_0.gguf` (`floor-mac`, `Remek/basal-omni-pico-GGUF` `f13a8cd5`): `f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354`
- `tokenizer.json` (`floor-mac`, `Remek/basal-omni-pico` `f5984597`): `b6d27c11283798debbfbcb1bd3bbdbcebac6c9b20d0be0c5b79231c97de97501`
- `LlamaRuntime.xcframework` (`llamacpp-b12110-54c34245c6b8`): `27cb54e96bb5f4f8790e89defc90b2ca0b6a18e92f0a6312481e0f49a865cef1`
- `LlamaReference.xcframework` (`llamacpp-b12110-54c34245c6b8`): `510c8f047011799a3d8163aa60bae3ae25983dde2038271f7f8e1b3e78b76d45`

Offline verification commands (run from repository root):

```sh
swift test --filter QualificationHarnessBehaviorTests
PYTHONPATH=tools python3 -m unittest tools/tests/test_078_qualification.py
swift run bench evaluate-qualification --input docs/measurements/2026-12-29-decision-runtime-qualification/bundle.json
```
