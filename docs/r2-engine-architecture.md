---
type: Engine Architecture
status: Authoritative R2 Design (synchronized with unpolar-architecture ADR-0074/0075/0076/0080/0083/0084/0085)
---
# R2 Modular Rust Engine Architecture

**Authoritative source of truth for the R2 engine architecture and diagrams
([ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2-engine-first-type-design-and-hardening.md),
[ADR-0085](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0085-r2-modularity-ffi-abi-type-level-formal-and-perf-hardening.md)).**
At the start of R2, card `ARCH-SYNC-R2-01` adds the local pre-push skill
`verify-engine-arch-sync` (gate `ARCH-SYNC-01`) in this repository to keep the
public Polish explanation and diagrams in
`github.com/bajor/unpolar-performance` (`src/silnik-r2.html`) synchronized with
this document.

**R1 is unchanged ([ADR-0055](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0055-inference-only-until-dss-2027.md)).**
This document specifies the R2 engine replacing `llama.cpp`'s model layer in
`ENG-05` (with `unpolar` product cutover in `ENG-05b`); R1 continues to ship
`BasalRuntime` + `llama.cpp b12110`.

## 1. Two-level modular topology and crate isolation

In R2, `github.com/bajor/unpolar-inference` replaces `llama.cpp`'s model layer
(`llama_model`, `llama_context`, `llama_vocab`, `llama_tokenize`, sampler) and
Swift `BasalRuntime` with a `#![no_std]` + `#![forbid(unsafe_code)]` Rust core
built behind a backend-agnostic `ModelExecutor` seam. A dedicated
`crates/unpolar-ggml-runtime` crate owns the GGUF v3 `mmap` loader, the Qwen3.5
hybrid forward graph, and the two-domain Static Arena over existing `ggml`
kernels — leaving `unpolar-core` and `unpolar-ffi` completely free of `ggml`
or Apple-specific types so whole-model backends (R3 Core ML / ANE, future
LiteRT / ONNX Runtime) and future platforms (Windows, Linux, Android) plug in
cleanly without rewriting the core (`ADR-0085`).

```text
Legend: --> call/data flow; : optional R3 whole-model backend (no ggml-sys).

+---------------------------------------------------------------------------+
| Apple App (Swift 6): InferencePort -> DecisionKit (~Copyable + actor)     |
|   UnpolarEngine.xcframework (assemble-xcframework + SwiftPM link settings)|
+-------------------------------------+-------------------------------------+
                                      | versioned extern "C" (panic=abort)
                                      v
+---------------------------------------------------------------------------+
| crates/unpolar-ffi (thin backend-agnostic C-ABI facade, zero ggml-sys)    |
|   unpolar_abi_version · UnpolarByteSource (Path/PosixFd/Win32/Slice)      |
|   3 handles (Tokenizer/Engine/Session) · caller err_buf · cancel_flag     |
|   feature-gated TLS TrackingSystemAlloc · C++ try/catch -> UnpolarStatus  |
+-------------------+---------------------+-------------------+-------------+
                    |                     |                   |
                    v                     v                   v
+----------------------+  +----------------------+  +-----------------------+
| unpolar-core         |  | unpolar-admission    |  | unpolar-tokenizer     |
| (#![no_std], forbid  |  | (#![no_std], forbid  |  | 256 B .uvocab v1 mmap |
| unsafe) ModelExecutor|  | unsafe) GGUF/MoE     |  | 1 vocab · 2-pass <=16M|
| ModelFamily · Policy |  | AdmittedModel · TCB  |  | encode_ordinary (safe)|
| verify_arena_layout  |  | verify_profile_policy|  | R2: tok-bpe-bytelevel |
+----------+-----------+  +----------------------+  +-----------------------+
           | ModelExecutor trait
           +--------------------------------------------+
           |                                            : (optional R3)
           v                                            v
+--------------------------------------------+  +---------------------------+
| crates/unpolar-ggml-runtime                |  | backend-coreml-ane (R3)   |
|   GGUF v3 mmap · Qwen35Hybrid (18GDN+6KV)  |  | ANE-01 implements         |
|   PrefillGraph (no lm_head) + QuestionGraph|  | ModelExecutor directly    |
|   Two-domain Static Arena + ggml_threadpool|  | zero ggml-sys / host slab |
+----------------------+---------------------+  +---------------------------+
                       |
                       v
+--------------------------------------------+
| ONE crates/ggml-sys (llama.cpp/ggml pin)   |
| features: cpu | accelerate | metal | cuda  |
| GGML_NATIVE=OFF · GGML_METAL_EMBED_LIBRARY |
| iOS: cpu+accel (Metal forbidden)           |
| macOS: metal+cpu+accel · R4: cuda+cpu      |
+--------------------------------------------+
```

Key structural and packaging rules (`ADR-0074`, `ADR-0084`, `ADR-0085`):

1. **Single `crates/ggml-sys` pinned to `ggml-org/llama.cpp/ggml`:** every
   profile builds from the `ggml/` subtree of pinned `ggml-org/llama.cpp`
   (guaranteeing all Qwen3.5 Gated DeltaNet ops) via one crate parameterized by
   Cargo features (`cpu`, `accelerate`, `metal`, R4 `cuda`) with single-package
   `cargo build -p <pkg> --no-default-features` isolation, `GGML_NATIVE=OFF`
   (`armv8.2-a+dotprod` baseline + runtime `i8mm`/`sme` dispatch), and
   `GGML_METAL_EMBED_LIBRARY=ON` + `GGML_METAL_SHADER_DEBUG=OFF` on `metal`.
2. **Coexistence isolation and Apple XCFramework packaging (`BUILD-01`):**
   `cargo xtask assemble-xcframework` combines `ios-decision` (`ios-arm64`,
   `ios-arm64-simulator`, zero Metal) and `macos-decision` (`macos-arm64`,
   embedded Metal) into one `UnpolarEngine.xcframework`. Because static `.a`
   archives carry no `LC_LOAD_DYLIB` commands, `Package.swift` declares
   conditional `linkerSettings` (`c++`, `Accelerate`, `Foundation`, and
   `Metal`/`MetalKit` `.when(platforms: [.macOS])`). During `ENG-02..ENG-05`
   coexistence with `LlamaRuntime.xcframework`, internal `ggml_*` symbols are
   hidden via `ld -r -exported_symbol _unpolar_*` (or isolated in disjoint
   SwiftPM targets never linking both in one Mach-O binary). `BUILD-01` splits
   `forbidden_links` (Mach-O frameworks/dylibs) from `forbidden_symbols`
   (exact C-API prefixes like `_llama_model_`, never colliding with Rust
   `LlamaBpe`), checks `Metal` + `ggml_backend_metal_init` on `macos-decision`
   alongside `Accelerate` + `ggml_backend_blas_init`, and runs `strip` only on
   final linked Mach-O binaries.
3. **Apple Accelerate `ggml-blas`, persistent `ggml_threadpool_t`, and QoS:**
   `backend-ggml-cpu` wires `ggml_backend_blas_init()` +
   `ggml_backend_cpu_init()` into `ggml_backend_sched`, owns a persistent
   `ggml_threadpool_t` (tuned `poll` avoiding `ggml`'s battery-draining `50`
   default; `QOS_CLASS_USER_INITIATED` on worker threads avoiding E-core
   swings), and frees BLAS cleanly on unload (`<= 20 MiB` post-free on iOS).
   `backend-ggml-metal` wraps `eval_item` in `@autoreleasepool`, verifies
   `MTL0` GPU execution (`PERF-08`), and tracks `wired_memory_delta_mib`.
4. **Controlled `ggml.patches[]` and internal core seams:** hand-written
   kernels from scratch remain forbidden (`ADR-0075`), while proven
   optimizations (`O07`, `O05`, residency-set opt-out) enter only via
   `POL-01`-protected `ggml.patches[]` (`path`, `sha256`, `upstream_pr`).
   Inside `unpolar-core`, `ModelFamily`, `DecisionContract`, and
   `TokenizerEngine` stay separated (implementing only R2's `Qwen35Hybrid`,
   `BasalFormat2`, and `tok-bpe-bytelevel`).
5. **Cross-platform & multi-browser readiness:** `unpolar-ffi` freezes
   `unpolar_abi_version()`, `struct_size`, `UnpolarByteSource` (`PathUtf8` /
   `PosixFd { fd, offset, len }` for Android/sandboxes / `Win32Handle` /
   `MappedSlice`), separate `UnpolarTokenizer*` / `UnpolarEngine*` /
   `UnpolarSession*` handles, caller-owned error buffers (no shared static
   buffer), and optional `const uint8_t* cancel_flag` (read via
   `AtomicU8::load(Ordering::Acquire)` inside `ggml_abort_callback` ->
   `UNPOLAR_STATUS_CANCELLED`).
   Apple `PreparationStamp`, App Group, and XPC concepts stay strictly inside
   Swift `DecisionKit` / `platform-apple`, never entering Rust.
6. **R2 / R3 / R4 delivery order (`ADR-0084`, `ADR-0085`):**
   - **R2 (Engine-first, before DSS June 2027, unblocked from `BYOM-01`):**
     start gates (`PERF-R2-01`, `POL-R2-01`, `CI-R2-01`, `DEAD-R2-01`,
     `ARCH-SYNC-R2-01`; `ENG-01` decoupled from `DEAD-R2-01`/`ARCH-SYNC-R2-01`,
     while `ENG-05` gates on both), `ENG-01` -> `FV-01` -> `ENG-02` ->
     `ENG-02a` -> parallel `FV-02` / `ENG-03` -> `ENG-04` (GGUF loader +
     adapters, after `FV-02`) -> `ENG-04b` (Qwen3.5 hybrid graph + sliced
     `lm_head` + `TelemetrySink`) -> `PERF-R2-02` -> `FV-03` + `ENG-06` ->
     `ENG-05` -> `ENG-05b` (`unpolar` cutover), plus `O12`/`O14`/`O15` (with
     `2027-03-01` cutoff on `llama.cpp`-only R1 experiments).
   - **R3 (BYOM, Core ML `ANE-01`, imported sites — gated by `BYOM-01` +
     `ENG-05`):** `BYOM-01`..`BYOM-06`, `077`, `FV-04`, `ANE-01`, optional
     `tok-unigram-spm`/`tok-wordpiece`, imported sites `080`..`082a`, `BMB-R3-01`.
   - **R4:** full `windows-cuda`/`linux-cuda` builds (`ENG-R4-01`) + open model
     tuning in `github.com/bajor/unpolar-post-training` (`L0`..`L5`, `D-01`/`D-02`).

## 2. R1 vs R2 comparison

| Area | R1 (`llama.cpp b12110`) | R2 target (after `ENG-05` / `ENG-05b`) |
|---|---|---|
| Model layer and forward graph | `llama_model` + `llama_context` + Swift `BasalRuntime` | Two-level Rust core (`unpolar-core` `ModelExecutor` + `unpolar-ggml-runtime`), zero `LlamaRuntime` / `_llama_model_` symbols (`BUILD-01`, `REL-01`) |
| Forward graph efficiency | Full-vocab `lm_head` (`40k`/`248k` rows) on prefill and decode | `PrefillGraph` (0 `lm_head` ops) + `QuestionGraph` slicing `lm_head` to 2–5 option rows (~8,000x–50,000x smaller matvec, ~1.89 MiB saved on Mac) + 2-slot `HybridStateSlots` |
| Tokenizer and vocab RAM | `llama_tokenize` (`14.02 MiB` `pico-t`) + separate `PromptFitPort` | One `unpolar-tokenizer` (`tok-bpe-bytelevel`, hand-written zero-alloc `qwen2` pre-tokenizer, `encode_ordinary` special-token ban) + 256 B header `.uvocab` v1 `mmap` (2-pass `<= 16 MiB` compiler) |
| Hot-path allocation (`eval_item`) | Dynamic C++ buffers (fragmentation and RAM spike risk) | Two-domain Static Arena (Steady State + frozen `ggml_backend_sched_reserve` Compute Scratch) + integer `verify_plan` + TLS fail-open `TrackingSystemAlloc` (strict in tests/`TCB-01`) + backend-aware `malloc_get_all_zones` / slope `<= 0` guard |
| State isolation, FFI & verification | `MODEL-05 <= 0.01` probs only | Raw option-logit + `071b` corpus parity + `EngineSession<E, Idle\|Prefilled\|Dirty>` + Swift 6 `~Copyable`/`actor` + parametric Kani + Miri + `ASan`/`UBSan`/`TSan` + BPE differential fuzzing + `EngineSessionIsolation.tla` |

## 3. Two-domain Static Arena, integer `verify_plan`, and `TCB-01`

At model load, `#![no_std]` + `#![forbid(unsafe_code)]` validation separates
mechanism from policy strictly in integer `Bytes(u64)` (YAML `MiB` ceil for
TCB, floor for caps; zero float math in `verify_plan`, `ADR-0085`):

- **Mechanism (`unpolar_core::plan_validator::verify_arena_layout`):** proves
  disjoint live tensor intervals, profile-parameterized `min_align_bytes`
  (`64 B` CPU, `4 KiB` x86_64/Android or `16 KiB` Apple Silicon page/GPU),
  `offset <= isize::MAX`, and checked `u64` totals.
- **Policy (`unpolar_admission::verify_profile_policy` / `verify_plan`):**
  takes `&AdmittedModel`, `UnverifiedPlan`, `&CalibratedTcb` (rejecting `null`
  in release), and `&ProfileCap`, returning `PlanAdmission { plan: VerifiedPlan,
  warnings }`: hard reject (`PlanReject::OverProfileCap`) above `124.00 MiB`
  (iOS) / `730.00 MiB` (macOS), and on `ios-decision` hard reject
  (`PlanReject::OverRealLoadGate`) at `>= 115.00 MiB` for project defaults
  (`PlanWarning::NearRealLoadGate` for imported BYOM).
- **Two verified arena domains (`crates/unpolar-ggml-runtime`):**
  1. **Steady State Arena:** owning `BoundArena` consumes `VerifiedPlan` and
     allocates one contiguous slab for `HybridStateSlots` (18 GDN + 6 KV
     `seq0`/`seq1`) + option logits.
  2. **Frozen Compute Scratch:** reserved **once** at load via
     `ggml_backend_sched_reserve` on worst-case shape, validated against
     `compute_arena_bytes`, and frozen (zero reallocations in `eval_item`).
- **Safe Rust + backend-aware C/C++ hot-path guards:**
  - `TrackingSystemAlloc` (feature-gated `global-tracking-alloc`) tracks only
    the calling thread via a TLS hot-path depth counter (`#[thread_local]` /
    `pthread_getspecific`). It hard-fails in tests/`bench/`/`TCB-01`
    (`strict-alloc-audit`) and runs **true fail-open** in production release
    builds (never returning `null_mut()` -> `SIGABRT`, incrementing a
    diagnostic counter instead).
  - OS-scoped `MemoryTelemetry` inspects all Darwin zones
    (`malloc_get_all_zones`) plus `ledger_phys_footprint` monotonic slope
    `<= 0` across iter `10..100..200`, with `@autoreleasepool` and separate
    calibrated jitter caps on CPU (`ENG-01`) vs Metal (`ENG-04`/`ENG-05`).
  - `contract/hardware-tcb.yaml` pins `calibrated_on: { device_model,
    os_version, os_build, ggml_tag }`, runs `TCB-01` on empty-cache `bench/`
    runs (`result_cache_bytes = 0`), tightens `allocator_slack_mib` to
    measured + `<= 2.00 MiB`, and warns on stale slack (`> 5 MiB` iOS /
    `> 15 MiB` macOS).

## 4. Pragmatic Rust & Swift 6 type-level design (`ENG-02a`, `ADR-0085`)

```text
Legend: --> ownership move; : borrow/cleanup enforced by compiler.

Track A: End-to-end integer witness chain (0 unverified allocs)
[AdmittedModel] -> verify_plan() -> [PlanAdmission{VerifiedPlan}]
 (GGUF+MoE+TOK2)                     (private ctor, Bytes(u64))
                                                 |
                                            try_alloc()
                                                 v
        [BoundArena] (owns plan; with_session(&mut E, &dyn HotPathHook))
             :
             v
Track B: Poison-proof session typestate (PhantomData<S>, 0 B marker overhead)
[Session<E,Idle>] -prefill()-> [Session<E,Prefilled>] -eval_q()-> OptionProbs
        ^                          |           |
        |   Err / cancel / Drop ---+-----------+---> [Session<E,Dirty>]
        +------------ reset_or_cancel(self) / Drop clears KV+GDN -----+
```

Key type-level guarantees (`ENG-02a`, `ADR-0085`):

1. **Domain newtypes & invariants:** `Bytes(u64)`, `ContextTokens` /
   `PromptTokens` / `PostAllowanceTokens`, `Alignment` (`Cpu64 | Page4K |
   Page16K`, replacing const-generic `ALIGN` bloat), `AlignedOffset`,
   `QuantFormat::checked_tensor_bytes(dims)`, `TokenId`, `SeqId`,
   `VocabDigest`-tagged `BoundedTokens` & `VerifiedQuestion` (O(1) 32 B check,
   no `GhostCell`), `Logit(f32)`, `TempScale(f32)` (`> 0.0`, finite),
   `FiniteProb(f32)` (normalizing `-0.0 -> +0.0`), `OptionProbs`, and
   `VerifiedSha256`. Explicit conversion accessors (`as_u64()`, `len()`) stay
   ergonomic.
2. **Poison-proof `EngineSession` + EN↔PL language tracking:** `Prefilled`
   tracks `active_lang: PromptLanguage` (re-prefilling `seq 0` on EN↔PL
   transitions) and `PrefixReuseStrategy` (`DualSlotCopy` in R2;
   `SingleSlotKvTruncate` slot for R3); mid-op errors/cancellations transition
   to `Dirty`; `EngineSession` wraps its state in `Option<SessionInner<'a, E>>`
   so consuming transitions `.take()` cleanly without `E0509` or `unsafe`,
   while `Drop` clears KV/GDN buffers on abnormal exit; `unpolar-ffi` mirrors
   this FSM + monotonic `generation_id`.
3. **No cross-crate sealed-trait trap:** sibling workspace crates implement
   `ModelExecutor` and `TokenizerEngine` cleanly, guarded by Cargo features,
   `compile_error!` target guards, and `DEP-01`.
4. **Workspace lints, compile-time FFI ABI checks & Swift 6 boundary:**
   `[workspace.lints]` bans `unsafe` in pure crates and panicking indexing /
   arithmetic / casts across non-test code; `unpolar-ffi` enforces distinct
   opaque C structs, `TryFrom<u32>` inputs, Rust `const` + C `_Static_assert`
   layout checks, and `cargo xtask check-ffi-header`; `DecisionKit` wraps C
   handles in Swift 6 `UnpolarEngineHandle: ~Copyable` inside `actor
   RustDecisionExecutor` (`Sendable` `UnpolarTokenizerHandle`, exhaustive
   `throws(DecisionEngineError)`).

## 5. Correctness-first verification stack and predictable `PERF-13`

- **PR Stage `B`, Nightly, and Release (`FORM-02`, `FORM-01`, `BUILD-01`,
  `PURE-01`, `LINT-01`):** `cargo xtask check-formal` runs parametric small-`N`
  `Kani` proofs (`N <= 8` intervals, `capacity <= 8` hash table with induction,
  30 min CI hang guard), `Miri` over pure slice cores (`UvocabView::from_bytes`),
  **`ASan` + `UBSan` + `TSan`** over `ggml-sys` + C++ shims + `unpolar-ffi` +
  `DecisionKit`, 8 core + 1 feature-gated `ios-decision` `trybuild`
  compile-fail tests on pinned `rust-toolchain.toml`, committed 250k
  `cargo-fuzz` + BPE differential fuzzing against Hugging Face /
  `llama_tokenize`, and `EngineSessionIsolation.tla`
  (`PrefillChunk`, `EvalChunk`, `AbortToDirty`, `LangSwitchReprefill`,
  `SupersedeTimeout`, `Reload`) paired with stateful `proptest` refinement.
- **Cutover parity (`ENG-05` + `ENG-05b`):** freezes BOTH calibrated
  probabilities AND raw pre-temperature option logits (binding `max_abs_diff
  <= 1e-2`) + top-16 logits across `DEC-01`, `n_ubatch`/`n_batch` boundaries
  (`63/64/65/511/512/513`), `1/3/9` questions + EN↔PL switches, and the `071b`
  200–300 post PL+EN corpus (Flip Rate `<= 0.5%`, `Delta ECE <= 0.005`), plus
  mandatory `078p` real-load Safari tab-pressure re-qualification on the
  tightest admitted `>= 8 GB` mobile floor.
- **Predictable `PERF-13` (`PERF-R2-02`):** filters by `activation_release <=
  current_release`, runs on `main`/`perf/*`/`bump/*`/nightly/release/pre-`ENG-05`
  under `benchmark_protocol` (`warmup >= 3`, `measured >= 20`, 3 fresh
  processes, `±5%` canary-throughput thermal gate, wireless `devicectl`
  `systemCrashLogs` + on-device timestamp guard), records zero-cost
  `TelemetrySink` `PhaseTimingsUs` (`tokenize_us`, `graph_bind_us`,
  `prefill_compute_us`, `state_copy_us`, `question_compute_us`, `readout_us`,
  `sync_us`, peak bytes), `item_latency_p99_ms`, `worst_case_3x313_pl_ms`,
  `ru_majflt`, `cold_to_warm_ratio`, `wired_memory_delta_mib`, and `MTL0` GPU
  proof, and enforces an explicit `POL-01`-protected milestone
  `cumulative_anchor` (never reset by `REL-02` MINOR merges) with per-metric
  drift caps (`+5%` latency, `+1.0 MiB` iOS / `+10.0 MiB` macOS RAM, `+25 ms`
  load).
