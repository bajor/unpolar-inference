# Reuse and DRY

Verify that the change reuses authoritative repository implementations, standard
library calls, platform APIs, and installed dependencies instead of copying
behavior or building parallel paths, while refusing to force bogus shared
abstractions across unrelated operations.

## Sub-features

- `reuse-repo-validator`: detects copied validation, parsing, formatting, or
  domain rules when the repository already has an authoritative implementation.
- `reuse-stdlib-platform`: detects new helpers or dependencies that duplicate
  the language standard library, platform SDK, or an installed dependency.
- `reuse-parallel-bridge`: detects a second implementation joined to or bridged
  beside the first instead of reusing or extending the authoritative one.
- `reuse-boundary-discipline`: accepts clean reuse and justified new helpers for
  distinct behavior without demanding speculative shared abstractions.

## How to get to it (user POV)

- Run `simplicity-and-reuse` before publishing a branch, opening a pull request,
  or creating a trail on any git repository diff.

## Driving it with inspect_diff.py and code search

Preconditions:

- `scope.json` exists with exact `base_commit`, `source_commit`, and
  `changed_files`.
- Every changed file is readable.

- **List new symbols.** Read the diff and list every new function, method, type,
  validator, parser, utility, or dependency introduced by the change.
- **Search the repository.** Query the codebase using structural search (such as
  a code graph tool if present) and targeted grep searches across domain terms,
  synonyms, sibling modules, and shared utility directories. Record every path
  and query searched.
- **Inspect affected callers.** Read callers of modified or newly introduced
  symbols to see how neighboring code already solves the same task.
- **Check standard library, platform APIs, and manifests.** Compare each new
  helper against the language standard library, platform SDKs, and installed
  dependencies listed in repository manifests (`package.json`, `Package.swift`,
  `pyproject.toml`, `Cargo.toml`, `go.mod`, or equivalents). Record what was
  checked.
- **Flag copied rules and parallel bridges.** When existing code already owns
  the rule or behavior, emit a `blocking` finding (`duplicate-rule`,
  `stdlib-duplication`, or `parallel-implementation`) naming the exact new
  `file:line`, the authoritative existing `file:line` or API, and how to reuse
  it directly.
- **Verify justified helpers and distinct behavior.** When two snippets look
  superficially alike but enforce independent domain rules that change for
  different reasons, do not flag them as duplication. For each justified new
  helper, record its rationale under `Retained helpers and intentional
  duplication`.

## Gotchas

- An empty single-keyword grep is not proof of no reusable code. Search by
  behavior, return type, and sibling directory structure before concluding a
  helper is novel.
- Joining a second implementation onto an existing one (for example, wrapping a
  duplicate parser in a fallback chain or syncing a second copy of a rule list)
  still violates DRY even if it references the first implementation.
- Never force two unrelated workflows into one shared helper solely to reduce
  line count; coupling independent policies increases maintenance cost.
