# Pure group and render determinism

Verifies that repeated diagram renders of an unchanged tree are byte-for-byte
identical (zero timestamps) and that `DecisionContract` and `ModelAdmission`
form the exact `PURE-01` group in the rendered SVG.

## Sub-features

- `det-repeat-render` runs the generator twice and compares raw bytes and
  SHA-256 digests.
- `det-no-timestamps` confirms rendered SVG output contains no dates, times, or
  volatile metadata.
- `det-pure-group` verifies `<g data-group="pure" data-gate="PURE-01">` contains
  `DecisionContract` and `ModelAdmission` and no other target.

## How to get to it (user POV)

- Run `python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py verify-determinism`.
- Run `python3 tools/inference gen-arch-diagram --stdout` twice and diff the
  outputs.

## Driving it with `verify_architecture_diagram.py`

Preconditions:

- Clean repository checkout with `Package.swift` and
  `docs/diagrams/architecture.svg`.

- **Verify determinism and pure group.** Run
  `python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py verify-determinism --evidence-dir /tmp/architecture-diagram-proof`.
  Exit code `0`, stdout prints `[verify-determinism] OK (errors=0)`, and
  `/tmp/architecture-diagram-proof/report.json` shows identical
  `render_1_sha256`, `render_2_sha256`, and `committed_sha256`, with
  `pure_group_targets: ["DecisionContract", "ModelAdmission"]`.
- **Direct CLI byte check.** Run
  `diff -u <(python3 tools/inference gen-arch-diagram --stdout) docs/diagrams/architecture.svg`.
  Exit code `0` with empty diff.

## Gotchas

- Pure target membership is derived from `PURE_CORE_ALLOWED_IMPORTS` in
  `tools/lib/source_checks.py`; never duplicate the pure-target list in a second
  file.
- If a future card changes pure targets under `PURE-01`, update the single
  source of truth under `POL-01` review and regenerate the diagram.
