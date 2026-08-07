#Requires -Version 5.1
<#
  Quality-first multi-parent wave.
  6 parents x 4 subagents = 24 agents.
  Prefer bugs fixed + tests + useful complete features over churn.
#>
[CmdletBinding()]
param(
  [switch]$Yolo,
  [switch]$AllowLegacyWave,
  [string]$WaveId = ("q" + (Get-Date -Format "yyyyMMdd-HHmmss"))
)
if (-not $AllowLegacyWave) {
  throw "Legacy 24-agent wave is disabled. Use fleet submit. Pass -AllowLegacyWave only for an explicitly approved legacy run."
}
if (-not $PSBoundParameters.ContainsKey("Yolo")) { $Yolo = $true }

$ErrorActionPreference = "Stop"
$FleetHome = Join-Path $env:USERPROFILE ".grok\fleet"
$WaveRoot = Join-Path $FleetHome "waves\$WaveId"
New-Item -ItemType Directory -Force -Path $WaveRoot | Out-Null
$HubEvents = Join-Path $WaveRoot "events.jsonl"
New-Item -ItemType File -Force -Path $HubEvents | Out-Null

$grok = (Get-Command grok).Source
$CadCam = "C:\Users\Zacha\Desktop\AZachProjects\CadCam"
$TakeCut = "C:\Users\Zacha\Documents\AIVideoEditing"

function Ensure-Worktree([string]$Path, [string]$Name, [string]$Repo) {
  if (Test-Path -LiteralPath $Path) { Write-Host "worktree ok $Path"; return }
  $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  $branch = "fleet/$Name-$WaveId"
  git -C $Repo worktree add -b $branch $Path HEAD 2>&1 | ForEach-Object { Write-Host $_ }
  if (-not (Test-Path -LiteralPath $Path)) { git -C $Repo worktree add $Path HEAD 2>&1 | ForEach-Object { Write-Host $_ } }
  $ErrorActionPreference = $prev
  if (-not (Test-Path -LiteralPath $Path)) { throw "worktree fail $Path" }
}

function Write-NoBom([string]$Path, [string]$Text) {
  $d = Split-Path -Parent $Path
  if ($d) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

# Fresh worktrees from current main tips (quality wave)
$wt = @{
  capture = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-capture"
  cam     = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-cam"
  viewer  = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-viewer"
  runui   = "C:\Users\Zacha\Desktop\AZachProjects\CadCam-fleet-runui"
  tcver   = "C:\Users\Zacha\Desktop\AZachProjects\TakeCut-fleet-verify"
  tcrend  = "C:\Users\Zacha\Desktop\AZachProjects\TakeCut-fleet-render"
}
Ensure-Worktree $wt.capture "capture" $CadCam
Ensure-Worktree $wt.cam "cam" $CadCam
Ensure-Worktree $wt.viewer "viewer" $CadCam
Ensure-Worktree $wt.runui "runui" $CadCam
Ensure-Worktree $wt.tcver "tcver" $TakeCut
Ensure-Worktree $wt.tcrend "tcrend" $TakeCut

$qualityGate = @"
## QUALITY GATE (non-negotiable)
- Ship ONLY if it improves quality: real bugs fixed, tests that would have caught them, or a complete useful feature users feel.
- NO shipping for shipping: no drive-by renames, no cosmetic-only CSS thrash, no "docs only" unless documenting a real contract bug.
- Prefer: reproduce bug -> fix -> regression test -> focused commit.
- Features must be complete enough to try (not half-wired).
- Run focused tests on everything you touch; report pass/fail honestly.
- If you find a critical bug but cannot fix safely, write BUGS.md with repro + risk + recommended fix.
- DO NOT weaken safety: CadCam server/cnc motion/Hold/STOP/Air vs Real; TakeCut splice authorities (transitions, terminal_release, suppressed_word policy).
"@

function New-Parent([string]$Id, [string]$Cwd, [string]$Mission, [string]$Protect, [string[]]$Kids) {
  $out = Join-Path $WaveRoot $Id
  New-Item -ItemType Directory -Force -Path $out | Out-Null
  $kids = ($Kids | ForEach-Object { "- $_" }) -join "`n"
  $instr = @"
# Parent $Id | Wave $WaveId

You are 1 of 6 quality-focused parents (6x4 = 24 agents). Working dir: $Cwd
Output dir: $out

$qualityGate

## Hard rules
1. Spawn EXACTLY 4 background subagents with non-overlapping scopes.
2. Wait for all 4. Children cannot spawn children.
3. Commit only high-quality changes on THIS checkout (focused commits, good messages).
4. Write $out\RESULT.md: what shipped, bugs found, tests, commits, what you deliberately did NOT ship.
5. Append to $HubEvents : {"parent":"$Id","status":"done","wave":"$WaveId"}

## Mission
$Mission

## Protect
$Protect

## Your 4 children (parallel)
$kids
"@
  Write-NoBom (Join-Path $out "INSTRUCTIONS.md") $instr
  $boot = "Read and FULLY execute $($out -replace '\\','/')/INSTRUCTIONS.md . Do not stop until RESULT.md exists at $out\RESULT.md . Quality over volume."
  Write-NoBom (Join-Path $out "BOOT.txt") $boot

  $logOut = Join-Path $out "stdout.log"
  $logErr = Join-Path $out "stderr.log"
  $exitPath = Join-Path $out "exitcode.txt"
  $wrapper = Join-Path $out "run-parent.ps1"
  $yolo = if ($Yolo) { "`$yolo=@('--yolo')" } else { "`$yolo=@()" }
  $wb = @"
`$ErrorActionPreference='Continue'
Set-Location -LiteralPath '$Cwd'
`$boot=[System.IO.File]::ReadAllText('$(Join-Path $out "BOOT.txt")')
$yolo
try {
  & '$grok' -p `$boot --cwd '$Cwd' --output-format plain --no-auto-update @yolo 1> '$logOut' 2> '$logErr'
  Set-Content -LiteralPath '$exitPath' -Value `$LASTEXITCODE
} catch {
  Set-Content -LiteralPath '$exitPath' -Value ('ERR:'+`$_.Exception.Message)
  `$_ | Out-File '$logErr' -Append
}
"@
  Write-NoBom $wrapper $wb
  $proc = Start-Process powershell.exe -ArgumentList @("-NoProfile","-ExecutionPolicy","Bypass","-File",$wrapper) -WorkingDirectory $Cwd -WindowStyle Hidden -PassThru
  Set-Content (Join-Path $out "pid.txt") $proc.Id
  Write-Host "STARTED $Id pid=$($proc.Id)"
  [pscustomobject]@{ id=$Id; pid=$proc.Id; cwd=$Cwd; out=$out }
}

$parents = @(
  (New-Parent "p1-cadcam-capture" $wt.capture `
    "CadCam CAPTURE path quality: post-cut capture, evidence, frame selection, recording format. Find real bugs; harden pure logic + tests. Useful UX only if complete." `
    "No server/cnc motion streaming changes. No Hold/STOP semantics changes." `
    @(
      "cap-frame-select: captureFrameSelection pure bugs+tests",
      "cap-postcut: postCutRoute correctness + tests",
      "cap-format: recordingFormat / capture contracts + tests",
      "cap-ui-polish: capture UI clarity only if bug/UX gap is real (complete)"
    )),
  (New-Parent "p2-cadcam-cam" $wt.cam `
    "CadCam CAM/generator pure quality: toolpath generators, geometry helpers used by CAM, pure tests. Hunt off-by-one, empty path, fail-closed edges. Do not rewrite whole generators for style." `
    "No server/cnc serial stream. Prefer pure modules under src/generator src/geometry src/cam." `
    @(
      "cam-gen-edges: generator edge-case tests + clear bugfixes",
      "cam-geom: geometry pure helpers bugs+tests",
      "cam-toolpath-worker: design toolpath protocol/transfer edges",
      "cam-materialize: materialize/outcome pure contract tests"
    )),
  (New-Parent "p3-cadcam-viewer" $wt.viewer `
    "CadCam viewer/bed/preview quality: BedPreview, design stage layers, viewer error boundary, render packet purity. Fix real re-render/correctness bugs; tests first." `
    "No twin/GLB rewrite. No CNC authority. Prefer pure extract + tests." `
    @(
      "view-layers: designStageLayers pure tests+bugs",
      "view-bed: bedPreview design zones / correctness",
      "view-error: ViewerErrorBoundary + fail-soft",
      "view-packet: studio render packet stability tests"
    )),
  (New-Parent "p4-cadcam-runui" $wt.runui `
    "CadCam Run/Prepare presentation quality (NOT machine authority): preflight UI honesty, export readiness language, Run rail clarity, fail-closed messaging. Ship only clear UX/contract improvements with tests where pure." `
    "NEVER change server/cnc motion, Hold/STOP behavior, Air vs Real rules, streaming queue. UI/copy/pure presentation only." `
    @(
      "run-preflight-ui: preflight panel honesty + tests if pure",
      "run-export-copy: ExportRunPrep readiness clarity",
      "run-shell-copy: RunShell / rail operator clarity",
      "run-proof: RecipeProofCloseout / coupon measure UX gaps"
    )),
  (New-Parent "p5-takecut-verify" $wt.tcver `
    "TakeCut verification + delivery quality deep dive: verification.py, delivery status, adversarial edges. Find false finals / false blocks. Tests that pin honesty." `
    "Do not weaken phone/PCM splice policies. No demo forest commits. No merge main." `
    @(
      "tv-verification: verification.py bugs+tests",
      "tv-delivery: delivery verification honesty edges",
      "tv-workflow: workflow status edge cases",
      "tv-adversarial: adversarial/delivery schema tests strengthen"
    )),
  (New-Parent "p6-takecut-render" $wt.tcrend `
    "TakeCut render/export/editorial quality: resolve_export robustness, render path fail-closed, editorial_director pure quality, short_review. Useful complete improvements only." `
    "No splice authority weakening. No assets/models/demo dump. No merge main." `
    @(
      "tr-resolve-export: resolve_export edge bugs+tests",
      "tr-render: render.py fail-closed + tests where pure",
      "tr-editorial: editorial_director pure quality+tests",
      "tr-short-review: short_review honesty + tests"
    ))
)

$manifest = [ordered]@{
  wave_id = $WaveId
  kind = "quality-first"
  launched_utc = (Get-Date).ToUniversalTime().ToString("o")
  target_agents = 24
  hub_events = $HubEvents
  parents = @($parents | ForEach-Object { [ordered]@{id=$_.id;pid=$_.pid;cwd=$_.cwd;out=$_.out} })
}
($manifest | ConvertTo-Json -Depth 8) | Set-Content (Join-Path $WaveRoot "manifest.json") -Encoding UTF8

foreach ($proj in @("cadcam","aivideo")) {
  $ev = Join-Path $FleetHome "projects\$proj\events.jsonl"
  if (Test-Path (Split-Path $ev)) {
    Add-Content $ev ((@{type="wave_quality.launched";wave_id=$WaveId;parents=6;target_agents=24;path=$WaveRoot;ts=(Get-Date).ToUniversalTime().ToString("o")} | ConvertTo-Json -Compress))
  }
}

Write-Host "QUALITY WAVE LIVE: $WaveId"
Write-Host "Root: $WaveRoot"
Write-Host "6 parents x 4 kids = 24 | quality-first gates in every prompt"
