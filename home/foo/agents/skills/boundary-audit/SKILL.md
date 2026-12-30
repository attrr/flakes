---
name: boundary-audit
description: Read-only architectural audit of module, type, and layer boundaries to distinguish essential separation from accidental glue before structural changes.
---

Audit only—do not edit code. Work directly in this session unless asked to fan out. Default to the current changeset and its immediate neighbors unless pointed elsewhere.

## Method

1. Step outside the current directory layout, wrapper types, and internal plumbing, which always look necessary when inspected locally.
2. Trace the actual end-to-end flow from inputs and sources to observable outputs and side effects.
3. Separate justified boundaries from accidental ones:
   - **Justified**: enforces invariants, isolates distinct responsibilities, platforms, or lifecycles, or maintains clean one-way dependencies.
   - **Accidental**: pass-through forwarding layers, redundant conversions, mixed concerns (e.g., data generation tangled with orchestration), or reverse dependencies.

## Guardrails

- Do not flag intentional structural separation (platform, role, or concern directories) as redundant unless it creates glue code or forces callers to stitch state together.
- Do not propose merging unrelated responsibilities into one god file.

## Output

Report concisely: which boundaries should stay, which are accidental glue (and why), and how responsibilities should move.
