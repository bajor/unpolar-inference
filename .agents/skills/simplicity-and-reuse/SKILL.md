---
name: simplicity-and-reuse
description: >-
  Verify before publication or trail creation that a change uses the simplest
  correct implementation, reuses existing repository code, standard libraries,
  platform APIs, and installed dependencies, avoids unnecessary indirection or
  parallel implementations, and keeps touched code readable within repository
  limits.
---

# Simplicity and reuse verification

Audit a change against its merge base, request, and acceptance criteria before
publishing a branch, opening a pull request, or creating a trail. Verify that
the change reuses authoritative implementations instead of duplicating rules,
avoids unnecessary layers and dependencies, and keeps touched code concise and
readable without trading away correctness, security, or measured performance.

This skill complements, rather than replaces, `test-unit-review` (unit test
minimality) and `blast-radius` (runtime downstream breakage proofs). Do not
duplicate their audits here; run them separately when their scope applies.

## Launch

Run the read-only scope helper from the target repository root (or pass
`--repo <path>`) against the merge base before reviewing code:

```sh
python3 <skill-dir>/scripts/inspect_diff.py scope \
  --repo . \
  --base main \
  --evidence-dir /tmp/simplicity-and-reuse-proof
```

No background daemon, network call, or credential is needed. To include
uncommitted working-tree edits during a local pre-commit check, pass
`--include-working-tree`. A review performed on a dirty working tree cannot
certify a final pushed commit; re-run against the final committed `HEAD` before
publication.

## Doctor

Verify git availability, repository state, merge-base resolution, and file
readability before starting the review:

```sh
python3 <skill-dir>/scripts/inspect_diff.py doctor --repo . --base main
```

Expected output: `[doctor] OK (errors=0)`. If `doctor` fails (missing base ref,
invalid option combination, detached unreachable history, or an unreadable
changed file), stop and report `BLOCKED`. Valid binary assets (such as images
or archives) are recorded as `binary` in `scope.json` without blocking
`doctor`. Never pass a review when scope extraction fails or a changed file
cannot be read.

## Drive

Run `doctor` and `scope` first, read every discovered `AGENTS.md` (repository
root and any nested `AGENTS.md` in touched directories) to obtain
repository-specific limits (file length, function length, nesting depth,
naming, and typing rules), and confirm you have the user request and acceptance
criteria for the change. Missing request/acceptance context or an unreadable
changed file produces `BLOCKED`.

Walk the three verification maps in [features/README.md](features/README.md)
against the diff and every touched file:

1. **Reuse and DRY (`features/reuse-and-dry.md`):**
   - Inspect affected callers and sibling modules.
   - Search the repository (using structural code-graph tools when available,
     plus multiple grep queries across synonyms and directory trees), the
     language standard library, platform SDK APIs, and already-installed
     dependencies in manifests/lockfiles.
   - Record every location and query searched. An empty search alone is not
     proof that no reusable code exists.
   - Flag copied rules or validators when an authoritative implementation
     already exists, new helpers that duplicate a standard library or platform
     API, and parallel implementations or glue code that joins a second
     implementation to the first instead of reusing the first.
   - Apply DRY to behavior and rules, not superficial text similarity. Do not
     demand a shared helper merely because two unrelated operations look alike.
2. **Indirection, layers, and dependencies (`features/indirection-and-layers.md`):**
   - Inspect every new utility, helper, wrapper, interface, strategy, adapter,
     configuration option, or dependency.
   - Require a concrete reason why existing code cannot meet the requirement.
   - Flag strategy/adapter/interface layers created for one fixed behavior,
     one-caller pass-through wrappers, speculative configuration or flags, and
     unjustified dependencies.
   - Accept clean reuse changes and justified new helpers for distinct behavior
     without forcing speculative abstractions.
3. **Readability, complexity, and types (`features/readability-and-types.md`):**
   - Check touched files and functions against limits in `AGENTS.md` (when
     `AGENTS.md` omits explicit numbers, use fallback review signals: hand-written
     source files over 1000 lines, functions over 30 lines, nesting depth of 3
     or more control-flow levels, or mixed responsibilities/abstraction levels
     in one function).
   - Check intent-revealing names, unexplained magic literals, dead code
     (unused imports, parameters, variables, branches, or functions introduced
     or left behind in touched code), and types that admit invalid states (such
     as correlated boolean flags instead of enums or sum types).
   - Compare every flagged construct with a concrete simpler alternative
     (direct call to existing implementation, inlining, guard-clause flattening,
     focused extraction, or tighter domain type).
   - Never trade correctness, readability, security, or measured performance
     for fewer lines.

## Evidence

Save the machine-readable scope artifact via `--evidence-dir` (default
`/tmp/simplicity-and-reuse-proof/scope.json`) and emit a structured review
report with every section below populated. Do not omit sections or accept an
author's unsupported claim of simplicity. This skill checks for concrete
simpler alternatives and unexamined reuse candidates; it does not certify a
mathematical minimum.

```markdown
## Simplicity and Reuse Review

- **Verdict:** PASS | FAIL | BLOCKED
- **Base commit:** `<full-40-char-sha>` (`<base-ref>`)
- **Source commit:** `<full-40-char-sha>` (`clean` | `dirty working tree - non-final`)
- **Limits source:** `<path(s) to AGENTS.md or "none found; fallback signals used">`
- **Scope evidence:** `<path to scope.json>`

### Reviewed files
- `<path>` (`A|M|D|R`, `+<added>/-<deleted>`, `<total-lines>` lines)

### Searched for reusable code
- **Repository (code graph / grep / directories):** `<queries and paths checked>`
- **Affected callers and sibling modules:** `<files inspected>`
- **Standard library and platform APIs:** `<APIs/modules checked>`
- **Installed dependencies:** `<manifests/lockfiles checked>`

### Findings
- `[SR-1]` (`blocking` | `dismissed`) `<category>` at `<file>:<line>`
  - **Rule:** `<concise rule violated>`
  - **Evidence:** `<exact symbol, existing authoritative file:line, or measured depth/lines>`
  - **Simpler alternative:** `<concrete replacement, reuse target, flattening, or extraction>`
  - **Disposition:** `unresolved` | `fixed` | `dismissed: <concrete reason>`

(Write `None.` when there are zero findings.)

### Retained helpers and intentional duplication
- `<file>:<line>` (`<symbol>`): `<concrete reason existing code/stdlib cannot meet the requirement>`

(Write `None.` when no new helper, abstraction, or intentional duplication was introduced.)
```

### Publication blocking rules

- **FAIL** blocks publication whenever any finding has `Disposition: unresolved`.
- **BLOCKED** blocks publication whenever `doctor` fails, a changed file is
  unreadable, request/acceptance context is missing, or a reuse candidate was
  not examined.
- **Stale review** blocks publication whenever the source commit changes after
  the review; re-run against the final source commit.
- **PASS** requires zero unresolved findings, zero unexamined reuse candidates,
  a clean final source commit, and a recorded reason for every retained helper
  or accepted duplication.

## Cleanup

This skill edits nothing in the target repository and starts no background
processes. Leave `/tmp/simplicity-and-reuse-proof/scope.json` intact as proof
for the pull request or trail description. Remove only disposable fixture
repositories created during skill qualification, never the evidence directory.

## Helpers

- [`scripts/inspect_diff.py`](scripts/inspect_diff.py): Python 3 standard
  library helper supporting `doctor` and `scope` with `--repo`, `--base`,
  `--head`, `--include-working-tree`, and `--evidence-dir`.
- [`features/README.md`](features/README.md): Index of verification maps
  covering reuse/DRY, indirection/layers, and readability/types.
