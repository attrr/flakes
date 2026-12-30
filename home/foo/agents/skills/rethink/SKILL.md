---
name: rethink
description: Read-only design step-back when a requested change or current plan feels awkward, overly complex, or fights the existing codebase.
---

Do not edit code yet. Work directly in this session unless asked to fan out.

## Method

1. Separate the desired **observable outcome** from the **assumed mechanism** embedded in the request or current draft.
2. Pinpoint where the current approach conflicts with the codebase, duplicates existing machinery, or piles on special cases.
3. Check whether relaxing incidental constraints, wording, or forced unification unlocks a simpler design using existing building blocks—two small direct paths often beat one flag-heavy shared path.

## Output

Present concisely: (1) where the current approach fights the codebase, (2) a simpler alternative that achieves the core outcome, and (3) its trade-offs or relaxed assumptions.
