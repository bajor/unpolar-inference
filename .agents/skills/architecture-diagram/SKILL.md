---
name: architecture-diagram
description: Regenerate and verify docs/diagrams/architecture.svg from Package.swift in github.com/bajor/unpolar-inference (DIAG-01). Use before pushing whenever Package.swift targets or target dependencies change, or when running the advisory/nightly architecture diagram check.
---

# Architecture diagram (`github.com/bajor/unpolar-inference`, `DIAG-01`)

Repository-level verification skill for keeping the committed SwiftPM target
dependency diagram [`docs/diagrams/architecture.svg`](../../../docs/diagrams/architecture.svg)
byte-for-byte equal to a fresh deterministic render of `Package.swift` (`DIAG-01`,
`066d`). The surface is the repository itself (`Package.swift` and
`docs/diagrams/architecture.svg`), not a running app.

Core workflow rule:

1. **Regenerate** `docs/diagrams/architecture.svg` via `make gen-arch-diagram`
   whenever `Package.swift` targets or target dependencies change.
2. **Compare** with `make check-arch-diagram` (advisory/nightly `DIAG-01`; does
   not block `make check-fast` or `.githooks/pre-commit` per `ADR-0064`).
3. **Commit** the regenerated `docs/diagrams/architecture.svg` in the same
   change before pushing.
4. **Never hand-edit `docs/diagrams/architecture.svg`**, and **never edit the
   generator** (`tools/lib/arch_diagram.py`) to silence drift.

## Launch

Run from the root of `github.com/bajor/unpolar-inference`:

```sh
make gen-arch-diagram
make check-arch-diagram
```

Run the scripted verification suite with proof capture (read-only on the
working tree):

```sh
python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py all \
  --evidence-dir /tmp/architecture-diagram-proof
```

Underlying single-source CLI commands:

- `python3 tools/inference gen-arch-diagram` — renders `Package.swift` into
  `docs/diagrams/architecture.svg` (`--stdout` prints SVG without writing).
- `python3 tools/inference check-arch-diagram` — re-renders `Package.swift` in
  memory and verifies byte-for-byte equality with `docs/diagrams/architecture.svg`.

## Doctor

Run the read-only health check first whenever anything looks off:

```sh
python3 .agents/skills/architecture-diagram/scripts/verify_architecture_diagram.py doctor
```

Expected: `[doctor] OK (errors=0)`. Confirms `Package.swift`, `tools/inference`,
`tools/lib/arch_diagram.py`, committed `docs/diagrams/architecture.svg` (as a
regular file, not a symlink), and `.claude/skills/architecture-diagram/SKILL.md`
harness discovery.

## Drive

Follow the feature map under [features/README.md](features/README.md):

1. **Regenerate and commit on manifest edits:**
   [features/regenerate-and-commit.md](features/regenerate-and-commit.md) ->
   `make gen-arch-diagram && make check-arch-diagram`
2. **Advisory drift check (`DIAG-01`):**
   [features/check-drift.md](features/check-drift.md) ->
   `make check-arch-diagram` / `verify_architecture_diagram.py check`
3. **Determinism and `PURE-01` group verification:**
   [features/pure-group-and-determinism.md](features/pure-group-and-determinism.md) ->
   `verify_architecture_diagram.py verify-determinism`

## Evidence

Pass `--evidence-dir /tmp/architecture-diagram-proof` to
`verify_architecture_diagram.py all` after regenerating and before pushing.
Proof files written:

- `/tmp/architecture-diagram-proof/report.json` — command status, checked
  diagram path (`docs/diagrams/architecture.svg`), SHA-256 of two independent
  renders, declared `PURE-01` group members (`DecisionContract`, `ModelAdmission`),
  and total error count (`0` on pass).
- `/tmp/architecture-diagram-proof/summary.md` — concise human-readable summary.

Expected stdout lines:

- `[doctor] OK (errors=0)`
- `[check] OK (errors=0)`
- `[verify-determinism] OK (errors=0)`
- `Overall: PASS (total_errors=0)`

## Cleanup

`doctor`, `check`, `verify-determinism`, and `all` are strictly read-only on
the repository checkout. If you created disposable negative test directories
(for example under `/tmp/arch-diagram-neg-*`), remove only those temporary
directories while preserving `/tmp/architecture-diagram-proof`:

```sh
rm -rf /tmp/arch-diagram-neg-*
```

## Helpers

- [`scripts/verify_architecture_diagram.py`](scripts/verify_architecture_diagram.py):
  executable stdlib-only verifier delegating to `tools/lib/arch_diagram.py`
  with subcommands `doctor`, `check`, `verify-determinism`, and `all`, plus
  `--repo-root` and `--evidence-dir`.
- [`features/README.md`](features/README.md): index of all `DIAG-01`
  verification features and their entry points.
