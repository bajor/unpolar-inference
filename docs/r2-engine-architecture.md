---
type: Engine Architecture
status: Authoritative R2 Design (synchronized with unpolar-architecture ADR-0074/0075/0076/0080/0083/0084)
---
# R2 Modular Rust Engine Architecture

**Authoritative source of truth for the R2 engine architecture and diagrams
([ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2a-engine-first-type-design-and-hardening.md)).**
At the start of R2a, card `ARCH-SYNC-R2-01` adds the local pre-push skill
`verify-engine-arch-sync` (gate `ARCH-SYNC-01`) in this repository to keep the
public Polish explanation and diagrams in
`github.com/bajor/unpolar-performance` (`src/silnik-r2.html`) synchronized with
this document.

**R1 is unchanged ([ADR-0055](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0055-inference-only-until-dss-2027.md)).**
This document specifies the R2 engine replacing `llama.cpp`'s model layer in
`ENG-05`; R1 continues to ship `BasalRuntime` + `llama.cpp b12110`.

## 1. Layer topology and crate isolation

In R2a, `github.com/bajor/unpolar-inference` replaces `llama.cpp`'s model layer
(`llama_model`, `llama_context`, `llama_vocab`, `llama_tokenize`, sampler) and
Swift `BasalRuntime` with a `#![no_std]` + `alloc` Rust core built over
existing `ggml` kernels (and an optional R2b Core ML / ANE adapter), keeping
`DecisionKit`'s public Swift API (`DecisionEngine`, `DecisionContract`,
`ModelAdmission`) unchanged.

```text
Legend: --> call/data flow; : optional R2b adapter (zero ggml-sys dep).

+---------------------------------------------------------------------------+
| Apple App (Swift 6): InferencePort -> DecisionKit (thin facade, same API) |
|   UnpolarEngine.xcframework (libtool -static + libc++) · 0 llama.cpp      |
+-------------------------------------+-------------------------------------+
                                      | flat extern "C" (panic=abort)
                                      v
+---------------------------------------------------------------------------+
| crates/unpolar-ffi (thin unsafe shell)                                    |
|   try_reserve · TrackingSystemAlloc · libmalloc check · BoundedArenaBind  |
|   every C++ shim wrapped in try/catch -> UNPOLAR_ERR_OOM/BACKEND/UNKNOWN  |
+-------------------+---------------------+---------------------------------+
                    |                     |                   |
                    v                     v                   v
+----------------------+  +----------------------+  +-----------------------+
| unpolar-core         |  | unpolar-admission    |  | unpolar-tokenizer     |
| (#![no_std] + alloc) |  | (#![no_std] + alloc) |  | .uvocab v1 mmap       |
| qwen35 graph         |  | GGUF/MoE validator   |  | 1 vocab in RAM        |
| verify_plan + types  |  | TOK-02, TCB, Prompt  |  | R2a: tok-bpe-bytelevel|
+----------+-----------+  +----------------------+  +-----------------------+
           |
           +--------------------------------------------+
           |                                            : (optional R2b)
           v                                            v
+--------------------------------------------+  +---------------------------+
| ONE crates/ggml-sys (Cargo features only)  |  | backend-coreml-ane (R2b)  |
| features: cpu | accelerate | metal | cuda  |  | ANE-01, zero ggml-sys dep |
| iOS: cpu+accel (Metal forbidden)           |  +---------------------------+
| macOS: metal+cpu+accel · R3: cuda+cpu      |
+--------------------------------------------+
```

Key structural rules:

1. **Single `crates/ggml-sys` crate:** profiles combining two `ggml` backends
   (such as `macos-decision` with Metal + CPU Accelerate BLAS) compile CMake
   `ggml` exactly once via Cargo features (`cpu`, `accelerate`, `metal`, and in
   R3 `cuda`) so `ld64`/`lld` never hits duplicate `ggml_*` symbols.
2. **Apple Accelerate `ggml-blas` stays enabled:** `backend-ggml-cpu-accelerate`
   initializes both `ggml_backend_blas_init()` and `ggml_backend_cpu_init()`,
   wires them into `ggml_backend_sched` for ~2x CPU speedup on `floor-mobile`,
   and frees both cleanly on unload (`<= 20 MiB` post-free on `ios-decision`).
   `BUILD-01` checks `nm` `required_symbols: [ggml_backend_blas_init]` on
   static `.a` slices and unstripped test-linked images, and `otool -L`
   `required_links: [Accelerate]` on linked Mach-O images.
3. **Controlled upstream `ggml` patches (`ggml.patches[]`, ADR-0084):**
   hand-written kernels from scratch remain forbidden (`ADR-0075`), while
   proven optimization patches (such as `O07`/`O05`) are permitted only via the
   `POL-01`-protected `ggml.patches[]` array in `engine-build-config.yaml`
   (each entry pinning `path`, `sha256`, and `upstream_pr`). Unlisted diffs
   fail `BUILD-01`.
4. **R2a vs R2b vs R3 scope split (ADR-0084):**
   - **R2a (Engine-first, before DSS June 2027, unblocked from `BYOM-01`):**
     R2 start gates (`PERF-R2-01`, `POL-R2-01`, `CI-R2-01`, `DEAD-R2-01`,
     `ARCH-SYNC-R2-01`), `ENG-01`..`ENG-06`, `ENG-02a` (Rust type-level
     design), `ENG-03` (`tok-bpe-bytelevel` only), `ENG-04` (Apple builds +
     Linux `cargo check` portability), `FV-01`..`FV-03`, `PERF-R2-02`, and
     optimizations `O12`/`O14`/`O15`.
   - **R2b (BYOM, Core ML `ANE-01`, imported sites — after DSS 2027, or
     earlier if R2a finishes ahead of schedule; gated by `BYOM-01`):**
     `BYOM-01`..`BYOM-06`, `077`, `FV-04`, `ANE-01`, `tok-unigram-spm` /
     `tok-wordpiece` if needed by a BYOM model, and imported sites `080`..`082a`.
   - **R3:** full `windows-cuda` and `linux-cuda` builds and CI CUDA runners
     (`ENG-R3-01`) plus open model tuning (`L0`..`L5`, `D-01`..`D-02`).

## 2. R1 vs R2 comparison

| Area | R1 (`llama.cpp b12110`) | R2 target (after `ENG-05`) |
|---|---|---|
| Model layer and forward graph | `llama_model` + `llama_context` + Swift `BasalRuntime` | Own Rust core (`unpolar-core`), zero `llama_*` symbols in binaries (`BUILD-01`, `REL-01`) |
| Compute kernels | `ggml` packaged inside `llama.cpp` XCFrameworks | Existing `ggml` kernels via one `crates/ggml-sys` (`ggml.patches[]` under `POL-01`) + optional R2b Core ML / ANE |
| Tokenizer and vocab RAM | `llama_tokenize` in RAM (`14.02 MiB` for `pico-t`) + separate `PromptFitPort` counter | One `unpolar-tokenizer` (`tok-bpe-bytelevel` in R2a) + read-only `mmap` `.uvocab` v1 for UI, CLI, and inference (Single Vocab Ownership) |
| Hot-path allocation (`eval_item`) | Dynamic C++ buffers (fragmentation and RAM spike risk) | Static Arena validated at load (dual-threshold `verify_plan`) + `0 B` Rust alloc (`TrackingSystemAlloc`) + C/C++ `libmalloc` & iter 10..100 delta (`<= 16 KiB`) guard |
| State isolation & numerical validity | `MODEL-05 <= 0.01` | `MODEL-05 <= 0.01` against frozen `llama.cpp` fixtures + `EngineSession<Idle \| Prefilled>` + `EngineSessionIsolation.tla` (`FORM-01`; bit-exact `DEC-03` withdrawn by ADR-0083) |

## 3. Static Arena, dual-threshold `verify_plan`, and TCB-01

At model load, pure `#![no_std]` `verify_plan` checks non-overlapping live
tensor intervals, alignment (`64 B` CPU / `16 KiB` GPU/page), checked `u64`
arithmetic, and two explicit iOS thresholds (ADR-0080, ADR-0084):

- **Hard reject (`PlanReject::OverProfileCap`):** static plan total
  `steady_arena + compute_arena + total_tcb + product_reserve > profile_cap_mib`
  (`124.00 MiB` on `ios-decision`, `730.00 MiB` on `macos-decision`) for every
  model.
- **Project-default real-load gate (`ios-decision`, `real_load_gate_mib: 115.00 MiB`):**
  static plan total `>= 115.00 MiB` fails with `PlanReject::OverRealLoadGate`
  for project default models (`pico-t`) and emits a structured warning for
  user-imported BYOM models.
- **Tightened `allocator_slack_mib`:** `ENG-01` and `ENG-05` must cut
  `allocator_slack_mib` in `contract/hardware-tcb.yaml` from the legacy
  `13.00 MiB` (`12.78 MiB` with `llama.cpp`) down to the measured value + at
  most `2.00 MiB` margin.
- **Rust + C/C++ hot-path guard:** `TrackingSystemAlloc` enforces `0 B` Rust
  heap allocations during `eval_item` (fail-open `UNPOLAR_ERR_OOM`), while
  tests and `bench/` additionally enforce default `libmalloc` zone
  `malloc_zone_statistics` `size_in_use` growth `<= 16 KiB` and
  `ledger_phys_footprint` delta `<= 16 KiB` between iteration 10 and iteration
  100 of `eval_item`.

## 4. Pragmatic Rust type-level design (`ENG-02a`, Alexander Granin)

`crates/unpolar-core` and `crates/unpolar-admission` make invalid memory,
session, and domain states unconstructable at compile time with zero runtime
RAM or latency overhead (ADR-0084, `ENG-02a`):

```text
Legend: --> linear ownership move; : borrow/reset constrained by type.

Track A: Compile-time proof token for Static Arena (0 unverified allocs)
[UnverifiedPlan] -verify_plan()-> [VerifiedPlan] -alloc_once()-> [BoundArena]
 (GGUF + graph)                   (private ctor)                 (sole input)
                                                                      :
        +-------------- borrows &'a mut BoundArena -------------------+
        v
Track B: Session-isolation typestate (PhantomData<S>, 0 B overhead)
[Session<Idle>] -prefill(item)-> [Session<Prefilled>] -eval_q()-> OptionProbs
        ^                                 |
        +--- reset_or_cancel(self) -------+
             (clears KV/GDN + drops HotPathGuard)
```

Mandatory type constructs:

1. **Newtypes and validated units (zero raw `u64`/`usize`/`f32` in public
   APIs):** `Bytes(u64)`, `AlignedOffset<const ALIGN: usize>(u64)`,
   `TokenId(u32)`, `SeqId(u8)`, `FiniteProb(f32)` (rejects `NaN`, `Inf`, and
   values outside `[0, 1]`), `OptionProbs` (2..5 finite probabilities summing
   to `1.0`), `VerifiedSha256([u8; 32])`.
2. **Arena proof token:** `VerifiedPlan` has a private constructor confined to
   `unpolar_core::plan_validator`; `BoundedArenaBackend::bind` accepts only
   `VerifiedPlan` / `BoundArena<'a>`.
3. **Session-isolation typestate:** `EngineSession<'a, Idle>` cannot call
   `eval_question`; `reset_or_cancel(self)` consumes `Prefilled` and returns a
   clean `EngineSession<'a, Idle>`, paired with RAII `HotPathGuard` activating
   `TrackingSystemAlloc`.
4. **Sum types (ADTs) and sealed traits:** `Provenance::ProjectSigned(Ed25519Proof)
   | UserImportedUnverified`, `Calibration::Fitted(TempScale) | Uncalibrated`,
   and Cargo-feature absence of `MetalBackend` in `ios-decision`. Dynamic
   tensor dimensions `[B, H, D]` are intentionally NOT encoded in `const
   generics` (preserving BYOM generality and avoiding `staticlib` bloat).

## 5. Correctness-first verification stack and enhanced `PERF-13` tracking

Per ADR-0084, engine verification optimizes strictly for correctness without
artificial CI runtime caps (`<= 3 min` / `<= 20 min` PR subset downgrades
removed):

- **PR Stage `B`, Nightly, and Release (`FORM-02`, `FORM-01`, `BUILD-01`,
  `PURE-01`, `LINT-01`):** `cargo xtask check-formal` runs full `Kani` unwind
  bounds, `Miri`, `trybuild` compile-fail typestate tests, and the committed
  deterministic `cargo-fuzz` corpus (up to 250k vocabularies), plus
  `EngineSessionIsolation.tla` via `/statechart`. Every `kani::assume(...)`
  cites a contract invariant (`LINT-01`, `POL-01`) and passes a seeded-break
  check.
- **Device-lab matrix (`PERF-13` + `TCB-01`, `PERF-R2-02`):** measures every
  active `(configuration × language)` row (`en`, `pl`, ...) on `floor-mobile`
  and `floor-mac`, recording:
  - **Dual-baseline slow-creep guard:** compares against last green `main`
    (`max_regression_pct`) **and** cumulative delta vs last release / `ENG-05`
    (`max_cumulative_drift_pct = 5.0%`), plus reports reference delta vs frozen
    R1 `B0` in every PR report and `unpolar-performance`.
  - **4-phase latency breakdown in every `HIST-01` entry:** `tokenize_ms`,
    `rust_graph_and_bind_ms`, `ggml_compute_ms`, `state_copy_and_readout_ms`.
  - **Paging and warm-up metrics:** `ru_majflt` (major page faults) and
    `cold_to_warm_ratio`, alongside `hot_path_iter_10_to_100_footprint_delta_kib <= 16`.
