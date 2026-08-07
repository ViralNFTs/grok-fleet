# Grok Fleet v3

Local high-fanout Grok workhorse with **Gauntlet Loop** quality control.

- **Orchestrator** = Grok TUI session (you talk to this one; loads `~/.grok/skills/fleet`)
- **Wave squads** = ~16 parents × 4 leaf subagents ≈ **64 slots** (WMI-detached)
- **Broker leaves** = direct single-purpose Grok jobs (builders/critics, no nested agents)
- **Board** = `projects/<slug>/FLEET.md`
- **Bar** = `projects/<slug>/gauntlet/BAR.md` (concrete, inspectable quality bar)
- **Wake signals** = `events.jsonl` lines

## Method stack

| Layer | Pattern |
|-------|---------|
| Outer | Loop Engineering (plan → fan-out → verify → halt) |
| Structure | Plan-and-Execute + multi-agent fan-out |
| Leaves | ReAct tool loops |
| Quality | Gauntlet / Evaluator-Optimizer (blind critic vs bar) |
| Memory | Skills, FLEET.md, packages, MCP as available |

## Quick start

```powershell
$fleet = "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1"

# High-capacity broker (defaults ~16/project, ~64 total; ceiling GROK_FLEET_MAX_SLOTS)
& $fleet broker-start

# Project + bar
& $fleet init my-app --cwd C:\path\to\repo --goal "Ship the next release" --session <session-id>
& $fleet gauntlet-bar my-app --goal "Ship the next release with tests and no protect-rail breaks"

# Wave burn (16×4 style; parents WMI-detached)
& $fleet wave plan my-app --goal "Quality burn across surfaces" --parents 16 --slots 4
& $fleet wave start my-app --hours 2
& $fleet wave status

# Or surgical builder + blind critic
& $fleet submit my-app fix-auth --role builder --mode edit --package auth --bar gauntlet/BAR.md --task "Fix X; add focused test"
& $fleet gauntlet my-app --package auth
& $fleet poll
& $fleet review <job-id> --decision accept --note "Critic pass + diff/tests OK"
```

Optional per-project lane map for waves: `projects/<slug>/lanes.json`

```json
{
  "lanes": [
    {
      "id": "p-cam",
      "name": "cam",
      "cwd": "C:\\path\\to\\worktree-or-repo",
      "mission": "Own cam/generator quality",
      "protect": "No CNC motion changes",
      "children": ["cam-a", "cam-b", "cam-c", "cam-d"]
    }
  ]
}
```

## FULL FORCE Gauntlet

A package is green only when:

1. Concrete `gauntlet/BAR.md`
2. Builder (or wave parent leaves) produce evidence
3. Blind critic runs on the **builder worktree** (`fleet gauntlet`)
4. Critic `result.json` has `decision=pass` (plus score/blockers as required)
5. `fleet review … accept` **without** `--override` (or override logged)

Scout-only + override is audit, not Gauntlet pass.

Max fan-out: `fleet wave plan --parents 16 --slots 4` then `wave start` (WMI-detached).
Halt: `fleet wave halt` (grace kill) or `fleet wave halt --force`.

## Safety

- Long-lived parents use **WMI detach** only (avoids ~5.5 min Job Object mass-kill).
- Nesting depth **1** (parent → leaf). Broker leaves use `--no-subagents`.
- Edit workers use **bypassPermissions** (headless writes must not hang on prompts).
- Workers never merge/push; orchestrator reviews after **critic pass**.
- Env `GROK_FLEET_MAX_SLOTS` caps total wave/broker ambition (default 64).

## Skill

- Grok: `~/.grok/skills/fleet/SKILL.md`
- Codex protocol: `~/.grok/fleet/CODEX.md`

## Legacy

Older `fleet-supervisor.ps1` / `launch-wave16.ps1` paths remain for forensics only;
`launch-wave16` requires `-AllowLegacyWave` (Start-Process / Job Object risk). Prefer
`fleet wave plan|start` + `fleet-wave-runner.ps1`. See `GODTIER.md` / `ROOT_CAUSE.md`.
