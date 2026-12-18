# Simplicity and reuse verification map

This directory holds the verification maps for `simplicity-and-reuse`. Read this
index before auditing a diff, then apply each map to every file listed in
`scope.json`.

## Baseline preconditions

- Run `scripts/inspect_diff.py doctor --repo <repo> --base <base>` and require
  `[doctor] OK (errors=0)`.
- Run `scripts/inspect_diff.py scope --repo <repo> --base <base> --evidence-dir <dir>`
  and read `<dir>/scope.json`.
- Read every `AGENTS.md` file listed in `scope.json` to collect repository-owned
  limits and conventions.
- Read the request and acceptance criteria for the change before judging whether
  a helper, layer, or option is necessary.

## Driving conventions

- Inspect the complete diff against the recorded `base_commit`, plus surrounding
  context and affected callers in each touched file.
- Search multiple terms and candidate modules before concluding that no reusable
  implementation exists.
- Prefer exact `file:line` citations over general claims.
- Keep `scope.json` after the review as proof of the exact commits and files
  inspected.

## Proof and skip reporting

- Every review report records `base_commit`, `source_commit`, all reviewed
  files, every searched location, all findings with a simpler alternative, and a
  rationale for each retained helper or accepted duplication.
- If a file cannot be read, a reuse candidate cannot be inspected, or the
  change's requirements are absent, report `BLOCKED` and name the exact gap.
- Never report a clean pass when any check in this map was skipped.

## Features

- [Reuse and DRY](./reuse-and-dry.md) covers existing repository solutions,
  copied rules, parallel implementations, standard library/platform APIs, and
  clean reuse boundaries.
- [Indirection and layers](./indirection-and-layers.md) covers unnecessary
  strategies, adapters, wrappers, speculative configuration, and unjustified
  dependencies.
- [Readability and types](./readability-and-types.md) covers repository line
  and nesting limits, function cohesion, intent-revealing names, unexplained
  literals, dead code, and invalid-state types.
