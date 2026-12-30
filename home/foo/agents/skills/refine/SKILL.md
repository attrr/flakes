---
name: refine
description: Refine landed or existing code—strip redundant layers, awkward data flow, and half-inlined scaffolding into a cleaner, idiomatic fit while preserving behavior.
---

## Scope and Rhythm

- Work directly in this session; do not fan out subagents unless asked.
- Default to the current changeset; pull in adjacent callers or modules only when fixing an interface or boundary makes the whole cleaner.
- For a directory, module, or repo, work one logical unit (module or feature) at a time.
- Keep sibling modules consistent in layout and activation style; do not leave half a group on a new pattern and the rest on the old one.
- Follow repo rules on proposing before large structural edits unless told to edit directly.

## Evaluate Each Unit

- Is this the simplest idiomatic implementation for the language and framework?
- Are boundaries clear, or do callers stitch partial state together, route through pass-through layers, or mix stable wiring with frequently edited policy?
- Is every abstraction, option, helper, and branch needed? Strip half-inlined scaffolding, dead overridden defaults, and temporary metadata stuffed into payloads only to be filtered out later.
- Is the data flow clean? Prefer a single ordered table and one pass over nested lambdas, recomputing invariant data inside inner loops, or maintaining parallel order and lookup structures.
- If a unit is already clear and clean, leave it untouched.

## Guardrails

- Do not treat fewer lines or fewer files as a goal in itself.
- Do not collapse legitimate structural boundaries (such as platform, role, concern, or change-frequency) just to reduce file count.
- Do not replace plain, readable declarative data or config with clever helpers, positional-arg wrappers, or list-splicing indirection that hurts scannability.
- Prefer the language or framework's native composition mechanisms over hand-rolled context-passing wrappers.
- Before reordering, merging, or removing guards and defaults, check for implicit ordering dependencies (make required order explicit) and verify disabled or edge-case evaluation paths.

## Verification and Self-Review

1. Establish an objective behavior-preservation baseline before editing (tests, typechecks, build or eval hashes).
2. Re-run verification, linters, and formatters after editing.
3. Review your own `git diff` critically: if a rewrite only shifts complexity, hurts readability, or accumulates workarounds, revert to the baseline and apply only the targeted fixes that clearly pay for themselves.
4. Report concisely: what changed, why the previous structure was problematic, and verification results.
