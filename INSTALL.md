# Install Grok Fleet

## Requirements

- Windows 10/11 (PowerShell 5.1+)
- [Grok CLI](https://grok.x.ai/) on `PATH` (`grok`)
- Git (for edit worktrees and wave isolation)

## Quick install (user home)

```powershell
# Clone
$dest = "$env:USERPROFILE\.grok\fleet"
git clone https://github.com/ViralNFTs/grok-fleet.git $dest

# Install skill so Grok auto-loads fleet/gauntlet language
$skill = "$env:USERPROFILE\.grok\skills\fleet"
New-Item -ItemType Directory -Force -Path $skill | Out-Null
Copy-Item "$dest\skills\fleet\SKILL.md" "$skill\SKILL.md" -Force

# Optional: add a helper alias
# Set-Alias fleet "$env:USERPROFILE\.grok\fleet\bin\fleet.cmd"
```

Or keep the clone elsewhere and point `GROK_FLEET_HOME` at a data directory while scripts stay next to `bin\`.

## Smoke test

```powershell
& "$env:USERPROFILE\.grok\fleet\bin\test-fleet-v3.ps1"
& "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1" help
```

## First project

```powershell
$fleet = "$env:USERPROFILE\.grok\fleet\bin\fleet.ps1"
& $fleet broker-start
& $fleet init my-app --cwd C:\path\to\repo --goal "Ship something real"
& $fleet gauntlet-bar my-app --goal "Ship something real with tests"
& $fleet submit my-app audit --role scout --mode read --package audit1 --bar gauntlet/BAR.md --task "Find top risks with file:line"
& $fleet gauntlet my-app
```

## Full-force wave

```powershell
& $fleet wave plan my-app --goal "Quality burn" --parents 16 --slots 4
& $fleet wave start my-app --hours 2
& $fleet wave status
```

## Notes

- Runtime state (`broker/jobs`, `waves`, `projects`) is local and gitignored.
- Long-lived parents launch via **WMI** to avoid Windows Job Object ~5.5 min kills.
- Edit jobs default to isolated git worktrees; workers do not commit/push.
