#Requires -Version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$fleetHome = if ($env:GROK_FLEET_HOME) { $env:GROK_FLEET_HOME } else { Join-Path $env:USERPROFILE ".grok\fleet" }
$bin = Join-Path $fleetHome "bin"
$fleet = Join-Path $bin "fleet.ps1"
$testsRoot = Join-Path $fleetHome "tests"
$tempRoot = Join-Path $testsRoot (".tmp-v3-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

function Assert-True([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw "ASSERT: $Message" }
}

function Assert-Contains([string]$Haystack, [string]$Needle, [string]$Message) {
  if ($Haystack -notlike "*$Needle*") { throw "ASSERT: $Message (missing '$Needle')" }
}

try {
  foreach ($name in @("fleet.ps1", "fleet-broker.ps1", "fleet-worker.ps1", "fleet-wave-runner.ps1", "fleet-git.ps1")) {
    $path = Join-Path $bin $name
    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    $errText = ($errors | ForEach-Object { $_.ToString() }) -join '; '
    Assert-True ($errors.Count -eq 0) "$name has parser errors: $errText"
  }

  # Isolated fleet home for CLI smoke
  $isoHome = Join-Path $tempRoot "fleet-home"
  $isoRepo = Join-Path $tempRoot "repo"
  New-Item -ItemType Directory -Force -Path $isoRepo | Out-Null
  Push-Location $isoRepo
  try {
    git init -q 2>$null
    "hello" | Set-Content -Path (Join-Path $isoRepo "README.md") -Encoding UTF8
    git add README.md 2>$null
    git -c user.email=test@example.com -c user.name=test commit -q -m "init" 2>$null
  } finally { Pop-Location }

  $env:GROK_FLEET_HOME = $isoHome
  $env:GROK_FLEET_MAX_SLOTS = "64"

  $help = & $fleet help | Out-String
  Assert-Contains $help "wave plan" "help mentions wave plan"
  Assert-Contains $help "gauntlet" "help mentions gauntlet"

  # Static plan success criteria / Phase G asserts
  $brokerSrc = Get-Content (Join-Path $bin "fleet-broker.ps1") -Raw
  Assert-Contains $brokerSrc "MaxWorkersPerProject = 16" "broker default per-project 16"
  Assert-Contains $brokerSrc "MaxWorkersTotal = 64" "broker default total 64"
  $runnerSrc = Get-Content (Join-Path $bin "fleet-wave-runner.ps1") -Raw
  $fleetSrc = Get-Content $fleet -Raw
  $workerSrc = Get-Content (Join-Path $bin "fleet-worker.ps1") -Raw

  # --- WMI detach (product path; no AllowLegacyWave on wave runner) ---
  Assert-Contains $runnerSrc "Win32_Process" "wave runner uses WMI/Win32_Process"
  Assert-Contains $runnerSrc "function Start-Detached" "wave runner defines Start-Detached"
  Assert-Contains $runnerSrc "CRITICAL: WMI Create only - never Start-Process from a Job Object shell." "wave runner forbids Start-Process under Job Object"
  Assert-Contains $runnerSrc "Invoke-CimMethod -ClassName Win32_Process -MethodName Create" "wave runner Start-Detached uses Invoke-CimMethod Win32_Process.Create"
  Assert-True ($runnerSrc -notlike "*AllowLegacyWave*") "wave runner does not require AllowLegacyWave"
  Assert-Contains $fleetSrc "Win32_Process" "fleet.ps1 uses WMI for detach"
  Assert-Contains $fleetSrc "Win32_ProcessStartup" "fleet uses Win32_ProcessStartup for hidden WMI detach"
  Assert-Contains $fleetSrc "Would WMI-detach: fleet-wave-runner.ps1" "wave start dry-run advertises WMI detach"
  Assert-Contains $fleetSrc "Failed to start wave runner: WMI return" "wave start fails with WMI return code"
  Assert-Contains $fleetSrc "Failed to start Fleet broker: WMI return" "broker-start fails with WMI return code"
  $lw16 = Join-Path $bin "launch-wave16.ps1"
  if (Test-Path -LiteralPath $lw16) {
    $lw16Src = Get-Content $lw16 -Raw
    Assert-Contains $lw16Src "if (-not `$AllowLegacyWave)" "launch-wave16 hard-gates without AllowLegacyWave"
  }

  # --- Halt + --force (kill parent trees) ---
  Assert-Contains $runnerSrc "Stop-ParentTree" "wave runner can kill parent trees on halt"
  Assert-Contains $runnerSrc "wave_halt" "halt reason present"
  Assert-Contains $runnerSrc "haltGraceSec = 20" "runner halt grace is 20s"
  Assert-Contains $runnerSrc "wave.halt_requested" "runner emits wave.halt_requested"
  Assert-Contains $runnerSrc "stop.request" "runner watches stop.request"
  Assert-Contains $runnerSrc 'taskkill /PID $procId /T /F' "runner Stop-ParentTree uses taskkill tree"
  Assert-Contains $fleetSrc "WAVE_HALT" "wave halt command"
  Assert-Contains $fleetSrc "--force" "wave halt force documented in CLI"
  Assert-Contains $fleetSrc "stop.request" "Cmd-WaveHalt writes stop.request"
  Assert-Contains $fleetSrc 'NotePropertyValue "halt_requested"' "wave halt sets plan state halt_requested"
  Assert-Contains $fleetSrc 'NotePropertyValue "halted"' "force sets plan state halted"
  Assert-Contains $fleetSrc "~20s grace" "halt docs/output mention ~20s grace"
  Assert-Contains $fleetSrc 'CommandLine = "cmd.exe /c taskkill /PID $procId /T /F"' "wave halt --force taskkills parents via WMI Create"

  # --- Critic blockers / schema ---
  Assert-Contains $fleetSrc '"blockers"' "critic schema includes blockers"
  Assert-Contains $fleetSrc '"required_revisions"' "critic schema includes required_revisions"
  Assert-Contains $fleetSrc '"decision", "score", "required_revisions", "blockers"' "critic required fields include decision score revisions blockers"
  Assert-Contains $fleetSrc 'enum = @("pass", "revise", "reject", "escalate")' "critic decision enum pass|revise|reject|escalate"
  Assert-True ($fleetSrc -match 'properties\.blockers\s*=') "critic schema defines blockers array property"
  Assert-Contains $workerSrc "Critic results require decision" "worker validates critic decision"
  Assert-Contains $workerSrc "Critic results require a numeric score 0-100" "worker requires critic score"
  Assert-Contains $workerSrc "Critic revise/reject requires non-empty required_revisions" "worker requires required_revisions on revise/reject"
  Assert-True ($workerSrc -like "*Critic revise/reject/escalate requires blockers*") "worker requires blockers on revise/reject/escalate"
  Assert-Contains $workerSrc "required_revisions" "worker preserves required_revisions"
  Assert-Contains $workerSrc "criticDecision" "worker captures critic decision"
  Assert-Contains $workerSrc "--no-subagents" "broker leaves force depth-1 via --no-subagents"

  # --- bypassPermissions (edit) + builder worktree (critic cwd) ---
  Assert-Contains $fleetSrc "bypassPermissions" "edit workers bypassPermissions"
  Assert-Contains $fleetSrc "isolated worktree edits are not cancelled mid-write" "edit permission comment documents worktree safety"
  Assert-Contains $fleetSrc "builder worktree" "gauntlet critic uses builder worktree"
  Assert-Contains $fleetSrc "You are running in the builder worktree" "gauntlet critic prompt pins builder worktree cwd"
  Assert-Contains $fleetSrc "Critic must run in the builder worktree" "gauntlet comment requires builder worktree for critic"

  # --- Gauntlet gate (accept only after critic pass / override) ---
  Assert-Contains $fleetSrc "Gauntlet gate" "review gates accept on critic"
  Assert-Contains $fleetSrc "need pass" "accept requires critic decision=pass"
  Assert-Contains $fleetSrc "has no critic pass yet" "accept blocked when package has no critic"
  Assert-Contains $fleetSrc "Use --override --note" "gate documents human override accept path"
  Assert-Contains $fleetSrc "Run fleet gauntlet or pass --override" "missing critic points to gauntlet or override"
  Assert-Contains $fleetSrc "from-critic" "revise supports --from-critic"
  Assert-Contains $fleetSrc "Blind Gauntlet critique" "gauntlet submits blind critic task text"
  Assert-Contains $fleetSrc "--blind" "gauntlet/submit supports --blind critic flag"
  Assert-Contains $fleetSrc "package.thrash" "thrash event present"
  Assert-Contains $fleetSrc "shared-cwd" "wave plan shared-cwd opt-out"
  Assert-Contains $fleetSrc "isolateWorktrees" "wave plan isolateWorktrees flag"

  & $fleet init demo --cwd $isoRepo --goal "v3 smoke" | Out-Null
  $barOut = & $fleet gauntlet-bar demo --goal "v3 smoke bar" | Out-String
  Assert-Contains $barOut "BAR" "gauntlet-bar creates bar"
  $barPath = Join-Path $isoHome "projects\demo\gauntlet\BAR.md"
  Assert-True (Test-Path -LiteralPath $barPath) "BAR.md exists"

  $planOut = & $fleet wave plan demo --goal "v3 smoke bar" --parents 2 --slots 4 | Out-String
  Assert-Contains $planOut "WAVE_PLAN" "wave plan succeeds"
  Assert-Contains $planOut "parents=2" "wave plan parents"

  $dry = & $fleet wave start demo --dry-run | Out-String
  Assert-Contains $dry "dry-run" "wave start dry-run"

  # Role prompt builder via submit dry-ish: create critic job metadata without broker by
  # temporarily pointing jobs only â€” full queue needs broker. Instead unit-test schema via parse.
  $schemaTest = @"
. '$fleet'
"@
  # Invoke Build-RolePrompt by loading functions is heavy; check submit usage error paths
  try {
    & $fleet submit demo c1 --role critic --mode edit --task "x" 2>&1 | Out-Null
    throw "expected critic+edit to fail"
  } catch {
    $msg = "$_"
    Assert-True ($msg -match "read|Critic") "critic must require read mode: $msg"
  }

  # Live submit needs grok on PATH and starts broker via WMI.
  $grok = Get-Command grok -ErrorAction SilentlyContinue
  if ($grok) {
    $sub = & $fleet submit demo b1 --role builder --mode read --package p-smoke --bar $barPath --task "Scout one file and report path" 2>&1 | Out-String
    Assert-Contains $sub "SUBMITTED" "builder submit works"
    Assert-Contains $sub "role=builder" "submit reports role"
    $pkg = Join-Path $isoHome "projects\demo\gauntlet\packages\p-smoke.json"
    Assert-True (Test-Path -LiteralPath $pkg) "package state written"

    $jobsRoot = Join-Path $isoHome "broker\jobs"
    Assert-True (Test-Path -LiteralPath $jobsRoot) "broker jobs dir exists"
    $jobs = Get-ChildItem $jobsRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $prompt = Get-Content (Join-Path $jobs.FullName "prompt.md") -Raw
    Assert-Contains $prompt "builder" "prompt is builder role"
    Assert-Contains $prompt "Quality bar" "prompt includes bar"
  } else {
    Write-Host "SKIP live submit (grok not on PATH)"
  }

  Write-Host "PASS test-fleet-v3"
  exit 0
}
catch {
  Write-Host "FAIL test-fleet-v3: $_"
  exit 1
}
finally {
  Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item Env:GROK_FLEET_HOME -ErrorAction SilentlyContinue
}

