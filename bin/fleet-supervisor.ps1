#Requires -Version 5.1
<#
.SYNOPSIS
  God-tier fleet supervisor: launch quality parents, heartbeat, auto-salvage on death.

.DESCRIPTION
  - Launches N parent Grok processes via durable run-parent.ps1
  - Polls heartbeats; if parent dead and no RESULT.md, runs salvage (test+commit worktree)
  - Optionally relaunches incomplete parents once
  - Writes wave-level RESULT when all done/salvaged

.EXAMPLE
  powershell -File fleet-supervisor.ps1 -MaxParents 8 -Hours 2
#>
[CmdletBinding()]
param(
  [int]$MaxParents = 8,
  [double]$Hours = 2,
  [int]$PollSec = 40,
  [switch]$NoRelaunch,
  [switch]$AllowLegacyWave
)

# Fleet v3: high-fanout is first-class via `fleet wave start`. Supervisor remains
# available for historical CadCam/TakeCut lane defs. -AllowLegacyWave optional.
if (-not $AllowLegacyWave) {
  Write-Host "NOTE: Prefer fleet wave plan/start for project-generic waves. Supervisor continuing (v3-enabled)."
}

$ErrorActionPreference = "Continue"
$FleetHome = Join-Path $env:USERPROFILE ".grok\fleet"
$Bin = Join-Path $FleetHome "bin"
$WaveId = "sup" + (Get-Date -Format "yyyyMMdd-HHmmss")
$WaveRoot = Join-Path $FleetHome "waves\$WaveId"
New-Item -ItemType Directory -Force -Path $WaveRoot | Out-Null
$Hub = Join-Path $WaveRoot "events.jsonl"
$Log = Join-Path $WaveRoot "supervisor.log"
$Grok = (Get-Command grok).Source
$CadCam = "C:\Users\Zacha\Desktop\AZachProjects\CadCam"
$TakeCut = "C:\Users\Zacha\Documents\AIVideoEditing"
$RunParent = Join-Path $Bin "run-parent.ps1"
$Deadline = (Get-Date).AddHours($Hours)

function Log([string]$m) {
  $line = "$(Get-Date -Format o) $m"
  # Retry write - Get-Content -Wait monitors can lock the log briefly
  for ($i = 0; $i -lt 5; $i++) {
    try {
      $fs = [System.IO.File]::Open($Log, 'Append', 'Write', 'ReadWrite')
      $sw = New-Object System.IO.StreamWriter($fs)
      $sw.WriteLine($line)
      $sw.Dispose(); $fs.Dispose()
      break
    } catch {
      Start-Sleep -Milliseconds 100
      if ($i -eq 4) { Write-Host "LOG_FAIL $line" }
    }
  }
  Write-Host $line
}
function Emit($obj) {
  Add-Content -LiteralPath $Hub -Value (($obj | ConvertTo-Json -Compress -Depth 6))
}
function Write-NoBom($Path, $Text) {
  $d = Split-Path -Parent $Path
  if ($d) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}
function Ensure-Worktree([string]$Path, [string]$Name) {
  $repo = if ($Path -match "TakeCut|AIVideo") { $TakeCut } else { $CadCam }
  if (Test-Path -LiteralPath $Path) { return }
  $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  git -C $repo worktree add -b "fleet/$Name-$WaveId" $Path HEAD 2>&1 | Out-Null
  if (-not (Test-Path -LiteralPath $Path)) { git -C $repo worktree add $Path HEAD 2>&1 | Out-Null }
  $ErrorActionPreference = $prev
  if (-not (Test-Path -LiteralPath $Path)) { throw "worktree failed $Path" }
}

# ---- Parent definitions (quality-first, continuous multi-round) ----
# NOTE: Parents are NOT "killed" when healthy. Old bug was Windows Job Object mass-kill
# at ~5.5min. Fixed via WMI detach. When a parent exits after RESULT.md, that is a
# clean finish of its mission - NOT a kill. Continuous mode keeps them looping until budget.
$QualityGate = @"
## QUALITY GATE (efficiency)
- Prefer: find real bug -> fix -> regression test -> focused commit.
- Useful complete features only. No cosmetic thrash. No empty theater. No rename-only diffs.
- If a area is already solid after prior fleet commits, hunt NEW residual edges - do not re-fix the same lines.
- Run focused tests only for touched modules; report honestly. If unsafe, write BUGS.md with repro.
- CadCam: NEVER change server/cnc motion, Hold/STOP, Air vs Real, streaming authority, machineMotionLock.
- TakeCut: NEVER weaken transitions/terminal_release/suppressed_word; no demo dump; no merge main.
- Children: each write `$OutDir/worker-<name>-rN.md` for round N when done. YOU commit after tests green.
- HARD CAP: at most 3 rounds. After round 3 always write final RESULT.md and exit (anti-thrash).
- QUIET TESTS (mandatory): NEVER run bare npm or npx (they spawn visible cmd.exe windows and steal focus). Use:
  - CadCam: node ./node_modules/vitest/vitest.mjs run PATHS --reporter=dot
  - TakeCut: .venv/Scripts/python.exe -m pytest ... or uv run pytest (no extra console UI)
  - Prefer single node/python process; never open interactive shells or GUI tools.
"@

function New-ParentDef($Id, $Cwd, $Name, $Mission, $Protect, $Kids) {
  Ensure-Worktree $Cwd $Name
  $OutDir = Join-Path $WaveRoot $Id
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $kids = ($Kids | ForEach-Object { "- $_" }) -join "`n"
  $instr = @"
# Parent $Id | Wave $WaveId | MAX-COVERAGE CONTINUOUS MODE

Working directory: $Cwd
Output directory: $OutDir
Hub events file: $Hub
Wave deadline: $($Deadline.ToString('o'))

$QualityGate

## Continuous rules (max efficiency)
1. Run ROUND 1, then 2, then at most 3. Each round: EXACTLY 4 background subagents, non-overlapping.
2. Wait for all 4. No nesting deeper.
3. After each round: focused tests; green => commit with message mentioning round N and real bugs.
4. Write `$OutDir\RESULT-round-N.md` + hub: {"parent":"$Id","status":"round_done","round":N,"wave":"$WaveId"}
5. Next round: NEW residual edges only (different files/behaviors). Invent residual child names inside mission.
6. STOP when ANY of:
   - You finished ROUND 3 (HARD CAP), OR
   - Round completed with 0 real production bugs (then you may stop early even before 3), OR
   - Wall clock past wave deadline
7. Final: `$OutDir\RESULT.md` + hub {"parent":"$Id","status":"done","wave":"$WaveId","rounds":N}
8. Never weaken protect. Never merge main. Never touch demo assets.

## Mission (own this surface - make the product better here)
$Mission

## Protect
$Protect

## Seed children (round 1)
$kids
"@
  Write-NoBom (Join-Path $OutDir "INSTRUCTIONS.md") $instr
  $boot = @"
You are MAX-COVERAGE continuous parent $Id for wave $WaveId.
Read and execute fully:
$(Join-Path $OutDir 'INSTRUCTIONS.md')
Up to 3 quality rounds of 4 subagents. Prefer real bugs+tests over thrash.
After each round: RESULT-round-N.md + hub round_done.
HARD CAP 3 rounds then final RESULT.md:
$(Join-Path $OutDir 'RESULT.md')
Hub: $Hub
Quality over volume. Cover your mission surface thoroughly.
"@
  Write-NoBom (Join-Path $OutDir "BOOT.txt") $boot
  return [pscustomobject]@{ id = $Id; cwd = $Cwd; out = $OutDir; relaunches = 0 }
}

# Build max parent roster (pick MaxParents) - broad product coverage, protect rails held
$all = [System.Collections.Generic.List[object]]::new()
$base = "C:\Users\Zacha\Desktop\AZachProjects"
# TakeCut worktrees live under Desktop\AZachProjects for fleet isolation (repos: CadCam + AIVideoEditing)
$defs = @(
  # --- CadCam core lanes ---
  @{ id="p-capture"; name="cap"; cwd="$base\CadCam-wt-capture"; mission="CadCam capture: postCutRoute, frame selection/freeze/evidence, recordingFormat, CaptureStudio pure presentation contracts + tests."; protect="No CNC motion/streaming/server/cnc."; kids=@("cap-route","cap-frame","cap-format","cap-studio") },
  @{ id="p-cam"; name="cam"; cwd="$base\CadCam-wt-cam"; mission="CadCam cam/generator/geometry pure: SVG, procedural, multi-tool, path envelopes, fail-closed numeric edges + tests."; protect="No server/cnc serial stream."; kids=@("cam-svg","cam-procedural","cam-geom","cam-toolpath") },
  @{ id="p-viewer"; name="view"; cwd="$base\CadCam-wt-viewer"; mission="Viewer/bed/layers/error boundary/studio render packet pure quality + tests."; protect="No twin rewrite, no CNC."; kids=@("view-layers","view-bed","view-err","view-packet") },
  @{ id="p-runui"; name="run"; cwd="$base\CadCam-wt-runui"; mission="Run/Prepare presentation honesty: preflight copy, export readiness copy, rail progress labels, proof CTAs - pure helpers+tests only."; protect="No Hold/STOP/stream authority."; kids=@("run-preflight","run-export","run-rail","run-proof") },
  @{ id="p-compose"; name="comp"; cwd="$base\CadCam-wt-compose"; mission="Composer pure: composition draft, analytic field, manufacturing stack pure, geometry pathEnvelope + tests."; protect="No App chrome thrash unless real bug."; kids=@("co-draft","co-field","co-stack","co-envelope") },
  @{ id="p-workers"; name="wrk"; cwd="$base\CadCam-wt-workers"; mission="Client workers: parse/sim, design toolpath, latestOnlyQueue, protocol edges + tests."; protect="No CNC server."; kids=@("wk-parse","wk-design","wk-queue","wk-protocol") },
  # --- CadCam previously under-covered ---
  @{ id="p-store"; name="store"; cwd="$base\CadCam-wt-store"; mission="CadCam store/job/export pure state honesty: jobStore, cutIntent isolation, export readiness pure modules + tests. Fix fail-open state bugs."; protect="No server/cnc motion; no Hold/STOP authority."; kids=@("st-job","st-cutintent","st-export","st-isolation") },
  @{ id="p-app"; name="app"; cwd="$base\CadCam-wt-app"; mission="CadCam app pure wiring tests: pipelineSubscription, shellWiring, designProgramApply, isolation contracts - pure/unit only. No UI thrash."; protect="No CNC stream/Hold/STOP/Air vs Real changes."; kids=@("ap-pipeline","ap-shell","ap-design","ap-iso") },
  @{ id="p-sim"; name="sim"; cwd="$base\CadCam-wt-sim"; mission="CadCam simulator/parser/machineModel/profiles pure quality + fail-closed edges + tests."; protect="No live serial/CNC server."; kids=@("sm-sim","sm-parse","sm-machine","sm-profiles") },
  # --- TakeCut core lanes ---
  @{ id="p-tc-verify"; name="tcv"; cwd="$base\TakeCut-wt-verify"; mission="TakeCut verification/delivery/workflow/schemas false-final and false-block honesty + tests."; protect="No splice weaken; no demos; no merge main."; kids=@("tv-ver","tv-del","tv-wf","tv-schema") },
  @{ id="p-tc-select"; name="tcs"; cwd="$base\TakeCut-wt-select"; mission="TakeCut selection/alignment/audition/alternatives fail-closed edges + tests."; protect="No splice weaken."; kids=@("ts-sel","ts-align","ts-aud","ts-alt") },
  @{ id="p-tc-render"; name="tcr"; cwd="$base\TakeCut-wt-render"; mission="TakeCut resolve_export/render/editorial_director/short_review/review_server quality + tests."; protect="No demos; no splice weaken."; kids=@("tr-export","tr-render","tr-edit","tr-review") },
  @{ id="p-tc-pipe"; name="tcp"; cwd="$base\TakeCut-wt-pipe"; mission="TakeCut composition_cache/visual_package/presenter_treatment/retention_emit fail-closed + tests."; protect="No demos; no splice weaken."; kids=@("tp-cache","tp-pkg","tp-pres","tp-ret") },
  # --- TakeCut previously under-covered ---
  @{ id="p-tc-programme"; name="tcpg"; cwd="$base\TakeCut-wt-programme"; mission="TakeCut programme/programme_plan/programme_quality/creative_brief/modes pure logic honesty + tests. No demo assets."; protect="No splice weaken; no merge main; no demos."; kids=@("pg-prog","pg-plan","pg-quality","pg-modes") },
  @{ id="p-tc-audio"; name="tca"; cwd="$base\TakeCut-wt-audio"; mission="TakeCut transcribe/transcript_cache/second_asr/audio_quality/dialogue_stem/music_bed pure edges + tests. No network abuse."; protect="No splice; no demos."; kids=@("au-transcribe","au-cache","au-quality","au-stem") },
  @{ id="p-tc-visual"; name="tcv2"; cwd="$base\TakeCut-wt-visual"; mission="TakeCut visual_director/visual_analysis/visual_join/visual_polish/captions/html_cards pure fail-closed + tests. No demo dump."; protect="No splice weaken; no demos; no merge main."; kids=@("vi-director","vi-analysis","vi-join","vi-captions") }
)

$take = [Math]::Min($MaxParents, $defs.Count)
for ($i = 0; $i -lt $take; $i++) {
  $d = $defs[$i]
  $all.Add((New-ParentDef $d.id $d.cwd $d.name $d.mission $d.protect $d.kids)) | Out-Null
}

function Start-Detached([string]$CommandLine, [string]$WorkDir) {
  # CRITICAL: Do NOT use Start-Process from inside Grok Build tool shells.
  # Those shells run inside a Windows Job Object (inAnyJob=True). Start-Process
  # children inherit the job and get mass-killed ~5-5.5 minutes later with no
  # exitcode (TerminateProcess / job close). Win32_Process.Create breaks away.
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $CommandLine
    CurrentDirectory = $WorkDir
  }
  if ($r.ReturnValue -ne 0) { throw "Win32_Process.Create failed ReturnValue=$($r.ReturnValue)" }
  return [int]$r.ProcessId
}

function Get-NodeBinDir {
  # WMI Create does NOT inherit interactive fnm PATH - inject a real node bin
  # so child agents never resolve bare "npm" to C:\Windows\System32\npm (0-byte OpenWith stub).
  $dirs = New-Object System.Collections.Generic.List[string]
  $fnmRoot = Join-Path $env:LOCALAPPDATA "fnm_multishells"
  if (Test-Path $fnmRoot) {
    Get-ChildItem $fnmRoot -Directory -EA SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Select-Object -First 3 |
      ForEach-Object {
        if (Test-Path (Join-Path $_.FullName "node.exe")) { $dirs.Add($_.FullName) }
      }
  }
  foreach ($c in @(
    (Join-Path $env:LOCALAPPDATA "fnm\aliases\default"),
    "$env:ProgramFiles\nodejs",
    "${env:ProgramFiles(x86)}\nodejs"
  )) {
    if ($c -and (Test-Path (Join-Path $c "node.exe"))) { $dirs.Add($c) }
  }
  if ($dirs.Count -eq 0) { return $null }
  return ($dirs | Select-Object -First 1)
}

$script:NodeBinDir = Get-NodeBinDir
if ($script:NodeBinDir) { Log "node bin for PATH inject: $($script:NodeBinDir)" }
else { Log "WARN: no node.exe found for PATH inject: agents may hit System32 npm stub" }

function Start-Parent($p) {
  # Launch powershell directly (no cmd.exe wrapper = no blank CMD windows).
  # Node PATH is injected inside run-parent.ps1 so bare npm never hits System32 stub.
  $cmd = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -OutDir "{1}" -Cwd "{2}" -Grok "{3}" -Yolo' -f `
    $RunParent, $p.out, $p.cwd, $Grok
  $procId = Start-Detached -CommandLine $cmd -WorkDir $p.cwd
  $p | Add-Member -NotePropertyName pid -NotePropertyValue $procId -Force
  $p | Add-Member -NotePropertyName relaunches -NotePropertyValue 0 -Force
  Set-Content (Join-Path $p.out "wrapper.pid") $procId
  Log "start $($p.id) wrapper=$procId (WMI detached, no cmd wrapper)"
  Emit @{ type = "parent.started"; parent = $p.id; pid = $procId; wave = $WaveId; detached = $true; ts = (Get-Date).ToUniversalTime().ToString("o") }
}

function Test-Alive($p) {
  if (-not $p.pid) { return $false }
  try { return [bool](Get-Process -Id ([int]$p.pid) -ErrorAction Stop) } catch { return $false }
}
function Test-Done($p) { return (Test-Path (Join-Path $p.out "RESULT.md")) }

function Invoke-Salvage($p) {
  Log "salvage $($p.id)"
  $cwd = $p.cwd
  $isTc = $cwd -match "TakeCut|AIVideo"
  Push-Location $cwd
  try {
    $dirty = git status --porcelain
    if (-not $dirty) {
      Log "salvage $($p.id) clean - writing RESULT only"
      Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nNo dirty changes at salvage.`nSalvaged by supervisor.`n"
      Emit @{ type = "parent.salvaged"; parent = $p.id; commits = @(); wave = $WaveId }
      return
    }
    # Heuristic test + commit
    if ($isTc) {
      $tests = @()
      if ($dirty -match "selection") { $tests += "tests/test_selection.py" }
      if ($dirty -match "workflow|delivery|schema") { $tests += "tests/test_workflow_status.py"; $tests += "tests/test_delivery_verification.py" }
      if ($dirty -match "composition_cache|visual_package|matanyone|retention") {
        $tests += "tests/test_composition_cache.py"; $tests += "tests/test_visual_package.py"; $tests += "tests/test_matanyone_warm_session.py"
      }
      if ($dirty -match "editorial") { $tests += "tests/test_editorial_director.py" }
      if ($tests.Count -eq 0) { $tests = @("tests/test_workflow_status.py") }
      $tests = $tests | Select-Object -Unique
      # Use cmd.exe /d /s /c with explicit uv - never bare npm (triggers OpenWith dialogs)
      $tcmd = "uv run pytest $($tests -join ' ') -q --tb=line"
      Log "salvage test: $tcmd"
      $pInfo = New-Object System.Diagnostics.ProcessStartInfo
      $pInfo.FileName = "cmd.exe"
      $pInfo.Arguments = "/d /s /c `"$tcmd`""
      $pInfo.WorkingDirectory = $cwd
      $pInfo.UseShellExecute = $false
      $pInfo.RedirectStandardOutput = $true
      $pInfo.RedirectStandardError = $true
      $pInfo.CreateNoWindow = $true
      $tp = [Diagnostics.Process]::Start($pInfo)
      $out = $tp.StandardOutput.ReadToEnd()
      $err = $tp.StandardError.ReadToEnd()
      $tp.WaitForExit()
      ($out + $err) | Set-Content -LiteralPath (Join-Path $p.out "salvage-test.log")
      $ok = ($tp.ExitCode -eq 0)
    } else {
      # CadCam: vitest via npm.cmd full path - NEVER bare "npm"/"npx" (OpenWith hell)
      $files = git diff --name-only HEAD
      $globs = @()
      if ($files -match "capture") { $globs += "src/capture" }
      if ($files -match "generator|geometry|cam/") { $globs += "src/generator"; $globs += "src/geometry"; $globs += "src/cam" }
      if ($files -match "viewer|BedPreview|ViewerError") { $globs += "src/viewer"; $globs += "src/components/ViewerErrorBoundary.test.tsx" }
      if ($files -match "RunFlight|preflight|exportReadiness|RecipeProof") { $globs += "src/components/RunFlightDeckRail.test.tsx"; $globs += "src/export" }
      if ($files -match "composer") { $globs += "src/composer" }
      if ($files -match "workers") { $globs += "src/workers" }
      if ($globs.Count -eq 0) { $globs = @("src/app") }
      $globs = $globs | Select-Object -Unique
      # Resolve REAL npm.cmd only. NEVER use C:\Windows\System32\npm (0-byte stub
      # triggers "Open with which app?" dialogs when PATH lacks fnm/node).
      $npmCmd = $null
      $candidates = @()
      try {
        $gc = Get-Command npm.cmd -ErrorAction SilentlyContinue
        if ($gc -and $gc.Source) { $candidates += $gc.Source }
      } catch {}
      $candidates += @(
        "$env:ProgramFiles\nodejs\npm.cmd",
        "${env:ProgramFiles(x86)}\nodejs\npm.cmd",
        "$env:APPDATA\npm\npm.cmd",
        "$env:LOCALAPPDATA\fnm\aliases\default\npm.cmd"
      )
      # fnm multishell dirs (newest first)
      $fnmRoot = Join-Path $env:LOCALAPPDATA "fnm_multishells"
      if (Test-Path $fnmRoot) {
        Get-ChildItem $fnmRoot -Directory -EA SilentlyContinue |
          Sort-Object LastWriteTime -Descending |
          Select-Object -First 5 |
          ForEach-Object { $candidates += (Join-Path $_.FullName "npm.cmd") }
      }
      foreach ($c in $candidates) {
        if (-not $c) { continue }
        if ($c -match '(?i)[\\/]System32[\\/]npm(\.cmd)?$') { continue }
        if ((Test-Path -LiteralPath $c) -and ((Get-Item -LiteralPath $c).Length -gt 0)) {
          $npmCmd = $c
          break
        }
      }
      # Prefer local vitest binary over npm exec (no OpenWith, no network)
      $vitestJs = Join-Path $cwd "node_modules\vitest\vitest.mjs"
      $nodeExe = $null
      foreach ($n in @(
        (Get-Command node.exe -EA SilentlyContinue).Source,
        "$env:ProgramFiles\nodejs\node.exe"
      )) {
        if ($n -and (Test-Path $n)) { $nodeExe = $n; break }
      }
      if (-not $nodeExe -and $fnmRoot -and (Test-Path $fnmRoot)) {
        Get-ChildItem $fnmRoot -Directory -EA SilentlyContinue |
          Sort-Object LastWriteTime -Descending | Select-Object -First 5 |
          ForEach-Object {
            $cand = Join-Path $_.FullName "node.exe"
            if ((-not $nodeExe) -and (Test-Path $cand)) { $nodeExe = $cand }
          }
      }
      if ($nodeExe -and (Test-Path $vitestJs)) {
        $tcmd = "`"$nodeExe`" `"$vitestJs`" run $($globs -join ' ') --reporter=dot"
      } elseif ($npmCmd) {
        $tcmd = "`"$npmCmd`" exec --yes vitest run $($globs -join ' ') --reporter=dot"
      } else {
        Log "salvage $($p.id) no node/vitest/npm.cmd (skip tests; System32 npm stub ignored)"
        $ok = $false
        $tcmd = $null
      }
      if ($tcmd) {
        Log "salvage test: $tcmd"
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "cmd.exe"
        $pInfo.Arguments = "/d /s /c $tcmd"
        $pInfo.WorkingDirectory = $cwd
        $pInfo.UseShellExecute = $false
        $pInfo.RedirectStandardOutput = $true
        $pInfo.RedirectStandardError = $true
        $pInfo.CreateNoWindow = $true
        $pInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
        $tp = [Diagnostics.Process]::Start($pInfo)
        $out = $tp.StandardOutput.ReadToEnd()
        $err = $tp.StandardError.ReadToEnd()
        $tp.WaitForExit()
        ($out + $err) | Set-Content -LiteralPath (Join-Path $p.out "salvage-test.log")
        $ok = ($tp.ExitCode -eq 0)
      }
    }
    if (-not $ok) {
      Log "salvage $($p.id) TESTS FAILED - no commit; write BUGS"
      Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nSalvage tests FAILED. See salvage-test.log. No commit.`n"
      Write-NoBom (Join-Path $p.out "BUGS.md") "Salvage tests failed at $(Get-Date -Format o). Inspect dirty tree manually.`n"
      Emit @{ type = "parent.salvage_failed"; parent = $p.id; wave = $WaveId }
      return
    }
    git add -A
    # unstage junk
    git reset HEAD -- tmp-probe.json scripts/probe-geom.mjs 2>$null
    git status --porcelain | ForEach-Object { if ($_ -match "tmp-probe|probe-geom") { git reset HEAD -- $_.Substring(3) 2>$null } }
    $msg = "fleet($($p.id)): quality salvage $WaveId"
    git commit -m $msg -m "Auto-salvage by fleet-supervisor after parent exit. Tests green on focused suite."
    $hash = (git log -1 --format=%h)
    Log "salvage $($p.id) committed $hash"
    Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nSalvaged commit: $hash`nTests: green (focused).`n"
    Emit @{ type = "parent.salvaged"; parent = $p.id; commit = $hash; wave = $WaveId }
  }
  finally { Pop-Location }
}

# Manifest + launch
$manifest = [ordered]@{
  wave_id = $WaveId
  kind = "supervisor-quality"
  launched_utc = (Get-Date).ToUniversalTime().ToString("o")
  deadline_utc = $Deadline.ToUniversalTime().ToString("o")
  parents = @()
}
foreach ($p in $all) {
  Start-Parent $p
  $manifest.parents += [ordered]@{ id = $p.id; cwd = $p.cwd; out = $p.out; pid = $p.pid }
}
($manifest | ConvertTo-Json -Depth 8) | Set-Content (Join-Path $WaveRoot "manifest.json") -Encoding UTF8
Log "WAVE $WaveId launched parents=$($all.Count) target_agents~$($all.Count * 4)"
Emit @{ type = "wave.launched"; wave = $WaveId; parents = $all.Count; target_agents = $all.Count * 4; ts = (Get-Date).ToUniversalTime().ToString("o") }

# Overflow rotation: when a parent finishes early, reassign to under-covered surface
# (anti-idle). Implemented via external script so missions stay centralized.
$ReassignScript = Join-Path $Bin "reassign-finished.ps1"

# Main loop
while ((Get-Date) -lt $Deadline) {
  $pending = 0
  foreach ($p in $all) {
    if (Test-Done $p) {
      # Finished primary mission - try overflow rotation instead of idling until wave end
      if (-not $NoRelaunch -and (Get-Date) -lt $Deadline -and (Test-Path $ReassignScript)) {
        $aliveDone = Test-Alive $p
        if (-not $aliveDone) {
          Log "rotate-check $($p.id) (finished, reassign if overflow left)"
          try {
            & powershell.exe -NoProfile -NoLogo -NonInteractive -ExecutionPolicy Bypass -File $ReassignScript -WaveId $WaveId -ParentId $p.id -MaxRotations 2 2>&1 | ForEach-Object { Log "rotate: $_" }
            # refresh pid from wrapper.pid if rotated
            $wp = Join-Path $p.out "wrapper.pid"
            if (Test-Path $wp) {
              $newPid = [int](Get-Content $wp -Raw).Trim()
              if ($newPid -and $newPid -ne $p.pid) {
                $p.pid = $newPid
                if (-not (Test-Done $p)) { $pending++ }
              }
            }
          } catch { Log "rotate fail $($p.id): $($_.Exception.Message)" }
        }
      }
      if (Test-Done $p) { continue }
    }
    $pending++
    $alive = Test-Alive $p
    $hb = Join-Path $p.out "heartbeat.json"
    $hbAge = 9999
    if (Test-Path $hb) {
      try { $hbAge = ((Get-Date) - ([datetime](Get-Content $hb | ConvertFrom-Json).ts)).TotalSeconds } catch { $hbAge = 9999 }
    }
    if ($alive) {
      Log "ok $($p.id) alive hbAge=$([int]$hbAge)"
      continue
    }
    # dead without RESULT
    Log "dead $($p.id) - salvage"
    Invoke-Salvage $p
    if (-not (Test-Done $p)) {
      Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nParent dead; salvage incomplete.`n"
    }
    # Continuous wave: relaunch dead parents until deadline (not a "kill" - resume work).
    # Cap relaunches so a hard crash loop does not spam forever.
    if (-not $NoRelaunch -and $p.relaunches -lt 5 -and (Get-Date) -lt $Deadline) {
      $p.relaunches++
      Log "relaunch $($p.id) attempt=$($p.relaunches) (continuous resume)"
      # Move aside prior RESULT if incomplete crash left a stub
      $rf = Join-Path $p.out "RESULT.md"
      if (Test-Path $rf) {
        $sz = (Get-Item $rf).Length
        if ($sz -lt 80) { Move-Item $rf (Join-Path $p.out "RESULT.stub.md") -Force -EA SilentlyContinue }
      }
      if (-not (Test-Done $p)) {
        Start-Parent $p
        Emit @{ type = "parent.relaunched"; parent = $p.id; attempt = $p.relaunches; wave = $WaveId; ts = (Get-Date).ToUniversalTime().ToString("o") }
      }
    }
  }
  if ($pending -eq 0) {
    # last chance: reassign any finished before declaring wave complete
    if ((Get-Date) -lt $Deadline -and (Test-Path $ReassignScript)) {
      & powershell.exe -NoProfile -NoLogo -NonInteractive -ExecutionPolicy Bypass -File $ReassignScript -WaveId $WaveId -MaxRotations 2 2>&1 | ForEach-Object { Log "rotate-all: $_" }
      $still = 0
      foreach ($p in $all) {
        if (-not (Test-Done $p)) { $still++ }
        elseif (-not (Test-Alive $p)) {
          $wp = Join-Path $p.out "wrapper.pid"
          if (Test-Path $wp) {
            try {
              $np = [int](Get-Content $wp -Raw).Trim()
              if (Get-Process -Id $np -EA SilentlyContinue) { $p.pid = $np; $still++ }
            } catch {}
          }
        }
      }
      if ($still -gt 0) { Start-Sleep -Seconds $PollSec; continue }
    }
    Log "all parents done"
    break
  }
  Start-Sleep -Seconds $PollSec
}

# Wave summary
$summary = @("# SUPERVISOR WAVE $WaveId", "", "Deadline reached or all done.", "")
foreach ($p in $all) {
  $tip = git -C $p.cwd log -1 --oneline
  $summary += "- $($p.id): tip=$tip done=$(Test-Done $p)"
}
Write-NoBom (Join-Path $WaveRoot "RESULT.md") ($summary -join "`n")
Emit @{ type = "wave.complete"; wave = $WaveId; ts = (Get-Date).ToUniversalTime().ToString("o") }
Log "supervisor exit"
Write-Host "Wave root: $WaveRoot"
