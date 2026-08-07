# Codex-to-Grok Fleet protocol (v3)

Shared operating contract for Codex (or any orchestrator) driving Fleet v3.

## Purpose

Use Grok as the high-volume workhorse. The orchestrator owns task design, quality
bars, blind critic review, architectural judgment, acceptance, and user updates.

Default posture: **high fan-out + Gauntlet**. Compact single jobs only for tiny work.

## Commands

```powershell
$fleet = "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1"

& $fleet broker-start
& $fleet gauntlet-bar <project> --goal "..."
& $fleet wave plan <project> --goal "..." --parents 16 --slots 4
& $fleet wave start <project> --hours 2

& $fleet submit <project> <worker> --owner "codex:<project>" --mode read|edit `
    --role builder|critic|planner|scout --package <id> --bar <path> --task "..."
& $fleet gauntlet <project> [--package <id>]
& $fleet poll --project <project> --owner "codex:<project>"
& $fleet poll <job-id> --details
& $fleet review <job-id> --decision accept|revise|reject --note "<evidence>"
& $fleet revise <job-id> --task "<focused correction>"
```

## Rules

- Capacity defaults are high; respect `GROK_FLEET_MAX_SLOTS`.
- Idle broker only polls local files (no model calls).
- Prefer independent packages in parallel; do not split tightly coupled work.
- Every quality-critical package needs a **concrete bar** and a **blind critic**.
- Accept only after critic pass (or log an explicit human override).
- Max **3** revise rounds per package (anti-thrash).
- Read jobs: no shell/git/tests under dontAsk. Edit jobs: isolated worktrees; no commit/merge/push.
- Broker leaves cannot spawn nested agents. Wave parents may spawn ≤4 leaves (depth 1).
- Wave parents must be WMI-detached (fleet wave start does this).
- Poll compact first; `--details` only for the package under review.
- Stay active until packages are terminal; update the user at least every ~60s during burns.
- Keep user updates short: decision, material change, blocker, next action.
