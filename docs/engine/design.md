---
type: Engine Design
status: Draft — R2; the owner approves it in card PE-01 of unpolar-architecture
---
# The portable Rust decision engine: design (R2)

**[user requirement, 2026-12-15 and 2026-12-16 UTC; design choice where
marked]** From R2 the decision engine in this repository becomes a library
written in Rust. It is one engine, configured by a *target profile* that
states the limits of one operating system, browser host and device class,
and its optimizations are chosen inside those limits. R2 ships it only for
Safari on macOS and on iOS/iPadOS. Android, Windows, Linux and other
browsers are designed for, not built.

This document and the rest of [`docs/engine/`](README.md) are the single
source of truth for the engine's design (§14). The decisions and the open
questions are in [`decisions.md`](decisions.md). Nothing here changes R1:
R1's engine is llama.cpp `b12110` behind `BasalRuntime`, and no Rust
enters this repository before card PE-02
([ADR-0055](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0055-inference-only-until-dss-2027.md)).
**[user requirement, 2026-12-17 UTC]** R2 ships after R1 and before the
June 2027 talk, whose subject is this engine; the engine replaces
llama.cpp in one step and is the one engine core (ED-21), and it runs
decision models only (ED-03)
([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)).

## 1. Scope

| Topic | R1 | R2 (before the June 2027 talk) |
|---|---|---|
| Engine | `BasalRuntime` in Swift over llama.cpp `b12110` ([section 30.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/30-inference-placement.md#302-shared-design)) | The Rust engine behind the same `DecisionEngine` protocol, the only engine; PE-11 removes llama.cpp in one step, and fixtures recorded from it stay as MODEL-05's reference (ED-21) |
| The library | DecisionKit, Swift, Apple only | The Rust engine with one C ABI; DecisionKit becomes its Swift facade |
| Shipped targets | Safari on macOS and iOS/iPadOS | The same; no new platform ships in R2 |
| Optimization | B0 and the profile of llama.cpp (section 34, O01 to O04) | The [section 34](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md) program on the Rust engine, the talk's subject; kernels per build target, chosen by profile and by CPU features at run time; whole plans per backend (ED-23) |

**[design choice]** Every limit of
[section 34.1](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md#341-the-workload-and-the-limits)
holds for the Rust engine unless the owner changes it.

What stays platform-specific: the app, the Safari extension, the site
plugins, consent, settings and presentation. They integrate a browser and
an operating system; they do not infer. Porting them is a product decision
for a later release **[design choice]**.

**WebExtensions first [user requirement, 2026-12-16 UTC].** Every
browser-facing part assumes the standard WebExtensions API, the extension
API that Chrome, Edge, Firefox and Safari share. R1's extension already is
one: Manifest V3, a nonpersistent background script and
`browser.runtime.sendNativeMessage`
([architecture section 6](https://github.com/bajor/unpolar-architecture/blob/main/docs/06-plugin-architecture.md#official-platform-constraints))
**[verified in unpolar-architecture]**. So:

1. The engine's requests and results have one host message schema, used
   by every WebExtensions host (§8; ENG-01).
2. The extension reaches Safari-only APIs from one adapter, so another
   browser replaces that adapter, not the extension **[guidance until a
   product card adds a check]**.
3. A new browser needs a host adapter and its layers (§10), never a
   second engine API.

Shipping another browser stays the owner's decision; designing for it is
the default.

What the engine is not: a general language-model runtime. unpolar's work
is one batch-1 prefill of an item's state, a copy of that state per
question, and a read of the option codes' logits. Nothing is generated
([section 34.1](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md#341-the-workload-and-the-limits)).
The engine has no sampler, no chat loop and no generation API
**[design choice]**. This keeps its surface small enough to verify.

## 2. Why Rust

The owner chose Rust on 2026-12-16 **[user requirement]**, after asking
for a low-level language, functional where possible, with a rich type
system. The table records why it fits this engine **[design choice; each
row is an assumption until PE-01 confirms it on the targets]**.

| Need | Rust | Alternatives weighed |
|---|---|---|
| No garbage collector, a predictable peak (130 MB iOS handler cap) | Ownership and explicit allocation | OCaml, Haskell: a collector and a runtime inside the handler's budget |
| Sum types, exhaustive matching, traits with associated types | `enum`, `match`, traits, const generics | C, Zig: no checked sum types; C++: `std::variant` matching is not checked for exhaustiveness |
| Memory safety where model files are untrusted input (BYOM) | Safe by default; `unsafe` confined to marked blocks | C, C++: any line can corrupt memory |
| One code base for iOS, macOS, Android, Windows, Linux and WebAssembly | A compiler target for each; a C ABI out | Swift: Android and Windows are not its first platforms **[assumption]**; Mojo: a young toolchain **[assumption]** |
| Checks an agent cannot skip | Clippy, Miri, Kani, cargo-fuzz, proptest, cargo-mutants, cargo-deny | Similar tools exist for C and C++, but the compiler does not enforce the same rules |

GPU kernels are not Rust: Metal kernels are MSL, and later backends use
their own kernel language (§12, [backends](backends.md#2-backends-and-where-they-run)).

## 3. Repository layout

**[design choice]** The Rust workspace lives in `engine/` of
`github.com/bajor/unpolar-inference`, beside DecisionKit, `contract/`,
`decisions` and `bench/`
([ADR-0037](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0037-inference-repository.md)). The repository stays one
release unit (REL-02).

**[user requirement, 2026-12-16 UTC]** The repository is split into
modules: the engine in the middle, one crate per compute backend below it
([`backends.md`](backends.md)) and one thin layer per platform above it
([`platforms.md`](platforms.md)), each behind one contract. Only the
`cpu` and `metal` backends and the Apple platform layer are built in R2;
the others have a place in the tree and no directory until their first
card:

```text
unpolar-inference/
  Package.swift             DecisionKit: the Apple platform layer (SwiftPM needs the root)
  Sources/
    DecisionContract/ ...   R1 Swift targets; facades over decision-contract (PE-15)
    BasalRuntime/           R1: the llama.cpp engine; PE-11 removes it
    RustRuntime/            R2: the Apple layer's Swift side, over the C ABI
  contract/engine/          target layers, capability manifests, host message schema,
                            host conformance fixtures
  engine/                   the Rust workspace
    crates/
      profile/              pure: layers and the meet
      decision-contract/    pure: the decision contract and admission rules
      backend-contract/     pure: the contract every backend implements
      core/                 pure: forward passes, CpuRef, StaticPlanner, PlanBuilder
      host/                 the host contract: the engine's one entry
      backend-registry/     the only crate that names concrete backends
      backend-conformance/  tests every backend passes
      host-conformance/     fixtures every platform layer replays
      backends/
        cpu/  metal/        R2
        vulkan/ cuda/ d3d12/ webgpu/      outline: no directory yet
      adapters/
        ffi/                R2: the C ABI, the Apple layer's Rust side
        native-messaging/ android-jni/ wasm/   outline: no directory yet
  platforms/                host-language code that is neither Swift nor Rust
    android/                outline: no directory yet
```

![Engine crates and their dependencies](diagrams/crate-layout.svg)

*Engine crates and their dependencies.*

Engine-owned contract files (target layers, generated capability
manifests and the host message schema) live under `contract/engine/`,
beside the R1 contract files, and the Swift adapter lives in
`Sources/RustRuntime/` **[design choice]**.

1. `profile`, `decision-contract`, `backend-contract` and `core` are pure:
   `#![forbid(unsafe_code)]`, and no file,
   network, clock, thread or randomness API. They compile for every target
   the engine names, including `wasm32-unknown-unknown` (PE-13). They are
   the functional core; everything that touches the OS is the shell.
2. **[user requirement, 2026-12-16 UTC]** Each compute backend (CPU,
   Metal, later Vulkan, CUDA, Direct3D 12, WebGPU) is its own crate under
   `engine/crates/backends/`, with its kernels beside its Rust code, and
   implements the one contract of `backend-contract`. `core` never depends
   on a backend, a backend depends on nothing else of the engine, and only
   `backend-registry` names concrete backends. A backend never reads a
   profile file; it receives a recorded plan and the limits that apply to
   it. The contract, its rules and how to add a backend are in
   [`backends.md`](backends.md).
3. **[user requirement, 2026-12-16 UTC]** Each platform's thin layer is
   its own module behind one host contract ([`platforms.md`](platforms.md)).
   An adapter under `engine/crates/adapters/` depends only on `host`, and
   no engine crate depends on an adapter. `ffi` is the only crate that
   exports a C ABI, the Rust side of the Apple layer; a host written in
   Rust uses `host` directly (§8).
4. A new architecture family, quantization or backend is a reviewed engine
   change, never a configuration value (§7).
5. **[user requirement, 2026-12-16 UTC, Q1]** The decision contract and
   model admission stay apart from the engine itself, in one versioned
   module: the crate `decision-contract` depends on no engine crate, and
   `DecisionContract` and `ModelAdmission` in Swift become facades over it
   with their public API unchanged (PE-15).

## 4. Type-level design

**[design choice; the sketches are illustrative, not normative]** The
engine uses the type system so that a wrong combination fails to compile.
The owner's list of Rust features, mapped to this workload:

| Feature | Use in the engine |
|---|---|
| Sealed traits and marker types | Closed sets of element types (`F32`, `F16`, `Q8` for GGUF `Q8_0`, later more) and memory spaces (`Host`, `Mapped`, `GpuShared`, `GpuPrivate`); no other crate can add one |
| Typestate | `Session<Empty>` to `Session<StateReady>` (the item's state prefilled) to one read per question; a GPU pass `Recording` to `Committed` |
| Newtypes, `NonZeroUsize` | `TokenId`, `LayerIdx`, `ByteOffset`, `ElemCount`, `Stride`; units never mix |
| Const generics, `const` assertions, `offset_of!` | Quantization block sizes; a compile-time proof that a Rust argument struct and its MSL twin share one layout |
| Branded lifetimes | Scratch tensors tied to one forward pass cannot escape it |
| Move semantics | A committed pass or a closed model handle cannot be used again |
| `bytemuck` or `zerocopy` with `#[repr(C)]` | Mapped GGUF headers read without `transmute` |
| `Infallible` | The reference interpreter cannot fail; native backends return their own error |
| Checked arithmetic, drop guards | Header math from untrusted files never overflows; scratch and state are released on every early return |

The workload changes three points of the owner's draft:

1. **No decode loop and no sampler.** The draft's `Session<NeedPrefill>`
   to `Session<Decoding>` and its sampling pipeline become a state prefill
   and a read of option-code logits (§1).
2. **Metal is macOS-only in R2.** iOS builds link no Metal (PERF-08,
   [section 30.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/30-inference-placement.md#302-shared-design)). GPU
   tensors on iOS stay out until a measurement and the owner allow them
   ([decisions](decisions.md#open-questions), Q6).
3. **Memory-space names are backend-neutral**, so a later Android or
   Windows GPU backend reuses the same type axes.

```rust
pub trait Ops {
    type Tensor<D: DType>;
    type Error;
    fn rms_norm(&mut self, x: &Self::Tensor<F32>, w: &Self::Tensor<F32>)
        -> Result<Self::Tensor<F32>, Self::Error>;
    fn matmul_q8(&mut self, w: &Self::Tensor<Q8>, x: &Self::Tensor<F32>)
        -> Result<Self::Tensor<F32>, Self::Error>;
    // gated_delta_net, attention, rope, ...
}
```

An architecture family's forward pass is written once, generic over
`Ops`, and runs through three interpreters:

| Interpreter | Tensor | Error | Purpose |
|---|---|---|---|
| `CpuRef` | owned `f32` buffers | `Infallible` | The oracle every backend is tested against |
| `StaticPlanner` | symbolic slots with byte sizes | `BudgetExceeded` | Predicts a model's memory ledger on a profile before any weight is read (§7) |
| `PlanBuilder` | slot handles | `Infallible` | Records the `Plan`: every operation with the type, shape and size of its buffers |

The production backends (`cpu`, `metal`, later others) do not implement
`Ops`. Each compiles the recorded plan once per model and runs it per item,
so it can fuse operations, plan its memory and send one batch of GPU work
per call ([backends §4](backends.md#4-how-the-engine-hands-work-to-a-backend);
ED-19).

![One forward pass, three interpreters](diagrams/interpreters.svg)

*One forward pass, three interpreters.*

## 5. Target profiles

**[design choice]** A target profile is the full set of limits the engine
respects on one target. It is data: resolved when the contract is built,
and checked when a model is opened.

It is composed from layers, and each layer may only narrow what the others
allow:

| Layer | Examples | Typical constraints |
|---|---|---|
| Engine defaults | `engine` | Weights mapped read-only, one sequence per prefill, no weight copy |
| OS family | `os/ios`, `os/macos`; later `os/android`, `os/windows` | Backends allowed or forbidden (iOS: no Metal), file mapping rules |
| OS version | `os-version/ios-26.0` | Minimum deployment target, APIs the build may call |
| Host | `host/safari-app-extension`; later `host/native-messaging`, `host/wasm-in-extension` | Process lifetime, static linking, environment variables, helper processes, how the browser reaches the engine |
| Device class | `device/apple-mobile-gaming-tier`, `device/apple-silicon-mac` | Measured kill limit, guaranteed and optional CPU features, GPU, the floor device that measures it |
| Product | `product/unpolar` | Handler peak cap, artifact cap, latency budget, questions per item, determinism policy |

![A target profile is the meet of six layers](diagrams/profile-meet.svg)

*A target profile is the meet of six layers.*

Narrowing is a lattice meet: a cap takes the minimum, an allowed set the
intersection, a forbidden set the union, a required feature the union. The
meet is commutative, associative and idempotent. So the order of the
layers does not matter, and adding a layer never widens admission
(REQ-USER-MODELS: no producer, fork or report widens admission). PE-03
proves these properties with property tests (ENG-01).

```yaml
# Illustrative only. Values stay in contract/profiles.yaml until PE-03.
layers:
  os/ios:
    backends_forbidden: [metal]        # PERF-08: 74-76 MB fixed charge
  host/safari-app-extension:
    linking: static
    environment_variables: forbidden
    helper_processes: forbidden
  device/apple-mobile-gaming-tier:
    floor_device: floor-mobile
    kill_limit: {value: 180 MiB, cites: M-2026-11-11}
    cpu_features_required: [neon]
    cpu_features_optional: [dotprod, i8mm]   # [assumption] until PE-01
  product/unpolar:
    peak_handler_footprint_mb: 130
    model_artifact_mb: 600
    item_latency_p95_ms: 5000
    questions_per_item: 3
profiles:
  ios-decision: [engine, os/ios, os-version/ios-26.0,
                 host/safari-app-extension,
                 device/apple-mobile-gaming-tier, product/unpolar]
```

1. The R1 profile names `ios-decision` and `macos-decision` stay, because
   the product and the training repository read them. PE-03 resolves both
   from layers and must reproduce the current `contract/profiles.yaml`
   values exactly, so the migration changes no number.
2. Every value cites a measurement record or an owner's design choice
   (BUDGET-03). Raising a cap or adding a target is the owner's decision
   and a contract change (MODEL-08).
3. The product layer holds caps the product owns
   ([section 29.3](https://github.com/bajor/unpolar-architecture/blob/main/docs/29-device-performance.md#293-budgets-and-hard-caps),
   [ADR-0037](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0037-inference-repository.md) decision 6). Where it is
   stored is open ([decisions](decisions.md#open-questions), Q5).

### Budgets the engine inherits

The R1 budgets hold for the Rust engine (§1). The pressure is on iOS: the
handler's peak cap is 130 MB, 70% of the 188.74 MB kernel limit, and the
measured peak in a real Safari handler is 113.13 MB, so 16.87 MB of
headroom remain. Past the cap PERF-11 fails the run; at the kernel limit
Jetsam kills the handler and the extension fails open. On macOS the cap is
730 MB, the measured peak 235.8 MB and the headroom 494.2 MB
([M-2026-12-09](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-12-09-review-measurements/index.md), [section 29.3](https://github.com/bajor/unpolar-architecture/blob/main/docs/29-device-performance.md#293-budgets-and-hard-caps)).

![Memory budget of the required configurations](diagrams/memory-budget.svg)

*Memory budget of the required configurations.*

## 6. One binary per build target

**[design choice]** The engine is compiled once per *build target*: a
Rust target triple, a minimum OS version and the backends linked in. Every
OS version above the minimum runs the same binary. Differences inside one
build target are chosen at run time:

- CPU features. Kernels for `dotprod`, `i8mm` or `sme` are compiled in and
  chosen by feature detection, because some admitted devices lack some
  features
  ([section 34.5](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md#345-leads), lead 2).
- GPU capabilities. A backend queries the device (for Metal, its GPU
  family) and refuses to start below the profile's minimum.

A separate binary is needed only when something must be absent at link
time, or the ABI differs:

| Build target | Rust triple | Minimum OS | Linked backends | Package | R2 |
|---|---|---|---|---|---|
| `ios-device` | `aarch64-apple-ios` | 26.0 | cpu | XCFramework slice | Ships |
| `ios-simulator` | `aarch64-apple-ios-sim` | 26.0 | cpu | XCFramework slice | Tests only |
| `macos` | `aarch64-apple-darwin` | 26.0 | cpu, metal | XCFramework slice | Ships |
| `macos-cpu-reference` | `aarch64-apple-darwin` | 26.0 | cpu | Test binary | Reference (PERF-01) |
| `android` | `aarch64-linux-android` | Owner decides | cpu; later vulkan | `.so` in an AAR | Outline |
| `windows` | `x86_64-pc-windows-msvc`, `aarch64-pc-windows-msvc` | Owner decides | cpu; later a GPU backend | Native messaging host `.exe` | Outline |
| `linux` | `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu` | Owner decides | cpu | Native messaging host | Outline |
| `web` | `wasm32-unknown-unknown` | None | WebAssembly SIMD; later WebGPU | `.wasm` inside the extension | Outline |

iOS and macOS are separate builds because iOS must link no Metal
(PERF-08), not because their OS versions differ. The minimum OS 26.0 is
the deployment target of REQ-DEVICE-FLOOR. Each shipped binary's SHA-256
is recorded in its profile, as the llama.cpp slices are today
([section 30.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/30-inference-placement.md#302-shared-design)).

### Why Metal is macOS-only

Metal is Apple's GPU API, as CUDA is NVIDIA's; a *backend* is the part of
the engine that runs its operations on one kind of hardware (`cpu` with
NEON on the CPU cores, `metal` as GPU kernels;
[backends §1](backends.md#1-words)). The owner's first draft ("iOS Inference Engine:
Rust + Metal") ran the model on the iPhone and iPad GPU. PERF-08 forbids
that: linking llama.cpp's Metal backend alone charged the iOS handler 74
to 76 MB ([M-2026-11-24](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-24-decision-runtime-spike/index.md)).
On top of the measured 113.13 MB that is about 187 to 189 MB, 57 to 59 MB
over the 130 MB cap and at the 188.74 MB kernel limit. Whether a smaller
Metal library of this engine would cost less is unmeasured
**[assumption]** ([decisions](decisions.md#open-questions), Q6).

![Linking Metal on iOS would exceed the handler cap](diagrams/metal-on-ios.svg)

*Linking Metal on iOS would exceed the handler cap.*

macOS keeps Metal because its handler has 494.2 MB of headroom and R1
already runs llama.cpp on the Mac GPU with every layer offloaded. A Rust
engine without a Metal backend would be slower on the Mac than R1, which
rule 12 of §9 forbids (card PE-10).

## 7. Which models the engine admits

**[design choice]** "Model-agnostic" means: any model whose architecture
family and operators the engine implements, whose quantization it
supports, whose predicted and measured costs fit the target profile, and
which follows a declarative decision contract
([section 36](https://github.com/bajor/unpolar-architecture/blob/main/docs/36-custom-model-verification-and-import.md)). It does not
mean arbitrary code. A model is data and never executable (App Review
2.5.2,
[section 36.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/36-custom-model-verification-and-import.md#362-hard-qualification-criteria-unpolar-performance-unpolar-inference-unpolar)).

Admission is a pure function of three inputs:

![Model admission is a pure function of three inputs](diagrams/model-admission.svg)

*Model admission is a pure function of three inputs.*

1. **Model manifest.** Read from the GGUF metadata and the release
   manifest: architecture family, layer counts, tensor shapes and
   quantizations, vocabulary size, the context it needs, the decision
   contract and its option codes.
2. **Capability manifest.** Generated by each build from what it compiled:
   the architecture families (a closed `enum`), operators, quantizations
   and linked backends. It is generated, never hand-edited, so it cannot
   claim what the binary lacks.
3. **Target profile.** The resolved limits of §5 and the profile's own
   allow-lists: families, quantizations, and the largest parameter count,
   vocabulary and context.

`admit` runs `StaticPlanner` over the model's graph to predict the memory
ledger (mapped weights, vocabulary, KV cache, recurrent state, scratch,
outputs) and refuses before any weight is read when a prediction exceeds a
cap. A model that passes is then measured by the on-device qualification
probe of
[BYOM-03](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/tasks/BYOM-03-on-device-qualification-probe.md).
The measurement decides; the prediction only refuses early.

Adding a family, for example another transformer layout, is an engine
change: a graph builder, `CpuRef` parity, fixtures and a `contract/VERSION`
raise. It reaches devices only in a new release (REL-02).

**Checking a model before using it [user requirement, 2026-12-16 UTC].**
An agent or a user who wants to know whether a model will run asks the
engine, not a document. The skill of card PE-14 takes a GGUF file and a
profile, runs `admit` with the build's capability manifest, and prints the
admitted plan or the refusal with its rule and number; an optional second
step runs the device probe. The inference repository's README names it.

The seven criteria classes of section 36.2 map onto these inputs: memory
and file size onto the profile and the planner, format and load mode onto
the capability manifest, context and decision semantics onto the model
manifest, and latency and determinism onto the device probe.

## 8. Bindings and hosts

**[design choice; the browser facts are assumptions until PE-01 checks
them]** A host written in another language reaches the engine through
the one C ABI of `ffi`; a host written in Rust, such as a desktop native
messaging host or the WebAssembly build, uses `host` directly. The ABI is
coarse: open a model with a profile, prefill an item's state, read the
option probabilities for one question, cancel, close, and report
statistics. Each host adds a thin platform layer; which layer serves which
host, where it lives and the rules that keep it thin are in
[`platforms.md`](platforms.md). Firefox for Android extensions have no
native messaging **[assumption]**, so an Android browser uses the
WebAssembly layer and an Android app the Kotlin layer.

![Every WebExtensions host speaks one host message schema](diagrams/hosts.svg)

*Every WebExtensions host speaks one host message schema.*

Every host speaks one host message schema: the engine's request and
result types, generated from the Rust types and committed under
`contract/` (PE-09; ENG-01 checks that the two agree). The Safari handler
forwards these messages from `browser.runtime.sendNativeMessage`; a native
messaging host would read the same messages on stdin; the WebAssembly
build would take them as JavaScript objects. This is how the
WebExtensions-first rule of §1 reaches the engine.

So R2 needs one binding, Swift. TypeScript appears only as generated
message types or WebAssembly declarations. Java is not needed, because
Kotlin covers an Android app. C# is not needed, because the Windows host
is a Rust executable.

R1 rejected inference inside the extension's script on iOS
([ADR-0037](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0037-inference-repository.md), rejected alternatives): the
iOS background is not persistent, a script engine keeps the whole model in
its own memory, and the GPU paths were slower than the CPU on the floor
iPad. A `host/wasm-in-extension` layer measures those limits before any
profile uses it.

### The ABI is coarse

An ABI (application binary interface) is the set of C functions and struct
layouts compiled into the library. Swift cannot call Rust directly; both
speak C, so they meet there. The engine exports about six calls: open a
model with a profile, prefill an item's state, read the option
probabilities for one question, cancel, close, report statistics. One item
is one prefill and three reads: four crossings. The rejected alternative,
a tensor-level API, would move the model graph into every binding (Swift,
later Kotlin and TypeScript), each repeating the graph, its parity tests
and its `unsafe` code. The cost of the choice: a host cannot steer single
operations; every new capability goes through Rust and the ABI version.

![A coarse ABI: four calls per item](diagrams/coarse-abi.svg)

*A coarse ABI: four calls per item.*

### Binding generator

Both options come from the owner's draft. `cbindgen` reads the Rust
`extern "C"` functions and writes a C header; a small hand-written Swift
class, `RustRuntime`, calls them, converts data and closes the handle in
`deinit`. uniffi generates idiomatic Swift and Kotlin bindings from
annotated Rust, with less hand-written code and Kotlin for free later, at
the cost of a larger dependency, a generator in the build, a serialization
layer per call **[assumption]** and generated code to review. With about
six functions the hand-written wrapper is small and every `unsafe` line is
visible in review. Proposed: `cbindgen` ([decisions](decisions.md#open-questions), Q2).

### DecisionKit stays the product's API

DecisionKit is the Swift package of this repository that the app and the
Safari handler import ([ADR-0037](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0037-inference-repository.md)):
`DecisionContract`, `ModelAdmission`, the `DecisionEngine` protocol and
`BasalRuntime`, the llama.cpp adapter. In R2 `RustRuntime` calls the Rust
engine through the C ABI, and `DecisionContract` and `ModelAdmission`
become facades over the `decision-contract` crate (PE-15). PE-11 then
removes `BasalRuntime` and llama.cpp in one change, after the owner adopts
the Rust engine on both profiles, and `RustRuntime` is DecisionKit's only
runtime (ED-21). Product code does not change; the product moves its pin.

![DecisionKit stays the product's API; one engine replaces the other behind it](diagrams/decisionkit.svg)

*DecisionKit stays the product's API; one engine replaces the other behind it.*

Kernel languages per backend: [backends §2](backends.md#2-backends-and-where-they-run)
and §12.

## 9. Guardrails for AI agents

**[design choice; rules 9, 11, 12 and 13: user requirement, 2026-12-16
UTC]** Agents write most of this engine, and every engine PR waits for
the owner's approval (rule 13). These rules make a wrong change fail to
build or fail a gate before the owner reads it. Each rule is its own card
(the table after the list), and all of them merge before the first
implementation card. PE-02 writes the rules into the inference
repository's `AGENTS.md`. Gate ENG-01 enforces the mechanical ones
([section 20.3](https://github.com/bajor/unpolar-architecture/blob/main/docs/20-enforcement.md#eng-01-portable-engine-r2)); the gate
that holds each rule is named after it.

1. **Nothing before approval.** No Rust crate, Cargo manifest or Rust
   toolchain file enters the inference repository before PE-01 and BYOM-01
   close **[guidance; POL-01 protects the files once PE-02 adds them]**.
2. **Crate tiers and dependency directions.** `profile`,
   `decision-contract`, `backend-contract` and `core` are
   `#![forbid(unsafe_code)]` and pure. `unsafe` appears only in the
   backend crates under `engine/crates/backends/`, the adapter crates under
   `engine/crates/adapters/` and `host`, one operation per block, each
   block with a `// SAFETY:` comment that states its invariant. `core`
   never depends on a backend or an adapter, a backend depends only on
   `backend-contract` and its compute API's binding, an adapter only on
   `host` and its platform's binding, and only `backend-registry` names
   concrete backends ([backends §3](backends.md#3-the-split-in-the-repository),
   [platforms §4](platforms.md#4-the-rules-that-keep-the-layers-thin);
   ENG-01, PURE-01).
3. **Workspace lints, denied.** `unsafe_op_in_unsafe_fn`, and the Clippy
   lints `undocumented_unsafe_blocks`, `multiple_unsafe_ops_per_block`,
   `unwrap_used`, `expect_used`, `panic`, `indexing_slicing`,
   `cast_possible_truncation`, `cast_sign_loss` and `cast_possible_wrap`.
   No `#[allow]`, `#[expect]` or `#[ignore]` is added (LINT-01).
4. **Closed vocabularies.** Element types, memory spaces, architecture
   families, quantizations and backends are sealed traits or `enum`s.
   Adding a member is a contract change that raises `contract/VERSION`
   (MODEL-08), never a configuration value.
5. **No number without a record.** Every value in a layer cites a
   measurement record or an owner's design choice (BUDGET-03). Layers only
   narrow (§5, ENG-01). An agent never raises a cap, adds a target or
   relaxes a gate; it prepares the evidence and stops.
6. **Tests by change type (ENG-01, PROP-01, MODEL-05):**

   | Change | Required evidence |
   |---|---|
   | Parser or header math | A `cargo-fuzz` corpus, Kani proofs for overflow and bounds, Miri |
   | Kernel or backend | The conformance kit ([backends §7](backends.md#7-the-conformance-kit)): differential property tests against `CpuRef` over odd shapes; golden readouts within MODEL-05 of the reference build |
   | Profile or layer | The narrowing properties; the R1 profiles resolve to their recorded values |
   | FFI | Layout assertions on every exported struct; Swift tests through DecisionKit |
   | Item path | Zero heap allocations per item after warm-up (a counting allocator) |
   | Performance | A prediction before the run and a before-and-after record (34.4) |

7. **Banned (ENG-01, LIC-01, OSS-01).** `transmute`, `static mut`, loading
   code at run time, build scripts that download, configuration through
   environment variables in engine crates, a dependency that fails
   `cargo-deny` or the license register, and editing a golden file to make
   a test pass.
8. **Determinism by construction (DEC-03).** Fixed reduction order, fixed
   chunk boundaries and no thread split that depends on timing, so the
   Rust engine passes [section 35](https://github.com/bajor/unpolar-architecture/blob/main/docs/35-deterministic-inference.md) without
   rework.
9. **An entry for every merge (HIST-01, PERF-12).** Every merge to
   `main` leaves one entry in `github.com/bajor/unpolar-performance`
   (PE-12). An engine merge records M1 to M3
   ([section 34.2](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md#342-metrics)) and the peak
   for its parent and for itself on the floor devices; any other merge
   records that no engine path changed, with no number.
10. **Report what was not verified (ENG-02).** A check that could not run
    is named in the handoff and never reported as passing.
11. **Never weaken a guardrail; a check catches it (ENG-02).** No agent
    raises a cap, widens a layer, silences or removes a lint, ignores or
    deletes a test, edits a golden file or relaxes a gate to get green.
    The `verify-engine-guardrails` skill diffs every change against its
    merge base, runs before every push and in the merge workflow, and
    fails on each of these patterns.
12. **No performance regression on a required configuration (ENG-03).**
    Each required configuration (a shipped profile on its floor device)
    has performance tests that pass before the merge. No metric gets worse
    than the merge base by more than that configuration's measured noise
    band, not even to add a model, a target or a feature.
13. **The owner approves (POL-02, REL-03).** Every engine PR waits on a
    protected environment until the owner approves that run, and so does
    every published version
    ([ADR-0074](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0074-owner-approval-of-decisions-engine-changes-and-releases.md)).
    An agent opens the PR, reports its checks and stops.
14. **The code stays on the architecture [user requirement, 2026-12-17
    UTC] (ENG-01).** `docs/engine/architecture.json` maps every crate,
    its tier, its allowed dependencies and the contract it implements; the
    drawing of the whole architecture is generated from it. The skill
    `verify-engine-architecture` fails when the crates, their dependency
    edges, the directories or the drawing differ from the map, and
    compile-fail tests hold the type-level rules: a `Plan` only from
    `PlanBuilder`, an `Executable` only from `Backend::compile`, backend
    traits sealed to the crates `backend-registry` names, profiles changed
    only by `meet`, adapters naming only `host`'s types (card PE-17).

![ENG-03 compares with the merge base; PERF-11 checks the cap](diagrams/regression-gate.svg)

*ENG-03 compares with the merge base; PERF-11 checks the cap.*

![Every engine PR and every release waits for the owner](diagrams/approval-flow.svg)

*Every engine PR and every release waits for the owner.*

**[user requirement, 2026-12-16 UTC]** One card per rule, all before
implementation (the cards live in the
[R2 backlog](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/README.md#pe-portable-rust-decision-engine-r2-free)):

| Rule | Card | Gate |
|---|---|---|
| 1. Nothing before approval | The task graph (PE-01, BYOM-01) and PEG-01 | POL-01, POL-02 |
| 2. Crate tiers and dependency directions | PEG-02 | ENG-01, PURE-01 |
| 3. Workspace lints | PEG-03 | LINT-01, ENG-01 |
| 4. Closed vocabularies | PEG-04 | MODEL-08 |
| 5. No number without a record | PEG-05 | BUDGET-03, ENG-01 |
| 6. Tests by change type | PEG-06 | ENG-01, PROP-01 |
| 7. Banned constructs | PEG-07 | ENG-01, LIC-01, OSS-01 |
| 8. Determinism | PEG-08 | DEC-03 |
| 9. An entry for every merge | PE-12 | HIST-01, PERF-12 |
| 10, 11. Report and never weaken | PEG-09 | ENG-02 |
| 12. No performance regression | PEG-10 | ENG-03 |
| 13. The owner approves | PEG-01 | POL-02, REL-03 |

The first implementation cards, PE-03 and PE-04, depend on PEG-01, PEG-09
and PEG-10, which depend on the others, so no engine code lands before
every guardrail holds.

## 10. Adding an OS or a browser

**[design choice]** The procedure for a new target after R2:

| Step | Who | Action | Result | Fails when |
|---|---|---|---|---|
| 1 | Owner | Decides to add the target and names its floor device | A scope decision | None |
| 2 | Agent | Measures the host's limits on the floor device: kill limit, process lifetime, threads, file mapping, GPU | A measurement record | A limit cannot be measured |
| 3 | Agent | Adds the OS, version, host and device layers, each value citing step 2 | A resolved profile | A layer widens a product cap, or a value has no record |
| 4 | Agent | Adds the build target: triple, minimum OS, backends; a new compute API is first a new backend ([backends §8](backends.md#8-adding-a-backend)) | A binary and its digest | The build links a forbidden backend |
| 5 | Agent | Generates the capability manifest and runs `CpuRef` parity and the differential tests on the target | Passing tests on the target's runner or device | Any parity failure |
| 6 | Agent | Adds the platform layer ([platforms §5](platforms.md#5-adding-a-platform-layer)) | The browser reaches the engine | The layer needs a widened layer or an engine change |
| 7 | Agent, then owner | Qualifies a default model on the floor device: PERF-11, MODEL-05, DEC-03 | The owner's approval | Any gate fails |
| 8 | Release | An inference repository release with an asset per build target (REL-02) | Consumers can pin it | REL-02 fails |

Acceptance: the resolved profile is in `contract/`, every gate of step 7
passes on the floor device, and the owner approved the target.

## 11. Migration from llama.cpp

**[design choice]**

![Delivery phases of track PE](diagrams/delivery-phases.svg)

*Delivery phases of track PE.*

1. **Replace in one step, with one engine core [user requirement,
   2026-12-17 UTC].** The Rust engine is built in `engine/` while R1's
   product keeps llama.cpp; no release ships both. Before the switch,
   MODEL-05 fixtures are recorded from llama.cpp `b12110` on
   `floor-mobile` and `floor-mac`, with their build digests, and frozen in
   `contract/engine/fixtures/`. When the Rust engine qualifies on both
   profiles and the owner adopts it, one change (PE-11) removes llama.cpp,
   `BasalRuntime`, their XCFrameworks and the profile's engine choice, and
   the product moves its pin (ED-21).
2. **Gate G1 is decided for this engine.** B0 and the profile of
   llama.cpp are the start of the talk's trajectory and the first target
   of ED-23; there is no patch series and no C prototype
   ([section 34.6](https://github.com/bajor/unpolar-architecture/blob/main/docs/34-inference-optimization.md#346-gate-g1-patch-llamacpp-or-write-an-engine),
   [ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)).
3. **Determinism.** If
   [DTI-02](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/tasks/DTI-02-deterministic-engine.md) lands on
   llama.cpp first, the Rust engine still passes DEC-03 before it replaces
   llama.cpp (PE-11).
4. **Section 36.** The capability manifest and `admit` (PE-07) are the
   engine half of
   [BYOM-02](https://github.com/bajor/unpolar-architecture/blob/main/docs/r2-delivery/tasks/BYOM-02-generalized-decision-contract-and-cli.md)'s
   generalized decision contract. BYOM-01 decides how the two align.

## 12. GPU kernels are not Rust

The CPU runs Rust compiled to machine code. The GPU runs small programs,
kernels, written in a GPU language and compiled by the GPU vendor's
toolchain: MSL for Metal (compiled to `.metallib`), SPIR-V for Vulkan,
WGSL for WebGPU and HLSL for Direct3D 12. Rust on the CPU only drives the
GPU: it allocates buffers, writes arguments, encodes a command buffer,
dispatches a kernel and waits.

![Rust drives the GPU; GPU kernels are written in MSL](diagrams/cpu-gpu-boundary.svg)

*Rust drives the GPU; GPU kernels are written in MSL.*

Consequences:

1. **Safety.** Rust's guarantees end at the GPU boundary: an
   out-of-bounds write in an MSL kernel corrupts GPU memory and no
   compiler stops it. So `metal` is a mechanism crate with documented
   `unsafe`, `offset_of!` assertions prove that every Rust argument struct
   matches its MSL twin, and every kernel is tested against `CpuRef`.
2. **Cost per platform.** Every GPU platform needs its kernels in its own
   language: Metal now; Vulkan, WebGPU or Direct3D later each mean a new
   kernel set.
3. **Testing.** Miri and Kani cannot run a GPU kernel, and the GitHub
   `macos-26` runner has no Metal GPU
   ([ADR-0070](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0070-github-hosting-and-github-actions-cicd.md)),
   so Metal kernels are tested on `floor-mac` in the device lab only.
4. **Build.** MSL is compiled with Apple's toolchain, so the macOS build
   needs Xcode, and the `.metallib` digest is recorded in the profile like
   the llama.cpp slices today. Projects that compile Rust to GPU code
   (rust-gpu to SPIR-V) do not produce MSL for Metal **[assumption]**.

Q3 was native MSL kernels (full control and Apple-specific operations
such as simdgroup matrices, Apple only) or `wgpu` with WGSL kernels that
its `naga` translator turns into MSL, SPIR-V or HLSL. **Answered
2026-12-17:** native MSL, starting from existing open-source kernels
(ED-22, [backends §10](backends.md#10-where-the-metal-kernels-start));
`wgpu` is measured when a second GPU platform arrives (Q14). Either way the kernels sit inside a backend crate behind
the one contract of [`backends.md`](backends.md), so the choice changes a
backend, not the engine.

## 13. Risks

| Risk | Effect | Mitigation |
|---|---|---|
| R1 and all of R2 before the talk at 5 to 6 owner hours a week | Not everything fits | The owner's plan to the talk (Q-D on PE-01) orders the tracks and cuts what does not fit ([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)) |
| The one-step replacement fails qualification on one profile | R2 cannot ship | PE-11 qualifies both profiles before it removes anything; until then R1's product keeps llama.cpp |
| Hand-written kernels are slower than llama.cpp's | No speed gain | The adoption rule of 34.4: a default switches only when M1 or M2 improves and nothing regresses |
| Parity drifts where llama.cpp treats an architecture specially (Gated DeltaNet) | MODEL-05 failures | `CpuRef` first, golden readouts frozen from llama.cpp before its removal, one layer at a time |
| Portability stays untested until a second platform ships | Apple assumptions leak into `core` | PE-13 builds and tests the pure crates on a non-Apple target in CI |
| An agent widens a limit to pass a gate | An unqualified model is admitted | Narrow-only layers, protected `contract/**`, caps changed by the owner only, and the guardrail diff check (ENG-02) |
| Owner approval of every engine PR and version slows delivery | Fewer merges per week | Small cards, gates green before the owner reads, one approval per pushed commit (ADR-0074) |
| Every new GPU API needs every operation written again | Each platform costs a kernel set | One contract and one conformance kit per backend ([backends](backends.md)); Q14 weighs one portable kernel language |
| A backend lacks an operation a model needs | The model silently runs elsewhere, slower | `compile` refuses with a typed error, the statistics name the backend that ran, and the capability manifest shows it before any weight is read ([backends §6](backends.md#6-which-backend-runs)) |


## 14. Keeping this document the single source of truth

**[user requirement, 2026-12-16 UTC]** This directory is the only home of
the engine's design. Rules:

1. A change to anything the engine is made of (the paths listed in
   [`scope.json`](scope.json): `engine/**`, the Rust manifests, the
   engine's contract files and the Swift `RustRuntime`) updates
   `docs/engine/` in the same pull request. `make check` fails otherwise
   (`tools/inference check-engine-docs`, gate ENG-04 in
   [section 20](https://github.com/bajor/unpolar-architecture/blob/main/docs/20-enforcement.md#203-gate-catalog)).
2. Diagrams are generated by [`diagrams/generate.py`](diagrams/generate.py);
   edit the generator, run it, and commit both. The check fails when a
   committed SVG differs from the generator's output, when an image link
   points at a missing file, or when an SVG is referenced by no document.
3. `unpolar-architecture` keeps the project-level decisions (ADR-0073,
   ADR-0074), the gates (section 20) and the delivery cards (track PE) and
   links here. It restates nothing from this directory. Its
   `engine-docs.lock.json` pins the commit of this directory it was last
   checked against, and its `verify-engine-docs-sync` skill fails when an
   engine-related architecture change does not move that pin to a commit
   that changed `docs/engine/`.
