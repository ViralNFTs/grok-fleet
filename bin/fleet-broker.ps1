#Requires -Version 5.1
<#
  Fleet v3 local broker.

  One detached, windowless broker owns the queue and starts direct Grok leaf
  workers (high-fanout defaults). Leaf workers never spawn nested
  agents, edit outside their job cwd rules, stage/commit/merge/push, or delete
  worktrees. Squad parents with subagents live in the wave runner, not here.
#>
[CmdletBinding()]
param(
  [ValidateRange(1, 24)][int]$MaxWorkersPerProject = 16,
  [ValidateRange(1, 80)][int]$MaxWorkersTotal = 64,
  [ValidateRange(200, 10000)][int]$PollMs = 750
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$fleetHome = if ($env:GROK_FLEET_HOME) { $env:GROK_FLEET_HOME } else { Join-Path $env:USERPROFILE ".grok\fleet" }
$brokerRoot = Join-Path $fleetHome "broker"
$queueDir = Join-Path $brokerRoot "queue"
$jobsDir = Join-Path $brokerRoot "jobs"
$eventsPath = Join-Path $brokerRoot "events.jsonl"
$heartbeatPath = Join-Path $brokerRoot "heartbeat.json"
$pidPath = Join-Path $brokerRoot "broker.pid"
$stopPath = Join-Path $brokerRoot "stop.request"
$logPath = Join-Path $brokerRoot "broker.log"
# Scripts ship with the install; state lives under GROK_FLEET_HOME.
$workerScript = Join-Path $PSScriptRoot "fleet-worker.ps1"

function Get-NowIso { return (Get-Date).ToUniversalTime().ToString("o") }

function Get-Field($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
  return $prop.Value
}

function Write-JsonAtomic([string]$Path, $Object) {
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$Path.$PID.tmp"
  $json = $Object | ConvertTo-Json -Depth 16
  [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Append-JsonLine([string]$Path, $Object) {
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $line = ($Object | ConvertTo-Json -Compress -Depth 12) + [Environment]::NewLine
  $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($line)
  $stream = [System.IO.File]::Open($Path, "OpenOrCreate", "Write", "ReadWrite")
  try {
    [void]$stream.Seek(0, "End")
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
  } finally {
    $stream.Dispose()
  }
}

function Write-Log([string]$Message) {
  $line = "$(Get-NowIso) $Message"
  Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
}

function Test-ProcessAlive([int]$ProcessId) {
  if ($ProcessId -le 0) { return $false }
  return $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Read-Json([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  try { return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}

function Emit-JobEvent([string]$Type, $Job, $Result = $null) {
  $event = [ordered]@{
    version = 2
    type = $Type
    id = [guid]::NewGuid().ToString("N").Substring(0, 12)
    ts = Get-NowIso
    job_id = [string](Get-Field $Job "id" "")
    project = [string](Get-Field $Job "project" "")
    worker = [string](Get-Field $Job "worker" "")
    state = if ($Result) { [string](Get-Field $Result "review_state" "") } else { "" }
    summary = if ($Result) { [string](Get-Field $Result "summary" "") } else { "" }
  }
  Append-JsonLine $eventsPath $event

  $projectEvents = [string](Get-Field $Job "project_events" "")
  if ($projectEvents) {
    $projectEvent = [ordered]@{
      version = 2
      type = $Type
      id = $event.id
      ts = $event.ts
      project = $event.project
      worker = $event.worker
      job_id = $event.job_id
      status = $event.state
      summary = $event.summary
      action = if ($Type -eq "broker.job.completed") { "orchestrator_review" } else { "note" }
    }
    Append-JsonLine $projectEvents $projectEvent
  }
}

function Write-Heartbeat($Active) {
  $activeByProject = [ordered]@{}
  foreach ($entry in @($Active.Values)) {
    $project = [string](Get-Field $entry "project" "unknown")
    if (-not $activeByProject.Contains($project)) { $activeByProject[$project] = 0 }
    $activeByProject[$project] = [int]$activeByProject[$project] + 1
  }

  $queuedByProject = [ordered]@{}
  $queueItems = @(Get-ChildItem -LiteralPath $queueDir -Filter "*.job" -File -ErrorAction SilentlyContinue)
  foreach ($queueItem in $queueItems) {
    $jobId = [System.IO.Path]::GetFileNameWithoutExtension($queueItem.Name)
    $job = Read-Json (Join-Path (Join-Path $jobsDir $jobId) "job.json")
    $project = [string](Get-Field $job "project" "unknown")
    if (-not $queuedByProject.Contains($project)) { $queuedByProject[$project] = 0 }
    $queuedByProject[$project] = [int]$queuedByProject[$project] + 1
  }

  Write-JsonAtomic $heartbeatPath ([ordered]@{
    version = 2
    pid = $PID
    state = "running"
    max_workers_per_project = $MaxWorkersPerProject
    max_workers_total = $MaxWorkersTotal
    active = $Active.Count
    active_by_project = $activeByProject
    queued = $queueItems.Count
    queued_by_project = $queuedByProject
    ts = Get-NowIso
  })
}

function Get-ActiveProjectCount($Active, [string]$Project) {
  $count = 0
  foreach ($entry in @($Active.Values)) {
    if ([string](Get-Field $entry "project" "") -eq $Project) { $count++ }
  }
  return $count
}

function New-FailureResult($Job, [string]$Summary, [string]$State = "failed") {
  return [ordered]@{
    version = 2
    id = [string](Get-Field $Job "id" "")
    project = [string](Get-Field $Job "project" "")
    worker = [string](Get-Field $Job "worker" "")
    status = $State
    review_state = $State
    exit_code = -1
    summary = $Summary
    findings = @()
    changed_files = @()
    tests = @()
    blocker = $Summary
    session_id = [string](Get-Field $Job "session_id" "")
    cwd = [string](Get-Field $Job "cwd" "")
    branch = [string](Get-Field $Job "branch" "")
    completed = Get-NowIso
  }
}

function Start-Worker([string]$JobId, [string]$JobDir, $Job) {
  $statusPath = Join-Path $JobDir "status.json"
  Write-JsonAtomic $statusPath ([ordered]@{
    id = $JobId
    state = "starting"
    updated = Get-NowIso
  })

  $arguments = '-NoProfile -NoLogo -NonInteractive -ExecutionPolicy Bypass -File "{0}" -JobDir "{1}"' -f `
    ($workerScript.Replace('"', '""')), ($JobDir.Replace('"', '""'))
  $processInfo = New-Object System.Diagnostics.ProcessStartInfo
  $processInfo.FileName = Join-Path $PSHOME "powershell.exe"
  $processInfo.Arguments = $arguments
  $processInfo.WorkingDirectory = Split-Path -Parent $workerScript
  $processInfo.UseShellExecute = $false
  $processInfo.CreateNoWindow = $true
  $processInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

  $process = [System.Diagnostics.Process]::Start($processInfo)
  if ($null -eq $process) { throw "Failed to start worker wrapper" }
  $wrapperProcessId = $process.Id
  $process.Dispose()
  [System.IO.File]::WriteAllText((Join-Path $JobDir "wrapper.pid"), [string]$wrapperProcessId)
  Remove-Item -LiteralPath (Join-Path $queueDir "$JobId.job") -Force -ErrorAction SilentlyContinue
  Emit-JobEvent "broker.job.started" $Job
  Write-Log "started job=$JobId wrapper=$wrapperProcessId"
  return $wrapperProcessId
}

function Complete-Job([string]$JobId, [string]$JobDir, $Job, $Result) {
  $seenPath = Join-Path $JobDir "broker.complete"
  if (-not (Test-Path -LiteralPath $seenPath)) {
    Emit-JobEvent "broker.job.completed" $Job $Result
    [System.IO.File]::WriteAllText($seenPath, "$(Get-NowIso)")
    Write-Log "completed job=$JobId state=$([string](Get-Field $Result 'review_state' ''))"
  }
}

foreach ($path in @($brokerRoot, $queueDir, $jobsDir)) {
  New-Item -ItemType Directory -Force -Path $path | Out-Null
}
if (-not (Test-Path -LiteralPath $workerScript)) { throw "Missing worker script: $workerScript" }

if (Test-Path -LiteralPath $pidPath) {
  $existingText = (Get-Content -LiteralPath $pidPath -Raw -ErrorAction SilentlyContinue).Trim()
  $existingProcessId = 0
  if ([int]::TryParse($existingText, [ref]$existingProcessId) -and (Test-ProcessAlive $existingProcessId) -and $existingProcessId -ne $PID) {
    throw "Fleet broker already running: pid=$existingProcessId"
  }
}

Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText($pidPath, [string]$PID)
$active = @{}
Write-Log "broker start pid=$PID max_per_project=$MaxWorkersPerProject max_total=$MaxWorkersTotal poll_ms=$PollMs"

try {
  # Recover wrappers that survived a broker restart.
  foreach ($jobDirItem in @(Get-ChildItem -LiteralPath $jobsDir -Directory -ErrorAction SilentlyContinue)) {
    $job = Read-Json (Join-Path $jobDirItem.FullName "job.json")
    if ($null -eq $job) { continue }
    $result = Read-Json (Join-Path $jobDirItem.FullName "result.json")
    if ($null -ne $result) {
      Complete-Job $jobDirItem.Name $jobDirItem.FullName $job $result
      continue
    }
    $wrapperText = (Get-Content -LiteralPath (Join-Path $jobDirItem.FullName "wrapper.pid") -Raw -ErrorAction SilentlyContinue)
    $wrapperProcessId = 0
    if ($wrapperText -and [int]::TryParse($wrapperText.Trim(), [ref]$wrapperProcessId) -and (Test-ProcessAlive $wrapperProcessId)) {
      $active[$jobDirItem.Name] = [pscustomobject]@{
        pid = $wrapperProcessId
        project = [string](Get-Field $job "project" "unknown")
      }
      continue
    }
    $state = Read-Json (Join-Path $jobDirItem.FullName "status.json")
    if ($null -ne $state -and [string](Get-Field $state "state" "") -in @("starting", "running")) {
      $failure = New-FailureResult $job "Worker wrapper disappeared before producing a result."
      Write-JsonAtomic (Join-Path $jobDirItem.FullName "result.json") $failure
      Write-JsonAtomic (Join-Path $jobDirItem.FullName "status.json") ([ordered]@{
        id = $jobDirItem.Name
        state = "failed"
        updated = Get-NowIso
      })
      Complete-Job $jobDirItem.Name $jobDirItem.FullName $job $failure
    }
  }

  while (-not (Test-Path -LiteralPath $stopPath)) {
    foreach ($jobId in @($active.Keys)) {
      $jobDir = Join-Path $jobsDir $jobId
      $job = Read-Json (Join-Path $jobDir "job.json")
      if ($null -eq $job) {
        $active.Remove($jobId)
        continue
      }

      if (Test-Path -LiteralPath (Join-Path $jobDir "cancel.request")) {
        $grokText = Get-Content -LiteralPath (Join-Path $jobDir "grok.pid") -Raw -ErrorAction SilentlyContinue
        $grokProcessId = 0
        if ($grokText -and [int]::TryParse($grokText.Trim(), [ref]$grokProcessId)) {
          Stop-Process -Id $grokProcessId -Force -ErrorAction SilentlyContinue
        }
        Stop-Process -Id ([int](Get-Field $active[$jobId] "pid" 0)) -Force -ErrorAction SilentlyContinue
        $cancelled = New-FailureResult $job "Cancelled by orchestrator." "cancelled"
        Write-JsonAtomic (Join-Path $jobDir "result.json") $cancelled
        Write-JsonAtomic (Join-Path $jobDir "status.json") ([ordered]@{
          id = $jobId
          state = "cancelled"
          updated = Get-NowIso
        })
      }

      $result = Read-Json (Join-Path $jobDir "result.json")
      if ($null -ne $result) {
        Complete-Job $jobId $jobDir $job $result
        $active.Remove($jobId)
        continue
      }

      if (-not (Test-ProcessAlive ([int](Get-Field $active[$jobId] "pid" 0)))) {
        $failure = New-FailureResult $job "Worker wrapper exited without producing a result."
        Write-JsonAtomic (Join-Path $jobDir "result.json") $failure
        Write-JsonAtomic (Join-Path $jobDir "status.json") ([ordered]@{
          id = $jobId
          state = "failed"
          updated = Get-NowIso
        })
        Complete-Job $jobId $jobDir $job $failure
        $active.Remove($jobId)
      }
    }

    if ($active.Count -lt $MaxWorkersTotal) {
      $queueItems = @(Get-ChildItem -LiteralPath $queueDir -Filter "*.job" -File -ErrorAction SilentlyContinue |
        Sort-Object CreationTimeUtc)
      foreach ($queueItem in $queueItems) {
        if ($active.Count -ge $MaxWorkersTotal) { break }
        $jobId = [System.IO.Path]::GetFileNameWithoutExtension($queueItem.Name)
        $jobDir = Join-Path $jobsDir $jobId
        $job = Read-Json (Join-Path $jobDir "job.json")
        if ($null -eq $job) {
          Remove-Item -LiteralPath $queueItem.FullName -Force -ErrorAction SilentlyContinue
          Write-Log "discard invalid queue item=$($queueItem.Name)"
          continue
        }
        $project = [string](Get-Field $job "project" "unknown")
        if ((Get-ActiveProjectCount $active $project) -ge $MaxWorkersPerProject) {
          continue
        }
        try {
          $active[$jobId] = [pscustomobject]@{
            pid = Start-Worker $jobId $jobDir $job
            project = $project
          }
        } catch {
          $failure = New-FailureResult $job $_.Exception.Message
          Write-JsonAtomic (Join-Path $jobDir "result.json") $failure
          Write-JsonAtomic (Join-Path $jobDir "status.json") ([ordered]@{
            id = $jobId
            state = "failed"
            updated = Get-NowIso
          })
          Remove-Item -LiteralPath $queueItem.FullName -Force -ErrorAction SilentlyContinue
          Complete-Job $jobId $jobDir $job $failure
        }
      }
    }

    Write-Heartbeat $active
    Start-Sleep -Milliseconds $PollMs
  }
}
finally {
  Write-Log "broker stop pid=$PID active=$($active.Count)"
  Write-JsonAtomic $heartbeatPath ([ordered]@{
    version = 2
    pid = $PID
    state = "stopped"
    max_workers_per_project = $MaxWorkersPerProject
    max_workers_total = $MaxWorkersTotal
    active = $active.Count
    queued = @(Get-ChildItem -LiteralPath $queueDir -Filter "*.job" -File -ErrorAction SilentlyContinue).Count
    ts = Get-NowIso
  })
  $pidText = (Get-Content -LiteralPath $pidPath -Raw -ErrorAction SilentlyContinue).Trim()
  if ($pidText -eq [string]$PID) {
    Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue
}
