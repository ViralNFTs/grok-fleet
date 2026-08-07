#Requires -Version 5.1
<#
  Reassign finished fleet parents to overflow missions until wave deadline.
  Archives RESULT.md -> RESULT-phaseN.md, rewrites BOOT/INSTRUCTIONS, WMI-launches run-parent.
  Use when a parent early-stops but the product still has uncovered surface.
#>
param(
  [Parameter(Mandatory = $true)][string]$WaveId,
  [string]$ParentId = "",  # empty = all finished parents
  [int]$MaxRotations = 2
)

$ErrorActionPreference = "Continue"
$FleetHome = Join-Path $env:USERPROFILE ".grok\fleet"
$WaveRoot = Join-Path $FleetHome "waves\$WaveId"
$RunParent = Join-Path $FleetHome "bin\run-parent.ps1"
$Grok = (Get-Command grok).Source
$base = "C:\Users\Zacha\Desktop\AZachProjects"
$CadCam = "C:\Users\Zacha\Desktop\AZachProjects\CadCam"
$TakeCut = "C:\Users\Zacha\Documents\AIVideoEditing"

# Overflow missions: surfaces not fully owned by the primary 16 lanes
$Overflow = @(
  @{ id = "ov-components"; cwd = "$base\CadCam-wt-components"; name = "compui"; repo = "cadcam"
     mission = "CadCam components pure presentation helpers + unit tests (studio tiles, HUD pure helpers, readiness labels). Prefer real fail-open UI contracts. No App thrash unless pure helper bug."
     protect = "No CNC motion/Hold/STOP/Air vs Real/streaming/server/cnc."
     kids = @("ui-prepare","ui-place","ui-cuts","ui-hud") }
  @{ id = "ov-export-doc"; cwd = "$base\CadCam-wt-export"; name = "expdoc"; repo = "cadcam"
     mission = "CadCam export + document pure modules: export readiness, document model edges, warnings pure. Fail-closed honesty + tests."
     protect = "No CNC stream authority."
     kids = @("ex-ready","ex-doc","ex-warn","ex-types") }
  @{ id = "ov-tc-platform"; cwd = "$base\TakeCut-wt-platform"; name = "tcplat"; repo = "takecut"
     mission = "TakeCut platform pure: project.py, media.py, timebase.py, atomic.py, exchange.py fail-closed edges + tests. No demos."
     protect = "No splice weaken; no merge main; no demos."
     kids = @("pl-project","pl-media","pl-time","pl-atomic") }
  @{ id = "ov-tc-fx"; cwd = "$base\TakeCut-wt-fx"; name = "tcfx"; repo = "takecut"
     mission = "TakeCut fx/polish pure: polish.py, fx_library.py, bg_blur.py, defocus_look.py, depth_fx pure edges + tests. No demo assets."
     protect = "No splice; no demos; no merge main."
     kids = @("fx-polish","fx-lib","fx-blur","fx-depth") }
  @{ id = "ov-tc-cards"; cwd = "$base\TakeCut-wt-cards"; name = "tccards"; repo = "takecut"
     mission = "TakeCut product_cards/html_cards/graphics_plan/captions residual pure fail-closed + tests. No demo dump."
     protect = "No splice; no demos; no merge main."
     kids = @("cd-product","cd-html","cd-graphics","cd-captions") }
  @{ id = "ov-cc-mesh"; cwd = "$base\CadCam-wt-mesh"; name = "mesh"; repo = "cadcam"
     mission = "CadCam mesh/resin/library/types pure edges + fail-closed tests. No CNC server."
     protect = "No CNC motion/streaming."
     kids = @("ms-mesh","ms-resin","ms-lib","ms-types") }
  @{ id = "ov-cc-hooks"; cwd = "$base\CadCam-wt-hooks"; name = "hooks"; repo = "cadcam"
     mission = "CadCam hooks + warnings + job pure helpers + tests. Fail-closed honesty."
     protect = "No Hold/STOP/stream authority."
     kids = @("hk-hooks","hk-warn","hk-job","hk-pure") }
  @{ id = "ov-tc-network"; cwd = "$base\TakeCut-wt-network"; name = "tcnet"; repo = "takecut"
     mission = "TakeCut network_isolation/cli pure safety edges + tests. No live network abuse; no demos."
     protect = "No splice; no demos; no merge main."
     kids = @("nt-iso","nt-cli","nt-modes","nt-text") }
  @{ id = "ov-cc-geom2"; cwd = "$base\CadCam-wt-geom2"; name = "geom2"; repo = "cadcam"
     mission = "CadCam geometry residual pure: envelope/topology/numeric fail-closed not covered by p-cam. Tests required."
     protect = "No CNC server/stream."
     kids = @("g2-env","g2-topo","g2-num","g2-svg") }
  @{ id = "ov-tc-review2"; cwd = "$base\TakeCut-wt-review2"; name = "tcrev2"; repo = "takecut"
     mission = "TakeCut short_review/review_server residual pure honesty + tests. No demos."
     protect = "No splice; no demos; no merge main."
     kids = @("rv-short","rv-server","rv-web","rv-schema") }
  @{ id = "ov-cc-worker2"; cwd = "$base\CadCam-wt-worker2"; name = "wrk2"; repo = "cadcam"
     mission = "CadCam workers residual pure: protocol/queue edges beyond p-workers R3. Tests required."
     protect = "No CNC server."
     kids = @("w2-parse","w2-queue","w2-proto","w2-design") }
  @{ id = "ov-cc-compose2"; cwd = "$base\CadCam-wt-compose2"; name = "comp2"; repo = "cadcam"
     mission = "CadCam composer residual pure beyond p-compose R3: draft/field/stack/envelope deeper fail-closed + tests."
     protect = "No App thrash unless pure helper bug; no CNC."
     kids = @("c2-draft","c2-field","c2-stack","c2-env") }
  @{ id = "ov-tc-select2"; cwd = "$base\TakeCut-wt-select2"; name = "tcs2"; repo = "takecut"
     mission = "TakeCut selection residual pure beyond primary lane. Fail-closed + tests. No splice weaken."
     protect = "No splice; no demos; no merge main."
     kids = @("s2-sel","s2-align","s2-aud","s2-alt") }
  @{ id = "ov-tc-verify2"; cwd = "$base\TakeCut-wt-verify2"; name = "tcv2b"; repo = "takecut"
     mission = "TakeCut verification residual pure beyond primary. False-final honesty + tests."
     protect = "No splice; no demos; no merge main."
     kids = @("v2-ver","v2-del","v2-wf","v2-schema") }
  @{ id = "ov-tc-render2"; cwd = "$base\TakeCut-wt-render2"; name = "tcr2"; repo = "takecut"
     mission = "TakeCut resolve_export/render/editorial residual pure beyond primary 3 rounds. Fail-closed + tests. No demos."
     protect = "No splice; no demos; no merge main."
     kids = @("r2-export","r2-render","r2-edit","r2-review") }
  @{ id = "ov-cc-capture2"; cwd = "$base\CadCam-wt-capture2"; name = "cap2"; repo = "cadcam"
     mission = "CadCam capture residual pure beyond primary: route/frame/format/studio deeper edges + tests."
     protect = "No CNC motion/streaming."
     kids = @("c2-route","c2-frame","c2-format","c2-studio") }
  @{ id = "ov-cc-runui2"; cwd = "$base\CadCam-wt-runui2"; name = "run2"; repo = "cadcam"
     mission = "CadCam Run/Prepare residual pure presentation beyond primary. Honesty + tests. No Hold/STOP authority."
     protect = "No Hold/STOP/stream authority."
     kids = @("ru-pre","ru-export","ru-rail","ru-proof") }
  @{ id = "ov-cc-store2"; cwd = "$base\CadCam-wt-store2"; name = "store2"; repo = "cadcam"
     mission = "CadCam store/job/export residual pure beyond primary. Fail-closed + tests."
     protect = "No CNC Hold/STOP/stream."
     kids = @("st2-job","st2-export","st2-iso","st2-cut") }
  @{ id = "ov-tc-audio2"; cwd = "$base\TakeCut-wt-audio2"; name = "tca2"; repo = "takecut"
     mission = "TakeCut audio residual pure beyond primary. No demos."
     protect = "No splice; no demos."
     kids = @("au2-tr","au2-cache","au2-qual","au2-stem") }
  @{ id = "ov-tc-pipe2"; cwd = "$base\TakeCut-wt-pipe2"; name = "tcp2"; repo = "takecut"
     mission = "TakeCut cache/package/presenter residual pure. No demos."
     protect = "No splice; no demos."
     kids = @("tp2-cache","tp2-pkg","tp2-pres","tp2-ret") }
  @{ id = "ov-cc-viewer2"; cwd = "$base\CadCam-wt-viewer2"; name = "view2"; repo = "cadcam"
     mission = "CadCam viewer residual pure beyond primary viewer. Layers/bed/err/packet deeper + tests."
     protect = "No twin rewrite; no CNC."
     kids = @("v2-layers","v2-bed","v2-err","v2-packet") }
  @{ id = "ov-tc-programme2"; cwd = "$base\TakeCut-wt-programme2"; name = "tcpg2"; repo = "takecut"
     mission = "TakeCut programme residual pure beyond primary. No demos."
     protect = "No splice; no demos."
     kids = @("pg2-prog","pg2-plan","pg2-qual","pg2-modes") }
  @{ id = "ov-cc-cam2"; cwd = "$base\CadCam-wt-cam2"; name = "cam2"; repo = "cadcam"
     mission = "CadCam cam/generator residual pure beyond primary cam. Fail-closed + tests. No CNC server."
     protect = "No CNC serial stream."
     kids = @("cm2-svg","cm2-proc","cm2-geom","cm2-tool") }
  @{ id = "ov-tc-visual2"; cwd = "$base\TakeCut-wt-visual2"; name = "tcv3"; repo = "takecut"
     mission = "TakeCut visual residual pure beyond primary visual. No demos."
     protect = "No splice; no demos."
     kids = @("vi2-dir","vi2-an","vi2-join","vi2-cap") }
  @{ id = "ov-cc-app2"; cwd = "$base\CadCam-wt-app2"; name = "app2"; repo = "cadcam"
     mission = "CadCam app pure residual wiring beyond primary app. pipeline/shell/design/iso + tests."
     protect = "No CNC Hold/STOP/Air/stream."
     kids = @("ap2-pipe","ap2-shell","ap2-design","ap2-iso") }
  @{ id = "ov-tc-select3"; cwd = "$base\TakeCut-wt-select3"; name = "tcs3"; repo = "takecut"
     mission = "TakeCut selection residual pure wave 3. Fail-closed + tests."
     protect = "No splice; no demos."
     kids = @("s3-sel","s3-align","s3-aud","s3-alt") }
  @{ id = "ov-cc-compose3"; cwd = "$base\CadCam-wt-compose3"; name = "comp3"; repo = "cadcam"
     mission = "CadCam composer residual pure wave 3 beyond compose2."
     protect = "No CNC; no App thrash unless pure bug."
     kids = @("c3-draft","c3-field","c3-stack","c3-env") }
  @{ id = "ov-tc-verify3"; cwd = "$base\TakeCut-wt-verify3"; name = "tcv3b"; repo = "takecut"
     mission = "TakeCut verification residual pure wave 3."
     protect = "No splice; no demos."
     kids = @("v3-ver","v3-del","v3-wf","v3-schema") }
  @{ id = "ov-cc-workers3"; cwd = "$base\CadCam-wt-workers3"; name = "wrk3"; repo = "cadcam"
     mission = "CadCam workers residual pure wave 3."
     protect = "No CNC server."
     kids = @("w3-parse","w3-queue","w3-proto","w3-design") }
  @{ id = "ov-cc-export2"; cwd = "$base\CadCam-wt-export2"; name = "exp2"; repo = "cadcam"
     mission = "CadCam export/document residual pure wave 2."
     protect = "No CNC stream."
     kids = @("ex2-ready","ex2-doc","ex2-warn","ex2-types") }
  @{ id = "ov-tc-render3"; cwd = "$base\TakeCut-wt-render3"; name = "tcr3"; repo = "takecut"
     mission = "TakeCut render residual pure wave 3."
     protect = "No splice; no demos."
     kids = @("r3-export","r3-render","r3-edit","r3-review") }
  @{ id = "ov-cc-sim2"; cwd = "$base\CadCam-wt-sim2"; name = "sim2"; repo = "cadcam"
     mission = "CadCam simulator/parser residual pure wave 2."
     protect = "No live CNC."
     kids = @("sm2-sim","sm2-parse","sm2-machine","sm2-prof") }
  @{ id = "ov-tc-audio3"; cwd = "$base\TakeCut-wt-audio3"; name = "tca3"; repo = "takecut"
     mission = "TakeCut audio residual pure wave 3."
     protect = "No demos."
     kids = @("au3-tr","au3-cache","au3-qual","au3-stem") }
  @{ id = "ov-cc-hooks2"; cwd = "$base\CadCam-wt-hooks2"; name = "hooks2"; repo = "cadcam"
     mission = "CadCam hooks residual pure wave 2."
     protect = "No CNC Hold/STOP."
     kids = @("hk2-hooks","hk2-warn","hk2-job","hk2-pure") }
)

function Write-NoBom($Path, $Text) {
  $d = Split-Path -Parent $Path
  if ($d) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function Ensure-Wt([string]$Path, [string]$Name, [string]$RepoKind) {
  if (Test-Path -LiteralPath $Path) { return }
  $repo = if ($RepoKind -eq "takecut") { $TakeCut } else { $CadCam }
  git -C $repo worktree add -b "fleet/$Name-$WaveId" $Path HEAD 2>&1 | Out-Null
  if (-not (Test-Path -LiteralPath $Path)) { git -C $repo worktree add $Path HEAD 2>&1 | Out-Null }
  if (-not (Test-Path -LiteralPath $Path)) { throw "worktree failed $Path" }
}

function Start-Detached([string]$CommandLine, [string]$WorkDir) {
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $CommandLine
    CurrentDirectory = $WorkDir
  }
  if ($r.ReturnValue -ne 0) { throw "Win32_Process.Create failed $($r.ReturnValue)" }
  return [int]$r.ProcessId
}

if (-not (Test-Path $WaveRoot)) { throw "Wave not found: $WaveRoot" }
$Hub = Join-Path $WaveRoot "events.jsonl"
$manifestPath = Join-Path $WaveRoot "manifest.json"
$manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json

# track which overflow used
$usedFile = Join-Path $WaveRoot "overflow-used.json"
$used = New-Object System.Collections.Generic.List[string]
if (Test-Path $usedFile) {
  try {
    $raw = Get-Content $usedFile -Raw | ConvertFrom-Json
    # normalize nested / scalar mess from prior writes
    function Add-Used($x) {
      if ($null -eq $x) { return }
      if ($x -is [string]) { if ($x -and -not $used.Contains($x)) { [void]$used.Add($x) }; return }
      if ($x.value) { Add-Used $x.value; return }
      if ($x -is [System.Collections.IEnumerable] -and -not ($x -is [string])) {
        foreach ($i in $x) { Add-Used $i }
      }
    }
    Add-Used $raw
  } catch { }
}

$parents = @($manifest.parents)
if ($ParentId) { $parents = @($parents | Where-Object { $_.id -eq $ParentId }) }

$assigned = 0
foreach ($p in $parents) {
  $out = $p.out
  if (-not $out) { $out = Join-Path $WaveRoot $p.id }
  $result = Join-Path $out "RESULT.md"
  if (-not (Test-Path $result)) {
    Write-Output "skip $($p.id) (not finished)"
    continue
  }
  # still running? skip
  $alive = $false
  try { $alive = [bool](Get-Process -Id ([int]$p.pid) -EA Stop) } catch {}
  if ($alive) {
    Write-Output "skip $($p.id) (wrapper still alive pid=$($p.pid))"
    continue
  }
  $rotFile = Join-Path $out "rotations.txt"
  $rots = 0
  if (Test-Path $rotFile) { $rots = [int](Get-Content $rotFile -Raw).Trim() }
  if ($rots -ge $MaxRotations) {
    Write-Output "skip $($p.id) (max rotations $rots)"
    continue
  }

  $next = $Overflow | Where-Object { $used -notcontains $_.id } | Select-Object -First 1
  if (-not $next) {
    Write-Output "skip $($p.id) (no overflow missions left)"
    continue
  }

  Ensure-Wt $next.cwd $next.name $next.repo
  $phase = $rots + 1
  Move-Item $result (Join-Path $out "RESULT-phase$phase.md") -Force
  # archive old boot
  if (Test-Path (Join-Path $out "BOOT.txt")) {
    Copy-Item (Join-Path $out "BOOT.txt") (Join-Path $out "BOOT-phase$phase.txt") -Force
  }
  # IMPORTANT: leave a RESULT.md lock so a running supervisor (Test-Done = file exists)
  # does not treat the parent as "dead without RESULT" and salvage/relaunch mid-rotation.
  # Overflow parent overwrites RESULT.md when truly finished.
  $lock = @"
# RESULT $($p.id) - ROTATED (overflow in progress)

**Status:** primary mission archived as RESULT-phase$phase.md; overflow running.
**Overflow:** $($next.id)
**Cwd:** $($next.cwd)

Do not salvage. Parent is alive on overflow mission (see BOOT.txt).
"@
  Write-NoBom $result $lock

  $kids = ($next.kids | ForEach-Object { "- $_" }) -join "`n"
  $instr = @"
# Parent $($p.id) | Wave $WaveId | ROTATION PHASE $($phase+1) OVERFLOW

Working directory: $($next.cwd)
Output directory: $out
Hub: $Hub

## QUALITY GATE
- Real bug -> fix -> regression test -> focused commit.
- No cosmetic thrash. No merge main.
- CadCam: NEVER server/cnc Hold/STOP Air vs Real streaming.
- TakeCut: NEVER weaken transitions/terminal_release/suppressed_word; no demos.
- HARD CAP 3 rounds then RESULT.md. Early stop if a round finds 0 prod bugs.

## Mission (OVERFLOW - make the product better on under-covered surface)
$($next.mission)

## Protect
$($next.protect)

## Seed children
$kids

## Rules
1. Spawn exactly 4 subagents per round; wait; commit if green.
2. RESULT-round-N.md + hub round_done each round.
3. Final RESULT.md + hub done when stop rules hit.
"@
  Write-NoBom (Join-Path $out "INSTRUCTIONS.md") $instr
  $boot = @"
You are ROTATED continuous parent $($p.id) for wave $WaveId (overflow phase $($phase+1)).
Primary mission already completed - you were reassigned to under-covered product surface.
Read and execute:
$(Join-Path $out 'INSTRUCTIONS.md')
Working directory MUST be: $($next.cwd)
Up to 3 rounds of 4 subagents. Quality over thrash.
Final RESULT.md: $(Join-Path $out 'RESULT.md')
Hub: $Hub
"@
  Write-NoBom (Join-Path $out "BOOT.txt") $boot
  # clear exitcode so wrapper is fresh
  Remove-Item (Join-Path $out "exitcode.txt") -Force -EA SilentlyContinue
  Remove-Item (Join-Path $out "heartbeat.json") -Force -EA SilentlyContinue

  $cmd = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -OutDir "{1}" -Cwd "{2}" -Grok "{3}" -Yolo' -f `
    $RunParent, $out, $next.cwd, $Grok
  $pidNew = Start-Detached -CommandLine $cmd -WorkDir $next.cwd
  Set-Content (Join-Path $out "wrapper.pid") $pidNew
  ($rots + 1).ToString() | Set-Content $rotFile
  if (-not $used.Contains($next.id)) { [void]$used.Add($next.id) }
  # plain JSON string array (avoid PS List -> {value,Count} wrapper)
  $jsonArr = '[' + (($used | ForEach-Object { '"' + ($_ -replace '"','\"') + '"' }) -join ',') + ']'
  Set-Content -LiteralPath $usedFile -Value $jsonArr -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $WaveRoot "overflow-used.json") -Value $jsonArr -Encoding UTF8

  # update manifest pid + cwd in memory write-back
  foreach ($mp in $manifest.parents) {
    if ($mp.id -eq $p.id) {
      $mp.pid = $pidNew
      $mp.cwd = $next.cwd
    }
  }

  Add-Content -LiteralPath $Hub -Value ((@{
    type = "parent.rotated"
    parent = $p.id
    overflow = $next.id
    cwd = $next.cwd
    pid = $pidNew
    phase = ($phase + 1)
    wave = $WaveId
    ts = (Get-Date).ToUniversalTime().ToString("o")
  } | ConvertTo-Json -Compress -Depth 5))

  Write-Output "ROTATED $($p.id) -> $($next.id) cwd=$($next.cwd) pid=$pidNew"
  $assigned++
}

($manifest | ConvertTo-Json -Depth 8) | Set-Content $manifestPath -Encoding UTF8
Write-Output "DONE assigned=$assigned used_overflow=$($used -join ',')"
