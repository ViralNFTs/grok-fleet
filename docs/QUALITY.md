# Fleet quality posture (v3)

Updated: 2026-08-07

## Rule

Ship quality, not noise. Bugs + tests + complete useful features only.

- **Gauntlet bar** required for quality burns (`gauntlet/BAR.md`).
- **Blind critic** before accept (builder self-grade is never final).
- **HARD CAP 3 rounds** per package / parent (anti-thrash).
- Prefer real production fixes over cosmetic thrash.

## Topology

- Default wave: up to **16 parents × 4 leaves** (project `lanes.json` or single-lane default).
- Broker leaves: high fan-out builders/critics without nesting.

## Protect rails (examples)

Project-specific rails live in `projects/<slug>/PROTECT.md`. Historical CadCam/TakeCut
rails remain in wave histories; new waves must restate protect text per lane.
