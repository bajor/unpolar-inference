---
type: Engine Decision Log
status: Draft — R2; the owner approves it in card PE-01 of unpolar-architecture
---
# Engine decisions and open questions (R2)

Every design decision of the portable Rust engine, in one place. The design
that follows from them is in [`design.md`](design.md). The project-level
decision that the engine exists is
[ADR-0073](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0073-r2-portable-rust-decision-engine.md),
owner approval of engine changes is
[ADR-0074](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0074-owner-approval-of-decisions-engine-changes-and-releases.md),
and the decision that R2 ships before the June 2027 talk with this engine
as the only one is
[ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md), all in `unpolar-architecture`.

Each entry states its source: **[user requirement]** with its date, or
**[design choice]**, which the owner confirms or changes in PE-01. A new
decision gets the next number; a reversed one stays, marked superseded,
with a link to the entry that replaces it.

## Decisions

### ED-01. R1 is unchanged

**[user requirement, 2026-12-16 UTC; amended 2026-12-17 by ED-21]** R1's
engine is llama.cpp `b12110` behind `BasalRuntime`. No Rust crate, Cargo
manifest or Rust toolchain file enters this repository before card PE-02.
R2, with this engine, ships after R1 and before the June 2027 talk, and the
talk shows this engine ([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)).
*Rejected on 2026-12-16, adopted on 2026-12-17:* Rust before the talk. B0,
measured on llama.cpp, stays the start of section 34's trajectory.

### ED-02. A portable Rust engine in this repository from R2

**[user requirement, 2026-12-16 UTC; layout: design choice]** The engine
becomes a Rust library in the workspace `engine/` of this repository,
beside DecisionKit. The repository stays one release unit (REL-02).
*Rejected:* C, C++, Zig, Swift, OCaml or Haskell ([design §2](design.md#2-why-rust));
a separate `unpolar-engine` repository, which would need a second pin and
a second release chain for a contract and an engine that release together;
making only llama.cpp's build portable, because the owner chose an engine
whose types, limits and readout the project owns.

### ED-03. A decision-model engine only: no sampler and no generation

**[design choice, 2026-12-16; made a requirement by the owner, 2026-12-17
UTC]** The engine runs decision models and nothing else. Its workload is
one prefill of an item's state, a copy per question and a read of the
option codes' probabilities. It has no sampler, no generation loop, no
chat API and no embedding service, and it never will: a request to
generate text is outside the engine, not a missing feature. Two contracts
hold this: the closed operation vocabulary has no sampling operation, and
the host contract has no call that generates (PEG-04). This keeps the
engine small enough to verify ([design §1](design.md#1-scope)).

### ED-04. Crate tiers: a pure core and an imperative shell

**[design choice]** `profile`, `decision-contract`, `backend-contract`
and `core` are pure and forbid unsafe code; the backend crates (`cpu`,
`metal`, later others) are mechanisms; `host` is the shell; `ffi` is the
only C ABI ([design §3](design.md#3-repository-layout), ED-19).

### ED-05. One forward pass, three interpreters

**[design choice]** A family's forward pass is written once, generic over
the op vocabulary `Ops`, and runs on `CpuRef` (the oracle), `StaticPlanner`
(the predicted memory ledger) and `PlanBuilder`, which records the plan the
production backends compile
([design §4](design.md#4-type-level-design)). *Trade-off:* more abstract
code; a backend cannot shortcut the graph. *Gain:* a differential-test
oracle, a memory prediction and the backends' input from the same
definition. *Amended 2026-12-16 by ED-19:* the native backends no longer
implement the op trait as the third interpreter; they compile the recorded
plan.

### ED-06. Target profiles that only narrow

**[design choice]** A profile is the meet of six layers (engine, OS
family, OS version, host, device class, product); caps take the minimum,
allowed sets the intersection, forbidden sets the union. The R1 profile
names `ios-decision` and `macos-decision` and their values are kept
([design §5](design.md#5-target-profiles)). *Rejected:* layers that may
widen, because REQ-USER-MODELS allows no producer, fork or report to widen
admission.

### ED-07. One binary per build target

**[design choice]** A build target is a Rust triple, a minimum OS and the
linked backends; every newer OS version runs the same binary, and CPU
features are chosen at run time ([design §6](design.md#6-one-binary-per-build-target)).
*Rejected:* a binary per OS version or per chip generation, which
multiplies builds, digests and CI jobs without a link-time reason.

### ED-08. Metal only on macOS

**[design choice, from PERF-08]** iOS builds link no Metal: linking it
charged 74 to 76 MB of the 130 MB handler cap. macOS has a Metal backend,
because R1 already runs on the Mac GPU and ED-14 forbids a regression
([design §6](design.md#why-metal-is-macos-only)).

### ED-09. Admission is a pure function over data

**[design choice]** `admit(model manifest, capability manifest, target
profile)` predicts the memory ledger and refuses before any weight is read;
the device probe of BYOM-03 measures and decides. Architecture families
are a closed `enum`; adding one is an engine release
([design §7](design.md#7-which-models-the-engine-admits)). *Rejected:*
loading model-specific code at run time, because a model must stay data
(App Review 2.5.2).

### ED-10. A coarse C ABI; Swift is the only binding in R2

**[design choice]** About six calls: open, prefill, read probabilities,
cancel, close, statistics. Rust hosts use the crates directly
([design §8](design.md#8-bindings-and-hosts)). *Rejected:* a tensor-level
API, which would copy the model graph into every binding.

### ED-11. WebExtensions first

**[user requirement, 2026-12-16 UTC]** Every browser-facing part assumes
the WebExtensions API that Chrome, Edge, Firefox and Safari share. The
engine has one versioned host message schema under `contract/engine/` that
every host uses ([design §1](design.md#1-scope), [§8](design.md#8-bindings-and-hosts)).
*Rejected:* an engine API per host, which would need a new API and new
parity tests for every browser.

### ED-12. The decision contract is one versioned module apart from the engine

**[user requirement, 2026-12-16 UTC, answer to Q1]** The crate
`decision-contract` holds the decision contract and the model admission
rules, versioned by `contract/VERSION` and depending on no engine crate.
The Swift `DecisionContract` and `ModelAdmission` become facades over it
with their public API unchanged (PE-15). *Reading recorded:* "one versioned
module" was read as one implementation for every platform, so a Rust
crate; the owner may correct it in PE-01.

### ED-13. One card per guardrail, before any engine code

**[user requirement, 2026-12-16 UTC]** Each rule of
[design §9](design.md#9-guardrails-for-ai-agents) is its own card
(PEG-01 to PEG-10 and PE-12), proven by a seeded violation, and the first
implementation cards depend on all of them. The `verify-engine-guardrails`
skill catches a weakened guardrail before every push and in the merge
workflow (ENG-02). *Rejected:* all guardrails in one card, where no single
rule can be shown to catch its own violation.

### ED-14. No performance regression, and an entry for every merge

**[user requirement, 2026-12-16 UTC]** Every required configuration has
performance tests that pass before the merge; no metric gets worse than the
merge base by more than its measured noise band, not even to add a model, a
target or a feature (ENG-03, PEG-10). Every merge to `main` leaves one entry
in `github.com/bajor/unpolar-performance` (PE-12). *Rejected:* a fixed
percentage tolerance (a number without a record, BUDGET-03) and measuring
only after the merge.

### ED-15. A skill that answers "will this model run?"

**[user requirement, 2026-12-16 UTC]** A skill runs `admit` for a GGUF
file and a profile and prints the plan or the refusal with its rule and
number; the repository's README names it (PE-14).

### ED-16. The owner approves every engine PR and every version

**[user requirement, 2026-12-16 UTC]** `engine/**` and `contract/**` are
protected paths, and every publishing job waits on Environment
`release-approval` (POL-02, REL-03, PEG-01; ADR-0074).

### ED-17. Replace llama.cpp step by step

**Superseded on 2026-12-17 by
[ED-21](#ed-21-one-engine-core-llamacpp-removed-in-one-step).**
**[design choice]** Both runtimes sit behind `DecisionEngine`; the
contract's `runtime` field chooses one per profile, and the owner switches
each default after qualification (PE-11). Gate G1 is unchanged and its
results are this track's baseline ([design §11](design.md#11-migration-from-llamacpp)).
*Rejected:* replacing llama.cpp at once, which loses the MODEL-05 reference
and the per-profile switch.

### ED-18. This directory is the single source of truth

**[user requirement, 2026-12-16 UTC]** The engine's design, decisions and
diagrams live only in `docs/engine/` of this repository. An engine change
updates them in the same pull request (ENG-04); `unpolar-architecture` links
here and pins the commit it was checked against
([design §14](design.md#14-keeping-this-document-the-single-source-of-truth)).
*Rejected:* keeping the design in `unpolar-architecture` with a copy here,
because two copies drift at the first change.

### ED-19. Compute backends behind one contract

**[user requirement, 2026-12-16 UTC; the shape of the contract: design
choice]** Every compute API (the CPU, Metal, later Vulkan, CUDA, Direct3D
12 and WebGPU) is its own backend crate under `engine/crates/backends/`,
with its kernels beside it, implementing the one contract of the crate
`backend-contract`. A backend compiles the whole recorded plan once per
model and runs it per item, or refuses it with a typed error; nothing
splits a plan between devices. Every backend passes the same conformance
kit against `CpuRef`, with tolerances the contract fixes in advance. Only
`backend-registry` names concrete backends, so adding one touches neither
`core` nor any other backend ([backends](backends.md)). *Rejected:* one
trait method per operation, which blocks fusion, memory planning and
batched GPU submission (crabml); a scheduler that splits plans between
backends, which falls back to the CPU silently (llama.cpp's scheduler, as
the chatllm.cpp analysis reads it); backends loaded at run time (design §9
rule 7).

### ED-20. Thin platform layers behind one host contract

**[user requirement, 2026-12-16 UTC; the rules: design choice]** Every
platform reaches the engine through its own thin layer: Apple through
DecisionKit's `RustRuntime` over the C ABI of `ffi`, and later desktop
browsers through a native messaging executable, Android through Kotlin
over JNI, and extensions without a native host through WebAssembly. Each
adapter crate depends only on `host`, no engine crate depends on an
adapter, every rule every platform needs lives once in Rust, and every
layer replays the same host conformance fixtures. Only the Apple layer is
built in R2; the others have a place in the tree and no directory
([platforms](platforms.md)). *Rejected:* an engine API per host (ED-11);
decision logic in each platform's language; placeholder crates for
outline platforms; moving DecisionKit out of the repository root, which
would break its URL pin.

### ED-21. One engine core; llama.cpp removed in one step

**[user requirement, 2026-12-17 UTC]** One engine core sits under the
kernels: the Rust engine. No second engine runs beside llama.cpp, and no
profile chooses between them. One change, card PE-11, removes llama.cpp,
`BasalRuntime`, their XCFrameworks and the profile's engine choice once the
Rust engine qualifies on `floor-mobile` and `floor-mac`; DecisionKit is
then a facade over `RustRuntime` alone. Before that change, fixtures
recorded from llama.cpp `b12110` on each floor device, with their build
digests, are frozen in `contract/engine/fixtures/` as MODEL-05's reference;
after it, the engine is compared with those fixtures and with `CpuRef`
([design §11](design.md#11-migration-from-llamacpp),
[ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)).
*Rejected:* ED-17's step-by-step switch, which keeps two engines to build,
test and ship; its reason, a reference for MODEL-05, survives as frozen
fixtures.

### ED-22. Metal kernels start from existing open-source kernels

**[user requirement, 2026-12-17 UTC; the sources: design choice]** The
owner asked whether the `metal` backend can start from llama.cpp's Metal
kernels and, if it can, to keep that. It can: the backend's kernels are
native MSL that start from the sources of
[backends §10](backends.md#10-where-the-metal-kernels-start), each file
keeping its upstream path, version and licence notice. *Rejected:* writing
every kernel from nothing, which costs weeks for kernels that already
exist under MIT; `wgpu` with WGSL for macOS (Q3), which loses Apple's
matrix instructions; any source without a licence file.

### ED-23. Optimize for whole plans

**[user requirement, 2026-12-17 UTC]** A GPU is fast only when many
kernels go in one batch of work and pipelines are built once; the owner
asked to optimize for exactly that. Every backend compiles the plan into
as few command batches as its API allows, fuses neighbouring operations
the plan marks as fusable, plans all intermediate memory once at compile
and builds every pipeline at compile. The counts that show it are
measured on every run of the conformance kit and published with each
merge: command batches per item, dispatches per item, and pipelines
created after warm-up, which must be zero
([backends §11](backends.md#11-optimizing-for-whole-plans)).

## Open questions

PE-01 records the owner's answer to each in this table. A proposed default
is a **[design choice]**, not a decision.
**[user requirement, 2026-12-17 UTC]** A question still open after the
owner's review is parked on the card it blocks in `unpolar-architecture`;
card PE-01 lists them all, and that card's step waits for the answer here.

| # | Question | Proposed default or answer |
|---|---|---|
| Q1 | Do `DecisionContract` and `ModelAdmission` move to Rust, or stay in Swift? | **Answered 2026-12-16:** apart from the engine, in one versioned module (ED-12) |
| Q2 | Binding generator: uniffi, or `cbindgen` with a hand-written Swift wrapper? | `cbindgen` ([design §8](design.md#binding-generator)) |
| Q3 | macOS GPU: native MSL kernels, or `wgpu` with WGSL? | **Answered 2026-12-17:** native MSL, starting from existing open-source kernels (ED-22) |
| Q4 | Weight formats: GGUF only, or also safetensors? | GGUF only, as in R1 |
| Q5 | Is the product layer of a profile a pinned copy here, or composed in the product? | Composed in the product; this repository holds engine-owned layers only |
| Q6 | May a minimal Metal path on iOS be measured? The 74 to 76 MB charge was measured with llama.cpp's Metal backend ([M-2026-11-24](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-24-decision-runtime-spike/index.md)) | No; PERF-08 stays until a measurement and the owner change it |
| Q7 | If G1 chooses Branch B, is its prototype in C or in Rust? | **Answered 2026-12-17:** G1 is decided for this Rust engine; there is no C prototype ([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)) |
| Q8 | Is `core` `no_std` with `alloc`? | `std`; `no_std` only if a target needs it |
| Q9 | Which non-Apple target comes first after R2? | None scheduled |
| Q12 | How wide is each required configuration's noise band for ENG-03? | The run-to-run spread PE-12 measures on each floor device; no number until measured |
| Q13 | May a later target split one plan between two backends (for example an operation a GPU lacks run on the CPU)? | No: a backend runs the whole plan or refuses it ([backends §5](backends.md#5-the-rules-of-the-contract)); revisit only with a measurement that a split beats the CPU backend |
| Q14 | When a second GPU platform arrives, are its kernels written natively for its API, or in one portable kernel language (WGSL through `wgpu`, or Slang) that also covers later APIs? | Decide then, by measuring both against the native backend on that platform's floor device; until then only `metal` exists (Q3) |
| Q15 | On a discrete GPU, may the weights be copied once into the GPU's own memory? The engine layer forbids a weight copy today | Yes, counted in a separate device-memory ledger, with host memory still holding no copy; the owner decides when such a target is chosen |
| Q16 | ED-12 says `decision-contract` depends on no engine crate, but the crate layout draws it depending on `profile`, and `admit` (design §7) runs `StaticPlanner` from `core`. Where do the admission rules and `admit` live? | `decision-contract` holds the rules and depends only on `profile`; `admit` lives in `core` and applies them |
| Q17 | ADR-0072's card ANE-01 puts a Core ML / Apple Neural Engine fallback behind `DecisionEngine`. Core ML runs a whole compiled model, so it cannot be a backend of this contract and would be a second engine core, which ED-21 rules out. Keep ANE-01 as a measurement only, add it as a separate admission route, or withdraw it? | A measurement only, shipped by nothing, until the owner decides ([backends §2](backends.md#npu-the-neural-engine)) |
| Q18 | Split MODEL-05 into two measured budgets: the backend against the reference on the same device, and one device against another? One bound of 0.01 serves both today, and the Mac-to-iPad difference uses 97% of it (9.675e-03, M-2026-11-26) | Yes, each budget from its own measurement, decided before the first GPU backend's tolerances (PE-16) |
