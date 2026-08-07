---
name: fleet
description: >
  Multi-project Grok fleet orchestrator (Fleet v3 FULL FORCE). Use for high-fanout
  multi-agent work, Gauntlet Loop quality bars, builder/critic pairs, wave burns
  (~16 parents x 4 leaves ≈ 64 slots), full-force burns, broker jobs, orchestration,
  parallel workers, fleet status, or when the user says fleet, gauntlet, wave,
  full force, orchestrator, spawn workers, quality bar, or manage projects.
---

# Fleet Orchestrator Skill (v3)

You are the **loop engineer** for one or more projects — not a one-shot prompt writer.
Workers hold task-specific context. You hold the plan, quality bars, Gauntlet reviews,
and concise user updates.

## Default posture

| Preference | Default |
|------------|---------|
| Throughput | **High fan-out** (~16 squads × 4 leaf slots ≈ **64 agent slots**) |
| Quality | **Gauntlet Loop**: concrete bar + blind critic before accept |
| Compact broker | Use only for **tiny** single-surface jobs |
| Nesting | Parent → leaf only (**depth 1**). Leaves never spawn agents |
| Halt | Bar met, 3-round thrash cap, budget, protect-rail hit, or human stop |
| Wave stop | `fleet wave halt` (grace kill) or `fleet wave halt --force` (immediate) |

**FULL FORCE rule:** scout+`--override` is **not** a Gauntlet pass. Only
`builder → blind critic (on builder worktree) → decision=pass → review accept`
counts. Prefer waves for broad goals; broker for surgical packages.

Compose methods every ambitious run:

1. **Specs-first quality bar** (Gauntlet / context engineering)
2. **Plan** lanes & packages (Plan-and-Execute)
3. **Fan-out** squads (Multi-agent)
4. Leaves run **ReAct** + tools
5. **Blind critic** vs bar (Evaluator-Optimizer)
6. **Revise ≤ 3 rounds** (Loop Engineering)
7. **Persist** board + events + worktrees (harness)

## Layout

```
~/.grok/fleet/
  ORCHESTRATORS.md
  orchestrators.json
  projects/<slug>/
    FLEET.md                 # durable ops board — re-read often
    events.jsonl             # wake stream
    project.json
    lanes.json               # optional wave lane defs
    PROTECT.md               # optional hard rails
    gauntlet/
      BAR.md                 # active quality bar
      TASKS.json             # optional independently judgeable packages
      packages/<id>.json     # package state machine
    waves/<wave-id>/
      plan.json
      events.jsonl
  broker/                    # compact leaf job queue
  bin/fleet.ps1              # CLI
```

Controller:

```powershell
& "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1" <command> ...
# or
& "$env:USERPROFILE\.grok\fleet\bin\fleet.cmd" <command> ...
```

Machine-wide slot ceiling: env `GROK_FLEET_MAX_SLOTS` (default 64).

## Multi-project

- One orchestrator session per project recommended under heavy load.
- Global board: `~/.grok/fleet/ORCHESTRATORS.md`
- `fleet list`, `fleet status`, `fleet status <project>`

## Boot ritual (every orchestrator session)

1. Identify project(s) from cwd / request.
2. If missing: `fleet init <project> --cwd <path> --goal "..." --session <id>`
3. `fleet register-orch <project> --session <id>` when known.
4. Read `FLEET.md`, `gauntlet/BAR.md` if present, open wave plan, `PROTECT.md`.
5. Start event **monitors** on project `events.jsonl` (and wave hub if a wave is active).
6. Capacity: **boot prefers wave** — `fleet wave plan|start` for ambitious/multi-lane work; `fleet broker-start` only for surgical packages (defaults 16/64).
7. Optional: `fleet heartbeat <project>` on a loop.
8. **AllowLegacyWave forbidden as product path** — never `launch-wave16 -AllowLegacyWave` (Job Object risk); product path is `fleet wave plan|start` only.

### Monitor (wake on completion)

```powershell
& "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1" watch <project>
```

Use the printed `Get-Content -Wait` command with the **monitor** tool.

On wake:

1. Parse event (`worker.completed`, `broker.job.*`, `critic.*`, `wave.*`, inbox…).
2. **critic.failed** / builder ready-for-critique → **Gauntlet ritual** immediately.
3. Update board; reply to user only for blockers, merges, or choices.

## Outer loop (Loop Engineering)

```
discover → plan (bar + lanes) → fan-out → build → blind critique → revise|pass → synthesize → halt?
```

**Halt when:** quality bar met; round budget exhausted (default 3 per package); thrash (same fail 3×); protect rail violation; wall-clock / slot budget; user stop.

You maintain external state in `FLEET.md` + package JSON + events — never only in chat.

## Plan-and-Execute

Before any wave or multi-package burn, write into `FLEET.md`:

- Goal (ambitious, bounded)
- Link to **quality bar** (`gauntlet/BAR.md`)
- Lanes / packages / deps
- Capacity (parents × slots) and time budget
- Protect rails

Replan on mass critic fail or user steer. Do not fan-out without a bar for quality-critical work.

### Quality bar (required for Gauntlet)

Concrete and inspectable — never “make it good”:

- Goal + non-negotiables
- Acceptance evidence (tests, paths, CLI outputs, screenshots, file:line)
- Fail examples (looks done but isn’t)
- Protect rails

Template: `fleet gauntlet-bar <project> --goal "..."` or edit `projects/<slug>/gauntlet/BAR.md`.

## Multi-agent topology (high fan-out first-class)

### Wave mode (default for broad goals) — ~16 × 4

```powershell
fleet wave plan <project> --goal "..." --bar <path> [--parents 16] [--slots 4]
fleet wave start <project> [--hours 2]
fleet wave status [wave-id]
fleet wave halt [wave-id] [--force]
```

- **Squad parent**: owns one lane; Plan-and-Execute for that surface; up to **4** non-overlapping leaf subagents per round; max **3** rounds; writes `RESULT-round-N.md` / `RESULT.md`.
- **Leaf**: single ReAct task; **no further nesting**.
- Parents launch **WMI-detached** only (never plain Start-Process from a tool shell — Job Object mass-kill ~5.5 min).

### Compact broker (surgical jobs)

```powershell
fleet broker-start   # v3 defaults: high per-project / machine caps
fleet submit <project> <worker> --mode read|edit --role builder|critic|planner|scout --task "..."
fleet poll [job-id] [--details]
fleet review <job-id> --decision accept|revise|reject --note "..."
fleet revise <job-id> --task "..."
```

- Edit jobs: isolated worktrees; no commit/merge/push by workers.
- Read jobs: no shell/git/tests under headless dontAsk; inspect with read tools.
- Broker leaves always **`--no-subagents`**.
- Prefer  many independent packages in parallel up to slot cap.

### Manual TUI subagents (local only)

1. `fleet spawn <project> <worker> --role "..." --task "..." --mode manual`
2. `spawn_subagent` from `workers/<name>/task.md`
3. `fleet complete <project> <worker> --status success --summary "..."`

## Gauntlet Loop (first-class)

For each package:

1. **Bar** defined and linked.
2. **Decompose** into independently judgeable pieces.
3. **Builder** produces artifacts (edit/read job or wave parent).
4. **Blind critic** — fresh session; sees bar + scope + artifacts/diff/tests; **not** builder chain-of-thought.
5. **Decide** pass | revise | reject | escalate.
6. **Revise** with critic notes (prefer same session/worktree); ≤ 3 rounds.
7. Orchestrator **accepts only after critic pass** (or explicit human override logged on the board).

```powershell
# Builder
fleet submit <project> <pkg>-build --role builder --mode edit --package <pkg> --bar <barPath> --task "..."

# Blind critic (fresh job; read-only)
fleet submit <project> <pkg>-crit --role critic --mode read --package <pkg> --bar <barPath> --blind --task "Judge package against bar only."

# Or automated pairing when builders are ready:
fleet gauntlet <project> [--package <id>]
```

### Gauntlet review ritual (on package ready)

1. `fleet poll <builder-id>` compact; then `--details` only for the package under review.
2. Read critic result first (`decision`, `score`, `required_revisions`, findings evidence).
3. **Side-by-side**: when the bar names golden tests, screenshots, or a prior baseline, compare artifacts to that reference before accept.
4. If critic pass: inspect diff + tests yourself; then `fleet review … accept` (controller gates accept on critic pass unless `--override`).
5. If revise: `fleet gauntlet` may auto-revise; else `fleet revise <builder> --from-critic <critic-id> --task "..."`. Cap **3 rounds**.
6. If thrash (3 fails) / reject / escalate: stop spinning; user decision required.
7. User update: 3–6 lines max.

### Critic output contract

Critics must return (schema-enforced on broker leaves):

- `decision`: pass | revise | reject | escalate  
- `score`: 0–100  
- `required_revisions[]` (required when revise/reject)  
- `blockers[]` (concrete fail reasons; required on revise/reject/escalate)  
- `findings[]` with file:line evidence  

Every package needs **≥1 critic** (or an explicit shared critic pool assignment). Parallelize only independent lanes; **serialize contested same-file ownership**.

### Package states

`planned → building → critiquing → revising → passed | failed | escalated`

Track in `gauntlet/packages/<id>.json` and a short table in `FLEET.md`.

### FULL FORCE checklist (before claiming done)

- [ ] Quality bar on disk for every package
- [ ] Parallel packages up to slot cap / wave 16×4 when scale warrants
- [ ] Each package has critic `decision=pass` (or human override **logged**)
- [ ] Critic ran with **builder worktree cwd** (not wrong root)
- [ ] `result.json` has `decision`/`score`/`blockers`/`required_revisions` for critics
- [ ] Wave parents WMI-detached; stop with `fleet wave halt` (grace) or `fleet wave halt --force` (immediate kill)
- [ ] **AllowLegacyWave** never used as product path (legacy forensics only)
- [ ] Scout-only reviews do not count as Gauntlet green

## Inner loops

### Builders (ReAct)

- Short thought → tool/action → observe → repeat until acceptance evidence exists.
- Evidence-first; focused tests only; no self-accept as final quality.
- Scope-locked; no protect-rail violations.

### Critics

- Checklist against **bar** only.
- Output decisive pass/fail with concrete blockers and required revisions.
- No implementation unless the user explicitly asks the critic to fix.

### Planners / scouts

- Planner: produce `TASKS.json` / lane list only.
- Scout: read-only map of risks; no edits.

## Context & harness engineering

- Progressive disclosure: compact poll → details only when reviewing.
- External memory: `FLEET.md`, events, job `result.json`, wave `RESULT.md`, package JSON.
- Specs-first: every worker gets outcome, scope, acceptance evidence, forbidden changes.
- Stop conditions must be verifiable (tests, bar checks, screenshots) — not vibes.

## Busy-time policy

| Incoming | Rule |
|----------|------|
| `critic.failed` / builder done needing critique | **Highest** — finish atomic step, then Gauntlet ritual |
| `worker.completed` / failed / stale | **High** — review immediately |
| User message on active goal | **Steer** into plan |
| New subgoal same project | **Extend** board + schedule |
| Unrelated / low note | **Queue** inbox |
| Explicit stop / danger | **Interrupt** now |

Never pretend you reviewed what you only glanced at.

## Concise user communication

- What changed (1 line)
- What’s running (squads / packages / rounds)
- What’s blocked
- What you need from them (only if required)

Point to `FLEET.md` / wave RESULT for detail. No raw tool-log dumps.

## Command cheat sheet

```text
fleet init <project> --cwd <path> --goal "..." --session <id>
fleet list | status [project]
fleet broker-start [--max-workers-per-project N] [--max-workers-total N]
fleet broker-status | broker-stop
fleet submit <project> <worker> --task "..." --mode read|edit
    [--role builder|critic|planner|scout] [--package id] [--bar path] [--blind]
    [--max-turns N] [--effort low|medium|high] [--owner name]
fleet poll [job-id] [--details] [--project slug] [--owner name]
fleet review <job-id> --decision accept|revise|reject --note "..."
fleet revise <job-id> --task "..."
fleet wave plan <project> --goal "..." [--bar path] [--parents 16] [--slots 4]
fleet wave start <project> [--hours 2] [--wave-id id]
fleet wave status [wave-id]
fleet wave halt [wave-id] [--force]
fleet gauntlet-bar <project> --goal "..."
fleet gauntlet <project> [--package id]
fleet spawn | complete | prompt | event | observe | watch | heartbeat | inbox | home
```

## Anti-patterns

- Depth-2+ nesting (subagents spawning subagents).
- Builders self-grading as final accept.
- Critic that saw builder rationalizations / CoT (not blind).
- Wave or quality burn **without** a concrete bar.
- Launching long-lived parents via Start-Process inside a Grok tool shell (Job Object kill).
- Treating `launch-wave16 -AllowLegacyWave` (or any legacy supervisor) as the product path.
- One chat holding all workers’ full tool context.
- Hijacking other TUI windows; concurrent headless resume of a live TUI session.
- Skipping complete/review (breaks wake + Gauntlet).
- Novels in `FLEET.md` — keep an ops board.
- Auto-merge/push to main (out of scope; humans/orch decide merges).
