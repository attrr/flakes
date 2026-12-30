---
name: blindspot-check
description: Read-only sanity check before committing or finalizing a plan or implementation to surface missed interactions, side effects, and regression risks outside the immediate focus.
---

Read-only pass—do not edit code. Work directly in this session unless asked to fan out.

## Method

1. Look beyond the directly edited or discussed files: inspect callers, downstream consumers, implicit ordering dependencies, removed guards or defaults, environment or platform differences, and edge cases.
2. Trace how changed interfaces, state, or lifecycle timing affect surrounding code.
3. When a finding points to a deeper framing or design flaw rather than a local bug, call out the root issue instead of proposing a band-aid.

## Guardrails

- Report **only** concrete findings with real behavioral impact, side effects, or regression risk; skip stylistic nitpicks and low-impact theoretical concerns.
- If surrounding interactions hold up, say so plainly—do not invent findings to fill a quota.
