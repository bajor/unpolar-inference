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

## R2, R3 & R4 Modular Engine Roadmap (`ADR-0071`, `ADR-0074`, `ADR-0075`, `ADR-0084`)

R1 runs only bundled `basal` defaults (`basal-omni-pico` on macOS, `pico-t` on
iOS/iPadOS) on Swift 6 `DecisionKit` over `llama.cpp b12110`. Post-R1 delivery
is split across three releases
([ADR-0084](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0084-r2-engine-first-type-design-and-hardening.md)):

- **R2 (Engine-first, before DSS June 2027, unblocked from `BYOM-01`):**
  evolves `unpolar-inference` into a shared Rust core with pragmatic type-level
  design (`ENG-02a`), Static Arena + `TCB-01` + correctness-first `FORM-01`/`FORM-02`,
  compile-time-selectable Apple CPU/Accelerate and macOS Metal adapters over
  existing `ggml` kernels (`ggml.patches[]` under `POL-01`), independent
  `tok-bpe-bytelevel` tokenizer enforcing Single Vocab Ownership (`TOK-02`),
  and declarative `cargo xtask` build configurator (`BUILD-01`), gated by the
  physical `floor-ipad` Rust memory spike (`ENG-01`). `ENG-05` removes
  `llama.cpp` and `BasalRuntime` in R2
  ([ADR-0075](https://github.com/bajor/unpolar-architecture/blob/main/docs/adr/0075-r2-before-the-talk-and-one-rust-engine.md)).
  See [docs/r2-engine-architecture.md](docs/r2-engine-architecture.md).
- **R3 (BYOM & Core ML ANE, gated by `BYOM-01`):** adds **any compliant
  user-imported dense model** (`BYOM-01`..`BYOM-06`, `ADR-0071`, `ADR-0082`)
  and optional Core ML / ANE (`ANE-01`). See
  [docs/r2-model-requirements.md](docs/r2-model-requirements.md) for the six
  open R3 BYOM design questions that block R3 implementation.
- **R4 (Full CUDA builds & open model tuning):** activates full
  `windows-cuda`/`linux-cuda` engine builds and CI CUDA runners (`ENG-R4-01`).

## Commands

```sh
make install-hooks   # install untracked .git/hooks wrappers (chaining Entire safely)
make check-fast      # fast quality, purity, license, skills, hygiene, format, and lint gates
make check-skills       # verify vendored skills against skills.lock.json (SKL-01)
make gen-arch-diagram   # regenerate docs/diagrams/architecture.svg from Package.swift
make check-arch-diagram # advisory/nightly architecture diagram drift check (DIAG-01)
make check-perf-reports # advisory/weekly PERF-12 performance report check against unpolar-performance
make check              # full host verification including Swift 6 strict build and tests
```
