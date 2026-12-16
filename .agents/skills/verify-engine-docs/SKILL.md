---
name: verify-engine-docs
description: "Check that docs/engine, the single source of truth for the portable Rust engine's design, decisions and diagrams, is complete and was updated by every change to the engine (gate ENG-04). Use before every push, before opening a pull request, and whenever engine/**, the Rust manifests, contract/engine/** or Sources/RustRuntime/** change."
---

# verify-engine-docs

`docs/engine/` is the only home of the portable Rust engine's design
(design, decisions, diagrams). This skill proves two things before a push:
the documentation is internally sound, and an engine change carried its
documentation change in the same pull request.

## Run

From the repository root:

```bash
python3 tools/inference check-engine-docs --base origin/main
```

Expected result: `check-engine-docs: PASS`. `make check` and the CI job
`check-fast-portable` run the same check (with the PR's base in CI).

## What it checks

1. `docs/engine/scope.json` exists and lists the documentation paths, the
   watched engine paths and the required files; every required file exists.
2. Every relative link in `docs/engine/**/*.md` resolves, and every
   `#anchor` matches a heading of its target document.
3. Every `docs/engine/diagrams/*.svg` is valid SVG with a `viewBox`, is
   linked by at least one document, and equals the output of
   `docs/engine/diagrams/generate.py` (no hand-edited diagrams).
4. With a base: if any watched path (for example `engine/**`,
   `Cargo.toml`, `contract/engine/**`, `Sources/RustRuntime/**`) was added,
   changed or deleted, some file under `docs/engine/` changed too.

## When it fails

- **Engine paths changed without a docs/engine change:** update
  `design.md` or add an `ED-NN` entry to `decisions.md` that records what
  changed and why. Never touch a document only to silence the check; the
  owner reviews the documentation change with the code (POL-02).
- **A diagram differs from the generator:** edit
  `docs/engine/diagrams/generate.py`, run
  `python3 docs/engine/diagrams/generate.py docs/engine/diagrams`, commit
  both.
- **A link or an anchor is broken:** fix the link, or the heading it
  points at.

Never edit `docs/engine/scope.json` to drop a watched path so that a change
passes; a change to the scope is itself reviewed by the owner.

## After the merge

`github.com/bajor/unpolar-architecture` pins the documentation commit in
its `engine-docs.lock.json`. After a docs/engine change merges to `main`,
move that pin there and run its `verify-engine-docs-sync` skill.
