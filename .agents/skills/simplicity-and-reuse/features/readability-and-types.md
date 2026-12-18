# Readability and types

Verify that touched files and functions stay concise, flat, self-explanatory,
free of dead code and unexplained literals, and backed by types that forbid
invalid states, using the repository's own `AGENTS.md` limits first.

## Sub-features

- `readability-size-and-nesting`: detects hand-written files or touched
  functions that exceed `AGENTS.md` bounds (or fallback signals: files over 1000
  lines, functions over 30 lines, nesting depth of 3 or more control-flow
  levels) or mix multiple responsibilities and abstraction levels.
- `readability-names-and-literals`: detects misleading or cryptic identifiers
  and unexplained magic literals whose meaning is not clear at the call site.
- `readability-dead-code`: detects unused imports, unused parameters, unused
  variables, unreachable branches, or obsolete helpers left behind in touched
  code.
- `readability-invalid-states`: detects boolean flag combinations or raw
  unvalidated primitives that allow invalid domain states where an enum, sum
  type, or validated domain type prevents them.

## How to get to it (user POV)

- Run `simplicity-and-reuse` on any hand-written source change before
  publication or trail creation.

## Driving it with inspect_diff.py and source inspection

Preconditions:

- `scope.json` contains `agents_md_files` and per-file `metrics` (line counts
  and function line spans and nesting depths for touched source files).

- **Load repository limits.** Read the discovered `AGENTS.md` files first and
  note any stated file-line limit, function-line limit, nesting limit, naming
  rule, or typing rule. Exclude generated files, lockfiles, and fixtures from
  hand-written line-count caps.
- **Inspect metrics from `scope.json`.** Review every touched file whose line
  count exceeds the repository limit and every touched function whose length or
  nesting depth exceeds the limit (or fallback signals: >30 lines or nesting
  depth >= 3).
- **Check cohesion and clarity in touched functions.** Read each touched
  function in full. Look for mixed responsibilities, mixed abstraction levels,
  deep conditional ladders that can flatten via guard clauses or early returns,
  unclear names, unexplained literals, and dead code or unused parameters.
- **Check type-level invariants.** Inspect newly added or modified data models,
  function parameters, and state fields for mutually exclusive booleans or raw
  primitives that should be enums, sum types, or validated domain types.
- **Report concrete improvements.** For each confirmed issue, emit a `blocking`
  finding (`readability-complexity`, `dead-code`, `unexplained-literal`, or
  `invalid-state-type`) citing `file:line`, measured lines/nesting or exact
  construct, and a concrete extraction, flattening, naming, or type-narrowing
  change.

## Gotchas

- Never demand compressing clear multi-line logic into cryptic one-liners to
  hit an arbitrary line count. Readability and correctness outrank raw line
  count.
- Do not flag unrelated legacy code in untouched parts of a file unless the
  change worsened it or left newly dead code behind.
- Do not invent repository-specific numeric thresholds when the repository's
  `AGENTS.md` defines different bounds; `AGENTS.md` always takes precedence.
