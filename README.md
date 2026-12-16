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

## R2 Multi-Model Roadmap & Prerequisite (`BYOM-01`)

R1 runs only bundled `basal` defaults (`basal-omni-pico` on macOS, `pico-t` on
iOS/iPadOS). In R2 (`ADR-0071`), `DecisionKit` will be adapted to run **any
compliant user-imported model** on iOS/iPadOS and macOS that satisfies the
joint requirements of `unpolar-performance`, this inference engine
(`unpolar-inference`), and the host application.

- **Hard pre-implementation blocker (`BYOM-01`):** see
  [docs/r2-model-requirements.md](docs/r2-model-requirements.md) for the
  engine-determined model qualification criteria, required `DecisionKit`
  adaptations, and open design questions that must be completed and
  owner-approved before any R2 engine implementation starts.

## R2 Portable Rust Engine (design)

From R2 the decision engine becomes a portable Rust library in `engine/`,
configured by target profiles. Its design, decisions and diagrams have one
home: [docs/engine/](docs/engine/README.md). Nothing in it changes R1.

- **Will a model run with this engine?** Card PE-14 adds an agent skill
  that runs `admit` for a GGUF file and a profile and prints the admitted
  plan or the refusal with its rule and number
  ([design §7](docs/engine/design.md#7-which-models-the-engine-admits)).
  Until it exists, the admission rules are in that section.
- `make check-engine-docs` checks that the documentation is complete and
  that an engine change updated it (gate ENG-04).

## Commands

```sh
make install-hooks   # install untracked .git/hooks wrappers (chaining Entire safely)
make check-fast      # fast quality, purity, license, skills, hygiene, format, and lint gates
make check-skills    # verify vendored skills against skills.lock.json (SKL-01)
make check-engine-docs  # docs/engine is complete and updated with every engine change (ENG-04)
make check           # full host verification including Swift 6 strict build and tests
```
