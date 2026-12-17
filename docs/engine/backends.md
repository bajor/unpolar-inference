---
type: Engine Design
status: Draft — R2; the owner approves it in card PE-01 of unpolar-architecture
---
# Compute backends: one contract for every CPU and GPU API (R2)

**[user requirement, 2026-12-16 UTC; design choice where marked]** The
engine will run on several kinds of hardware: the CPU of every device,
Apple GPUs through Metal, and later NVIDIA GPUs through CUDA, Android,
Linux and Windows GPUs through Vulkan or Direct3D 12, and browsers through
WebGPU. The owner asked for a split in the engine's repository with one
contract between the engine and each of these, the same for all of them,
so that adding a new one is a new module and not a change to the engine.
This document is that contract. The crate layout it lives in is
[design §3](design.md#3-repository-layout); the decision is
[ED-19](decisions.md#ed-19-compute-backends-behind-one-contract).

## 1. Words

- **Compute API.** The interface through which a program uses a kind of
  hardware: Metal for Apple GPUs, CUDA for NVIDIA GPUs, Vulkan, Direct3D
  12 and WebGPU for GPUs of many vendors. Metal is to Apple GPUs what CUDA
  is to NVIDIA GPUs. The CPU needs no compute API.
- **Kernel.** One small program that runs one operation on the GPU, for
  example a matrix multiplication, written in the API's own language
  (MSL for Metal, CUDA C++ for CUDA) ([design §12](design.md#12-gpu-kernels-are-not-rust)).
  A backend holds dozens of kernels.
- **Backend.** One crate of the engine that runs the engine's work on one
  compute API: its kernels plus the Rust code that loads them, allocates
  memory, sends work to the device and reads results. `metal` is a
  backend; CUDA support would be a `cuda` backend.
- **Plan.** The list of operations of one forward pass, with the type,
  shape and size of every intermediate buffer, recorded once per model and
  profile (§3).
- **Contract.** The Rust traits and types every backend implements and
  nothing else: the crate `backend-contract`.

What the owner calls "a kernel" in the request is a backend here: the
contract sits between the engine and a backend; kernels are the inside of
a backend.

## 2. Backends and where they run

**[design choice; the API and platform facts of the outline rows are
assumptions until design §10 step 2 measures them on a floor device]**

| Backend | Compute API | Runs on | Kernel language | Compiled to | Status |
|---|---|---|---|---|---|
| `cpu` (aarch64) | None: CPU cores | iPhone, iPad, Mac, Arm Android and Windows devices | Rust `std::arch` (NEON, `dotprod`, `i8mm`) | Machine code in the binary | R2 ships (PE-08) |
| `metal` | Metal | macOS; iOS forbidden by PERF-08 ([design §6](design.md#why-metal-is-macos-only)) | MSL | `.metallib` in the package | R2 ships (PE-10) |
| `cpu` (x86_64) | None | Windows and Linux PCs | Rust `std::arch` (AVX2, AVX-512) | Machine code | Outline |
| `vulkan` | Vulkan | Android, Linux, Windows | GLSL or HLSL | SPIR-V embedded in the binary | Outline |
| `cuda` | CUDA | NVIDIA GPUs on Windows and Linux | CUDA C++ | PTX embedded in the binary | Outline |
| `d3d12` | Direct3D 12 | Windows | HLSL | DXIL embedded in the binary | Outline |
| `webgpu` | WebGPU | Browsers that expose it | WGSL | Text in the `.wasm` package | Outline |

### NPU: the Neural Engine

**[user requirement, 2026-12-17 UTC: the owner asked for more on this]**
An NPU (neural processing unit) is a third kind of processor beside the
CPU and the GPU, built only for the multiply-and-add of neural networks:
Apple's Neural Engine (ANE) in every iPhone, iPad and Mac with Apple
silicon, Qualcomm's Hexagon in Android phones.

1. **How a program reaches it.** Apple offers no public API for writing
   ANE kernels; an app reaches the ANE only through Core ML, which takes
   a whole model converted ahead of time (an `.mlpackage`, compiled to
   `.mlmodelc`) and decides itself which layers run on the ANE, the GPU or
   the CPU (`MLComputeUnits`). Stateful models, such as one that keeps a
   recurrent state between calls, use `MLState` (iOS 18 and macOS 15)
   **[assumption; verify against Apple's documentation in ANE-01]**.
   Qualcomm's Hexagon is reached through the vendor's SDK in the same
   shape: a whole graph compiled by the vendor's tools
   **[assumption]**.
2. **Why it is not a backend of this contract.** The contract hands a
   backend this engine's plan and lets it compile its own kernels (§4).
   An NPU runs no kernel of ours: it runs the vendor's compiled graph.
   And Core ML chooses per layer where each part runs, which is the
   silent split that rule 1 of §5 forbids.
3. **What it would cost.** A second model artifact per model (the Core ML
   package beside the GGUF), its own MODEL-05 parity and DEC-03
   repeatability, its own memory ledger, and no way to share the
   reference interpreter's operations.
4. **Where it stands.** ADR-0072's card ANE-01 puts a Core ML / ANE
   fallback behind `DecisionEngine`: a whole second engine, which one
   engine core (ED-21) rules out. The owner decides in Q17 whether ANE-01
   stays a measurement only, becomes a separate admission route, or is
   withdrawn ([open questions](decisions.md#open-questions)).
5. **A route that keeps one core [design choice; unmeasured].** If an
   NPU is wanted later, the least drift comes from translating this
   engine's recorded `Plan` into a Core ML program at build time, so the
   forward pass is still written once; Core ML's own placement and its
   speed on `pico-t` would then have to be measured. Nothing in R2 builds
   this.

## 3. The split in the repository

**[design choice]** Every backend is its own crate under
`engine/crates/backends/<name>/`, with its kernels beside its Rust code in
`kernels/`; the contract is the crate `backend-contract`, the shared tests
`backend-conformance`, and `backend-registry` links the backends in. The
full repository tree is in [design §3](design.md#3-repository-layout).
Only `cpu` and `metal` are built in R2; an outline backend has no
directory until its first card.

Dependency directions, checked by gate ENG-01 (PEG-02):

1. `core` depends on `backend-contract` and never on a backend.
   Its twin above the engine, the platform layers, is
   [`platforms.md`](platforms.md).
2. A backend depends on `backend-contract` and on its compute API's
   binding, and on nothing else of the engine: not `core`, not `profile`,
   not `host`, not another backend.
3. Only `backend-registry` depends on concrete backends. `host` depends on
   `core` and `backend-registry`.

![The split: the engine depends on the contract, every backend implements it](diagrams/backend-contract.svg)

*The split: the engine depends on the contract, every backend implements it.*

So a backend cannot reach into the engine, the engine cannot call a
backend's internals, and two backends cannot share hidden code. What they
share is the contract.

## 4. How the engine hands work to a backend

A family's forward pass is written once against the op vocabulary `Ops`
([design §4](design.md#4-type-level-design)). The interpreter
`PlanBuilder` runs it once per model and profile and records a `Plan`.
The backend receives the whole plan:

1. **Compile, once per model.** The backend checks that it supports every
   operation of the plan, picks its kernels, fuses neighbouring operations
   where it can, places buffers and caches its GPU pipelines. It returns an
   `Executable` and the memory it allocated, or a typed refusal.
2. **Run, per item.** One call for the item's state prefill and one per
   question read, each sent to the device as one batch of work.

```rust
// Illustrative, not normative: PE-16 fixes the names and fields.
pub trait Backend {
    fn kind(&self) -> BackendKind;              // closed enum: Cpu, Metal, ...
    fn capabilities(&self) -> &Capabilities;    // ops, element types, device facts
    fn compile(&mut self, plan: &Plan, weights: &MappedWeights, limits: &Limits)
        -> Result<Box<dyn Executable>, BackendError>;
}

pub trait Executable {
    fn ledger(&self) -> MemoryLedger;           // what the backend allocated
    fn run(&mut self, entry: Entry, io: &mut Io) -> Result<(), BackendError>;
}

pub enum Entry { PrefillState, ReadOptions }

pub enum BackendError {
    Unsupported(OpKind),        // the plan needs an op this backend lacks
    BelowProfileMinimum,        // the device is older than the profile allows
    OverBudget(MemoryLedger),   // compiling would exceed a cap
    Device(DeviceCode),         // the API reported an error
    Cancelled,
}
```

**Why the whole plan and not one call per operation.** The first sketch of
design §4 gave the backend one method per operation, as crabml does: one
kernel per call. The owner's analysis of crabml records the cost: such a
trait blocks fusing operations and planning memory, and its WebGPU
backend creates a pipeline, a parameter buffer and a submission for every
operation
([analysis T14](https://github.com/bajor/open-source-inference-engines/blob/main/analyses/crabml--crabml.md#t14-backend-webgpu-i-jeden-kod-modelu-dla-wszystkich-backendów))
**[verified in that analysis]**. A GPU is fast only when many kernels go
in one submission and pipelines are built once; a plan gives the backend
everything it needs for both. The forward pass still has one definition,
and `CpuRef` still runs it directly as the oracle.

## 5. The rules of the contract

**[design choice]**

1. **A backend runs the whole plan or refuses it.** No silent split of one
   plan between a GPU and the CPU. llama.cpp's backend scheduler copies
   activations at every device boundary
   ([chatllm.cpp analysis T1](https://github.com/bajor/open-source-inference-engines/blob/main/analyses/foldl--chatllm.cpp.md#t1-rozmieszczanie-warstw-na-urządzeniach-scheduler-ggml-i-alokator-na-warstwę)),
   and reading its Vulkan code the same analysis finds an operation sent
   back to the CPU in every step and warns that the scheduler moves
   unsupported operations there without notice
   ([T5](https://github.com/bajor/open-source-inference-engines/blob/main/analyses/foldl--chatllm.cpp.md#t5-wybór-typu-kv-cache-i-kwantyzacja-samego-k))
   **[an interpretation from code in that analysis]**. Speed and memory
   then depend on which operations happen to be covered. Here `compile` returns
   `Unsupported(op)`, and the engine tries the next backend the profile
   allows (§6).
2. **A closed, versioned vocabulary.** `Op`, the element types and
   `BackendKind` are closed `enum`s in `backend-contract`. A new operation
   is a contract change that raises `contract/VERSION`, and every backend
   either implements it or refuses plans that use it
   ([design §9](design.md#9-guardrails-for-ai-agents), rule 4).
3. **One meaning per operation.** `CpuRef` defines what each operation
   computes. The tolerance of each operation and element type is a table
   in `backend-contract`, set from `CpuRef`'s error analysis before a
   backend exists, and only the owner changes it (rule 11). crabml loosened
   its CPU-against-GPU tolerances from 1e-5 to 1e-2 in the commit that
   introduced an approximation
   ([analysis T11](https://github.com/bajor/open-source-inference-engines/blob/main/analyses/crabml--crabml.md#t11-tablice-exp-i-gelu-indeksowane-bitami-f16-oraz-tańszy-rope))
   **[verified in that analysis]**; here that change fails ENG-02.
4. **Compared on the same device.** A backend is compared with `CpuRef`
   and the reference build on the same machine. The difference between
   devices is not a backend's budget: the CPU builds already differ by
   9.675e-03 between a Mac and an iPad, 97 per cent of MODEL-05's 0.01
   ([M-2026-11-26](https://github.com/bajor/unpolar-architecture/blob/main/docs/measurements/2026-11-26-33-10-readouts-across-devices/index.md))
   **[verified in unpolar-architecture]**.
5. **The backend owns its memory and reports it.** It allocates buffers
   and kernels at compile time, none per item after warm-up, and returns
   its ledger. The engine compares that ledger with the profile's caps
   before the first item; `StaticPlanner`'s prediction only refuses
   earlier (design §7).
6. **It reads nothing on its own.** No file, profile, environment
   variable or other backend. It receives the plan, the mapped weights and
   the limits that apply to it (design §3, rule 2).
7. **Errors, not panics.** Every failure is a `BackendError`. A device
   error is reported with its code, and the extension fails open as today.
8. **Compiled in, never loaded.** Backends are linked by Cargo features
   per build target (design §6); nothing is loaded at run time
   ([design §9](design.md#9-guardrails-for-ai-agents), rule 7).

What a backend may do inside: fuse operations, choose kernel variants by
the device it finds (Apple GPU family, CPU features), and use its own
queues and threads, as long as the result stays within the tolerance table
and is the same on every run (DEC-03, rule 8).

## 6. Which backend runs

**[design choice]** The profile lists the backends it allows, in order of
preference (`os/macos`: `metal`, then `cpu`; `os/ios`: `cpu` only). The
engine takes the first one that is linked into the build, accepts the
device, and compiles the plan within the caps:

![Choosing a backend: the first allowed one that accepts the device and the plan](diagrams/backend-choice.svg)

*Choosing a backend: the first allowed one that accepts the device and the plan.*

The statistics call of the C ABI ([design §8](design.md#the-abi-is-coarse))
names the backend that ran and the reason each earlier one was skipped,
so a fallback to the CPU is always visible. The capability manifest
(design §7) lists the operations of every linked backend, so `admit` can
say before any weight is read which backend a model will run on.

## 7. The conformance kit

**[design choice]** `backend-conformance` is a test crate generic over any
`Backend`. A new backend runs the whole suite by naming itself once. It
checks:

| Check | Pass when |
|---|---|
| Every operation against `CpuRef`, over generated shapes including odd and edge sizes, for every element type the backend declares | Within the tolerance table |
| Every fixture model of every admitted family, end to end | Probabilities within MODEL-05 of the reference build on the same device; decisions equal except within 0.01 of a threshold |
| The same plan run twice | Bit-identical results (DEC-03) |
| A plan with an operation the backend does not declare | `compile` returns `Unsupported`, never panics |
| The item path after warm-up | No heap allocation on the CPU side (counting allocator) |
| The declared capabilities | Equal to what the backend actually compiles; the generated manifest proves it |

GPU backends run the kit on a device that has the GPU: the `metal`
backend on `floor-mac`, because the hosted `macos-26` runner has no Metal
GPU ([design §12](design.md#12-gpu-kernels-are-not-rust)).

## 8. Adding a backend

**[design choice]** For a new compute API, after the owner chose it (and,
for a new OS, after design §10):

| Step | Who | Action | Result | Fails when |
|---|---|---|---|---|
| 1 | Owner | Chooses the API and the floor device that measures it | A scope decision | None |
| 2 | Agent | Creates `engine/crates/backends/<name>/`, depending only on `backend-contract` and the API's binding | An empty crate that builds | The dependency check (PEG-02) finds another engine dependency |
| 3 | Agent | Writes the kernels under `kernels/` in the API's language and a build step that compiles them with the vendor's toolchain | Compiled kernels and their digest | A build step downloads anything (rule 7) |
| 4 | Agent | Implements `Backend` and `Executable` | The backend compiles plans | None |
| 5 | Agent | Adds one entry to `backend-registry` behind a Cargo feature and the target's `cfg`, and names the backend in the build target table (design §6) | The backend is linked into that build only | It is linked into a target whose profile forbids it |
| 6 | Agent | Runs the conformance kit on the floor device | Every check of §7 passes | Any check fails |
| 7 | Agent | Allows the backend in the OS or host layer, citing the measurement | A resolved profile | A value has no record (rule 5) |
| 8 | Agent | Records performance against the `cpu` backend on the floor device | A performance entry (PE-12) | A required configuration regresses (ENG-03) |
| 9 | Owner | Approves the pull request | Merged | POL-02 |

Not touched: `core`, the other backends, `ffi`, the hosts and the
contract, unless the API needs an operation the contract lacks, which is
then its own reviewed contract change first.

## 9. Costs and rejected alternatives

- **Cost.** Every GPU API needs every operation written again in its own
  language, about a dozen operations times the quantizations admitted. The
  contract makes that work separate and testable; it does not make it
  smaller. Whether a second GPU platform uses one portable kernel language
  instead is open ([Q14](decisions.md#open-questions)).
- **Rejected: one method per operation** (§4): blocks fusion, memory
  planning and batched submission.
- **Rejected: a scheduler that splits a plan between backends** (§5 rule
  1): silent CPU fallback and copies at every device boundary. Whether a
  later target needs a split is open
  ([Q13](decisions.md#open-questions)).
- **Rejected: backends as plugins loaded at run time.** Code loaded at run
  time is banned (rule 7), and App Review forbids downloaded code.
- **Rejected: core generic over each backend.** `core` stays generic over
  `Ops` for its three interpreters, and backends sit behind
  `dyn Backend` at plan granularity, a few virtual calls per item, so
  adding a backend recompiles no forward pass **[design choice; ENG-03
  measures the cost]**.
- **Weights on a discrete GPU.** On Apple silicon the GPU reads the mapped
  weights without a copy. A discrete GPU (most CUDA and many Vulkan
  devices) must copy them into its own memory once, which the engine
  layer's "no weight copy" does not allow today
  ([Q15](decisions.md#open-questions)).

## 10. Where the Metal kernels start

**[user requirement, 2026-12-17 UTC; sources read 2026-12-17, nothing
compiled or measured]** The owner asked whether the `metal` backend can
take llama.cpp's Metal kernels as its starting point, whether a better
open-source kernel set exists, and, if one does, what it offers over
llama.cpp (ED-22). Every file taken keeps its upstream path, version and
licence notice in the backend's `kernels/`.

| Source | Licence | What it has for `pico-t` | Taken for |
|---|---|---|---|
| [llama.cpp `b12110`](https://github.com/ggml-org/llama.cpp/tree/b12110/ggml/src/ggml-metal/kernels), `ggml/src/ggml-metal/kernels/` (41 `.metal` files) | MIT ([LICENSE](https://github.com/ggml-org/llama.cpp/blob/b12110/LICENSE)) | Q8_0 matrix-vector (`kernel_mul_mv_q8_0_f32`), matrix-matrix (`kernel_mul_mm_q8_0_f32`) and matrix-unit (`kernel_mul_mv_mma_q8_0_f32_*`) kernels that read GGUF's `block_q8_0` directly; a Gated DeltaNet kernel (`gated_delta_net.metal`) | The Q8_0 matrix products, with ggml's argument structs (`ggml_metal_kargs_*`) replaced by the plan's |
| [MLX v0.32.5](https://github.com/ml-explore/mlx/tree/v0.32.5/mlx/backend/metal/kernels) (Apple, 2026-11-25) | MIT ([LICENSE](https://github.com/ml-explore/mlx/blob/main/LICENSE)) | A chunked Gated DeltaNet kernel (`gated_delta_update.metal`, `gated_delta_fused_chunk`) and a matrix-unit variant (`gated_delta_update_nax.metal`); GEMM (`steel_gemm_fused`) and attention (`steel_attention`) | The Gated DeltaNet prefill: `pico`'s 16 Gated DeltaNet heads are 128 wide (`ssm.state_size` 128, `ssm.inner_size` 2048 in the GGUF of `basal-omni-pico`, read 2026-12-17), the one head size MLX instantiates; whether its list of head counts holds 16 is checked in PE-10 |
| [Crane](https://github.com/lucasjinreal/Crane/tree/main/crane-core/kernels/metal), `crane-core/kernels/metal/gdn_fused.metal` | MIT ([LICENSE](https://github.com/lucasjinreal/Crane/blob/main/LICENSE)) | A fused Gated DeltaNet path: chunked recurrence, the steps before it (`gdn_prep`, `gdn_conv_silu`) and after it (`gdn_post_norm`) | A reference for fusing the steps around the recurrence |
| [candle-metal-kernels 0.11.1](https://crates.io/crates/candle-metal-kernels) (2026-10-31) | MIT OR Apache-2.0 | A Rust host over `objc2-metal` with ggml's quantized kernels ported (older than `b12110`) and MLX's GEMM | The shape of the Rust host side: loading `.metallib`, pipelines, argument encoding |

Not taken: [attention.rs](https://github.com/guoqingbao/attention.rs),
which has no licence file; and
[metal-flash-attention](https://github.com/philipturner/metal-flash-attention)
(MIT), which compiles its kernels at run time and has no quantized or
Gated DeltaNet kernels.

What this start offers over taking llama.cpp's kernels alone:

1. **Chunked Gated DeltaNet prefill.** llama.cpp's Gated DeltaNet kernel
   walks the tokens one at a time, and its prefill builds the chunked form
   from generic operations instead; MLX and Crane run the recurrence per
   chunk in one kernel. Eighteen of `pico-t`'s 24 layers are Gated
   DeltaNet. The speedup is not measured; card PE-10 measures it on
   `floor-mac`.
2. **A matrix-unit path for Gated DeltaNet.** MLX has one; llama.cpp's
   Gated DeltaNet kernel has none.
3. **A Rust host exists.** `candle-metal-kernels` shows the launch code in
   Rust, while llama.cpp's shaders are tied to ggml's C structs and
   `ggml-common.h`.
4. **The licences combine.** MIT and MIT OR Apache-2.0 sources can be
   used together in this Apache-2.0 repository with their notices kept.

**What it does not change.** Metal runs only on macOS (ED-08); on iPhone
and iPad, where the talk's `floor-mobile` numbers are measured, the `cpu`
backend runs, unless Q6 measures a small Metal path and the owner changes
PERF-08.

## 11. Optimizing for whole plans

**[user requirement, 2026-12-17 UTC]** A GPU is fast only when many
kernels go in one batch of work and pipelines are built once; the owner
asked to optimize for exactly that and to write it down (ED-23). The plan
gives the backend everything it needs at compile time:

| Technique | What the backend does at `compile` | What it removes per item |
|---|---|---|
| One batch per entry | Encodes the whole prefill, and each question read, as one command buffer (Metal) or one parallel region (CPU) | A submission and a wait per operation |
| Pipelines built once | Creates every compute pipeline the plan needs and keeps it | Shader compilation and pipeline creation on the item path |
| Fusion | Joins neighbouring operations the plan marks fusable: dequantization inside the matrix product, the gating and normalisation around the Gated DeltaNet recurrence, and the convolution with SiLU before it | Round trips of intermediate tensors through memory |
| One memory plan | Places every intermediate buffer once, reusing a buffer whose lifetime has ended | Allocation on the item path and part of the peak |
| Arguments written once | Writes the argument structs of every dispatch at compile; per item only the input changes | Re-encoding per item |

What each run of the conformance kit measures and every merge publishes
(PE-12): command batches per item, dispatches per item, pipelines created
after warm-up (must be 0) and heap allocations after warm-up (must be 0,
ENG-01). These are the same overheads that condition 1 of architecture
section 34.6 measures on llama.cpp, so the talk can show both.

Trade-offs:

- **A more complex contract.** A backend is a small compiler, not a set of
  functions; PE-16's conformance kit is what keeps that safe.
- **Compile cost.** Pipelines and the memory plan are built per model and
  profile, once; their time counts in the first item after the handler
  starts (card O13 measures it).
- **Coarser parity checks.** A fused kernel cannot be compared operation
  by operation; the kit compares it with the unfused sequence of `CpuRef`
  on the same inputs, within the tolerance table.
- **Harder debugging.** A failure inside one batch names the batch, not
  the operation; the kit's per-operation tests run unfused first.
