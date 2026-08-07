#Requires -Version 5.1
<#
  Fleet v3 wave runner - project-generic high-fanout squads.

  Reads plan.json (from fleet wave plan), launches up to N parent Grok processes
  via WMI (Job Object safe), each instructed to run up to 4 leaf subagents per round
  for up to 3 Gauntlet-aware quality rounds.

  Stop: write stop.request in the wave_dir.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$PlanPath,
  [double]$Hours = 0,
  [int]$PollSec = 40
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Continue"

if (-not (Test-Path -LiteralPath $PlanPath)) { throw "Plan not found: $PlanPath" }
$plan = Get-Content -LiteralPath $PlanPath -Raw -Encoding UTF8 | ConvertFrom-Json
$waveId = [string]$plan.wave_id
$waveDir = [string]$plan.wave_dir
if (-not $waveDir) { $waveDir = Split-Path -Parent $PlanPath }
New-Item -ItemType Directory -Force -Path $waveDir | Out-Null
$hub = if ($plan.wave_events) { [string]$plan.wave_events } else { Join-Path $waveDir "events.jsonl" }
$log = Join-Path $waveDir "runner.log"
$stopPath = Join-Path $waveDir "stop.request"
$hours = if ($Hours -gt 0) { $Hours } elseif ($plan.hours) { [double]$plan.hours } else { 2 }
$deadline = (Get-Date).AddHours($hours)
$slots = if ($plan.slots) { [int]$plan.slots } else { 4 }
$maxRounds = if ($plan.max_rounds) { [int]$plan.max_rounds } else { 3 }
$barPath = [string]$plan.bar_path
$bin = Split-Path -Parent $MyInvocation.MyCommand.Path
$runParent = Join-Path $bin "run-parent.ps1"
$grokCmd = Get-Command grok -ErrorAction SilentlyContinue
if (-not $grokCmd) { throw "grok CLI not found on PATH" }
$grok = $grokCmd.Source

function Log([string]$m) {
  $line = "$(Get-Date -Format o) $m"
  try {
    $fs = [System.IO.File]::Open($log, 'Append', 'Write', 'ReadWrite')
    $sw = New-Object System.IO.StreamWriter($fs)
    $sw.WriteLine($line)
    $sw.Dispose(); $fs.Dispose()
  } catch { }
  Write-Host $line
}

function Emit($obj) {
  $line = ($obj | ConvertTo-Json -Compress -Depth 8)
  Add-Content -LiteralPath $hub -Value $line -Encoding UTF8
  $projEvents = [string]$plan.project_events
  if ($projEvents) {
    try { Add-Content -LiteralPath $projEvents -Value $line -Encoding UTF8 } catch { }
  }
}

function Write-NoBom([string]$Path, [string]$Text) {
  $d = Split-Path -Parent $Path
  if ($d) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
  [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

function Start-Detached([string]$CommandLine, [string]$WorkDir) {
  # CRITICAL: WMI Create only - never Start-Process from a Job Object shell.
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $CommandLine
    CurrentDirectory = $WorkDir
  }
  if ($r.ReturnValue -ne 0) { throw "Win32_Process.Create failed ReturnValue=$($r.ReturnValue)" }
  return [int]$r.ProcessId
}

function Ensure-Worktree([string]$Path, [string]$Name, [string]$RepoHint) {
  if (Test-Path -LiteralPath $Path) { return }
  $repo = $RepoHint
  if (-not $repo -or -not (Test-Path (Join-Path $repo ".git"))) {
    if (Test-Path -LiteralPath $Path) { return }
    # If cwd does not exist and we cannot create a worktree, leave it - parent will fail honestly
    return
  }
  $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  git -C $repo worktree add -b "fleet/$Name-$waveId" $Path HEAD 2>&1 | Out-Null
  if (-not (Test-Path -LiteralPath $Path)) { git -C $repo worktree add $Path HEAD 2>&1 | Out-Null }
  $ErrorActionPreference = $prev
}

$barExcerpt = ""
if ($barPath -and (Test-Path -LiteralPath $barPath)) {
  $raw = Get-Content -LiteralPath $barPath -Raw -Encoding UTF8
  if ($raw.Length -gt 4000) { $barExcerpt = $raw.Substring(0, 4000) + "`n...[truncated]..." } else { $barExcerpt = $raw }
}

$parents = New-Object System.Collections.Generic.List[object]
foreach ($lane in @($plan.lanes)) {
  $id = [string]$lane.id
  $cwd = [string]$lane.cwd
  $name = [string]$lane.name
  if (-not (Test-Path -LiteralPath $cwd)) {
    # try create worktree beside repo if path missing
    $parentRepo = Split-Path -Parent $cwd
    if ($parentRepo -and (Test-Path (Join-Path $parentRepo ".git"))) {
      Ensure-Worktree $cwd $name $parentRepo
    }
  }
  $outDir = Join-Path $waveDir $id
  New-Item -ItemType Directory -Force -Path $outDir | Out-Null
  $kids = @($lane.children)
  if ($kids.Count -gt $slots) { $kids = $kids[0..($slots - 1)] }
  $kidBlock = ($kids | ForEach-Object { "- $_" }) -join "`n"
  $mission = [string]$lane.mission
  $protect = [string]$lane.protect

  $roundResultPath = Join-Path $outDir "RESULT-round-N.md"
  $finalResultPath = Join-Path $outDir "RESULT.md"
  $instrPath = Join-Path $outDir "INSTRUCTIONS.md"
  $deadlineText = $deadline.ToString('o')
  $instr = @(
    "# Squad parent $id | Wave $waveId | Fleet v3 Gauntlet"
    ""
    "Working directory: $cwd"
    "Output directory: $outDir"
    "Hub events: $hub"
    "Wave deadline: $deadlineText"
    "Slots per round: $slots"
    "Max rounds: $maxRounds"
    ""
    "## Quality bar (Gauntlet - you do not self-accept final quality)"
    "Bar path: $barPath"
    $barExcerpt
    ""
    "## Rules"
    "1. Plan-and-Execute for YOUR lane only. Decompose into independently judgeable leaf tasks."
    "2. Each round: up to $slots background subagents, non-overlapping scopes. Depth 1 only - leaves MUST NOT spawn agents."
    "3. Leaves use ReAct (thought -> tool -> observe). Prefer real bugs+tests or complete useful features."
    "4. After each round: focused tests; write $roundResultPath and emit hub JSON parent.round_done for parent $id."
    "5. HARD CAP $maxRounds rounds (anti-thrash). After final round write $finalResultPath."
    "6. Never weaken protect rails. Never merge main. Never commit/push unless tests green and bar evidence exists."
    "7. Stop early if a round finds 0 real production issues, or past deadline, or stop.request appears in wave dir."
    ""
    "## Mission"
    $mission
    ""
    "## Protect"
    $protect
    ""
    "## Seed children (round 1)"
    $kidBlock
  ) -join "`n"
  Write-NoBom $instrPath $instr
  $boot = @(
    "You are Fleet v3 squad parent $id for wave $waveId."
    "Read and fully execute:"
    $instrPath
    "Run up to $maxRounds rounds of up to $slots subagents. Gauntlet bar applies."
    "After each round: RESULT-round-N.md + hub event."
    "Final RESULT.md:"
    $finalResultPath
    "Hub: $hub"
    "Quality over thrash. Cover your mission surface."
  ) -join "`n"
  Write-NoBom (Join-Path $outDir "BOOT.txt") $boot
  $parents.Add([pscustomobject]@{ id = $id; cwd = $cwd; out = $outDir; pid = 0; relaunches = 0 }) | Out-Null
}

function Start-Parent($p) {
  $cmd = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -OutDir "{1}" -Cwd "{2}" -Grok "{3}" -Yolo' -f `
    $runParent, $p.out, $p.cwd, $grok
  $procId = Start-Detached -CommandLine $cmd -WorkDir $p.cwd
  $p.pid = $procId
  Set-Content (Join-Path $p.out "wrapper.pid") $procId
  Log "start $($p.id) wrapper=$procId (WMI detached)"
  Emit @{ type = "parent.started"; parent = $p.id; pid = $procId; wave = $waveId; detached = $true; ts = (Get-Date).ToUniversalTime().ToString("o") }
}

function Test-Alive($p) {
  if (-not $p.pid) { return $false }
  try { return [bool](Get-Process -Id ([int]$p.pid) -ErrorAction Stop) } catch { return $false }
}
function Test-Done($p) { return (Test-Path (Join-Path $p.out "RESULT.md")) }
function Test-StopRequested { return (Test-Path -LiteralPath $stopPath) }

function Stop-ParentTree($p, [string]$Reason) {
  $procId = 0
  try { $procId = [int]$p.pid } catch { $procId = 0 }
  if ($procId -le 0) {
    $pidFile = Join-Path $p.out "wrapper.pid"
    if (Test-Path -LiteralPath $pidFile) {
      $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue).Trim()
      [void][int]::TryParse($raw, [ref]$procId)
    }
  }
  if ($procId -le 0) { return }
  Log "stop-parent $($p.id) pid=$procId reason=$Reason"
  try {
    # Kill process tree: wrapper powershell + grok child
    $killCmd = "taskkill /PID $procId /T /F"
    $null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
      CommandLine = "cmd.exe /c $killCmd"
      CurrentDirectory = $env:TEMP
    }
  } catch {
    try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue } catch { }
  }
  Emit @{ type = "parent.stopped"; parent = $p.id; pid = $procId; wave = $waveId; reason = $Reason; ts = (Get-Date).ToUniversalTime().ToString("o") }
  if (-not (Test-Done $p)) {
    Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nStopped: $Reason`n"
  }
}

Log "wave-runner start wave=$waveId parents=$($parents.Count) slots=$slots hours=$hours plan=$PlanPath"
Emit @{ type = "wave.runner_started"; wave = $waveId; parents = $parents.Count; slots = $slots; ts = (Get-Date).ToUniversalTime().ToString("o") }

foreach ($p in $parents) {
  if (-not (Test-Path -LiteralPath $p.cwd)) {
    Log "SKIP $($p.id) missing cwd $($p.cwd)"
    Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nSkipped: cwd missing.`n"
    continue
  }
  try { Start-Parent $p } catch { Log "FAIL start $($p.id): $_" }
}

$haltGraceSec = 20
$haltSeenAt = $null
while ((Get-Date) -lt $deadline) {
  if (Test-StopRequested) {
    if ($null -eq $haltSeenAt) {
      $haltSeenAt = Get-Date
      Log "stop.request observed - grace ${haltGraceSec}s then kill parents"
      Emit @{ type = "wave.halt_requested"; wave = $waveId; ts = (Get-Date).ToUniversalTime().ToString("o") }
    } elseif (((Get-Date) - $haltSeenAt).TotalSeconds -ge $haltGraceSec) {
      Log "halt grace elapsed - stopping parent trees"
      foreach ($p in $parents) {
        if (Test-Alive $p) { Stop-ParentTree $p "wave_halt" }
      }
      break
    }
  }
  $allDone = $true
  foreach ($p in $parents) {
    if (Test-Done $p) { continue }
    $allDone = $false
    if (-not (Test-Alive $p)) {
      if ($p.relaunches -lt 1 -and -not (Test-Done $p) -and -not (Test-StopRequested)) {
        Log "relaunch $($p.id)"
        $p.relaunches++
        try { Start-Parent $p } catch { Log "relaunch fail $($p.id): $_" }
      } elseif (-not (Test-Done $p)) {
        Write-NoBom (Join-Path $p.out "RESULT.md") "# RESULT $($p.id)`nParent exited without RESULT. Salvage placeholder.`n"
        Emit @{ type = "parent.salvaged"; parent = $p.id; wave = $waveId }
      }
    }
  }
  if ($allDone) { Log "all parents done"; break }
  Start-Sleep -Seconds $PollSec
}

# Deadline: stop any still-running parents
foreach ($p in $parents) {
  if ((Test-Alive $p) -and -not (Test-Done $p)) {
    Stop-ParentTree $p "deadline_or_exit"
  }
}

$doneCount = @($parents | Where-Object { Test-Done $_ }).Count
$finishedAt = Get-Date -Format o
$summary = @(
  "# WAVE RESULT $waveId"
  ""
  "Finished: $finishedAt"
  "Parents: $($parents.Count)"
  "With RESULT.md: $doneCount"
  "Plan: $PlanPath"
  "Bar: $barPath"
  ""
  "Gauntlet: orchestrator should run blind critics / review before merge."
) -join "`n"
Write-NoBom (Join-Path $waveDir "RESULT.md") $summary
Emit @{ type = "wave.finished"; wave = $waveId; done = $doneCount; total = $parents.Count; ts = (Get-Date).ToUniversalTime().ToString("o") }

try {
  $plan.state = "finished"
  $plan | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $PlanPath -Encoding UTF8
} catch { }

Log "wave-runner exit wave=$waveId done=$doneCount/$($parents.Count)"
exit 0
