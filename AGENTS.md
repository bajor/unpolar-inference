# AGENTS.md: github.com/bajor/unpolar-inference

This repository is the decision engine for iOS and macOS (architecture
sections 30.2 to 30.6, ADR-0037): the Swift package `DecisionKit`, the
versioned model import contract in `contract/`, the `decisions` command for
macOS and the device harness `bench/`. The app pins a tag of it in
`Package.resolved`, and the training repository, once R4 activates open model
tuning, pins one in `model-import.lock.json`; this repository depends on neither. It ships in
R1, and since ADR-0055 it also produces the iOS default `pico-t` with
`decisions derive`. After R1 it runs the inference optimization program
(`docs/34-inference-optimization.md` in `github.com/bajor/unpolar-architecture`,
synced read-only into `github.com/bajor/unpolar/docs/architecture/` per ADR-0067):
one measured change per branch, compared with the stock `b12110` build on the
same device (MODEL-05), each with its measurement record.

## Hard Inference Guardrails (NEVER VIOLATE)

- **Zero Metal on iOS:** never set `GGML_METAL=ON`, link `Metal`, or embed `.metallib` in iOS/iPadOS build flags or XCFramework slices (`PERF-08`).
- **Always bump `contract/VERSION`:** any change under `contract/**` or to `BasalRuntime` format-2 rules must increment `contract/VERSION` (`MODEL-08`, `REL-02`).
- **Keep contract pure:** `DecisionContract` and `ModelAdmission` never import `llama`, `Metal`, clocks, randomness, or file/network IO (`PURE-01`).
- **Zero consumer coupling:** never name or import `unpolar` or `unpolar-post-training` (formerly `unpolar-training`, `ADR-0052`, `ADR-0077`).
- **Protect the 5-field `PreparationStamp` and `MMAP`:** never add `OS build` or `app build number` to `PreparationStamp`, and never enable `use_extra_bufts`, weight repacking, `mlock`, or multi-sequence `llama_decode` (`MODEL-03`, `PERF-08`).
- **Zero weights in git & zero HF uploads in R1:** publish `pico-t` and XCFramework assets only to `github.com/bajor/unpolar-inference` (`HYG-01`, `ADR-0067`).
- **Zero suppressions:** never commit `swiftlint:disable`, `# noqa`, `# type: ignore`, or `--no-verify` (`LINT-01`).

- Swift 6, complete strict concurrency, warnings are errors. `DecisionContract`
  and `ModelAdmission` are pure: immutable values in, values out, no clocks,
  randomness, IO or platform frameworks (PURE-01), because the product's
  `model-management` Domain imports them. Files, llama.cpp and devices appear
  only in `BasalRuntime`'s adapter, `ModelPreparation` and the `decisions`
  command.
- In R1 (and for project-shipped defaults), only basal models run
  (REQ-BASAL-MODELS): stock pico on Mac and its derived model on iPhone and
  iPad. A model or manifest with a category head, a fixed question list or
  prompt text of its own is refused (DEC-02), and a lineage that does not end
  at a base in the basal register is refused (MODEL-03). For the R2 Rust engine
  (unblocked from `BYOM-01`, `ADR-0084`), read
  [`docs/r2-engine-architecture.md`](docs/r2-engine-architecture.md); for R3
  multi-model BYOM support beyond basal (ADR-0071, `REQ-USER-MODELS`,
  `ADR-0084`), read
  [`docs/r2-model-requirements.md`](docs/r2-model-requirements.md): completing
  and approving `BYOM-01` is a hard pre-implementation blocker before any R3
  BYOM/ANE work begins.
- `BasalRuntime` renders basal's prompt format 2 exactly as basal's own
  renderer does and reads the answer only from the option codes. Verify it
  against the basal engine with the vendored golden prompts and the unmodified
  `basal-selfcheck` through `decisions serve` (DEC-01); never edit a golden
  file to match the implementation.
- One engine in R1: llama.cpp `b12110` built from source with Accelerate BLAS
  on, `GGML_METAL=ON` with every layer on the GPU for the Mac, and
  `GGML_METAL=OFF` set explicitly for iPhone and iPad, each slice and the Mac
  CPU reference recorded by binary digest in the envelope (PERF-08). Never
  link an upstream/third-party prebuilt framework (link only the source-built
  `LlamaRuntime` / `LlamaReference` XCFrameworks pinned by checksum from
  `github.com/bajor/unpolar-inference` per `069`/`ADR-0067`), never let
  Metal into an iOS slice or bundle,
  never let the Mac fall back to the CPU reference, never enable weight
  repacking or `mlock`, never put more than one sequence in one
  `llama_decode`, and build every runtime setting from `contract/profiles.yaml`.
  The Mac build counts as qualified only after the Safari handler checks of
  architecture section 30.4 pass on the floor Mac.
  Another engine (Core ML, MLX) arrives only behind
  `DecisionEngine`, with its own envelope, engine ledger and device
  measurement, in its own reviewed change.
- `contract/**` is protected and versioned. Any change to it, or to a format-2
  rule, raises `contract/VERSION`; when that change merges to `main` it
  becomes a MAJOR release (MODEL-08, REL-02). Never widen what a device accepts to
  admit a fixture, and never add a producer report, account or tool as a
  precondition of import.
- Every engine value in `contract/profiles.yaml` (envelope shapes, engine
  peak, the iOS model) cites a measurement record in `docs/measurements/`
  (BUDGET-03); there is no number without one. The engine ledger's steady
  entries plus its largest transient fit the declared engine peak (PERF-03).
  The declared engine peak is a bound: every measured commit on `main`,
  nightly, release and `perf/*` stays at or under it on each required floor
  device (PERF-11 in GitHub Actions `device-lab`; ADR-0064, ADR-0070), and raising it is a
  contract change.
- Every merge to `main` that changes a shipped path (`Sources/**`,
  `contract/**`, `Package.swift`, the llama.cpp pin or its build flags) and
  passes the build and the device tier becomes a DecisionKit release, tag
  `vMAJOR.MINOR.0`; MAJOR rises with `contract/VERSION` (REL-02, ADR-0052).
  Never move, delete or reuse a tag, and never name a consumer here: the app
  and the training repository take releases on their own.
- Measure on physical devices with `bench/`, inside a real Safari extension
  handler process, under the validation protocol (architecture section 29.8):
  a fresh process per case, the kernel peak, 3 consecutive completions and a
  kernel record for any termination. Take the device lab's per-device lock;
  the product's device steps use the same devices. A harness run that cannot
  read its fixtures fails loudly; it never reports a configuration as passing.
- No model weights enter git (HYG-01). Fixtures are synthetic, or tiny fixture
  models in basal's format.
- Read only inputs that are `approved` in this repository's `licenses.yaml`
  (LIC-01, architecture section 14): the llama.cpp source and the vendored
  basal fixtures. The register is protected.
- This repository measures no model's answer quality and compares no two
  models' answers: that is the training framework's measurement
  (architecture section 8.9, ADR-0047, ADR-0048). The checks here decide whether a
  model can run, never whether it is good. `ModelAdmission` checks the digest
  and shape of a measurement record a release lists, and its result never
  depends on the record's values or on whether one is present (MEAS-02).
- Write comments only for non-obvious intent or constraints; never commit
  TODO markers or lint/type suppressions (LINT-01, ADR-0064). Tag every test
  that covers a requirement with its REQ ID; the product's TRACE-01 reads those
  tags at the pinned revision.
- Before any push, run every applicable local verification skill in
  `.agents/skills/` once added by its task:
  - `.agents/skills/verify-inference-contract/SKILL.md`
    (`python3 .agents/skills/verify-inference-contract/scripts/verify_inference_contract.py all --evidence-dir /tmp/verify-inference-contract-proof`,
    and `--self-test` for 1:1 guardrail verification):
    **mandatory before every push** (and enforced automatically by
    `.githooks/pre-push`) — enforces `MODEL-08` `contract/VERSION`
    parity, iOS Metal-free slices (`PERF-08`), `PURE-01` core purity,
    `PreparationStamp` / runtime envelope rules, zero consumer coupling,
    zero `.gguf` weights / R1 HF uploads (`HYG-01`, `ADR-0067`), and zero
    inline suppressions (`LINT-01`).
  - `.agents/skills/verify-performance-sync/SKILL.md`
    (`python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py all --branch-safe`
    on feature branches; strict
    `python3 .agents/skills/verify-performance-sync/scripts/verify_performance_sync.py all`
    on `main`):
    **mandatory before every push** (and enforced automatically by
    `.githooks/pre-push` via `--branch-safe`, which runs strictly on `main`)
    whenever any performance-related or engine-architecture file
    (`contract/VERSION`, `contract/profiles.yaml`, `bench/**`, `docs/measurements/**`,
    `docs/r2-engine-architecture.md`, `docs/r2-model-requirements.md`,
    `docs/diagrams/architecture.svg`, or llama.cpp pin/build flags; excluding
    general `Sources/**`, `Tests/**`, `tools/tests/**`, `.agents/**`, `.claude/**`,
    and `Package.swift` so routine code PRs are not blocked on public
    `unpolar-performance` updates) changed — never pin unmerged feature-branch
    SHAs into `github.com/bajor/unpolar-performance`; update `unpolar-performance`
    via `sync-engine-architecture` (for engine architecture/diagram changes)
    and/or `refresh-limits` -> `bro-visual-review` (`bro-model` + monochrome SVG)
    immediately after merging to `main` and verify with strict
    `verify_performance_sync.py all` before pushing `main`.
  - `simplicity-and-reuse` (locked after `P00`) before opening a trail, and
    `test-unit-review` (`066c`) whenever adding or editing `@Test` suites.
  - `.agents/skills/architecture-diagram/SKILL.md`
    (`make gen-arch-diagram` / `make check-arch-diagram`, advisory/nightly
    `DIAG-01`; does not block `make check-fast` or `.githooks/pre-commit` per
    `ADR-0064`): re-renders `docs/diagrams/architecture.svg` from
    `Package.swift` whenever targets or dependencies change — regenerate,
    compare, and commit in the same change before pushing; never hand-edit the
    SVG or modify the generator to silence drift.
  - `.agents/skills/perf-report/SKILL.md`
    (`make check-perf-reports`, advisory/weekly post-push `PERF-12`; never
    blocks `.githooks/pre-push` or GitHub Actions PR builds per `ADR-0064`
    decision 16): records each pushed range of `unpolar-inference` in
    `github.com/bajor/unpolar-performance` using its shared helpers with
    `--repo unpolar-inference`, citing every value of every
    `docs/measurements/history/` entry (or `no record: no metrics history yet`
    before `069a`) and naming `contract/profiles.yaml` budget-cited records in
    `## Path`; never runs benchmarks and carries no copy of
    `unpolar-performance` helpers.
  - `metrics-history` (added by `069a`, extended by `078a`) records the current
    metrics with the UTC time, measured commit, and non-evidence tree hash under
    `docs/measurements/history/` (`HIST-01`, checked alongside `PERF-11` by
    `make check-device-perf`, keeping host-only local `make check` fast and
    hardware-free on ordinary feature PRs); for every local `main`, `perf/*`,
    `bump/*`, and release-tag push touching measured engine paths (skipping
    `docs-only` changes; zero self-hosted GitHub Actions runners per `ADR-0092`),
    local `.githooks/pre-push` and `metrics-history` enforce fresh physical
    floor-device runs under `tools/device-lock` (`floor-mobile` = `iPhone Air`
    first, falling back to `iPad Air M3`, single device per `ADR-0065`/`ADR-0099`,
    plus `floor-mac` Metal + CPU reference),
    portable `ubuntu-latest` CI validates the committed evidence JSON and tree-hash
    freshness (`HIST-01`/`PERF-11`), `PERF-11` fails any measured run that breaks
    a limit `contract/profiles.yaml` declares or moves past its noise threshold
    without a `cause`, and `make perf-charts` redraws one deterministic SVG chart
    per performance metric and profile in `docs/measurements/charts/` with commits
    on the horizontal axis (`HIST-02` in `make check-fast`); never hand-edit any
    of these outputs.
- Obtain an independent pre-push review of the final local commit via a fresh
  read-only session using
  `../unpolar-architecture/.agents/skills/implement-next-r1-ticket/scripts/run_claude_review.py`
  (automatic fallback chain: `codex review -c 'sandbox_mode="read-only"' -c 'model_reasoning_effort="medium"'` ->
  `claude --model opus --effort medium --strict-mcp-config -p` ->
  `agy --model claude-opus-5-5-medium --mode plan -p`; no prior implementation
  context, no `--resume`/`--continue`; never after a push).
- Report no metric you did not measure, and report what you did not verify.

## Mac-free Rust, Rex Linux auto-offload, and Mac disk preflight (`ADR-0100`)

Never install or run local Rust tools (`rustc`, `cargo`, `rustup`,
`rust-analyzer`, `rust-analyzer-mcp`) on `floor-mac`. Offload every Rust
workload (R2+ engine builds, `cargo test`, `clippy`, `rustfmt`, `cargo xtask`,
`kani`, `proptest`) and every Linux-testable check (`make check-fast-portable`
auto-offloads on macOS unless `UNPOLAR_LOCAL_ONLY=1`; explicit
`make offload-fast`, `make offload-rust CMD="..."`, `make offload-cmd CMD="..."`)
from `floor-mac` to `linux-opt-host` over Rex (`$UNPOLAR_LINUX_HOST`).
Apple-native Swift SDK builds, Metal, and physical `floor-mobile`/`floor-mac`
qualification stay on `floor-mac` and run `tools/rex-offload --mac-preflight`
(`make mac-preflight`) first to enforce zero local Rust and auto-prune `> 12h`
stale caches/artifacts when free disk space is `< 15 GiB` (fail-closed
`< 5 GiB`).

<!-- entire-agent:begin -->
Read .entire/agent-guide.md for this repository's workflow, source inspection, and verification guidance.
@.entire/agent-guide.md
<!-- entire-agent:end -->
