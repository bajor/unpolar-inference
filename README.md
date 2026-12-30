# unpolar-inference (`DecisionKit`)

On-device decision engine repository for iOS, iPadOS, and macOS (Apache-2.0).

## Layout

- `Package.swift` — Swift 6 `DecisionKit` package providing:
  - `DecisionContract` (pure)
  - `ModelAdmission` (pure)
  - `BasalRuntime` (effectful runtime adapter, carrying `PrivacyInfo.xcprivacy`)
  - `ModelPreparation` (effectful app-side preparation)
  - `decisions` (macOS CLI executable)
  - `bench` (device-harness target skeleton under `bench/`)
- `licenses.yaml` — commercial-use input register enforced by `LIC-01`.
- `skills.lock.json` — pinned generic verification skills from `github.com/bajor/skills` (`SKL-01`).
- `.github/workflows/ci.yml` — fail-fast, diff-scoped GitHub Actions CI/CD workflow (`ci-gate`, `protected-paths` environment gate, and `main` contract-version tagging via `GITHUB_TOKEN`).
- `.github/CODEOWNERS` — maintainer ownership mirroring `tools/protected-paths.yaml`.
- `tools/` — repository gates (`FMT-01`, `LINT-01`, `TYPE-01`, `PURE-01`, `SIZE-01`, `HYG-01`, `LIC-01`, `OSS-01`, `SKL-01`, `SKL-02`, `POL-01`, `BDD-01`, and contract-version tagging).

## SwiftPM Consumption

Consumers resolve `DecisionKit` over public HTTPS directly from this repository with zero credentials (`OSS-01`):

- Canonical HTTPS source: `https://github.com/bajor/unpolar-inference.git`

## Modular engine roadmap

R1 runs only bundled `basal` defaults (`basal-omni-pico` on macOS, `pico-t` on
iOS/iPadOS) on Swift 6 `DecisionKit` over `llama.cpp b12110`. The [release plan](https://github.com/bajor/unpolar-architecture/blob/main/docs/25-roadmap.md#254-releases-after-bootstrap)
sets the following targets for the engine.

- **R2 (target before mid-2027):**
  evolves `unpolar-inference` into a shared Rust core with pragmatic type-level
  design (`ENG-02a`), Static Arena + `TCB-01` + correctness-first `FORM-01`/`FORM-02`,
  compile-time-selectable Apple CPU/Accelerate and macOS Metal adapters over
  existing `ggml` kernels (`ggml.patches[]` under `POL-01`), independent
  `tok-bpe-bytelevel` tokenizer enforcing Single Vocab Ownership (`TOK-02`),
  and declarative `cargo xtask` build configurator (`BUILD-01`), gated by the
  physical `floor-ipad` Rust memory spike (`ENG-01`). `ENG-05` removes
  `llama.cpp` and `BasalRuntime` in R2
  ([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-rust-engine.md)).
  See [docs/r2-engine-architecture.md](docs/r2-engine-architecture.md).
- **R3:** optimize the engine on Mac and iPad, with initial screening on Linux.
- **R4:** expand support to desktop Chrome and Firefox and plan for Firefox
  on Android. Android delivery can follow the desktop release.
- **R5:** after `R4-08` and `BYOM-01`, support compliant user-imported models,
  optional Core ML / ANE and imported sites. See the
  [model import design prerequisites](docs/r2-model-requirements.md).
- **R6:** add full `windows-cuda` and `linux-cuda` builds (`ENG-R6-01`) and
  open model tuning.

## Commands

```sh
make install-hooks   # install untracked .git/hooks wrappers (chaining Entire safely)
make check-fast      # portable checks and tests, plus Swift format and lint on macOS
make check-skills       # verify vendored skills against skills.lock.json (SKL-01)
make gen-arch-diagram   # regenerate docs/diagrams/architecture.svg from Package.swift
make check-arch-diagram # advisory/nightly architecture diagram drift check (DIAG-01)
make check-perf-reports # advisory/weekly PERF-12 performance report check against unpolar-performance
make check              # full macOS verification including Swift 6 strict build and tests
```

For R2 development, the pre-push hook runs `make check-fast` on Linux without
Xcode and `make check` on macOS. Both also verify the inference contract and
performance sync. Run `make check` on a Mac to verify Swift changes.

The performance site needs Python 3.12 or later. On Linux the hook looks for
a compatible `python3` or versioned interpreter on your PATH. Set `PYTHON`
to select a specific interpreter.
