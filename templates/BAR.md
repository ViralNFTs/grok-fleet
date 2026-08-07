# Quality bar — {{PROJECT}}

Updated: {{UPDATED}}

## Goal

{{GOAL}}

## Non-negotiables

- (list hard requirements that cannot be waived)
- Protect rails honored (see PROTECT.md if present)

## Acceptance evidence (inspectable)

- [ ] Focused tests green for every touched behavior
- [ ] File:line proof for each material claim
- [ ] Diff is purposeful (no rename-only / empty theater)
- [ ] No merge/push performed by workers

## Fail examples (looks done but isn't)

- Summary claims success without evidence paths
- Self-graded pass without a blind critic
- Scope expansion beyond the package
- Weakened safety / protect rails

## Blind critic instructions

Judge only against this bar and produced artifacts (diff, tests, files).
Do not trust builder rationalizations. Prefer fail-closed when evidence is missing.
Decision must be one of: pass | revise | reject | escalate.
