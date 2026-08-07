# Grok Fleet v3

**Local multi-agent control plane for [Grok](https://grok.x.ai/)** — high-fanout waves (~16 parents × 4 leaves ≈ **64 agent slots**), a compact job **broker**, and **Gauntlet Loop** quality control (concrete bar + blind critic before accept).

Built for Windows + PowerShell. Orchestrator = your Grok TUI session (or Codex); workers = headless `grok` jobs.

> Runtime state (jobs, worktrees, waves, project boards) lives under `~/.grok/fleet` and is **not** in this repo.

## Why

One chat drowning in tool context does not scale. Fleet splits work:

| Role | Job |
|------|-----|
| **You / orchestrator** | Plan, bar, reviews, user updates |
| **Wave squads** | Parallel lane parents (WMI-detached, depth-1 subagents) |
| **Broker leaves** | Single-purpose builders / scouts / **blind critics** |
| **Board + events** | Durable memory + wake signals (`FLEET.md`, `events.jsonl`) |

Quality is not vibes: packages go **builder → blind critic (on builder worktree) → `decision=pass` → review accept**. Scout + override is audit, not a Gauntlet pass.

## Features

- **Fleet v3 CLI** — `init`, `submit`, `poll`, `review`, `revise`, `wave`, `gauntlet`, `broker-*`
- **High fan-out defaults** — broker ~16/project, ~64 total (`GROK_FLEET_MAX_SLOTS`)
- **Waves** — `wave plan|start|status|halt` with isolated worktrees when possible
- **Gauntlet** — quality bar, package state machine, auto-revise, thrash cap (3 rounds)
- **Job Object safe** — long-lived parents via **WMI Create** (not tool-shell `Start-Process`)
- **Grok skill** — `skills/fleet/SKILL.md` for orchestrator protocol
- **Tests** — `bin/test-fleet-v3.ps1`, `bin/test-fleet-v2.ps1`

## Install

See **[INSTALL.md](./INSTALL.md)**.

```powershell
git clone https://github.com/ViralNFTs/grok-fleet.git $env:USERPROFILE\.grok\fleet
New-Item -ItemType Directory -Force -Path $env:USERPROFILE\.grok\skills\fleet | Out-Null
Copy-Item $env:USERPROFILE\.grok\fleet\skills\fleet\SKILL.md $env:USERPROFILE\.grok\skills\fleet\SKILL.md -Force
```

## Quick start

```powershell
$fleet = "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1"

& $fleet broker-start
& $fleet init my-app --cwd C:\path\to\repo --goal "Ship the next release"
& $fleet gauntlet-bar my-app --goal "Ship with tests; no protect-rail breaks"

# Surgical package
& $fleet submit my-app fix-auth --role builder --mode edit --package auth `
  --bar gauntlet/BAR.md --task "Fix X; add focused test"
& $fleet gauntlet my-app --package auth
& $fleet poll
& $fleet review <job-id> --decision accept --note "Critic pass + diff OK"

# Full-force wave
& $fleet wave plan my-app --goal "Quality burn" --parents 16 --slots 4
& $fleet wave start my-app --hours 2
& $fleet wave status
# & $fleet wave halt [--force]
```

## Layout (repo)

```text
bin/                 # fleet.ps1, broker, worker, wave-runner, tests
skills/fleet/        # SKILL.md for Grok orchestrator
templates/           # FLEET.md, BAR.md, ORCHESTRATORS.md
CODEX.md             # Codex-as-orchestrator protocol
QUALITY.md           # Quality posture
docs/                # History / forensics (Job Object root cause, etc.)
```

After install, local runtime appears under `~/.grok/fleet/projects`, `broker/`, `waves/`.

## Method stack

| Layer | Pattern |
|-------|---------|
| Outer | Loop Engineering |
| Structure | Plan-and-Execute + multi-agent fan-out |
| Leaves | ReAct tool loops |
| Quality | Gauntlet / generator–critic |
| Memory | Skills, boards, events, worktrees |

## Safety

- Parents: **WMI detach only** (see `docs/ROOT_CAUSE.md` — ~5.5 min Job Object mass-kill).
- Nesting depth **1** (parent → leaf). Broker leaves use `--no-subagents`.
- Edit workers: isolated worktrees when git is available; **no commit/merge/push** by workers.
- Accept path: critic `decision=pass` or explicit `--override` logged.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bin\test-fleet-v3.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\bin\test-fleet-v2.ps1
```

## Status

Actively used on Windows for multi-project Grok orchestration (CadCam, media pipelines, self-audits). Expect rough edges; PRs welcome.

## License

MIT — see [LICENSE](./LICENSE).

## Related docs

- [INSTALL.md](./INSTALL.md)
- [CODEX.md](./CODEX.md) — using Codex as the reviewing orchestrator
- [skills/fleet/SKILL.md](./skills/fleet/SKILL.md) — full orchestrator protocol
- [docs/ROOT_CAUSE.md](./docs/ROOT_CAUSE.md) — Windows Job Object forensics
