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

## Commands

```sh
make install-hooks   # install untracked .git/hooks wrappers (chaining Entire safely)
make check-fast      # fast quality, purity, license, skills, hygiene, format, and lint gates
make check-skills    # verify vendored skills against skills.lock.json (SKL-01)
make check           # full host verification including Swift 6 strict build and tests
```
