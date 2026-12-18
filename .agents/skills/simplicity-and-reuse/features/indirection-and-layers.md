# Indirection and layers

Verify that every new abstraction, interface, strategy, adapter, configuration
option, or dependency earns its complexity for the current requirement rather
than adding speculative flexibility.

## Sub-features

- `layer-single-implementation`: detects strategy patterns, factories,
  interfaces, or adapters created for a single fixed behavior with no current
  second implementation.
- `layer-passthrough`: detects one-caller wrappers or forwarding layers that
  repeat the same signature without hiding meaningful complexity or policy.
- `layer-speculative-config`: detects unrequested feature flags, configuration
  knobs, or generalization hooks not required by the request or acceptance
  criteria.
- `layer-dependency`: detects new third-party dependencies when a small direct
  implementation, existing code, or standard library API satisfies the request.

## How to get to it (user POV)

- Run `simplicity-and-reuse` on any change that adds types, protocols,
  interfaces, helper modules, configuration keys, or dependencies.

## Driving it with inspect_diff.py and caller inspection

Preconditions:

- `scope.json` lists the touched files and diff statistics.
- The request and acceptance criteria are known.

- **Inventory new layers.** List every new interface, protocol, abstract class,
  strategy, factory, registry, adapter, wrapper function, config option, and
  added dependency in the diff.
- **Count current uses.** Inspect all callers and implementations in the
  repository for each new abstraction. Verify whether a second real
  implementation or boundary contract exists today (such as a documented
  external I/O seam needed for deterministic testing).
- **Compare with a concrete simpler alternative.** Sketch the direct
  implementation without the extra layer and check whether it satisfies the
  exact request, acceptance criteria, and testability requirements.
- **Flag needless indirection.** When the direct implementation meets the same
  requirements with lower reader load and no loss of correctness, security, or
  measured performance, emit a `blocking` finding (`unnecessary-indirection`)
  with `file:line`, evidence of single fixed use, and the concrete direct
  replacement.
- **Record justified abstractions.** When an abstraction protects a real
  boundary (for example, isolating external I/O, clock, or platform APIs) or
  serves multiple live implementations, keep it and record the reason under
  `Retained helpers and intentional duplication`.

## Gotchas

- Test-only mocking of internal collaborators is not a valid reason to add a
  strategy or interface layer. Reserve seams for real external boundaries or
  multiple active implementations.
- Do not remove a boundary that genuinely separates domain policy from volatile
  infrastructure when the repository's architecture or `AGENTS.md` requires
  that separation.
