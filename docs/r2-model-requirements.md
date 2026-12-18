---
type: Engine Design Prerequisite
status: Draft — R2 Pre-Implementation Blocker (BYOM-01)
---
# R2 Multi-Model Engine Requirements and Design Prerequisite (`BYOM-01`)

**[user requirement, 2026-12-11 UTC; design choice where marked]**
**Hard pre-implementation blocker for R2:** no R2 multi-model engine
implementation (`BYOM-02`..`BYOM-05`) may begin in this repository until this
specification and the paired architecture specification in
[`unpolar-architecture` section 36](https://github.com/bajor/unpolar-architecture/blob/main/docs/36-custom-model-verification-and-import.md)
are completed, approved by the owner (`BYOM-01`), and locked into `contract/`
with a `MAJOR` bump to `contract/VERSION` (`MODEL-08`, `REL-02`).

**R1 is strictly unchanged.** Until the June 2027 Data Science Summit AI
Edition talk (`ADR-0055`), R1 remains `basal`-only (`BasalRuntime` format-2,
`basal-omni-pico` on macOS, `pico-t` on iOS/iPadOS) with zero changes to the
R1 `contract/`, Swift `DecisionKit`, or bundled `llama.cpp b12110` runtimes.

**R2 modular engine architecture ([ADR-0074](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0074-r2-modular-rust-engine-pluggable-backends-and-tokenizer.md)):**
On 2026-12-18 the owner adopted a modular Rust core with compile-time-selectable
pluggable backend adapters (no custom kernels from scratch), an independent
selectable tokenizer enforcing Single Vocab Ownership and 3-tier deterministic
model-tokenizer verification (`TOK-02`), and a declarative build configurator
with pre-/post-build checks (`BUILD-01`), gated by the physical `floor-ipad`
Safari Extension Rust memory spike (`ENG-01`).

## 1. Why `unpolar-inference` co-determines which models can be imported

In R2 (`ADR-0071`), the decision engine must evolve from a `basal`-only runtime
into a general on-device decision engine capable of executing **any compliant
user-imported model** independently on iOS/iPadOS (`ios-decision`) and macOS
(`macos-decision`).

Which models are eligible for import is **not determined solely by platform
performance budgets or host-app rules**. Admission is jointly determined by
**three authorities**, all of which must pass simultaneously:

1. **`unpolar-performance` (hardware & OS budgets):** floor-device kernel
   footprint caps, file-size limits, latency ceilings, cold-load timeout, and
   post-free fragmentation bounds
   (<https://bajor.github.io/unpolar-performance/>).
2. **`unpolar-inference` (this repository — engine capabilities & ABI):**
   shared R2 Rust core (`unpolar-core`, `unpolar-admission`, `unpolar-tokenizer`,
   `unpolar-ffi`) behind a thin Swift `DecisionKit` wrapper on Apple and native
   C ABI libraries (`.dll`/`.lib`/`.so`/CLI) on Windows/Linux; compile-time-selectable
   pluggable backend adapters (`backend-ggml-cpu`, `backend-ggml-metal`,
   `backend-ggml-cuda`, `backend-coreml-ane`, plus optional post-`O09`
   `backend-custom-pico` — no custom kernels from scratch); declarative build
   configurator (`cargo xtask`, `BUILD-01`) with `forbidden_links` verification;
   supported model file formats and GGUF architectures; compiled GGML tensor
   operators; quantization compatibility with zero-copy `mmap` (no repacking,
   no `mlock`); backend build envelopes (`GGML_METAL=OFF` + Accelerate BLAS on
   iOS/iPadOS; `GGML_METAL=ON` on macOS XPC; CUDA on Windows/Linux);
   single-sequence decode KV-cache/context limits; independent selectable
   tokenizer with Single Vocab Ownership and 3-tier deterministic compatibility
   checks (`TOK-02`); declarative prompt/readout contract; and the
   `DecisionEngine` / `DecisionContract` / `ModelAdmission` /
   `decisions qualify` / on-device probe interfaces (`ADR-0074`).
3. **Host application & platform safety boundaries:** Safari Web Extension
   handler limits, Apple App Review 2.5.2 (zero executable code in imported
   bundles), provenance disclosure (*Project-signed* vs *User-imported*),
   atomic `ModelTuple` swap/rollback, and fail-open governor behavior.

Because `unpolar-inference` owns the compiled runtime and `DecisionKit`
contract, **adapting the engine for R2 directly determines which non-basal
model families, quantizations, and prompt protocols users can import**.

## 2. Engine-determined model requirements (`unpolar-inference` authority)

Every model admitted by `DecisionKit` in R2 — whether `basal`-derived or
third-party — must satisfy all engine invariants below in addition to
`unpolar-performance` platform budgets:

| # | Engine requirement area | iOS / iPadOS (`ios-decision`) | macOS (`macos-decision`) | Enforcement / gate |
|---|---|---|---|---|
| 1 | **Format, architecture & GGML operator allowlist** | GGUF format supported by the pinned source-built `LlamaRuntime` XCFramework; model architecture and every tensor operator must exist in the engine's declared compiled-op allowlist (no custom ops, no runtime plugins, zero executable code per App Review 2.5.2) | Same compiled-op allowlist verified against the pinned `LlamaRuntime` (Metal) and `LlamaReference` (CPU) XCFrameworks | `ModelAdmission` static GGUF header parser (`BYOM-02`), `PERF-08` |
| 2 | **Quantization & zero-copy `mmap` compatibility** | Artifact `<= 600 MB`. Read-only `LLAMA_LOAD_MODE_MMAP` mandatory; `mlock` **forbidden**; CPU weight repacking **forbidden** (`use_extra_bufts = false`, no `CPU_REPACK` heap allocation — repacking raised post-load footprint to `590 MB` vs `17.6 MB` in M-2026-11-26 **[verified]**). Quantization type must run natively under Accelerate BLAS without repacking | Artifact `<= 900 MB`. Read-only `mmap`, no `mlock`, no `CPU_REPACK` (`761.88 MiB` copy measured in M-2026-11-11 **[verified]**), no-copy Metal host buffers; quantization must be supported on Apple Silicon Metal | `ModelAdmission` + `contract/profiles.yaml`, `MODEL-01/02/03`, `PERF-08` |
| 3 | **Backend build envelope, configurator & memory ceiling** | Built via declarative `engine-build-config.yaml` (`BUILD-01`): `backend-ggml-cpu` (`GGML_METAL=OFF` + Accelerate BLAS; optional R2 `backend-coreml-ane`), never linking Metal/CUDA/`.metallib` on iOS (Metal adds `70.6–72.5 MiB` even at `n_gpu_layers = 0` **[verified, M-2026-11-24]**). Rust iOS embedded profile (`std::alloc::System`, zero `tokio`/`rayon`/`jemalloc`/`mimalloc`, zero JSON DOM, `deny(unwrap/expect/panic)` + `try_reserve`), gated by physical `floor-ipad` spike `ENG-01` (`delta_peak_mib <= +2.0 MiB` pre-dedup; target `<= 0 MiB` with Single Vocab Ownership). Total handler dirty footprint `<= 124 MiB` (`< 115 MiB` real-load gate `078p`; `68.9%` of measured `180.00 MiB` Jetsam limit **[verified, M-2026-11-11, ADR-0072]**), leaving governor headroom (`>= 34 MiB` / `>= 20 MiB` **[design choice]**) | Built via declarative `engine-build-config.yaml` (`BUILD-01`): `backend-ggml-metal` (`GGML_METAL=ON`, all layers on GPU in persistent XPC service, `<= 730 MiB` cap, bounded Metal residency for 8 GB Macs) plus `macos-cpu-ref` CPU reference; non-Apple targets (`windows-cuda`, `linux-cuda`) compile `backend-ggml-cuda` + `backend-ggml-cpu` via multi-OS CI matrix (`ADR-0074`) | `cargo xtask check-config` & `verify-artifact` (`BUILD-01`), `ENG-01`, `OnDeviceQualificationProbe` (`BYOM-03`), `PERF-01`, `PERF-03`, `PERF-08`, `PERF-11` |
| 4 | **Single-sequence decode, context (`n_ctx`), independent tokenizer & Single Vocab Ownership** | `sequences_per_decode = 1`, `n_outputs_max >= n_seq_max`, bounded `n_ubatch`. Context fit: `rendered template + filter + prefill <= n_ctx - 600` (`min_post_token_allowance >= 600` active-tokenizer tokens over `storage_char_limit: 1,200` / `item_text_byte_cap: 2,400 B`). Independent Rust tokenizer (`tok-bpe-bytelevel`, `tok-unigram-spm`, `tok-wordpiece`) enforces **Single Vocab Ownership** (`mmap` binary index, backend skips duplicate `llama_vocab` allocation so `14.02 MiB` `pico-t` / `68.7 MiB` `pico` RAM is never doubled **[verified, M-2026-11-24]**) and passes **3-tier deterministic model-tokenizer verification** (`TOK-02`: Tier 1 structural/embedding-shape/pre-tokenizer/single-token codes; Tier 2 canonical SHA-256 binding; Tier 3 golden-vector + semantic sanity probe) | Same single-sequence decode, `n_ctx - 600` context-fit invariants (`PromptFitPort`), Single Vocab Ownership, and 3-tier deterministic tokenizer compatibility checks (`TOK-01`, `TOK-02`, `ADR-0074`). Supported scripts/languages declared explicitly in bundle manifest | `unpolar-tokenizer` + `unpolar-admission`, `PromptFitPort`, `TOK-01`, `TOK-02`, `BUDGET-04` |
| 5 | **Declarative decision semantics & numerical validity** | Zero free-text generation and zero baked-in questions or category heads (`DEC-02`). Must conform to a **declarative decision protocol** (`basal-format-2` or a generalized R2 declarative prompt + single-token option-logit adapter) producing a finite probability vector over 2–5 user answers summing to `1.0` (zero `NaN`/`Inf`; `MODEL-05`). Optional temperature calibration (`T = 1.0` + *Uncalibrated* warning if absent) | Identical declarative decision protocol, numerical invariants, and calibration semantics across platforms | `DecisionContract` + `ModelAdmission` + probe fixture suite (`BYOM-02`/`BYOM-03`), `DEC-01`, `DEC-02`, `MODEL-05` |
| 6 | **Latency, cold load, state reuse & clean unload** | Per-item p95 `<= 5,000 ms` at up to 3 questions; cold load `< 15,000 ms`; declared state-reuse capability (`sequence_copy` / KV prefix reuse / none); clean context unload `<= 20 MB` post-free fragmentation **[design choice, ADR-0064]** vs `5.70 MiB` / `5.98 MB` baseline **[verified, M-2026-12-09]** | Per-item p95 `<= 5,000 ms` at up to 9 questions; cold load `< 15,000 ms` (including first-run Metal shader compile); clean unload and fail-open governor compliance | `OnDeviceQualificationProbe`, `PERF-02`, `PERF-10` |
| 7 | **Determinism, integrity & pure-core isolation** | Same-device repeatability status measured against [section 35](https://github.com/bajor/unpolar-architecture/blob/main/docs/35-deterministic-inference.md) (`DEC-03`). SHA-256 digest validation, bounded archive extraction, and pure `DecisionContract` / `ModelAdmission` modules (`PURE-01`: zero IO, clocks, randomness, or `llama` imports) | Same determinism reporting, digest/archive bounds, and `PURE-01` pure-core separation | `PURE-01`, `MODEL-03`, `MODEL-06`, `DEC-03`, `SEC-02` |

## 3. Required R2 engine architecture adaptations (to design in `BYOM-01`)

Adapting `unpolar-inference` from R1 (`basal`-only) to R2 (multi-model BYOM)
requires designing the following changes before writing R2 code:

```text
Legend: --> data/control flow; [ ] pure module (PURE-01); ( ) effectful module.

[cargo xtask + engine-build-config.yaml] (BUILD-01 pre/post-build checks)
       |
       v
[unpolar-admission] <-- contract/ v2+ (GGUF arch/quant/op allowlist + TOK-02)
       |
       v  (StaticAdmissionValidator — zero weight allocation)
[unpolar-core + unpolar-tokenizer] <-- Declarative DecisionAdapter + Single Vocab
       |                               Ownership (tok-bpe / unigram / wordpiece)
       v  (unpolar-ffi C ABI -> thin Swift DecisionKit on Apple / .dll / .so)
(Pluggable Backend Adapters — compile-time Cargo features, zero custom kernels)
  - backend-ggml-cpu      (iOS .appex Accelerate, macOS CPU ref, Win/Linux CPU)
  - backend-ggml-metal    (macOS XPC service only; forbidden on iOS)
  - backend-ggml-cuda     (Windows / Linux GPU)
  - backend-coreml-ane    (R2 ANE-01 MLState slot)
  - backend-custom-pico   (optional ONLY if Gate G1 O09 adopts Branch B)
       |
       +--> (decisions qualify <bundle>)   offline host CLI (macOS/Linux/Win)
       +--> (OnDeviceQualificationProbe)   crash-safe on-device probe
                                           -> QualificationVerdict
```

Key engine design invariants to preserve during adaptation:

- **`DecisionContract` and `ModelAdmission` remain 100% pure (`PURE-01`):**
  static GGUF header metadata parsing, capability-matrix checks, prompt
  rendering, and option-probability post-processing stay deterministic pure
  Swift with zero IO, clocks, randomness, or `llama` imports.
- **Zero consumer coupling (`ADR-0052`, `OSS-01`):** `unpolar-inference` never
  imports or depends on any host application or training repository.
- **No quality gating in the inference engine (`MEAS-02`):** this repository
  verifies whether a model can safely, deterministically, and validly run on
  device under the decision contract — never whether a user's model is "good".
- **Offline CLI never replaces on-device qualification:** `decisions qualify`
  gives model authors fast static/host feedback, but only on-device probing in
  `DecisionKit` can admit a model for activation.

## 4. Open engine design questions blocking R2 implementation (`BYOM-01`)

No R2 engine implementation card (`BYOM-02`..`BYOM-05`) may start until the
owner approves concrete answers to all items below (paired with
`unpolar-architecture` section 36.4):

1. **Decoupling `DecisionEngine` from `BasalRuntime` format-2:** exact Swift
   protocol boundaries between `DecisionContract`, `BasalRuntime` (kept as a
   first-class adapter for `basal-format-2`), and the generalized declarative
   `DecisionAdapter` for non-basal GGUF models (chat template, prompt-injection
   neutralization, 2–5 single-token option codes, logit-to-probability readout,
   optional temperature calibration).
2. **Machine-readable engine capability matrix in `contract/`:** exact schema
   declaring allowed GGUF architectures, GGML operators, and quantization types
   verified to load with `mmap` + `use_extra_bufts = false` + no `mlock` for
   both iOS Accelerate BLAS and macOS Metal, and how the matrix updates on
   `llama.cpp` bumps.
3. **`contract/VERSION` v2+ MAJOR bump and backward compatibility:** exact
   versioning rules so R1 `basal` bundles and R2 general custom bundles coexist
   cleanly without breaking R1 tests or `DEC-01` goldens.
4. **Custom-model `PreparationStamp` semantics:** how `ModelPreparation`
   records qualification/preparation state for user-imported bundles while
   keeping the 5-field `PreparationStamp` invariant (`MODEL-03`, no OS build or
   app build number).
5. **Admitted R2 runtime scope:** whether R2 BYOM ships strictly on the bundled
   `llama.cpp` GGUF backend or also specifies a bundled Core ML adapter behind
   `DecisionEngine` (with its own envelope, engine ledger, and device checks).
6. **State-reuse heterogeneity and latency policy:** exact handling in
   `DecisionEngine` and `OnDeviceQualificationProbe` for architectures without
   `llama_memory_seq_cp` (pure attention vs hybrid SSM/recurrent), hard-reject
   vs user-acknowledged warning thresholds, and iOS app-vs-extension memory
   parity (`probe_in_progress` Jetsam-crash marker).
7. **Determinism reporting (`DEC-03`):** exact probe verdict semantics when a
   user-imported non-basal model exhibits minor cross-run drift (hard reject vs
   `AdmittedWithWarnings` with an explicit UI badge).

8. **Modular Rust workspace, Single Vocab Ownership, `BUILD-01` configurator &
   `ENG-01` iOS spike (`ADR-0074`):** exact crate boundaries (`unpolar-core`,
   `unpolar-admission`, `unpolar-tokenizer`, `unpolar-ffi`, `backend-ggml-cpu`,
   `backend-ggml-metal`, `backend-ggml-cuda`, `backend-coreml-ane`), exact
   `skip_vocab` / `mmap`-binary Single Vocab Ownership interface preventing
   double vocabulary RAM on iOS, exact 3-tier `TOK-02` failure codes, exact
   `cargo xtask` `BUILD-01` pre-/post-build verification checks, and owner
   sign-off on the physical `floor-ipad` `ENG-01` memory spike before `ENG-02`.

## 5. Prerequisite exit criteria (`BYOM-01`)

This prerequisite closes only when:

1. All eight open questions in section 4 have owner-approved designs recorded
   both here and in `unpolar-architecture` (`docs/36`, `ADR-0074`, and
   `docs/specs/`), and `ENG-01` passes on physical `floor-ipad` before `ENG-02`
   begins.
2. Every failure code and seeded negative fixture across all seven requirement
   rows in section 2 plus `TOK-02` and `BUILD-01` is specified for `ENG-02..04`,
   `BYOM-02` (static validator + CLI), and `BYOM-03` (on-device probe).
3. Existing R1 `basal` contracts, `PURE-01`, `PERF-08`, and `OSS-01` invariants
   remain completely intact.
