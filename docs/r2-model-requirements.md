---
type: Engine Design Prerequisite
status: Draft — R5 Pre-Implementation Blocker (BYOM-01)
---
# R5 Multi-Model (BYOM) Requirements and Design Prerequisite (`BYOM-01`)

**[user requirement, 2026-12-11 UTC; amended 2026-12-24 by ADR-0084; design choice where marked]**
**Hard pre-implementation blocker for R5 (BYOM, Core ML ANE, imported sites):**
no R5 multi-model engine implementation (`BYOM-02`..`BYOM-06`, `ANE-01`) may
begin in this repository until `R4-08` closes and this specification and the paired architecture
specification in
[`unpolar-architecture` section 36](https://github.com/bajor/unpolar-architecture/blob/main/docs/36-custom-model-verification-and-import.md)
are completed, approved by the owner (`BYOM-01`), and locked into `contract/`
with a `MAJOR` bump to `contract/VERSION` (`MODEL-08`, `REL-02`).
Per [ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2-engine-first-type-design-and-hardening.md),
**R2 engine-first work** (`ENG-01`..`ENG-06`, `ENG-02a`, `FV-01`..`FV-03`,
`PERF-R2-02`, `ARCH-SYNC-R2-01`) is unblocked from `BYOM-01` and starts
immediately after R1 releases; see
[`docs/r2-engine-architecture.md`](r2-engine-architecture.md) (authoritative
source of truth for the R2 engine architecture and diagrams).

**R1 is strictly unchanged.** R1 (`ADR-0055`) remains `basal`-only
(`BasalRuntime` format-2, `basal-omni-pico` on macOS, `pico-t` on iOS/iPadOS) with zero changes to the
R1 `contract/`, Swift `DecisionKit`, or bundled `llama.cpp b12110` runtimes.

**R2 modular engine architecture ([ADR-0074](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0074-r2-modular-rust-engine-pluggable-backends-and-tokenizer.md)):**
On 2026-12-18 the owner adopted a modular Rust core with compile-time-selectable
pluggable backend adapters (existing kernels only, none of the project's own), an independent
selectable tokenizer enforcing Single Vocab Ownership and 3-tier deterministic
model-tokenizer verification (`TOK-02`), and a declarative build configurator
with pre-/post-build checks (`BUILD-01`), gated by the physical `floor-ipad`
Safari Extension Rust memory spike (`ENG-01`).

**Amended on 2026-12-18 UTC by [ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-rust-engine.md):**
R2 ships after R1 and before mid-2027. The Rust core is the project's
own engine on existing kernels: its adapters link ggml's backends, not
llama.cpp's model layer, and card `ENG-05` removes llama.cpp and
`BasalRuntime` in R2. The project writes no kernel, so `backend-custom-pico`
is withdrawn. Before the removal, MODEL-05 readouts from llama.cpp `b12110`
on each floor device are frozen under `perf/parity-ref-b12110-*.jsonl`
(outside `contract/`); afterwards the engine is
compared with them. Without `llama_vocab`, Single Vocab Ownership holds by
construction, and `TOK-02` keeps the rule for every build.

**Amended on 2026-12-18 UTC (extended 2026-12-19 UTC) by [ADR-0076](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0076-r2-engine-platforms-and-per-configuration-performance-matrix.md):**
the engine is modular so it can later be built natively for platforms
beyond Apple's (Windows, Android, Linux) and for many device classes, each
from its own profile; a new platform adds a profile and, at most, an
adapter over an existing kernel library, and never changes
`unpolar-core`. R2 still ships the Apple app only. The supported engine
configurations (profile, backend, tokenizer, model, declared languages `en`/`pl`/…,
device) and the device pool are listed in
[`engine-perf-matrix.example.yaml`](https://github.com/bajor/unpolar-architecture/blob/main/docs/specs/engine-perf-matrix.example.yaml).
Gate `PERF-13` measures every `(configuration × language)` row with a device
in the pool after each engine change in this repository using that
configuration's tokenizer against its standalone profile/workload limits
(`contract/profiles.yaml` `n_ctx`, mirrored `min_post_token_allowance`,
`engine_peak_mib`, plus `engine-perf-matrix.yaml` `workload_limits`
`storage_char_limit` and `item_latency_p95_max_ms` for decision profiles),
compares each `(configuration × language)` row only with its own baseline,
and fails when any `required` row regresses or breaches its config limits (so
English never hides a Polish tokenizer/prefill regression); `optional` rows
(an extra mobile device, rented pods) are reported per language, and
`build-only` configurations (no device yet) are reported as not measured. Card
[`PERF-R2-02`](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/tasks/PERF-R2-02-engine-configuration-performance-matrix.md)
adds `cargo xtask perf-matrix` and the local `engine-perf-matrix` skill
before `ENG-05`.

**Amended on 2026-12-24 UTC by [ADR-0085](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0085-r2-modularity-ffi-abi-type-level-formal-and-perf-hardening.md):**
- **Modularity gate `MOD-01`, two-level runtime seam & two-domain Static
  Arena:** `cargo xtask check-modularity` enforces strict crate-graph isolation
  (`unpolar-core`, `unpolar-admission`, `unpolar-arena`, `unpolar-tokenizer`,
  and `unpolar-ffi` must never depend on `ggml-sys`; backend adapters stay
  mutually independent). `unpolar-core` (`#![no_std]`, `#![forbid(unsafe_code)]`)
  owns backend-agnostic `ModelExecutor` + `ModelFamily` / `DecisionContract` /
  `TokenizerEngine`, `crates/unpolar-arena` owns the runtime-agnostic
  `BoundArena` slab allocator (zero `ggml-sys`), and
  `crates/unpolar-ggml-runtime` owns GGUF v3 `mmap` loading, the Qwen3.5
  hybrid graph (`ENG-04b`: unified 1-slot KV + 2-slot GDN `HybridStateSlots`,
  `PrefillGraph` without `lm_head`, `QuestionGraph` slicing `lm_head` to 2–5
  option rows), and once-reserved frozen `ggml_backend_sched_reserve` Compute
  Scratch (`vbuffer_realloc_count == 0`). Whole-model backends (R5 `ANE-01`,
  future LiteRT/ONNX Runtime) implement `ModelExecutor` directly.
- **Versioned cross-platform `unpolar-ffi` C ABI & Swift 6 wrapper:**
  `unpolar_abi_version()`, `struct_size`, `UnpolarByteSource` (with its own
  `struct_size`, `PathUtf8`, `PosixFd`, `Win32Handle`, `MappedSlice`), 4 opaque
  handles (`UnpolarTokenizer*`, `UnpolarTokenizerScratch*`, `UnpolarEngine*`,
  `UnpolarSession*`), `AtomicU8` 3-state exclusive session lease, 13
  `UnpolarStatus` codes, caller-owned error buffer (no static buffer),
  `cancel_flag`, ObjC++ `.mm` `@try/@catch` bridges, compile-time layout
  asserts, `cargo xtask check-ffi-header`, and Swift 6 `~Copyable` + `actor`
  wrapper in `DecisionKit` over `UnpolarEngine.xcframework` (`UnpolarEngine`
  module + per-slice `PrivacyInfo.xcprivacy`).
- **Packaging, tokenizer, formal & perf hardening:** `crates/ggml-sys` pinned
  to `ggml-org/llama.cpp/ggml` with `GGML_NATIVE=OFF`,
  `GGML_METAL_EMBED_LIBRARY=ON`, `assemble-xcframework` + SwiftPM
  `linkerSettings`, disjoint SwiftPM target coexistence isolation with
  `LlamaRuntime` (never `ld -r`), and split `forbidden_links` vs
  `forbidden_symbols`; 1-file streaming 256-byte `.uvocab` v1 header
  (`Section 2 = piece_hash_table`, `Section 3 = merges`, `body_crc32`,
  `is_control` bit 4, pre-compiled in releases), `encode_ordinary`
  special-token prohibition, 2-pass `<= 16 MiB` streaming compiler, and
  HF-oracle BPE differential fuzzing; `std::thread_local!` `.try_with()`
  fail-open `TrackingSystemAlloc` + bounded-delta `malloc_statistics_t` /
  `phys_footprint` stability audit (`@autoreleasepool` on Metal, excluded from
  App Store builds) + parametric small-`N` Kani + `ASan`/`UBSan`/`TSan` +
  centered raw-logit `ENG-05` parity (`perf/parity-ref-b12110-*.jsonl`) +
  `ENG-05b` host-application cutover; and `PERF-13` milestone
  `cumulative_anchor` in `perf/perf-matrix-baselines/**`, per-metric drift
  caps, `N >= 20` + canary thermal gate, and `TelemetrySink` `PhaseTimingsUs`.
  See [`docs/r2-engine-architecture.md`](r2-engine-architecture.md) for the
  complete R2 specification.

**Amended on 2026-12-21 UTC by [ADR-0080](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0080-r2-static-arena-tcb-accounting-and-pragmatic-formal-verification.md):**
the R2 Rust engine adopts **Static Arena execution** validated by pure
`#![no_std]` `verify_plan` (zero `unsafe`), `crates/unpolar-arena`
(`BoundArena`, zero `ggml-sys`), `crates/unpolar-ggml-runtime`, and per-thread
`TrackingSystemAlloc` over `std::alloc::System` enforcing `0 B` Rust heap
allocation during `eval_item` in `strict-alloc-audit` (fail-open + diagnostic
counter in production release builds). Deterministic Arena bytes
(`certified_arena_mib`) are separated from calibrated OS, driver, and upstream
`ggml` residuals in `POL-01`-protected
[`formal/hardware-tcb.yaml`](https://github.com/bajor/unpolar-architecture/blob/main/docs/specs/hardware-tcb.example.yaml)
(outside `contract/` so hardware re-calibration never bumps `contract/VERSION`),
enforced by blocking gate **`TCB-01`** inside `PERF-11` and `PERF-13`
(`measured_residual_mib = engine_peak_mib - certified_arena_mib <= total_tcb_mib`).
Gate **`FORM-02`** runs parametric small-`N` `Kani` (30 min hang guard) +
`Miri` + `ASan`/`UBSan`/`TSan` + `trybuild` compile-fail typestate tests + the
committed 250k `cargo-fuzz` and HF-oracle BPE differential fuzz corpus over
integer dual-threshold `verify_plan` (`124`/`115 MiB`), `unpolar-arena`,
`unpolar-ffi`, 256-byte `.uvocab` v1 `UvocabView` parsing / `piece_hash_table`
termination / 2-pass `<= 16 MiB` streaming compiler, and GGUF `MODEL-06`
overflow checks on PR Stage `B`, Nightly, and release (`ADR-0084`, `ADR-0085`),
while `FORM-01` adds `EngineSessionIsolation.tla` via `/statechart`
(`FV-01`..`FV-03`, with local anti-drift skill `verify-engine-formal` tracked by
`covered_tree_sha256`). `TrackingSystemAlloc` is paired with bounded-delta
OS-scoped `malloc_get_all_zones` (`malloc_statistics_t.size_in_use`) +
`phys_footprint` stability checks (`@autoreleasepool` on Metal, excluded from
App Store builds) to cover C/C++ `libmalloc` calls inside `ggml` and Apple
Accelerate (`ADR-0084`, `ADR-0085`). `ENG-05` waits for `FV-03` before removing
`llama.cpp`.

**Amended on 2026-12-24 UTC by [ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2-engine-first-type-design-and-hardening.md):**
- **Engine delivery:** R2 is planned for release before mid-2027 and does not wait for `BYOM-01`.
  Under the [current release order](https://github.com/bajor/unpolar-architecture/blob/main/docs/25-roadmap.md#254-releases-after-bootstrap),
  R3 optimizes the Apple engine, R4 expands platform and browser support,
  and R5 adds model import, `ANE-01` and imported sites after `R4-08` and
  `BYOM-01` close.
- **Mandatory pragmatic Rust type-level design (`ENG-02a`, hardened by ADR-0085):**
  validated newtypes (`Bytes(u64)`, `Alignment`, `AlignedOffset`, `TokenId`,
  `SeqId`, `Logit`, `TempScale`, `FiniteProb`, `VerifiedSha256`,
  `VocabDigest`-tagged `BoundedTokens` / `VerifiedQuestion`), integer
  `AdmittedModel -> verify_plan -> PlanAdmission { plan: VerifiedPlan,
  warnings } -> owning BoundArena`, poison-proof `EngineSession<'a, E, Idle |
  Prefilled | Dirty>` with `active_lang`, `SessionInner { needs_reset: bool }`
  Drop cleanup (without `Option` wrapper), and `EngineSession::with_session(&mut E, &dyn HotPathHook, ...)`,
  ADTs (`Provenance`, `Calibration`), and Swift 6 `~Copyable` + `actor` FFI
  wrapper in `DecisionKit`.
- **Dual-threshold `verify_plan` & tightened `allocator_slack_mib`:** hard
  reject above `124.00 MiB` plus warning / stricter limit `< 115.00 MiB` for
  project defaults on `ios-decision`; `ENG-01`/`ENG-05` cut
  `allocator_slack_mib` to measured + `<= 2.00 MiB`.
- **Focused R2 scope & controlled `ggml.patches[]`:** R2 (`ENG-03`)
  implements `tok-bpe-bytelevel` only (`tok-unigram-spm` and `tok-wordpiece`
  defer to R5/R6); full `windows-cuda` and `linux-cuda` builds move to R6
  (`ENG-R6-01`; R2 checks portability via `cargo check --target
  x86_64-unknown-linux-gnu`); `BUILD-01` permits explicit `POL-01`-protected
  `ggml.patches[]` (`path`, `sha256`, `upstream_pr`).
- **Enhanced `PERF-13` tracking & architecture sync (`ARCH-SYNC-R2-01`):**
  dual-baseline slow-creep guard against an explicit `POL-01`-protected
  milestone `cumulative_anchor` (never auto-reset by `REL-02` MINOR merges,
  with per-metric thresholds `+5%` latency, `+1.0 MiB` iOS / `+10.0 MiB` macOS
  RAM, `+25 ms` load + reference delta vs R1 `B0`), `TelemetrySink`
  `PhaseTimingsUs`, `ru_majflt`, `cold_to_warm_ratio`, `N >= 20` + canary
  thermal gate, and start-of-R2 skill `verify-engine-arch-sync` (`ARCH-SYNC-01`)
  keeping `unpolar-performance/src/silnik-r2.html` synced from
  [`docs/r2-engine-architecture.md`](r2-engine-architecture.md).

**Amended on 2026-12-24 UTC (Apple Accelerate `ggml-blas` in R2 & [ADR-0083](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0083-withdraw-deterministic-inference.md)):**
- **Apple Accelerate `ggml-blas` stays enabled in R2 for speed:** all Apple
  CPU-capable profiles (`ios-decision`, `macos-decision`, `macos-cpu-ref`)
  build `crates/backend-ggml-cpu` with `crates/ggml-sys` features `cpu` +
  `accelerate` (`GGML_BLAS=ON`, `GGML_BLAS_VENDOR=Apple`). Because `ggml`
  exposes `ggml-blas` as a separate backend from `ggml-cpu`, the Rust core MUST
  initialize both `ggml_backend_blas_init()` and `ggml_backend_cpu_init()`,
  wire them together in `ggml_backend_sched` so large `MUL_MAT` ops dispatch
  to Accelerate BLAS (~2x CPU speedup on `floor-mobile`, within the `26.00 MiB`
  `kernel_scratch_mib` allowance in `formal/hardware-tcb.yaml`), and free
  both backends cleanly on unload (`ios_memory_gate.max_post_free_mib <= 20 MiB`
  on `ios-decision`; `macos-decision` registers `Metal` + `BLAS` + `CPU` and
  frees cleanly). Gate `BUILD-01` enforces `nm` defined (`T`) `required_symbols`
  (`ggml_backend_blas_init` on Apple CPU profiles, plus `ggml_backend_metal_init`
  on `macos-decision`) on static `.a` archives and unstripped test-linked
  images plus `otool -L` `required_links` (`Accelerate` on Apple profiles, plus
  `Metal` on `macos-decision`) on linked Mach-O images (CLI, test-linked image,
  `.appex`/`.app`/XPC) so CMake cannot silently drop BLAS or Metal (`ENG-02`,
  `ENG-04`, `ADR-0085`).
- **Deterministic inference (`REQ-DETERMINISTIC-INFERENCE`, `DEC-03`, track
  `DTI`) is withdrawn ([ADR-0083](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0083-withdraw-deterministic-inference.md)):**
  bit-identical repeated inference across runs is not required in any release.
  Numerical validity (`MODEL-05 <= 0.01`, zero sampling), cross-item KV/GDN
  state isolation (`EngineSessionIsolation.tla`, `FORM-01`, `FV-03`), `TOK-02`,
  and Static Arena `verify_plan` remain unchanged.

## 1. Why `unpolar-inference` co-determines which models can be imported

In R5 (`ADR-0071`, `ADR-0084`), building on the R2 Rust engine (`ADR-0074`,
`ADR-0075`), the decision engine evolves from a bundled-defaults runtime into a
general on-device decision engine capable of executing **any compliant
user-imported dense model** independently on iOS/iPadOS (`ios-decision`) and
macOS (`macos-decision`).

Which models are eligible for import is **not determined solely by platform
performance budgets or host-app rules**. Admission is jointly determined by
**three authorities**, all of which must pass simultaneously:

1. **`unpolar-performance` (hardware & OS budgets):** floor-device kernel
   footprint caps, file-size limits, latency ceilings, cold-load timeout, and
   post-free fragmentation bounds
   (<https://bajor.github.io/unpolar-performance/>).
2. **`unpolar-inference` (this repository — engine capabilities & ABI):**
   shared R2 Rust core (`unpolar-core` and `unpolar-admission` as `#![no_std]`
   + `extern crate alloc` under `PURE-01`, `unpolar-tokenizer`, `unpolar-ffi`
   with flat `extern "C"` `try/catch` + fallible OOM boundary, plus one shared
   `crates/ggml-sys` build crate parameterized by Cargo features to prevent
   duplicate `ggml_*` symbols across co-enabled backends) packaged via
   `cargo xtask assemble-xcframework` + SwiftPM `linkerSettings` (`c++`,
   `Accelerate`, `Foundation`, and `Metal`/`MetalKit` `.when(platforms:
   [.macOS])`) into `UnpolarEngine.xcframework` behind a thin Swift 6
   `DecisionKit` wrapper (`~Copyable` + `actor`) on Apple and native C ABI
   libraries (`.dll`/`.lib`/`.so`/CLI) on Windows/Linux; compile-time-selectable
   pluggable backend adapters (`backend-ggml-cpu`, `backend-ggml-metal`,
   `backend-ggml-cuda`, `backend-coreml-ane` — existing kernels only, none
   of the project's own, `ADR-0075`); declarative build
   configurator (`cargo xtask`, `BUILD-01`) with `forbidden_links` verification;
   supported model file formats and GGUF architectures; compiled GGML tensor
   operators; quantization compatibility with zero-copy `mmap` (no repacking,
   no `mlock`); backend build envelopes (`GGML_METAL=OFF` + Accelerate BLAS on
   iOS/iPadOS; `GGML_METAL=ON` on macOS XPC; CUDA on Windows/Linux);
   single-sequence decode KV-cache/context limits; independent selectable
   tokenizer with Single Vocab Ownership, `.uvocab` v1 read-only `mmap` binary
   format + bounded-RAM (`<= 16 MiB`) streaming compiler in `ModelPreparation`
   / `decisions qualify`, and 3-tier deterministic compatibility checks
   (`TOK-02`); declarative prompt/readout contract; and the
   `DecisionEngine` / `DecisionContract` / `ModelAdmission` /
   `decisions qualify` / on-device probe interfaces (`ADR-0074`).
3. **Host application & platform safety boundaries:** Safari Web Extension
   handler limits, Apple App Review 2.5.2 (zero executable code in imported
   bundles), provenance disclosure (*Project-signed* vs *User-imported*),
   atomic `ModelTuple` swap/rollback, and fail-open governor behavior.

Because `unpolar-inference` owns the compiled runtime and `DecisionKit`
contract, **adapting the R2 Rust engine for R5 BYOM directly determines which
non-basal dense model families, quantizations, and prompt protocols users can
import**.

## 2. Engine-determined model requirements (`unpolar-inference` authority)

Every model admitted by `DecisionKit` from R5 onward — whether `basal`-derived
or third-party dense — must satisfy all engine invariants below in addition to
`unpolar-performance` platform budgets:

| # | Engine requirement area | iOS / iPadOS (`ios-decision`) | macOS (`macos-decision`) | Enforcement / gate |
|---|---|---|---|---|
| 1 | **Format, architecture & GGML operator allowlist** | GGUF format read by `crates/unpolar-ggml-runtime`; an architecture family whose forward graph `unpolar-ggml-runtime` builds behind `unpolar-core`'s `ModelExecutor` trait, and every tensor operator in the profile adapter's compiled ggml-op allowlist (no custom ops, no runtime plugins, zero executable code per App Review 2.5.2) | Same compiled-op allowlist verified against the `backend-ggml-metal` and `backend-ggml-cpu` builds of the profile (R1: the `LlamaRuntime` and `LlamaReference` XCFrameworks, removed by `ENG-05`) | `ModelAdmission` static GGUF header parser (`BYOM-02`), `PERF-08` |
| 2 | **Quantization & zero-copy `mmap` compatibility** | Artifact `<= 572 MiB`. Read-only `mmap` mandatory; `mlock` **forbidden**; CPU weight repacking **forbidden** (no ggml `CPU_REPACK` buffer type; R1 sets `use_extra_bufts = false` — repacking raised post-load footprint to `562.7 MiB` vs `16.8 MiB` in M-2026-11-26 **[verified]**). Quantization type must run natively under Accelerate BLAS without repacking | Artifact `<= 858 MiB`. Read-only `mmap`, no `mlock`, no `CPU_REPACK` (`761.88 MiB` copy measured in M-2026-11-11 **[verified]**), no-copy Metal host buffers; quantization must be supported on Apple Silicon Metal | `ModelAdmission` + `contract/profiles.yaml`, `MODEL-01/02/03`, `PERF-08` |
| 3 | **Backend build envelope, configurator & memory ceiling** | Built via declarative `engine-build-config.yaml` (`BUILD-01`): `backend-ggml-cpu-accelerate` (`crates/backend-ggml-cpu` + `crates/ggml-sys` features `cpu` + `accelerate`: `GGML_METAL=OFF`, `GGML_BLAS=ON`, `GGML_BLAS_VENDOR=Apple`, wiring both `ggml_backend_blas_init()` and `ggml_backend_cpu_init()` into `ggml_backend_sched` and freeing both cleanly on unload; verified via `nm` defined (`T`) `required_symbols: [ggml_backend_blas_init]` on static `.a` slices and unstripped test-linked images and `otool -L` `required_links: [Accelerate]` on linked Mach-O images; optional R5 `backend-coreml-ane`), never linking Metal/CUDA/`.metallib` on iOS (Metal adds `70.6–72.5 MiB` even at `n_gpu_layers = 0` **[verified, M-2026-11-24]**). Rust iOS embedded profile (`TrackingSystemAlloc` over `std::alloc::System`, zero `tokio`/`rayon`/`jemalloc`/`mimalloc`, zero JSON DOM, `deny(unwrap/expect/panic)` + `try_reserve`), gated by physical `floor-ipad` spike `ENG-01` (`delta_peak_mib <= +2.0 MiB` pre-dedup; target `<= 0 MiB` with Single Vocab Ownership). Total handler dirty footprint `<= 124 MiB` (`< 115 MiB` real-load gate `078p`; `68.9%` of measured `180.00 MiB` Jetsam limit **[verified, M-2026-11-11, ADR-0072]**), leaving governor headroom (`>= 34 MiB` / `>= 20 MiB` **[design choice]**) | Built via declarative `engine-build-config.yaml` (`BUILD-01`): `backend-ggml-metal` (`GGML_METAL=ON`, all layers on GPU in persistent XPC service, `<= 730 MiB` cap, bounded Metal residency for 8 GB Macs) plus `backend-ggml-cpu-accelerate` and `macos-cpu-ref` CPU+Accelerate reference (registering `Metal` + `BLAS` + `CPU` in `macos-decision` and `BLAS` + `CPU` in `macos-cpu-ref`, verified via `nm` defined (`T`) `required_symbols` [`ggml_backend_blas_init` + `ggml_backend_metal_init` on `macos-decision`] on static `.a` slices and unstripped test-linked images and `otool -L` `required_links` [`Accelerate` + `Metal` on `macos-decision`] on linked Mach-O images); non-Apple targets (`windows-cuda`, `linux-cuda`) defer full CUDA builds to **R6** (`ENG-R6-01`, `ADR-0084`), while R2 checks core portability via `cargo check --target x86_64-unknown-linux-gnu` (`ADR-0074`, `ADR-0084`, `ADR-0085`) | `cargo xtask check-config` & `verify-artifact` (`BUILD-01`), `ENG-01`, `OnDeviceQualificationProbe` (`BYOM-03`), `PERF-01`, `PERF-03`, `PERF-08`, `PERF-11` |
| 4 | **Single-sequence decode, context (`n_ctx`), independent tokenizer & Single Vocab Ownership** | `sequences_per_decode = 1`, `n_outputs_max >= n_seq_max`, bounded `n_ubatch`. Context fit: `rendered template + filter + prefill <= n_ctx - 600`, checked for every tokenizer in every configuration ([2.1](#21-prompt-fit-is-a-property-of-each-tokenizer)) (`min_post_token_allowance >= 600` active-tokenizer tokens over `storage_char_limit: 1,200` / `item_text_byte_cap: 2,400 B`). Independent Rust tokenizer (R2 implements `tok-bpe-bytelevel` only; `tok-unigram-spm` and `tok-wordpiece` defer to R5/R6 behind `TokenizerEngine`, `ADR-0084`) enforces **Single Vocab Ownership** (canonical `.uvocab` v1 read-only `mmap` binary index compiled from GGUF/`tokenizer.json` by a `<= 16 MiB` bounded-RAM streaming compiler in `ModelPreparation`/`decisions qualify`, never JSON DOM in `.appex`; the Rust tokenizer owns the only vocabulary and R2 holds no `llama_vocab`, so the vocabulary RAM measured in R1 (`14.02 MiB` `pico-t` / `68.7 MiB` `pico` **[verified, M-2026-11-24]**) is never doubled **[design choice, ADR-0075]**) and passes **3-tier deterministic model-tokenizer verification** (`TOK-02`: Tier 1 structural/embedding-shape/pre-tokenizer/single-token codes; Tier 2 canonical SHA-256 binding; Tier 3 golden-vector + semantic sanity probe) | Same single-sequence decode, `n_ctx - 600` context-fit invariants (`PromptFitPort`), Single Vocab Ownership, `.uvocab` v1 streaming compilation, and 3-tier deterministic tokenizer compatibility checks (`TOK-01`, `TOK-02`, `ADR-0074`). Supported scripts/languages declared explicitly in bundle manifest | `unpolar-tokenizer` + `unpolar-admission`, `PromptFitPort`, `TOK-01`, `TOK-02`, `BUDGET-04` |
| 5 | **Declarative decision semantics & numerical validity** | Zero free-text generation and zero baked-in questions or category heads (`DEC-02`). Must conform to a **declarative decision protocol** (`basal-format-2` or a generalized R5 declarative prompt + single-token option-logit adapter) producing a finite probability vector over 2–5 user answers summing to `1.0` (zero `NaN`/`Inf`; `MODEL-05`). Optional temperature calibration (`T = 1.0` + *Uncalibrated* warning if absent) | Identical declarative decision protocol, numerical invariants, and calibration semantics across platforms | `DecisionContract` + `ModelAdmission` + probe fixture suite (`BYOM-02`/`BYOM-03`), `DEC-01`, `DEC-02`, `MODEL-05` |
| 6 | **Latency, cold load, state reuse & clean unload** | Per-item p95 `<= 5,000 ms` at up to 3 questions; cold load `< 15,000 ms`; declared state-reuse capability (`sequence_copy` / KV prefix reuse / none); clean context unload `<= 20 MiB` post-free fragmentation **[design choice, ADR-0064, ADR-0072]** vs `5.70 MiB` baseline **[verified, M-2026-12-09]** | Per-item p95 `<= 5,000 ms` at up to 9 questions; cold load `< 15,000 ms` (including first-run Metal shader compile); clean unload and fail-open governor compliance | `OnDeviceQualificationProbe`, `PERF-02`, `PERF-10` |
| 7 | **Integrity, session isolation & pure-core isolation** | Cross-item KV/GDN state isolation and cancel safety (`EngineSessionIsolation.tla`, `FORM-01`, `FV-03`; bit-identical repeated inference `DEC-03` is withdrawn by [ADR-0083](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0083-withdraw-deterministic-inference.md)). SHA-256 digest validation, bounded archive extraction, flat `extern "C"` FFI (`try/catch` C++ wrappers + fallible Rust OOM), and pure `DecisionContract` / `ModelAdmission` / `#![no_std]` + `alloc` `unpolar-core` + `unpolar-admission` (`PURE-01` extended to Rust in `verify_inference_contract.py` / `source_checks.py` in `ENG-02`: zero IO, clocks, randomness, or `llama` imports) | Same session isolation, digest/archive bounds, `extern "C"` FFI safety, and `PURE-01` pure-core separation | `PURE-01`, `MODEL-03`, `MODEL-06`, `FORM-01`, `FORM-02` |

### 2.1 Prompt fit is a property of each tokenizer

**[user requirement, 2026-12-19 UTC]** **Any change of tokenizer, or of the
format-2 overhead, can overflow the context.** The R1 window
(`storage_char_limit: 1,200`, `item_text_byte_cap: 2,400 B`) was chosen with
one tokenizer, `pico-t`, and leaves little room: the real 5-answer Polish
filter (350 tokens) plus a 1,200-character Polish post totals 901 of
`n_ctx = 1,024` `pico-t` tokens, 123 tokens of headroom; a 1,400-character
window would leave 31 **[verified,
[M-2026-12-09](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-12-09-review-measurements/index.md)
section 2.2]**. Another tokenizer, a re-balanced trim, a longer chat template
or a changed format-2 system message moves all of these numbers.

So in R2 every tokenizer is validated in every iOS configuration: for each
`ios-decision` configuration of
[`engine-perf-matrix.yaml`](https://github.com/bajor/unpolar-architecture/blob/main/docs/specs/engine-perf-matrix.example.yaml)
and every imported model, that configuration's own tokenizer counts the
rendered template, the real EN and PL 5-answer filters of architecture experiment 33.7 and
a `storage_char_limit` post of each language, and the build or import fails
when the total exceeds `n_ctx` or a real filter leaves fewer than
`min_post_token_allowance` tokens for the post. The gate is `TOK-02` clause 5
in the
[architecture gate catalog](https://github.com/bajor/unpolar-architecture/blob/main/docs/20-enforcement.md#203-gate-catalog),
delivered by card
[`ENG-03`](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/tasks/ENG-03-independent-tokenizer-and-deterministic-checks.md)
item 4.

### 2.2 Why tokenizer choice per language drives character capacity, prefill latency, and answer agreement

The model reads **tokens**, not characters, while posts arrive in a fixed
character/byte window (`storage_char_limit: 1,200`, `item_text_byte_cap: 2,400 B`).
How the chosen tokenizer splits a given language therefore directly governs
three engine properties:

1. **How many characters fit inside `n_ctx`:** higher token-per-character
   inflation consumes `n_ctx` faster and reduces usable post characters. On
   the 1,200-character Polish post derived from
   [M-2026-12-09 table 2.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-12-09-review-measurements/index.md)
   (`evidence/33-7-real-diacritics.json`) **[verified]**, full
   `basal-omni-pico` (248,320 tokens) needs **374 tokens**, whereas
   global-rank `pico-t` (40,000 tokens) needs **551 tokens** (`1.47x`,
   leaving 123 of 1,024 tokens with the 350-token Polish 5-answer filter),
   while the equivalent English post + filter takes **452 tokens**.
   Unsupported scripts inflate severely (Ukrainian `4.7–4.8x`, Chinese
   `5.1–5.2x` in [M-2026-11-26](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-26-33-7-prompt-fit/index.md)
   **[verified]**), collapsing usable character capacity.
2. **State prefill latency:** every state token passes through all transformer
   and recurrent layers during prefill (`item_ms = state_prefill(S) + N × c`).
   More tokens for the same character-length post mean a longer prefill: in
   [M-2026-11-24 `REPORT.md`](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-24-decision-runtime-spike/REPORT.md)
   (section 7, floor iPad app process at `n_ubatch = 128`) **[verified]**,
   142 state tokens took `279 ms` vs `1,318 ms` for 762 tokens
   (**[assumption]** prefill cost scales roughly proportionally for 551
   tokens; not measured separately at 551 tokens).
3. **Answer agreement across devices/models:** when the same text splits into
   different token pieces, calibrated probabilities shift even though
   embedding row arithmetic is bit-identical on shared pieces. In
   [M-2026-11-24](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-24-decision-runtime-spike/index.md)
   **[verified]**, `0/10` Polish and `0/10` English prompts tokenized
   identically between `pico-t` and `pico`, shifting calibrated probabilities
   by up to **0.320** (Polish) and **0.384** (English).

Accordingly, R2 pairs `TOK-02` clause 5 with per-`(configuration × language)`
performance tests against each profile's standalone limits (`PERF-13` in
`PERF-R2-02`: `state_prefill_p95_ms`, `item_latency_p95_ms`,
`post_tokens_at_storage_char_limit`, `prompt_fit_headroom_tokens`,
`post_token_allowance_headroom_tokens`, `model_load_ms`, `engine_peak_mib`).

## 3. Required R2/R5 engine architecture adaptations (R5 BYOM designed in `BYOM-01`)

Adapting `unpolar-inference` from R1 (`basal`-only on `llama.cpp`) through R2
(own Rust engine, unblocked from `BYOM-01`) to R5 (multi-model BYOM, gated by
`BYOM-01`) uses the following layered architecture:

```text
Legend: --> data/control flow; [ ] pure module (PURE-01); ( ) effectful module.

[cargo xtask + engine-build-config.yaml] (MOD-01 + BUILD-01 checks)
       |
       v  (UnpolarEngine.xcframework + SwiftPM linkerSettings)
(Swift 6 DecisionKit: ~Copyable + actor)
       |
       v  (extern "C" ObjC++ @try/@catch + UnpolarByteSource)
(crates/unpolar-ffi)  <-- thin versioned C ABI facade (zero ggml-sys)
       |
       +--> [unpolar-admission]  <-- contract/ v2+ (GGUF/dense/TOK-02/TCB)
       +--> (unpolar-tokenizer)  <-- 256 B .uvocab v1 (<= 16 MiB, mmap RO)
       +--> [unpolar-core]       <-- #![no_std], verify_plan, ModelExecutor
                 |
                 +--> (crates/unpolar-ggml-runtime)  <-- 2 graphs + sched
                 |         |--> (crates/unpolar-arena: 0 ggml-sys)
                 |         v
                 |    (ONE crates/ggml-sys: cpu/accelerate/metal/R6 cuda)
                 |
                 +--> (backend-coreml-ane)           <-- R5 ANE-01, no ggml-sys
       |
       +--> (decisions qualify <bundle>)   offline host CLI (macOS/Linux/Win)
       +--> (OnDeviceQualificationProbe)   crash-safe on-device probe
                                           -> QualificationVerdict
```

Key engine design invariants to preserve during adaptation:

- **`unpolar-core`, `unpolar-admission`, `DecisionContract`, and `ModelAdmission` remain 100% pure (`PURE-01`):**
  static GGUF header metadata parsing, capability-matrix checks, prompt
  rendering, and option-probability post-processing stay deterministic pure
  `#![no_std]` + `extern crate alloc` Rust (`unpolar-core` / `unpolar-admission`,
  enforced by `verify_inference_contract.py` + `tools/lib/source_checks.py` from
  `ENG-02`) behind thin pure-Swift `DecisionKit` facades with zero IO, clocks,
  randomness, or `llama` imports.
- **Zero consumer coupling (`ADR-0052`, `OSS-01`):** `unpolar-inference` never
  imports or depends on any host application or training repository.
- **No quality gating in the inference engine (`MEAS-02`):** this repository
  verifies whether a model can safely and validly run on
  device under the decision contract with isolated per-item state — never
  whether a user's model is "good".
- **Offline CLI never replaces on-device qualification:** `decisions qualify`
  gives model authors fast static/host feedback, but only on-device probing in
  `DecisionKit` can admit a model for activation.

## 4. Open R5 BYOM design questions blocking R5 implementation (`BYOM-01`)

Per [ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2-engine-first-type-design-and-hardening.md),
R2 engine-first cards (`ENG-01`..`ENG-06`, `ENG-02a`, `ENG-04b`, `ENG-05b`,
`FV-01`..`FV-03`, `PERF-R2-02`, `ARCH-SYNC-R2-01`) own the core engine design
decisions directly (see [`docs/r2-engine-architecture.md`](r2-engine-architecture.md))
and do not wait for `BYOM-01`. No R5 BYOM implementation card (`BYOM-02`..`BYOM-06`,
`ANE-01`) may start until the owner approves concrete answers to the six R5
BYOM items below (paired with `unpolar-architecture` section 36.4):

1. **Decoupling `DecisionEngine` from `BasalRuntime` format-2:** exact
   boundaries between `DecisionContract` and the declarative `DecisionAdapter`
   in the Rust core, which renders `basal-format-2` for basal models and the
   declared chat template for non-basal GGUF models (prompt-injection
   neutralization, 2–5 single-token option codes, logit-to-probability readout,
   optional temperature calibration), aligning with `ENG-05`'s MAJOR
   `DecisionKit` release removing `BasalRuntime` and `ENG-05b`'s
   host-application cutover (`ADR-0075`, `ADR-0085`).
2. **Machine-readable engine capability matrix in `contract/`:** exact schema
   declaring allowed GGUF architectures, GGML operators, and quantization types
   verified to load with `mmap`, no `CPU_REPACK` buffer and no `mlock` for
   both iOS Accelerate BLAS and macOS Metal, and how the matrix updates on
   ggml bumps.
3. **`contract/VERSION` v2+ MAJOR bump and backward compatibility:** exact
   versioning rules so R1/R2 `basal` bundles and R5 general custom bundles coexist
   cleanly without breaking R1 tests or `DEC-01` goldens.
4. **Custom-model `PreparationStamp` semantics:** how `ModelPreparation`
   records qualification/preparation state for user-imported bundles while
   keeping the 5-field `PreparationStamp` invariant (`MODEL-03`, no OS build or
   app build number).
5. **Admitted R5 runtime scope:** which dense architecture families beyond
   `qwen35` the Rust engine implements in R5, since each needs a forward graph
   in `crates/unpolar-ggml-runtime` behind `ModelExecutor` (`ADR-0075`,
   `ADR-0082`, `ADR-0085`), and whether R5 also admits user models through
   `backend-coreml-ane` (`ANE-01`), with its own envelope, engine ledger and
   device checks.
6. **State-reuse heterogeneity and latency policy:** exact handling in
   `DecisionEngine` and `OnDeviceQualificationProbe` for architectures whose
   state the Rust core cannot copy per question (pure attention vs hybrid
   SSM/recurrent), hard-reject
   vs user-acknowledged warning thresholds, and iOS app-vs-extension memory
   parity (`probe_in_progress` Jetsam-crash marker).
7. **Determinism reporting (closed by [ADR-0083](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0083-withdraw-deterministic-inference.md)):**
   withdrawn — no release requires bit-identical repeated inference (`DEC-03`);
   `MODEL-05` (`<= 0.01`) and `EngineSessionIsolation.tla` (`FORM-01`) remain
   in force.

*(Note: the earlier item 8 covering the modular Rust workspace, single
`crates/ggml-sys`, `.uvocab` v1 compiler, `unpolar-ffi`, `BUILD-01`, and
`ENG-01` iOS spike was removed from `BYOM-01` by `ADR-0084` and is owned
directly by R2 engine-first delivery in
[`docs/r2-engine-architecture.md`](r2-engine-architecture.md).)*

## 5. Prerequisite exit criteria (`BYOM-01` for R5)

This R5 BYOM prerequisite closes only when:

1. All six R5 BYOM design areas in section 4 (plus item 7 closed by ADR-0083;
   R2 engine-core workspace/type-level/Static Arena decisions live in
   [`docs/r2-engine-architecture.md`](r2-engine-architecture.md) and R2 cards
   `ENG-01`..`ENG-06`, `ENG-02a`, `ENG-04b`, `ENG-05b`, `FV-01`..`FV-03` per
   ADR-0084 / ADR-0085) have owner-approved designs recorded both here and in
   `unpolar-architecture` (`docs/36` and `docs/specs/`).
2. Every failure code and seeded negative fixture across all seven requirement
   rows in section 2 plus `TOK-02` and `BUILD-01` is specified for `BYOM-02`
   (static validator + CLI), `BYOM-03` (on-device probe), and `BYOM-06`
   (dense-only admission).
3. Existing R1 `basal` contracts, `PURE-01`, `PERF-08`, and `OSS-01` invariants
   remain completely intact.
