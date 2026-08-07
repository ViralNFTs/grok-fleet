#Requires -Version 5.1
<#
.SYNOPSIS
  Launch 4 parent Grok headless processes x 4 subagents = 16 agents.
  This session (or any watcher) monitors ~/.grok/fleet/waves/<id>/.

.NOTES
  Subagents cannot nest. Multi-parent is required for 16-wide fan-out.
#>
[CmdletBinding()]
param(
  [switch]$Yolo,
  [switch]$AllowLegacyWave,
  [string]$WaveId = (Get-Date -Format "yyyyMMdd-HHmmss")
)
# Fleet v3: this legacy helper still uses Start-Process (Job Object risk).
# Prefer: fleet wave plan|start (WMI-detached). Require explicit opt-in.
if (-not $AllowLegacyWave) {
  throw "launch-wave16 is legacy and uses Start-Process. Use: fleet wave plan|start. Pass -AllowLegacyWave only for forensics."
}
if (-not $PSBoundParameters.ContainsKey("Yolo")) { $Yolo = $true }

$ErrorActionPreference = "Stop"
$FleetHome = Join-Path $env:USERPROFILE ".grok\fleet"
$WaveRoot = Join-Path $FleetHome "waves\$WaveId"
New-Item -ItemType Directory -Force -Path $WaveRoot, (Join-Path $WaveRoot "_hub") | Out-Null
$HubEvents = Join-Path $WaveRoot "events.jsonl"
New-Item -ItemType File -Force -Path $HubEvents | Out-Null

$grok = (Get-Command grok -ErrorAction Stop).Source
$CadCam = "C:\Users\Zacha\Desktop\AZachProjects\CadCam"
$TakeCut = "C:\Users\Zacha\Documents\AIVideoEditing"
$wtUx = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-ux"
$wtEngine = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-engine"
$wtTcQ = "C:\Users\Zacha\Desktop\AZachProjects\TakeCut-fleet-quality"
$wtTcP = "C:\Users\Zacha\Desktop\AZachProjects\TakeCut-fleet-pipeline"

function Ensure-Worktree {
  param([string]$Path, [string]$Name, [string]$Repo)
  if (Test-Path -LiteralPath $Path) {
    Write-Host "worktree ok: $Path"
    return
  }
  $prev = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  $branch = "fleet/$Name-$WaveId"
  git -C $Repo worktree add -b $branch $Path HEAD 2>&1 | ForEach-Object { Write-Host $_ }
  if (-not (Test-Path -LiteralPath $Path)) {
    git -C $Repo worktree add $Path HEAD 2>&1 | ForEach-Object { Write-Host $_ }
  }
  $ErrorActionPreference = $prev
  if (-not (Test-Path -LiteralPath $Path)) { throw "worktree failed: $Path" }
}

Ensure-Worktree -Path $wtUx -Name "ux" -Repo $CadCam
Ensure-Worktree -Path $wtEngine -Name "engine" -Repo $CadCam
# TakeCut may not be ideal as multi-worktree if huge untracked - still isolate if git
if (Test-Path (Join-Path $TakeCut ".git")) {
  try { Ensure-Worktree -Path $wtTcQ -Name "tcq" -Repo $TakeCut } catch { $wtTcQ = $TakeCut; Write-Host "tc quality uses main tree: $_" }
  try { Ensure-Worktree -Path $wtTcP -Name "tcp" -Repo $TakeCut } catch { $wtTcP = $TakeCut; Write-Host "tc pipeline uses main tree: $_" }
} else {
  $wtTcQ = $TakeCut
  $wtTcP = $TakeCut
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function New-ParentPack {
  param(
    [string]$Id,
    [string]$Cwd,
    [string]$Mission,
    [string]$Protect,
    [string[]]$Children
  )
  $outDir = Join-Path $WaveRoot $Id
  New-Item -ItemType Directory -Force -Path $outDir | Out-Null
  $childBlock = ($Children | ForEach-Object { "- $_" }) -join "`n"
  $instructions = @"
# Parent orchestrator: $Id

You are ONE of FOUR parent Grok processes in wave $WaveId.
Target architecture: 4 parents x 4 subagents = 16 agents.

## Working directory
$Cwd

## Output directory (write here)
$outDir

## Hard rules
1. Spawn EXACTLY 4 background subagents (spawn_subagent, background true).
2. You may NOT nest deeper than one level - only you spawn children.
3. Wait until all 4 complete (poll outputs).
4. Commit solid work on THIS checkout if tests pass (focused commits only).
5. When fully done, write $outDir\RESULT.md and append one line to $HubEvents :
   {"parent":"$Id","status":"done","wave":"$WaveId"}

## Your 4 children (run ALL in parallel)
$childBlock

## Mission
$Mission

## Protect (do not violate)
$Protect

## Quality bar
Ship real code/tests. No empty theater. Prefer focused vitest/pytest on touched files.
"@
  $instrPath = Join-Path $outDir "INSTRUCTIONS.md"
  Write-Utf8NoBom $instrPath $instructions

  # Short bootstrap - long prompts via -p can be flaky; instructions file is source of truth
  $boot = @"
You are parent orchestrator $Id for wave $WaveId.
Read and FULLY execute the markdown file at:
$instrPath
Do not stop until RESULT.md exists at:
$outDir\RESULT.md
and you have appended a done event to:
$HubEvents
"@
  $bootPath = Join-Path $outDir "BOOT.txt"
  Write-Utf8NoBom $bootPath $boot

  $logOut = Join-Path $outDir "stdout.log"
  $logErr = Join-Path $outDir "stderr.log"
  $exitPath = Join-Path $outDir "exitcode.txt"
  $wrapper = Join-Path $outDir "run-parent.ps1"

  # IMPORTANT: Do NOT use Start-Process -ArgumentList for prompts with spaces.
  # Windows PowerShell re-parses and splits -p values (error: unexpected argument 'file').
  # Call operator preserves argv correctly.
  $yoloFlag = if ($Yolo) { "`$yolo = @('--yolo')" } else { "`$yolo = @()" }
  $wrapperBody = @"
`$ErrorActionPreference = 'Continue'
Set-Location -LiteralPath '$Cwd'
`$grok = '$grok'
`$boot = [System.IO.File]::ReadAllText('$bootPath')
$yoloFlag
try {
  # Native call - keeps -p text as one argument
  & `$grok -p `$boot --cwd '$Cwd' --output-format plain --no-auto-update @yolo 1> '$logOut' 2> '$logErr'
  Set-Content -LiteralPath '$exitPath' -Value `$LASTEXITCODE
} catch {
  Set-Content -LiteralPath '$exitPath' -Value ('ERR:' + `$_.Exception.Message)
  `$_ | Out-File -FilePath '$logErr' -Append
}
"@
  Write-Utf8NoBom $wrapper $wrapperBody

  # Launch detached powershell running the wrapper
  $proc = Start-Process -FilePath "powershell.exe" `
    -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $wrapper) `
    -WorkingDirectory $Cwd `
    -WindowStyle Hidden `
    -PassThru

  Set-Content -LiteralPath (Join-Path $outDir "pid.txt") -Value $proc.Id
  Write-Host "STARTED $Id wrapper_pid=$($proc.Id) cwd=$Cwd"
  return [pscustomobject]@{ id = $Id; pid = $proc.Id; cwd = $Cwd; out = $outDir }
}

$parents = @(
  (New-ParentPack -Id "p1-cadcam-ux" -Cwd $wtUx `
    -Mission "CadCam UI polish: Place/HUD, Cuts scoreboard evidence-only, Prepare tiles, Design launch. Prefer UI components." `
    -Protect "server/cnc/*, Hold/STOP, Air!=Real, designProgramApply, streaming, twin rewrite." `
    -Children @(
      "ui-place-polish: Place / stage HUD clarity + tests",
      "ui-cuts-scoreboard: Cuts panel evidence-only polish + tests",
      "ui-prepare-tiles: Prepare Setup tiles copy/layout improvements",
      "ui-design-launch: Design empty/launch pad clarity"
    )),
  (New-ParentPack -Id "p2-cadcam-engine" -Cwd $wtEngine `
    -Mission "CadCam engine/pure modules: field keepouts tests, pipeline subscription isolation, cutIntent edges, jobStore/toolpath pure tests. Avoid App chrome." `
    -Protect "server/cnc/* runtime motion/serial/stream. No Hold/STOP policy changes." `
    -Children @(
      "engine-field-tests: dual-keepout/field pure tests + clear bugfixes",
      "engine-pipeline-subs: Design-mode subscription isolation tests/fixes",
      "engine-cutintent: cutIntent.ts edge cases + tests",
      "engine-jobstore: jobStore/toolpath worker pure tests (no CNC server)"
    )),
  (New-ParentPack -Id "p3-takecut-quality" -Cwd $wtTcQ `
    -Mission "TakeCut quality: selection false-friends, workflow delivery honesty, audio silence cache edges, visual join honesty." `
    -Protect "Do not weaken transitions/terminal_release/suppressed_word. No resolve demos/assets/models commits. No merge main." `
    -Children @(
      "tc-selection: more false-friend/coverage tests+fixes",
      "tc-workflow: delivery/workflow status honesty",
      "tc-audio-quality: silence cache edge cases",
      "tc-visual-join: join gate honesty tests"
    )),
  (New-ParentPack -Id "p4-takecut-pipeline" -Cwd $wtTcP `
    -Mission "TakeCut pipeline: composition_cache integrity, visual-package CLI status, presenter/warm offline contracts, retention micro-moves." `
    -Protect "Splice authorities. No demo forest/assets/models. No merge main. Avoid selection/workflow files owned by p3." `
    -Children @(
      "tc-composition-cache: cache integrity edges",
      "tc-visual-package: package CLI/status edges",
      "tc-presenter-warm: matanyone_session/presenter offline tests",
      "tc-retention-micro: retention_emit density caps"
    ))
)

$manifest = [ordered]@{
  wave_id = $WaveId
  launched_utc = (Get-Date).ToUniversalTime().ToString("o")
  architecture = "4 parent processes x 4 subagents = 16"
  hub_events = $HubEvents
  parents = @($parents | ForEach-Object { [ordered]@{ id = $_.id; pid = $_.pid; cwd = $_.cwd; out = $_.out } })
}
$manifestPath = Join-Path $WaveRoot "manifest.json"
($manifest | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $manifestPath -Encoding UTF8

foreach ($proj in @("cadcam", "aivideo")) {
  $ev = Join-Path $FleetHome "projects\$proj\events.jsonl"
  if (Test-Path (Split-Path $ev)) {
    $line = (@{ type = "wave16.launched"; wave_id = $WaveId; parents = 4; target_agents = 16; path = $WaveRoot; ts = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json -Compress)
    Add-Content -LiteralPath $ev -Value $line
  }
}

Write-Host ""
Write-Host "WAVE16 LIVE: $WaveId"
Write-Host "Root: $WaveRoot"
Write-Host "Hub events: $HubEvents"
Write-Host "Manifest: $manifestPath"
Write-Host "Monitor: watch $HubEvents and */RESULT.md */stdout.log"
