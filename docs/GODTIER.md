# Fleet God-Tier Control Plane

> **Absorbed into Fleet v3.** Prefer first-class commands:
> `fleet wave plan|start` + `fleet-wave-runner.ps1` (WMI-detached, Gauntlet-aware).
> Historical supervisor scripts remain for forensics; Job Object lessons below still apply.
>
> Legacy entrypoints that still check `-AllowLegacyWave` are optional; v3 wave path
> does not require that switch.

## Root cause of ~5.5 min mass death (confirmed)

Grok Build tool shells run with **`inAnyJob=True`** (Windows Job Object).  
`Start-Process` children **inherit that job**. The job reaps the tree ~**316–331s** later with a **hard kill** (no `exitcode`, heartbeats stuck on `running`).

**Proof:** same `run-parent.ps1` via `Win32_Process.Create` → `inAnyJob=False` → clean lifetime / clean `exitcode=0`.  
Measured fleet waves: `316s` and `331s` wall clock to last heartbeat.

**Fix:** launch supervisor + parents only via **WMI** (`launch-supervisor-detached.ps1` / supervisor `Start-Detached`).

See `ROOT_CAUSE.md` for full forensics.

## Problems fixed
1. **Job Object mass-kill (~5.5 min)** — WMI detached launch.
2. **Parent death without RESULT** — fragile argv/`Start-Process` quoting; long prompts split; no always-on exitcode/heartbeat.
3. **No auto-salvage** — when parents died, work sat dirty until a human/orch noticed.
4. **No durable supervisor** — waves were fire-and-forget.
5. **Log file lock** — never tail `supervisor.log` with `Get-Content -Wait`.

## Architecture now
```
fleet-supervisor.ps1  (2h loop)
  ├─ 8 quality parents (worktree isolated)
  │    └─ each: run-parent.ps1
  │         └─ grok --prompt-file BOOT.txt --yolo
  │              └─ 4 subagents each (~32 agents)
  ├─ heartbeat.json every ~15s per parent
  ├─ on parent death: focused tests -> commit OR BUGS.md
  └─ wave RESULT.md at end
```

## Commands
```powershell
# Max parallel quality burn (8 parents x 4 = ~32)
powershell -File $env:USERPROFILE\.grok\fleet\bin\fleet-supervisor.ps1 -MaxParents 8 -Hours 2

# Durable single parent runner (used by supervisor)
powershell -File $env:USERPROFILE\.grok\fleet\bin\run-parent.ps1 -OutDir ... -Cwd ... -Yolo
```

## Quality gate (every parent prompt)
- Bug -> fix -> regression test preferred
- Complete useful features only
- No cosmetic thrash / empty theater
- Protect CNC motion + TakeCut splice authorities
- Children write worker-*.md; parent commits after green tests

## Active wave
See newest `~/.grok/fleet/waves/sup*` for supervisor waves.

## Lessons learned (applied)
- Never Get-Content -Wait on supervisor.log while supervisor writes it (file lock).
- Log writes use shared Append stream with retry.
- Parents still can die mid-run; salvage must not depend only on supervisor poll - orch can salvage anytime.
- Auto-salvage only commits when focused tests pass (cam/compose failed gate this wave).
