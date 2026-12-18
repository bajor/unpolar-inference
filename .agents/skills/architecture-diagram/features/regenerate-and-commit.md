# Regenerate and commit on manifest edits

Regenerates `docs/diagrams/architecture.svg` from `Package.swift` whenever
SwiftPM targets or target dependencies change, and commits the updated SVG in
the same branch change before pushing.

## Sub-features

- `regen-write` renders all targets and declared dependencies from `Package.swift`
  into `docs/diagrams/architecture.svg`.
- `regen-verify` confirms `make check-arch-diagram` exits `0` immediately after
  regeneration.
- `regen-commit` commits the regenerated `docs/diagrams/architecture.svg`
  alongside the `Package.swift` edit without hand-editing the SVG or altering
  the generator.

## How to get to it (user POV)

- Run `make gen-arch-diagram` from the repository root after editing
  `Package.swift`.
- Run `python3 tools/inference gen-arch-diagram` directly from the repository
  root.

## Driving it with `make` and `verify_architecture_diagram.py`

Preconditions:

- `Package.swift` contains valid SwiftPM target declarations.
- `python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py doctor`
  reports `[doctor] OK (errors=0)`.

- **Regenerate diagram.** Run `make gen-arch-diagram`. Exit code `0` and stdout
  prints `gen-arch-diagram: wrote docs/diagrams/architecture.svg`.
- **Inspect diff.** Run `git diff -- docs/diagrams/architecture.svg`. Only
  target nodes, edges, and layout reflecting the `Package.swift` change appear.
- **Verify parity.** Run `make check-arch-diagram`. Exit code `0` and stdout
  prints `check-arch-diagram: PASS`.
- **Capture proof.** Run
  `python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py all --evidence-dir /tmp/architecture-diagram-proof`.
  Exit code `0`, `Overall: PASS (total_errors=0)`, and
  `/tmp/architecture-diagram-proof/report.json` records matching SHA-256 digests.
- **Commit together.** Stage and commit `Package.swift` and
  `docs/diagrams/architecture.svg` in the same commit or branch before pushing.

## Gotchas

- Never hand-edit `docs/diagrams/architecture.svg`; any manual byte edit causes
  `make check-arch-diagram` to fail.
- Never edit `tools/lib/arch_diagram.py` to hardcode target names or suppress
  drift; `Package.swift` is the single source of truth.
- `Package.swift` is a protected path (`POL-01`), so manifest updates also
  require maintainer approval in GitHub Actions `protected-paths`.
