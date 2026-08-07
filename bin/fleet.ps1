#Requires -Version 5.1
<#
.SYNOPSIS
  Grok Fleet v3 controller - high-fanout multi-project orchestrator + Gauntlet.

.DESCRIPTION
  Terminal-first control plane for Grok Build orchestrators, broker leaf jobs,
  and WMI-detached wave squads (parents x leaf subagents). Home: ~/.grok/fleet

.EXAMPLE
  fleet init my-app --cwd C:\work\my-app --goal "Ship v2"
  fleet wave plan my-app --goal "Quality burn" --parents 16 --slots 4
  fleet wave start my-app --hours 2
  fleet submit my-app fix --role builder --mode edit --package p1 --bar BAR.md --task "..."
  fleet gauntlet my-app --package p1
  fleet status my-app
#>

[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [string]$Command = "help",

  [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
  [string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:FleetHome = if ($env:GROK_FLEET_HOME) { $env:GROK_FLEET_HOME } else { Join-Path $env:USERPROFILE ".grok\fleet" }
$script:ProjectsDir = Join-Path $script:FleetHome "projects"
$script:TemplatesDir = Join-Path $script:FleetHome "templates"
$script:RegistryPath = Join-Path $script:FleetHome "orchestrators.json"
$script:GlobalBoard = Join-Path $script:FleetHome "ORCHESTRATORS.md"
$script:BrokerRoot = Join-Path $script:FleetHome "broker"
$script:BrokerJobs = Join-Path $script:BrokerRoot "jobs"
$script:BrokerQueue = Join-Path $script:BrokerRoot "queue"
$script:WavesRoot = Join-Path $script:FleetHome "waves"
$script:DefaultMaxWorkersPerProject = 16
$script:DefaultMaxWorkersTotal = 64
$script:MaxSlotsCeiling = if ($env:GROK_FLEET_MAX_SLOTS) { [int]$env:GROK_FLEET_MAX_SLOTS } else { 64 }
. (Join-Path $PSScriptRoot "fleet-git.ps1")

function Get-NowIso {
  return (Get-Date).ToUniversalTime().ToString("o")
}

function Get-Slug {
  param([string]$Name)
  $s = $Name.Trim().ToLowerInvariant()
  $s = $s -replace '[^a-z0-9]+', '-'
  $s = $s.Trim('-')
  if ([string]::IsNullOrWhiteSpace($s)) { throw "Invalid project/worker name: '$Name'" }
  return $s
}

function Ensure-FleetHome {
  New-Item -ItemType Directory -Force -Path $script:ProjectsDir | Out-Null
  if (-not (Test-Path $script:RegistryPath)) {
    @{ version = 1; orchestrators = @() } | ConvertTo-Json -Depth 6 | Set-Content -Path $script:RegistryPath -Encoding UTF8
  }
  if (-not (Test-Path $script:GlobalBoard)) {
    $tpl = Join-Path $script:TemplatesDir "ORCHESTRATORS.md"
    if (Test-Path $tpl) {
      (Get-Content $tpl -Raw) -replace '\{\{UPDATED\}\}', (Get-NowIso) | Set-Content -Path $script:GlobalBoard -Encoding UTF8
    } else {
      "# Orchestrators`n" | Set-Content -Path $script:GlobalBoard -Encoding UTF8
    }
  }
}

function Read-JsonFile {
  param([string]$Path, $Default = $null)
  if (-not (Test-Path $Path)) { return $Default }
  try {
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    return $raw | ConvertFrom-Json
  } catch {
    return $Default
  }
}

function Write-JsonFile {
  param([string]$Path, $Object)
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $Object | ConvertTo-Json -Depth 10 | Set-Content -Path $Path -Encoding UTF8
}

function Write-JsonAtomic {
  param([string]$Path, $Object)
  $dir = Split-Path -Parent $Path
  if ($dir) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $tmp = "$Path.$PID.tmp"
  $json = $Object | ConvertTo-Json -Depth 16
  [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-OptionalProperty {
  param($Object, [string]$Name, $Default = $null)
  if ($null -eq $Object) { return $Default }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
  return $prop.Value
}

function Test-ProcessIdAlive {
  param([int]$ProcessId)
  if ($ProcessId -le 0) { return $false }
  return $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Get-BrokerProcessId {
  $path = Join-Path $script:BrokerRoot "broker.pid"
  if (-not (Test-Path -LiteralPath $path)) { return 0 }
  $text = (Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue).Trim()
  $processId = 0
  if (-not [int]::TryParse($text, [ref]$processId)) { return 0 }
  if (-not (Test-ProcessIdAlive $processId)) { return 0 }
  return $processId
}

function Resolve-BrokerJobDir {
  param([Parameter(Mandatory)][string]$JobId)
  if (-not (Test-Path -LiteralPath $script:BrokerJobs)) { throw "No broker jobs exist" }
  $exact = Join-Path $script:BrokerJobs $JobId
  if (Test-Path -LiteralPath $exact) { return $exact }
  $matches = @(Get-ChildItem -LiteralPath $script:BrokerJobs -Directory |
    Where-Object { $_.Name.StartsWith($JobId, [StringComparison]::OrdinalIgnoreCase) })
  if ($matches.Count -eq 0) { throw "Unknown broker job '$JobId'" }
  if ($matches.Count -gt 1) { throw "Ambiguous broker job prefix '$JobId'" }
  return $matches[0].FullName
}

function Get-ProjectPaths {
  param([string]$Project)
  $slug = Get-Slug $Project
  $root = Join-Path $script:ProjectsDir $slug
  return [pscustomobject]@{
    Slug        = $slug
    Root        = $root
    Meta        = Join-Path $root "project.json"
    FleetMd     = Join-Path $root "FLEET.md"
    Events      = Join-Path $root "events.jsonl"
    WorkersDir  = Join-Path $root "workers"
    Inbox       = Join-Path $root "orchestrator-inbox.jsonl"
  }
}

function Require-Project {
  param([string]$Project)
  $p = Get-ProjectPaths $Project
  if (-not (Test-Path $p.Meta)) { throw "Unknown project '$Project'. Run: fleet init $Project" }
  return $p
}

function Parse-NamedArgs {
  param([string[]]$Tokens)
  $tokenList = [System.Collections.Generic.List[string]]::new()
  foreach ($token in @($Tokens)) {
    if ($null -ne $token) { $tokenList.Add([string]$token) }
  }
  $positional = New-Object System.Collections.Generic.List[string]
  $named = @{}
  for ($i = 0; $i -lt $tokenList.Count; $i++) {
    $t = $tokenList[$i]
    if ($t -match '^--([^=]+)=(.*)$') {
      $named[$Matches[1]] = $Matches[2]
    } elseif ($t -match '^--(.+)$') {
      $key = $Matches[1]
      $next = if ($i + 1 -lt $tokenList.Count) { $tokenList[$i + 1] } else { $null }
      if ($null -eq $next -or $next.StartsWith('--')) {
        $named[$key] = $true
      } else {
        $named[$key] = $next
        $i++
      }
    } else {
      $positional.Add($t)
    }
  }
  return [pscustomobject]@{ Positional = $positional.ToArray(); Named = $named }
}

function Append-Event {
  param(
    [Parameter(Mandatory)][string]$EventsPath,
    [Parameter(Mandatory)][hashtable]$Event
  )
  if (-not $Event.ContainsKey('ts')) { $Event['ts'] = Get-NowIso }
  if (-not $Event.ContainsKey('id')) { $Event['id'] = [guid]::NewGuid().ToString('N').Substring(0, 12) }
  $line = ($Event | ConvertTo-Json -Compress -Depth 8)
  $dir = Split-Path -Parent $EventsPath
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Add-Content -Path $EventsPath -Value $line -Encoding UTF8
  return $Event
}

function Prepend-FleetUpdate {
  param(
    [Parameter(Mandatory)][string]$FleetMdPath,
    [Parameter(Mandatory)][string]$Line
  )
  if (-not (Test-Path $FleetMdPath)) { return }
  $content = Get-Content -Path $FleetMdPath -Raw -Encoding UTF8
  $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm")
  $entry = "- $stamp - $Line"
  # keep ASCII-only board lines
  $marker = "## Recent updates (newest first)"
  if ($content -match [regex]::Escape($marker)) {
    $content = $content -replace ([regex]::Escape($marker)), "$marker`r`n`r`n$entry"
  } else {
    $content = $content.TrimEnd() + "`r`n`r`n$marker`r`n`r`n$entry`r`n"
  }
  # bump Updated line if present
  $iso = Get-NowIso
  $content = [regex]::Replace($content, '(?m)^Updated:.*$', "Updated: $iso", 1)
  Set-Content -Path $FleetMdPath -Value $content -Encoding UTF8 -NoNewline:$false
}

function Update-WorkerRow {
  param(
    [string]$FleetMdPath,
    [string]$Name,
    [string]$Role,
    [string]$Mode,
    [string]$Status,
    [string]$Session,
    [string]$LastEvent,
    [string]$NextAction
  )
  if (-not (Test-Path $FleetMdPath)) { return }
  $lines = Get-Content -Path $FleetMdPath -Encoding UTF8
  $out = New-Object System.Collections.Generic.List[string]
  $row = "| $Name | $Role | $Mode | $Status | $Session | $LastEvent | $NextAction |"
  $inWorkers = $false
  $workerRows = New-Object System.Collections.Generic.List[string]
  $bufferingWorkers = $false

  function Flush-WorkerRows {
    param($OutList, $Rows, $NewRow, $Name)
    $written = $false
    foreach ($r in $Rows) {
      if ($r -match "^\|\s*$([regex]::Escape($Name))\s*\|") {
        $OutList.Add($NewRow)
        $written = $true
      } else {
        $OutList.Add($r)
      }
    }
    if (-not $written) { $OutList.Add($NewRow) }
  }

  foreach ($line in $lines) {
    if ($line -match '^## Workers\s*$') {
      $inWorkers = $true
      $bufferingWorkers = $false
      $workerRows.Clear()
      $out.Add($line)
      continue
    }
    if ($inWorkers -and $line -match '^## ') {
      if ($bufferingWorkers) {
        Flush-WorkerRows -OutList $out -Rows $workerRows -NewRow $row -Name $Name
        $bufferingWorkers = $false
      }
      $inWorkers = $false
      $out.Add("")
      $out.Add($line)
      continue
    }
    if ($inWorkers) {
      if ($line -match '^\|\s*-{2,}') {
        $out.Add($line)
        $bufferingWorkers = $true
        continue
      }
      if ($line -match '^\|' -and -not $bufferingWorkers) {
        $out.Add($line) # header
        continue
      }
      if ($bufferingWorkers -and $line -match '^\|') {
        $workerRows.Add($line)
        continue
      }
      # ignore blanks inside workers section while buffering
      continue
    }
    $out.Add($line)
  }
  if ($bufferingWorkers) {
    Flush-WorkerRows -OutList $out -Rows $workerRows -NewRow $row -Name $Name
  }
  Set-Content -Path $FleetMdPath -Value ($out -join "`r`n") -Encoding UTF8
}

function Refresh-GlobalBoard {
  Ensure-FleetHome
  $reg = Read-JsonFile $script:RegistryPath @{ version = 1; orchestrators = @() }
  $rows = New-Object System.Collections.Generic.List[string]
  $rows.Add("# Orchestrators (all projects)")
  $rows.Add("")
  $rows.Add("Updated: $(Get-NowIso)")
  $rows.Add("")
  $rows.Add("| project | status | cwd | orch session | workers | last event |")
  $rows.Add("|---------|--------|-----|--------------|---------|------------|")

  $orchList = @($reg.orchestrators)
  if ($orchList.Count -eq 0) {
    # still list projects on disk
    Get-ChildItem -Path $script:ProjectsDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $meta = Read-JsonFile (Join-Path $_.FullName "project.json") $null
      if ($null -eq $meta) { return }
      $active = 0
      $wdir = Join-Path $_.FullName "workers"
      if (Test-Path $wdir) {
        Get-ChildItem $wdir -Directory | ForEach-Object {
          $wm = Read-JsonFile (Join-Path $_.FullName "meta.json") $null
          if ($wm -and $wm.status -in @('running', 'queued', 'review')) { $active++ }
        }
      }
      $last = ""
      $ev = Join-Path $_.FullName "events.jsonl"
      if (Test-Path $ev) {
        $lastLine = Get-Content $ev -Tail 1 -ErrorAction SilentlyContinue
        if ($lastLine) {
          try { $last = ($lastLine | ConvertFrom-Json).type } catch { $last = "event" }
        }
      }
      $rows.Add("| $($meta.slug) | $($meta.status) | $($meta.cwd) | $($meta.orchestrator_session) | $active | $last |")
    }
  } else {
    foreach ($o in $orchList) {
      $p = Get-ProjectPaths $o.project
      $active = 0
      if (Test-Path $p.WorkersDir) {
        Get-ChildItem $p.WorkersDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
          $wm = Read-JsonFile (Join-Path $_.FullName "meta.json") $null
          if ($wm -and $wm.status -in @('running', 'queued', 'review')) { $active++ }
        }
      }
      $last = ""
      if (Test-Path $p.Events) {
        $lastLine = Get-Content $p.Events -Tail 1 -ErrorAction SilentlyContinue
        if ($lastLine) {
          try { $last = ($lastLine | ConvertFrom-Json).type } catch { $last = "event" }
        }
      }
      $status = if ($o.status) { $o.status } else { "active" }
      $rows.Add("| $($o.project) | $status | $($o.cwd) | $($o.session_id) | $active | $last |")
    }
  }

  $rows.Add("")
  $rows.Add("## Commands")
  $rows.Add("")
  $rows.Add('```')
  $rows.Add('fleet list')
  $rows.Add('fleet status <project>')
  $rows.Add('fleet watch <project>   # monitor completion events')
  $rows.Add('```')
  $rows.Add("")
  Set-Content -Path $script:GlobalBoard -Value ($rows -join "`r`n") -Encoding UTF8
}

function Register-Orchestrator {
  param(
    [string]$Project,
    [string]$SessionId,
    [string]$Cwd,
    [string]$Label = ""
  )
  Ensure-FleetHome
  $reg = Read-JsonFile $script:RegistryPath @{ version = 1; orchestrators = @() }
  $list = [System.Collections.Generic.List[object]]::new()
  foreach ($item in @($reg.orchestrators)) { $list.Add($item) }

  $slug = Get-Slug $Project
  $existing = $null
  for ($i = 0; $i -lt $list.Count; $i++) {
    if ($list[$i].project -eq $slug) { $existing = $i; break }
  }
  $entry = [pscustomobject]@{
    project     = $slug
    session_id  = $SessionId
    cwd         = $Cwd
    label       = $Label
    status      = "active"
    registered  = Get-NowIso
    updated     = Get-NowIso
  }
  if ($null -ne $existing) {
    $entry.registered = $list[$existing].registered
    $list[$existing] = $entry
  } else {
    $list.Add($entry)
  }
  $reg.orchestrators = $list.ToArray()
  Write-JsonFile $script:RegistryPath $reg
  Refresh-GlobalBoard
}

function Cmd-Help {
  @"
Grok Fleet v3 - high-fanout orchestrator + Gauntlet control plane

Usage:
  fleet <command> [args] [--flags]

Commands:
  init <project> --cwd <path> [--goal <text>] [--session <id>] [--label <name>]
      Create a project fleet board and register an orchestrator.

  list
      List all projects / orchestrators.

  status [project]
      Show fleet status (all projects if omitted).

  broker-start [--max-workers-per-project 16] [--max-workers-total 64] [--poll-ms 750]
      Start the detached, windowless Fleet broker (high-fanout defaults).

  broker-status
      Show one compact broker/queue status snapshot.

  broker-stop
      Gracefully stop the broker without killing active workers.

  submit <project> <worker> --task <text> [--mode read|edit]
         [--role builder|critic|planner|scout] [--package <id>] [--bar <path>] [--blind]
         [--max-turns 12] [--effort low] [--owner <name>]
      Queue one direct Grok leaf job. Edit jobs use an isolated worktree by default.
      Critics should use --mode read --role critic --blind and a --bar path.

  revise <job-id> --task <focused correction>
      Resume the same Grok session and worktree with the original Git baseline.

  poll [job-id] [--details] [--project <slug>] [--owner <name>]
      Show compact job status or selectively expand evidence.

  cancel <job-id>
      Request cancellation of one broker job.

  review <job-id> --decision accept|revise|reject [--note <text>]
      Record the orchestrator's review decision. This never merges or deletes a worktree.

  wave plan <project> --goal <text> [--bar <path>] [--parents 16] [--slots 4] [--shared-cwd]
      Write a Gauntlet-aware wave plan. Default: isolated git worktree per lane when
      lanes.json is absent. Pass --shared-cwd to force one tree (not recommended).

  wave start <project> [--wave-id <id>] [--hours 2] [--dry-run]
      WMI-detach the wave runner (parents x leaf subagents). Requires plan.

  wave status [wave-id]
      Show active/latest wave status from plan + heartbeats.

  wave halt [wave-id] [--force]
      Request wave halt (stop.request). Runner kills parent trees after ~20s grace;
      --force kills parent wrapper.pid trees and runner immediately.

  gauntlet-bar <project> --goal <text>
      Scaffold projects/<slug>/gauntlet/BAR.md

  gauntlet <project> [--package <id>]
      Pair ready builders with blind critic jobs against the bar.

  spawn <project> <worker> --role <text> --task <text> [--cwd <path>] [--mode headless|manual] [--yolo]
      Register a manual worker. Legacy headless mode is disabled; use submit.

  prompt <project> <worker> <message...>
      Send a follow-up to a headless worker session (grok -p --resume).

  complete <project> <worker> --status success|failed|blocked --summary <text> [--result-path <path>]
      Mark worker done, append wake event, update FLEET.md (the completion signal).

  event <project> --type <name> [--worker <name>] [--message <text>] [--priority high|normal|low]
      Emit a custom fleet event (steer / note / alert).

  observe <project> [worker]
      Print board + recent events (+ worker meta if named).

  watch <project>
      Print a ready-to-run monitor command for this project's events.jsonl.

  heartbeat <project>
      Scan workers, emit stale warnings, refresh board.

  register-orch <project> --session <id> [--cwd <path>] [--label <name>]
      Bind this TUI session as the project's orchestrator.

  inbox <project> --priority high|normal|low --note <text> [--source user|system]
      Queue a steer/extend/wait note for the orchestrator.

  home
      Print fleet home path.

Notes:
  - Default posture: high fan-out + Gauntlet (concrete bar + blind critic).
  - Slot ceiling: GROK_FLEET_MAX_SLOTS (default 64).
  - Wave parents launch WMI-detached (Job Object safety). Leaf broker jobs use --no-subagents.
  - Durable memory: projects/<slug>/FLEET.md
"@
}

function Cmd-Init {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet init <project> --cwd <path> [--goal ...] [--session ...]" }
  $project = $a.Positional[0]
  $cwd = if ($a.Named['cwd']) { $a.Named['cwd'] } else { (Get-Location).Path }
  $goal = if ($a.Named['goal']) { $a.Named['goal'] } else { "(set a goal)" }
  $session = if ($a.Named['session']) { $a.Named['session'] } else { "" }
  $label = if ($a.Named['label']) { $a.Named['label'] } else { $project }

  Ensure-FleetHome
  $p = Get-ProjectPaths $project
  New-Item -ItemType Directory -Force -Path $p.Root, $p.WorkersDir | Out-Null

  $now = Get-NowIso
  $meta = [pscustomobject]@{
    slug                  = $p.Slug
    display_name          = $project
    cwd                   = (Resolve-Path -LiteralPath $cwd).Path
    goal                  = $goal
    status                = "active"
    orchestrator_session  = $session
    orchestrator_label    = $label
    created               = $now
    updated               = $now
  }
  Write-JsonFile $p.Meta $meta

  if (-not (Test-Path $p.FleetMd)) {
    $tpl = Join-Path $script:TemplatesDir "FLEET.md"
    $body = if (Test-Path $tpl) { Get-Content $tpl -Raw } else { "# Fleet - {{PROJECT}}`n`nUpdated: {{UPDATED}}`n`n## Goal`n`n{{GOAL}}`n`n## Recent updates (newest first)`n`n" }
    $body = $body.Replace('{{PROJECT}}', $p.Slug).Replace('{{UPDATED}}', $now).Replace('{{ORCH_SESSION}}', $session).Replace('{{CWD}}', $meta.cwd).Replace('{{GOAL}}', $goal)
    Set-Content -Path $p.FleetMd -Value $body -Encoding UTF8
  } else {
    # refresh goal/session if re-init
    $content = Get-Content $p.FleetMd -Raw
    $content = [regex]::Replace($content, '(?m)^Updated:.*$', "Updated: $now", 1)
    Set-Content -Path $p.FleetMd -Value $content -Encoding UTF8
  }

  if (-not (Test-Path $p.Events)) { New-Item -ItemType File -Path $p.Events -Force | Out-Null }

  if ($session) {
    Register-Orchestrator -Project $p.Slug -SessionId $session -Cwd $meta.cwd -Label $label
  } else {
    Register-Orchestrator -Project $p.Slug -SessionId "" -Cwd $meta.cwd -Label $label
  }

  Append-Event -EventsPath $p.Events -Event @{
    type    = "fleet.initialized"
    project = $p.Slug
    message = "Fleet project initialized"
    goal    = $goal
  } | Out-Null

  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "initialized (cwd=$($meta.cwd))"
  Refresh-GlobalBoard

  Write-Output "Initialized fleet project: $($p.Slug)"
  Write-Output "  board:  $($p.FleetMd)"
  Write-Output "  events: $($p.Events)"
  Write-Output "  cwd:    $($meta.cwd)"
  if ($session) { Write-Output "  orch:   $session" }
  Write-Output ""
  Write-Output "Next: fleet watch $($p.Slug)"
}

function Cmd-List {
  Ensure-FleetHome
  $reg = Read-JsonFile $script:RegistryPath @{ version = 1; orchestrators = @() }
  $projects = Get-ChildItem -Path $script:ProjectsDir -Directory -ErrorAction SilentlyContinue
  if (-not $projects) {
    Write-Output "No fleet projects yet. Run: fleet init <name> --cwd <path>"
    return
  }
  "{0,-20} {1,-10} {2,-8} {3}" -f "PROJECT", "STATUS", "WORKERS", "CWD"
  "{0,-20} {1,-10} {2,-8} {3}" -f "-------", "------", "-------", "---"
  foreach ($dir in $projects) {
    $meta = Read-JsonFile (Join-Path $dir.FullName "project.json") $null
    if ($null -eq $meta) { continue }
    $active = 0
    $wdir = Join-Path $dir.FullName "workers"
    if (Test-Path $wdir) {
      Get-ChildItem $wdir -Directory | ForEach-Object {
        $wm = Read-JsonFile (Join-Path $_.FullName "meta.json") $null
        if ($wm -and $wm.status -in @('running', 'queued', 'review')) { $active++ }
      }
    }
    "{0,-20} {1,-10} {2,-8} {3}" -f $meta.slug, $meta.status, $active, $meta.cwd
  }
  Write-Output ""
  Write-Output "Global board: $script:GlobalBoard"
}

function Cmd-Status {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  Ensure-FleetHome
  if ($a.Positional.Count -lt 1) {
    Cmd-List
    return
  }
  $p = Require-Project $a.Positional[0]
  $meta = Read-JsonFile $p.Meta
  Write-Output "=== Fleet: $($meta.slug) ==="
  Write-Output "status:  $($meta.status)"
  Write-Output "cwd:     $($meta.cwd)"
  Write-Output "goal:    $($meta.goal)"
  Write-Output "orch:    $($meta.orchestrator_session)"
  Write-Output "board:   $($p.FleetMd)"
  Write-Output "events:  $($p.Events)"
  Write-Output ""
  Write-Output "--- Workers ---"
  if (Test-Path $p.WorkersDir) {
    $workers = Get-ChildItem $p.WorkersDir -Directory
    if (-not $workers) { Write-Output "(none)" }
    foreach ($w in $workers) {
      $wm = Read-JsonFile (Join-Path $w.FullName "meta.json") $null
      if ($null -eq $wm) { continue }
      "  [{0}] {1}  role={2}  mode={3}  session={4}" -f $wm.status, $wm.name, $wm.role, $wm.mode, $wm.session_id
    }
  } else {
    Write-Output "(none)"
  }
  Write-Output ""
  Write-Output "--- Last 8 events ---"
  if (Test-Path $p.Events) {
    Get-Content $p.Events -Tail 8 -ErrorAction SilentlyContinue | ForEach-Object { Write-Output $_ }
  } else {
    Write-Output "(no events)"
  }
}

function Cmd-Spawn {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 2) { throw "Usage: fleet spawn <project> <worker> --role <text> --task <text> [--mode headless|manual]" }
  $project = $a.Positional[0]
  $workerName = Get-Slug $a.Positional[1]
  $role = if ($a.Named['role']) { [string]$a.Named['role'] } else { $workerName }
  $task = if ($a.Named['task']) { [string]$a.Named['task'] } else { throw "--task is required" }
  $mode = if ($a.Named['mode']) { [string]$a.Named['mode'] } else { "manual" }
  if ($mode -eq "headless") {
    throw "Legacy headless spawn is disabled because it inherits caller process lifetime. Use: fleet submit $project $workerName --task `"$task`""
  }
  $yolo = [bool]$a.Named['yolo']
  $p = Require-Project $project
  $meta = Read-JsonFile $p.Meta
  $cwd = if ($a.Named['cwd']) { [string]$a.Named['cwd'] } else { [string]$meta.cwd }

  $wdir = Join-Path $p.WorkersDir $workerName
  New-Item -ItemType Directory -Force -Path $wdir | Out-Null
  $now = Get-NowIso
  $sessionId = ""
  $launchError = $null
  $status = "queued"

  $workerPrompt = @"
You are fleet worker '$workerName' on project '$($p.Slug)'.
Role: $role
Project cwd: $cwd

Task:
$task

When finished:
1) Write a concise result summary.
2) The orchestrator will mark you complete - focus on quality against the task.
Do not expand scope beyond the task unless blocked.
"@

  Set-Content -Path (Join-Path $wdir "task.md") -Value $workerPrompt -Encoding UTF8

  if ($mode -eq "headless") {
    $grok = Get-Command grok -ErrorAction SilentlyContinue
    if (-not $grok) { throw "grok CLI not found on PATH; cannot spawn headless worker" }
    $status = "running"
    try {
      $tmpOut = Join-Path $wdir "last-run.json"
      $tmpErr = Join-Path $wdir "last-run.err.txt"
      $tmpPrompt = Join-Path $wdir "prompt.txt"
      Set-Content -Path $tmpPrompt -Value $workerPrompt -Encoding UTF8

      $gArgs = [System.Collections.Generic.List[string]]::new()
      $gArgs.AddRange([string[]]@("--prompt-file", $tmpPrompt, "--cwd", $cwd, "--output-format", "json"))
      if ($yolo) { $gArgs.Add("--yolo") }

      $proc = Start-Process -FileName $grok.Source -ArgumentList $gArgs.ToArray() -WorkingDirectory $cwd -PassThru -WindowStyle Hidden -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
      $wait = [bool]$a.Named['wait']
      if ($wait) {
        $proc.WaitForExit()
        $jsonText = Get-Content $tmpOut -Raw -ErrorAction SilentlyContinue
        if ($jsonText) {
          try {
            $j = $jsonText | ConvertFrom-Json
            if ($j.sessionId) { $sessionId = [string]$j.sessionId }
            elseif ($j.session_id) { $sessionId = [string]$j.session_id }
          } catch {
            $lines = $jsonText -split "`n"
            foreach ($line in ($lines | Select-Object -Last 20)) {
              try {
                $j = $line | ConvertFrom-Json
                if ($j.sessionId) { $sessionId = [string]$j.sessionId; break }
                if ($j.session_id) { $sessionId = [string]$j.session_id; break }
              } catch {}
            }
          }
        }
        if ($proc.ExitCode -ne 0) {
          $status = "failed"
          $launchError = "headless exit $($proc.ExitCode)"
        } else {
          $status = "review"
        }
      } else {
        Set-Content -Path (Join-Path $wdir "pid.txt") -Value $proc.Id -Encoding UTF8
      }
      $wmPid = $proc.Id
    } catch {
      $status = "failed"
      $launchError = $_.Exception.Message
      $wmPid = $null
    }
  } else {
    $wmPid = $null
    $status = "manual"
  }

  $wm = [pscustomobject]@{
    name         = $workerName
    project      = $p.Slug
    role         = $role
    task         = $task
    mode         = $mode
    status       = $status
    session_id   = $sessionId
    cwd          = $cwd
    pid          = $wmPid
    created      = $now
    updated      = $now
    result_path  = ""
    last_summary = ""
    error        = $launchError
  }
  Write-JsonFile (Join-Path $wdir "meta.json") $wm

  Append-Event -EventsPath $p.Events -Event @{
    type       = "worker.spawned"
    project    = $p.Slug
    worker     = $workerName
    role       = $role
    mode       = $mode
    status     = $status
    session_id = $sessionId
    message    = "Worker spawned: $workerName ($role)"
  } | Out-Null

  Update-WorkerRow -FleetMdPath $p.FleetMd -Name $workerName -Role $role -Mode $mode -Status $status -Session $(if ($sessionId) { $sessionId.Substring(0, [Math]::Min(8, $sessionId.Length)) } else { "-" }) -LastEvent "spawned" -NextAction $(if ($mode -eq "manual") { "run as subagent / attach" } else { "await completion" })
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "spawned worker **$workerName** ($role) mode=$mode status=$status"
  Refresh-GlobalBoard

  Write-Output "Spawned worker: $workerName"
  Write-Output "  project: $($p.Slug)"
  Write-Output "  mode:    $mode"
  Write-Output "  status:  $status"
  Write-Output "  dir:     $wdir"
  if ($sessionId) { Write-Output "  session: $sessionId" }
  if ($wmPid) { Write-Output "  pid:     $wmPid" }
  if ($launchError) { Write-Output "  error:   $launchError" }
  if ($mode -eq "manual") {
    Write-Output ""
    Write-Output "Manual/subagent mode: spawn a subagent with the prompt in:"
    Write-Output "  $(Join-Path $wdir 'task.md')"
    Write-Output "When done: fleet complete $($p.Slug) $workerName --status success --summary `"...`""
  }
}

function Cmd-Prompt {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 3) { throw "Usage: fleet prompt <project> <worker> <message...>" }
  $project = $a.Positional[0]
  $workerName = Get-Slug $a.Positional[1]
  $message = ($a.Positional[2..($a.Positional.Count - 1)] -join " ")
  $p = Require-Project $project
  $wdir = Join-Path $p.WorkersDir $workerName
  $metaPath = Join-Path $wdir "meta.json"
  if (-not (Test-Path $metaPath)) { throw "Unknown worker '$workerName' on project '$project'" }
  $wm = Read-JsonFile $metaPath
  if (-not $wm.session_id) {
    throw "Worker has no session_id. Use headless spawn with --wait, or set session in meta.json"
  }
  $yolo = -not [bool]$a.Named['no-yolo']
  $grok = Get-Command grok -ErrorAction SilentlyContinue
  if (-not $grok) { throw "grok CLI not found on PATH" }

  $tmpPrompt = Join-Path $wdir "followup-prompt.txt"
  $tmpOut = Join-Path $wdir "followup-out.json"
  $tmpErr = Join-Path $wdir "followup-err.txt"
  Set-Content -Path $tmpPrompt -Value $message -Encoding UTF8
  $gArgs = [System.Collections.Generic.List[string]]::new()
  $gArgs.AddRange([string[]]@("--prompt-file", $tmpPrompt, "--resume", [string]$wm.session_id, "--cwd", [string]$wm.cwd, "--output-format", "json"))
  if ($yolo) { $gArgs.Add("--yolo") }

  $proc = Start-Process -FileName $grok.Source -ArgumentList $gArgs.ToArray() -WorkingDirectory $wm.cwd -PassThru -WindowStyle Hidden -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
  $wm.status = "running"
  $wm.updated = Get-NowIso
  Write-JsonFile $metaPath $wm

  Append-Event -EventsPath $p.Events -Event @{
    type       = "worker.prompted"
    project    = $p.Slug
    worker     = $workerName
    session_id = $wm.session_id
    message    = $message
    pid        = $proc.Id
  } | Out-Null
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "prompted **$workerName**: $($message.Substring(0, [Math]::Min(80, $message.Length)))"
  Update-WorkerRow -FleetMdPath $p.FleetMd -Name $workerName -Role $wm.role -Mode $wm.mode -Status "running" -Session $(if ($wm.session_id) { $wm.session_id.Substring(0, [Math]::Min(8, $wm.session_id.Length)) } else { "-" }) -LastEvent "prompted" -NextAction "await completion"

  Write-Output "Prompted worker $workerName (pid $($proc.Id), session $($wm.session_id))"
  Write-Output "When finished: fleet complete $($p.Slug) $workerName --status success --summary `"...`""
}

function Cmd-Complete {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 2) { throw "Usage: fleet complete <project> <worker> --status success|failed|blocked --summary <text>" }
  $project = $a.Positional[0]
  $workerName = Get-Slug $a.Positional[1]
  $status = if ($a.Named['status']) { [string]$a.Named['status'] } else { "success" }
  $summary = if ($a.Named['summary']) { [string]$a.Named['summary'] } else { "" }
  $resultPath = if ($a.Named['result-path']) { [string]$a.Named['result-path'] } else { "" }

  $p = Require-Project $project
  $wdir = Join-Path $p.WorkersDir $workerName
  $metaPath = Join-Path $wdir "meta.json"
  if (-not (Test-Path $metaPath)) { throw "Unknown worker '$workerName'" }
  $wm = Read-JsonFile $metaPath
  $wm.status = if ($status -eq "success") { "review" } else { $status }
  $wm.updated = Get-NowIso
  $wm.last_summary = $summary
  if ($resultPath) { $wm.result_path = $resultPath }
  if ($summary) {
    Set-Content -Path (Join-Path $wdir "result.md") -Value $summary -Encoding UTF8
    if (-not $resultPath) { $wm.result_path = (Join-Path $wdir "result.md") }
  }
  Write-JsonFile $metaPath $wm

  $ev = Append-Event -EventsPath $p.Events -Event @{
    type        = "worker.completed"
    project     = $p.Slug
    worker      = $workerName
    status      = $status
    summary     = $summary
    result_path = $wm.result_path
    session_id  = $wm.session_id
    role        = $wm.role
    message     = "CHECK_WORKER:$workerName status=$status"
    action      = "orchestrator_review"
    priority    = if ($status -eq "failed") { "high" } else { "high" }
  }

  Update-WorkerRow -FleetMdPath $p.FleetMd -Name $workerName -Role $wm.role -Mode $wm.mode -Status $wm.status -Session $(if ($wm.session_id) { $wm.session_id.Substring(0, [Math]::Min(8, $wm.session_id.Length)) } else { "-" }) -LastEvent "completed:$status" -NextAction "ORCH REVIEW"
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "COMPLETED **$workerName** ($status): $summary"
  Refresh-GlobalBoard

  Write-Output "Completion signal emitted for $workerName"
  Write-Output "  event_id: $($ev.id)"
  Write-Output "  action:   orchestrator_review"
  Write-Output "  events:   $($p.Events)"
}

function Cmd-Event {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet event <project> --type <name> [--message <text>]" }
  $p = Require-Project $a.Positional[0]
  $type = if ($a.Named['type']) { [string]$a.Named['type'] } else { throw "--type required" }
  $message = if ($a.Named['message']) { [string]$a.Named['message'] } else { "" }
  $worker = if ($a.Named['worker']) { [string]$a.Named['worker'] } else { "" }
  $priority = if ($a.Named['priority']) { [string]$a.Named['priority'] } else { "normal" }

  $ev = Append-Event -EventsPath $p.Events -Event @{
    type     = $type
    project  = $p.Slug
    worker   = $worker
    message  = $message
    priority = $priority
    action   = if ($type -match 'completed|failed|alert') { "orchestrator_review" } else { "note" }
  }
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "event ${type}: $message"
  Write-Output ($ev | ConvertTo-Json -Compress)
}

function Cmd-Observe {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet observe <project> [worker]" }
  $p = Require-Project $a.Positional[0]
  Write-Output "===== FLEET.md ====="
  if (Test-Path $p.FleetMd) { Get-Content $p.FleetMd -Encoding UTF8 } else { Write-Output "(missing)" }
  if ($a.Positional.Count -ge 2) {
    $workerName = Get-Slug $a.Positional[1]
    $wdir = Join-Path $p.WorkersDir $workerName
    Write-Output ""
    Write-Output "===== worker $workerName ====="
    if (Test-Path (Join-Path $wdir "meta.json")) {
      Get-Content (Join-Path $wdir "meta.json") -Raw
    }
    if (Test-Path (Join-Path $wdir "result.md")) {
      Write-Output "--- result.md ---"
      Get-Content (Join-Path $wdir "result.md") -Raw
    }
  }
  Write-Output ""
  Write-Output "===== last events ====="
  if (Test-Path $p.Events) { Get-Content $p.Events -Tail 15 }
}

function Cmd-Watch {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet watch <project>" }
  $p = Require-Project $a.Positional[0]
  $events = $p.Events
  $watcher = Join-Path $script:FleetHome "bin\watch-events.ps1"
  # Robust tailer survives delete/recreate (unlike Get-Content -Wait)
  $cmd = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$watcher`" `"$events`""
  Write-Output "Project: $($p.Slug)"
  Write-Output "Events:  $events"
  Write-Output ""
  Write-Output "For the orchestrator monitor tool, run this command (each new line = wake event):"
  Write-Output $cmd
  Write-Output ""
  Write-Output "Or call: fleet heartbeat $($p.Slug)"
}

function Cmd-Heartbeat {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet heartbeat <project>" }
  $p = Require-Project $a.Positional[0]
  $staleHours = if ($a.Named['stale-hours']) { [double]$a.Named['stale-hours'] } else { 2 }
  $now = Get-Date
  $issues = @()
  if (Test-Path $p.WorkersDir) {
    Get-ChildItem $p.WorkersDir -Directory | ForEach-Object {
      $wm = Read-JsonFile (Join-Path $_.FullName "meta.json") $null
      if ($null -eq $wm) { return }
      if ($wm.status -in @('running', 'queued')) {
        try {
          $updated = [datetime]::Parse($wm.updated)
          if (($now.ToUniversalTime() - $updated.ToUniversalTime()).TotalHours -gt $staleHours) {
            $issues += "STALE worker $($wm.name) status=$($wm.status) updated=$($wm.updated)"
            Append-Event -EventsPath $p.Events -Event @{
              type     = "worker.stale"
              project  = $p.Slug
              worker   = $wm.name
              status   = $wm.status
              message  = "Worker silent > ${staleHours}h"
              priority = "high"
              action   = "orchestrator_review"
            } | Out-Null
          }
        } catch {}
      }
      # detect dead headless pid
      if ($wm.pid -and $wm.status -eq 'running') {
        $proc = Get-Process -Id ([int]$wm.pid) -ErrorAction SilentlyContinue
        if (-not $proc) {
          $issues += "PID dead for $($wm.name) - mark complete or investigate"
          Append-Event -EventsPath $p.Events -Event @{
            type     = "worker.pid_exited"
            project  = $p.Slug
            worker   = $wm.name
            message  = "Process $($wm.pid) no longer running; needs complete/review"
            priority = "high"
            action   = "orchestrator_review"
          } | Out-Null
        }
      }
    }
  }
  Append-Event -EventsPath $p.Events -Event @{
    type    = "fleet.heartbeat"
    project = $p.Slug
    message = if ($issues.Count) { ($issues -join "; ") } else { "ok" }
    issues  = $issues.Count
  } | Out-Null
  Refresh-GlobalBoard
  Write-Output "Heartbeat $($p.Slug): $(if ($issues.Count) { $issues -join ' | ' } else { 'ok' })"
}

function Cmd-RegisterOrch {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet register-orch <project> --session <id> [--cwd <path>]" }
  $p = Require-Project $a.Positional[0]
  $meta = Read-JsonFile $p.Meta
  $session = if ($a.Named['session']) { [string]$a.Named['session'] } else { throw "--session required" }
  $cwd = if ($a.Named['cwd']) { [string]$a.Named['cwd'] } else { [string]$meta.cwd }
  $label = if ($a.Named['label']) { [string]$a.Named['label'] } else { [string]$meta.orchestrator_label }
  $meta.orchestrator_session = $session
  $meta.updated = Get-NowIso
  if ($a.Named['cwd']) { $meta.cwd = (Resolve-Path -LiteralPath $cwd).Path }
  Write-JsonFile $p.Meta $meta
  Register-Orchestrator -Project $p.Slug -SessionId $session -Cwd $meta.cwd -Label $label
  Append-Event -EventsPath $p.Events -Event @{
    type       = "orchestrator.registered"
    project    = $p.Slug
    session_id = $session
    message    = "Orchestrator bound to session $session"
  } | Out-Null
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "orchestrator registered session=$session"
  Write-Output "Registered orchestrator for $($p.Slug) -> $session"
}

function Cmd-Inbox {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet inbox <project> --note <text> [--priority high|normal|low]" }
  $p = Require-Project $a.Positional[0]
  $note = if ($a.Named['note']) { [string]$a.Named['note'] } else { throw "--note required" }
  $priority = if ($a.Named['priority']) { [string]$a.Named['priority'] } else { "normal" }
  $source = if ($a.Named['source']) { [string]$a.Named['source'] } else { "user" }
  $entry = @{
    ts       = Get-NowIso
    priority = $priority
    source   = $source
    note     = $note
  }
  Add-Content -Path $p.Inbox -Value (($entry | ConvertTo-Json -Compress)) -Encoding UTF8
  Append-Event -EventsPath $p.Events -Event @{
    type     = "orchestrator.inbox"
    project  = $p.Slug
    priority = $priority
    message  = $note
    source   = $source
    action   = if ($priority -eq "high") { "steer_or_interrupt" } else { "queue" }
  } | Out-Null
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "INBOX [$priority/$source]: $note"
  Write-Output "Queued inbox note on $($p.Slug) [$priority]"
}

function Cmd-BrokerStart {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  $maxWorkersPerProject = if ($a.Named['max-workers-per-project']) {
    [int]$a.Named['max-workers-per-project']
  } elseif ($a.Named['max-workers']) {
    [int]$a.Named['max-workers']
  } else {
    $script:DefaultMaxWorkersPerProject
  }
  $maxWorkersTotal = if ($a.Named['max-workers-total']) {
    [int]$a.Named['max-workers-total']
  } else {
    [Math]::Min($script:DefaultMaxWorkersTotal, $script:MaxSlotsCeiling)
  }
  $pollMs = if ($a.Named['poll-ms']) { [int]$a.Named['poll-ms'] } else { 750 }
  if ($maxWorkersPerProject -lt 1 -or $maxWorkersPerProject -gt 24) { throw "--max-workers-per-project must be 1..24" }
  if ($maxWorkersTotal -lt 1 -or $maxWorkersTotal -gt 80) { throw "--max-workers-total must be 1..80" }
  if ($maxWorkersTotal -gt $script:MaxSlotsCeiling) {
    throw "--max-workers-total ($maxWorkersTotal) exceeds GROK_FLEET_MAX_SLOTS ($($script:MaxSlotsCeiling))"
  }
  if ($maxWorkersTotal -lt $maxWorkersPerProject) { throw "--max-workers-total must be at least --max-workers-per-project" }
  if ($pollMs -lt 200 -or $pollMs -gt 10000) { throw "--poll-ms must be 200..10000" }

  $existingProcessId = Get-BrokerProcessId
  if ($existingProcessId -gt 0) {
    Write-Output "BROKER running pid=$existingProcessId"
    return
  }

  New-Item -ItemType Directory -Force -Path $script:BrokerRoot | Out-Null
  New-Item -ItemType Directory -Force -Path $script:BrokerJobs | Out-Null
  New-Item -ItemType Directory -Force -Path $script:BrokerQueue | Out-Null
  Remove-Item -LiteralPath (Join-Path $script:BrokerRoot "stop.request") -Force -ErrorAction SilentlyContinue

  # Scripts live next to fleet.ps1; broker state lives under FleetHome/broker.
  $brokerScript = Join-Path $PSScriptRoot "fleet-broker.ps1"
  if (-not (Test-Path -LiteralPath $brokerScript)) { throw "Missing broker script: $brokerScript" }
  $workDir = $PSScriptRoot
  # WMI Create does not reliably inherit caller env; pin GROK_FLEET_HOME explicitly.
  $commandLine = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "$env:GROK_FLEET_HOME=''{0}''; & ''{1}'' -MaxWorkersPerProject {2} -MaxWorkersTotal {3} -PollMs {4}"' -f `
    $script:FleetHome.Replace("'", "''"), $brokerScript.Replace("'", "''"), $maxWorkersPerProject, $maxWorkersTotal, $pollMs

  # WMI owns process creation, so the broker is outside the invoking agent's
  # Job Object. Startup configuration also prevents a console window.
  $startup = New-CimInstance -ClassName Win32_ProcessStartup -Namespace "root\cimv2" -ClientOnly -Property @{
    ShowWindow = [uint16]0
  }
  $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $commandLine
    CurrentDirectory = $workDir
    ProcessStartupInformation = $startup
  }
  if ($created.ReturnValue -ne 0) { throw "Failed to start Fleet broker: WMI return $($created.ReturnValue)" }

  $ready = $false
  for ($attempt = 0; $attempt -lt 50; $attempt++) {
    Start-Sleep -Milliseconds 100
    $brokerProcessId = Get-BrokerProcessId
    if ($brokerProcessId -eq [int]$created.ProcessId) {
      $ready = $true
      break
    }
  }
  if (-not $ready) { throw "Fleet broker process $($created.ProcessId) did not become ready" }
  Write-Output "BROKER started pid=$($created.ProcessId) per-project=$maxWorkersPerProject total=$maxWorkersTotal"
}

function Cmd-BrokerStatus {
  $brokerProcessId = Get-BrokerProcessId
  $heartbeat = Read-JsonFile (Join-Path $script:BrokerRoot "heartbeat.json")
  $queued = 0
  if (Test-Path -LiteralPath $script:BrokerQueue) {
    $queued = @(Get-ChildItem -LiteralPath $script:BrokerQueue -Filter "*.job" -File -ErrorAction SilentlyContinue).Count
  }
  $active = if ($heartbeat) { [int](Get-OptionalProperty $heartbeat "active" 0) } else { 0 }
  $maxPerProject = if ($heartbeat) { [int](Get-OptionalProperty $heartbeat "max_workers_per_project" 0) } else { 0 }
  $maxTotal = if ($heartbeat) { [int](Get-OptionalProperty $heartbeat "max_workers_total" 0) } else { 0 }
  $state = if ($brokerProcessId -gt 0) { "running" } else { "stopped" }
  $timestamp = if ($heartbeat) { [string](Get-OptionalProperty $heartbeat "ts" "") } else { "" }
  Write-Output "BROKER state=$state pid=$brokerProcessId active=$active queued=$queued per-project=$maxPerProject total=$maxTotal ts=$timestamp"
  if ($heartbeat) {
    $activeByProject = Get-OptionalProperty $heartbeat "active_by_project" $null
    $queuedByProject = Get-OptionalProperty $heartbeat "queued_by_project" $null
    if ($null -eq $activeByProject) { $activeByProject = [pscustomobject]@{} }
    if ($null -eq $queuedByProject) { $queuedByProject = [pscustomobject]@{} }
    $projects = @(
      @($activeByProject.PSObject.Properties | ForEach-Object { $_.Name }) +
      @($queuedByProject.PSObject.Properties | ForEach-Object { $_.Name }) |
      Sort-Object -Unique
    )
    foreach ($project in $projects) {
      $projectActive = [int](Get-OptionalProperty $activeByProject $project 0)
      $projectQueued = [int](Get-OptionalProperty $queuedByProject $project 0)
      Write-Output "PROJECT $project active=$projectActive queued=$projectQueued"
    }
  }
}

function Cmd-BrokerStop {
  $brokerProcessId = Get-BrokerProcessId
  if ($brokerProcessId -le 0) {
    Write-Output "BROKER already-stopped"
    return
  }
  New-Item -ItemType Directory -Force -Path $script:BrokerRoot | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $script:BrokerRoot "stop.request"), (Get-NowIso))
  Write-Output "BROKER stop-requested pid=$brokerProcessId active-workers-continue"
}

function New-CompactOutputSchema {
  param([string]$Role = "builder")
  $role = $Role.ToLowerInvariant()
  $schema = [ordered]@{
    type = "object"
    additionalProperties = $false
    required = @("status", "summary", "findings", "changed_files", "tests", "blocker")
    properties = [ordered]@{
      status = [ordered]@{
        type = "string"
        enum = @("success", "no_change", "blocked", "failed")
      }
      summary = [ordered]@{
        type = "string"
        minLength = 1
        maxLength = 600
      }
      findings = [ordered]@{
        type = "array"
        maxItems = 8
        items = [ordered]@{
          type = "object"
          additionalProperties = $false
          required = @("title", "evidence", "recommendation", "confidence")
          properties = [ordered]@{
            title = [ordered]@{ type = "string"; minLength = 1; maxLength = 140 }
            evidence = [ordered]@{ type = "string"; minLength = 1; maxLength = 300 }
            recommendation = [ordered]@{ type = "string"; minLength = 1; maxLength = 300 }
            confidence = [ordered]@{ type = "string"; enum = @("high", "medium", "low") }
          }
        }
      }
      changed_files = [ordered]@{
        type = "array"
        maxItems = 12
        items = [ordered]@{ type = "string"; minLength = 1; maxLength = 160 }
      }
      tests = [ordered]@{
        type = "array"
        maxItems = 8
        items = [ordered]@{ type = "string"; minLength = 1; maxLength = 180 }
      }
      blocker = [ordered]@{
        type = "string"
        maxLength = 240
      }
    }
  }
  if ($role -eq "critic") {
    $schema.required = @("status", "summary", "findings", "changed_files", "tests", "blocker", "decision", "score", "required_revisions", "blockers")
    $schema.properties.decision = [ordered]@{
      type = "string"
      enum = @("pass", "revise", "reject", "escalate")
    }
    $schema.properties.score = [ordered]@{
      type = "number"
      minimum = 0
      maximum = 100
    }
    $schema.properties.required_revisions = [ordered]@{
      type = "array"
      maxItems = 12
      items = [ordered]@{ type = "string"; minLength = 1; maxLength = 300 }
    }
    $schema.properties.blockers = [ordered]@{
      type = "array"
      maxItems = 12
      items = [ordered]@{ type = "string"; minLength = 1; maxLength = 300 }
    }
  }
  return $schema
}

function Get-BarExcerpt {
  param([string]$BarPath, [int]$MaxChars = 3500)
  if ([string]::IsNullOrWhiteSpace($BarPath)) { return "" }
  if (-not (Test-Path -LiteralPath $BarPath)) { throw "Bar file not found: $BarPath" }
  $text = Get-Content -LiteralPath $BarPath -Raw -Encoding UTF8
  if ($null -eq $text) { return "" }
  $text = $text.Trim()
  if ($text.Length -le $MaxChars) { return $text }
  return $text.Substring(0, $MaxChars) + "`n...[bar truncated for prompt]..."
}

function Build-RolePrompt {
  param(
    [string]$Role,
    [string]$Task,
    [string]$Mode,
    [string]$ModeRule,
    [string]$Cwd,
    [string]$BarPath,
    [string]$PackageId,
    [bool]$Blind
  )
  $role = $Role.ToLowerInvariant()
  $barBlock = ""
  if ($BarPath) {
    $excerpt = Get-BarExcerpt -BarPath $BarPath
    $barBlock = @"

## Quality bar (inspectable)
Bar path: $BarPath
$excerpt
"@
  }
  $packageLine = if ($PackageId) { "Package: $PackageId" } else { "" }

  if ($role -eq "critic") {
    $blindRules = if ($Blind) {
      @"
- BLIND evaluation: judge only the quality bar + artifact paths (result fields, changed_files, tests, source files).
- Do NOT open builder prompt.md, stdout logs, chat transcripts, or chain-of-thought rationalizations.
- Do NOT treat builder summary prose as proof; re-check evidence yourself.
"@
    } else {
      "- Prefer independent judgment against the bar; still require file:line evidence."
    }
    return @"
Role: critic (Gauntlet blind evaluator)
$packageLine
Task: $Task

Rules:
- Work only in $Cwd with built-in read/search tools for this judgment.
- $ModeRule
- You are a HARSH critic with FRESH context. Do not implement fixes.
- Judge ONLY against the quality bar and produced artifacts (diff evidence, tests, files).
$blindRules
- Prefer fail-closed: if evidence is missing, decision=revise or reject with concrete blockers.
- When baselines/golden tests/screenshots exist, do a side-by-side compare against the bar references.
- Return enforced JSON including decision (pass|revise|reject|escalate), score 0-100,
  required_revisions[], blockers[] (concrete fail reasons), and findings with file:line evidence.
$barBlock
"@
  }

  if ($role -eq "planner") {
    return @"
Role: planner
$packageLine
Task: $Task

Rules:
- Work only in $Cwd.
- $ModeRule
- Produce a concrete decomposition only: independently judgeable packages/tasks with
  acceptance evidence and forbidden changes. Do not implement.
- Do not spawn subagents or expand beyond planning.
- Return enforced JSON; put the plan outline in findings/summary.
$barBlock
"@
  }

  if ($role -eq "scout") {
    return @"
Role: scout (read-only recon)
$packageLine
Task: $Task

Rules:
- Work only in $Cwd.
- $ModeRule
- Map risks and hotspots with file:line evidence. Do not edit.
- Do not spawn subagents.
- Return enforced JSON with decisive findings.
$barBlock
"@
  }

  # builder (default)
  return @"
Role: builder
$packageLine
Task: $Task

Rules:
- Work only in $Cwd and follow its AGENTS.md/instructions except where the
  Fleet mode rule below explicitly delegates repository sync/Git lifecycle to the orchestrator.
- $ModeRule
- Use a ReAct loop: short thought, tool action, observe, repeat until acceptance evidence exists.
- Do not spawn subagents or expand scope beyond this task.
- Collect concrete evidence (tests, file:line) before concluding. You do NOT self-accept final quality —
  a separate blind critic / orchestrator will judge against the bar.
- Put review-worthy evidence in findings; keep the summary decisive.
- Return only the enforced JSON result.
$barBlock
"@
}

function Cmd-Submit {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 2) {
    throw "Usage: fleet submit <project> <worker> --task <text> [--mode read|edit] [--role builder|critic|planner|scout]"
  }
  $project = $a.Positional[0]
  $worker = Get-Slug $a.Positional[1]
  $task = if ($a.Named['task']) { [string]$a.Named['task'] } else { throw "--task is required" }

  $projectPaths = Require-Project $project
  $projectMeta = Read-JsonFile $projectPaths.Meta
  $resumeSession = ""
  $resumeJob = $null
  $resumeResult = $null
  $resumeJobId = ""
  if ($a.Named['resume']) {
    $resumeValue = [string]$a.Named['resume']
    try {
      $resumeDir = Resolve-BrokerJobDir $resumeValue
      $resumeJob = Read-JsonFile (Join-Path $resumeDir "job.json")
      $resumeResult = Read-JsonFile (Join-Path $resumeDir "result.json")
      $resumeJobId = Split-Path -Leaf $resumeDir
      if ($resumeResult) { $resumeSession = [string](Get-OptionalProperty $resumeResult "session_id" "") }
      if (-not $resumeSession -and $resumeJob) { $resumeSession = [string](Get-OptionalProperty $resumeJob "session_id" "") }
    } catch {
      $resumeSession = $resumeValue
    }
    if (-not $resumeSession) { throw "Could not resolve resume session '$resumeValue'" }
    if ($resumeJob -and [string](Get-OptionalProperty $resumeJob "project" "") -ne $projectPaths.Slug) {
      throw "Resume job belongs to a different project"
    }
  }

  $roleRaw = if ($a.Named['role']) {
    [string]$a.Named['role']
  } elseif ($resumeJob) {
    [string](Get-OptionalProperty $resumeJob "role" "builder")
  } else {
    "builder"
  }
  $role = $roleRaw.ToLowerInvariant()
  if ($role -notin @("builder", "critic", "planner", "scout")) {
    # Allow free-form role labels but normalize known fleet roles for prompts/schema
    if ($roleRaw -match 'critic') { $role = "critic" }
    elseif ($roleRaw -match 'plan') { $role = "planner" }
    elseif ($roleRaw -match 'scout|recon|audit') { $role = "scout" }
    else { $role = "builder" }
  }
  $displayRole = $roleRaw
  $packageId = if ($a.Named['package']) {
    Get-Slug ([string]$a.Named['package'])
  } elseif ($resumeJob) {
    [string](Get-OptionalProperty $resumeJob "package_id" "")
  } else {
    ""
  }
  $barPath = if ($a.Named['bar']) {
    [string]$a.Named['bar']
  } elseif ($resumeJob) {
    [string](Get-OptionalProperty $resumeJob "bar_path" "")
  } else {
    ""
  }
  if ($barPath -and -not [System.IO.Path]::IsPathRooted($barPath)) {
    $candidate = Join-Path $projectPaths.Root $barPath
    if (Test-Path -LiteralPath $candidate) { $barPath = $candidate }
    else {
      $gauntletBar = Join-Path $projectPaths.Root "gauntlet\$barPath"
      if (Test-Path -LiteralPath $gauntletBar) { $barPath = $gauntletBar }
    }
  }
  $blind = [bool]$a.Named['blind'] -or ($role -eq "critic")
  if ($role -eq "critic" -and -not $barPath) {
    $defaultBar = Join-Path $projectPaths.Root "gauntlet\BAR.md"
    if (Test-Path -LiteralPath $defaultBar) { $barPath = $defaultBar }
    else { throw "Critic jobs require --bar <path> or projects/<slug>/gauntlet/BAR.md" }
  }

  $resumeMode = if ($resumeJob) { ([string](Get-OptionalProperty $resumeJob "mode" "")).ToLowerInvariant() } else { "" }
  $mode = if ($a.Named['mode']) {
    ([string]$a.Named['mode']).ToLowerInvariant()
  } elseif ($resumeMode) {
    $resumeMode
  } elseif ($role -in @("critic", "planner", "scout")) {
    "read"
  } else {
    "edit"
  }
  if ($mode -notin @("read", "edit")) { throw "--mode must be read or edit" }
  if ($resumeMode -and $mode -ne $resumeMode) { throw "A resumed job must keep mode '$resumeMode'" }
  if ($role -eq "critic" -and $mode -ne "read") { throw "Critic jobs must use --mode read" }
  $maxTurns = if ($a.Named['max-turns']) {
    [int]$a.Named['max-turns']
  } elseif ($resumeJob) {
    [int](Get-OptionalProperty $resumeJob "max_turns" $(if ($mode -eq "edit") { 16 } else { 12 }))
  } elseif ($mode -eq "edit") {
    16
  } else {
    12
  }
  if ($maxTurns -lt 1 -or $maxTurns -gt 40) { throw "--max-turns must be 1..40" }
  $effort = if ($a.Named['effort']) {
    ([string]$a.Named['effort']).ToLowerInvariant()
  } elseif ($resumeJob) {
    ([string](Get-OptionalProperty $resumeJob "reasoning_effort" "low")).ToLowerInvariant()
  } else {
    "low"
  }
  if ($effort -notin @("low", "medium", "high")) { throw "--effort must be low, medium, or high" }

  $requestedCwd = if ($a.Named['cwd']) {
    [string]$a.Named['cwd']
  } elseif ($resumeJob) {
    [string](Get-OptionalProperty $resumeJob "cwd" "")
  } else {
    [string]$projectMeta.cwd
  }
  if (-not (Test-Path -LiteralPath $requestedCwd)) { throw "cwd does not exist: $requestedCwd" }

  $stamp = Get-Date -Format "yyyyMMddHHmmss"
  $jobId = "$stamp-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
  $sessionId = [guid]::NewGuid().ToString()
  $cwd = $requestedCwd
  $branch = if ($resumeJob) { [string](Get-OptionalProperty $resumeJob "branch" "") } else { "" }
  $worktreeMode = if ($a.Named['worktree']) {
    ([string]$a.Named['worktree']).ToLowerInvariant()
  } elseif ($resumeJob) {
    "current"
  } elseif ($mode -eq "edit") {
    "auto"
  } else {
    "current"
  }
  if ($worktreeMode -notin @("auto", "current")) { throw "--worktree must be auto or current" }

  if ($mode -eq "edit" -and $worktreeMode -eq "auto") {
    $prevEapWt = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $repoRootOutput = @(& git -C $requestedCwd rev-parse --show-toplevel 2>$null)
    $ErrorActionPreference = $prevEapWt
    if ($LASTEXITCODE -ne 0 -or $repoRootOutput.Count -eq 0) {
      # Non-git project: edit uses current worktree (no isolation). Prefer git for production packages.
      # Gauntlet scout/read auto-revise also passes --worktree current when promoting to edit builder.
      $worktreeMode = "current"
      $cwd = $requestedCwd
      Write-Output "WARN edit isolation skipped (not a git repo); using --worktree current at $cwd"
    } else {
      $repoRoot = ([string]($repoRootOutput[0])).Trim()
      $worktreeParent = Join-Path $script:BrokerRoot "worktrees\$($projectPaths.Slug)"
      New-Item -ItemType Directory -Force -Path $worktreeParent | Out-Null
      $cwd = Join-Path $worktreeParent $jobId
      $branch = "grok-fleet/$($projectPaths.Slug)/$jobId"
      $baseRef = if ($a.Named['base-ref']) { [string]$a.Named['base-ref'] } else { "HEAD" }
      $ErrorActionPreference = "Continue"
      $worktreeOutput = @(& git -C $repoRoot worktree add --quiet -b $branch $cwd $baseRef 2>&1)
      $ErrorActionPreference = $prevEapWt
      if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $cwd)) {
        throw "Failed to create isolated worktree: $worktreeOutput"
      }
    }
  }

  $baselineGit = if ($resumeJob -and $null -ne (Get-OptionalProperty $resumeJob "baseline_git" $null)) {
    Get-OptionalProperty $resumeJob "baseline_git" $null
  } else {
    Get-FleetGitSnapshot -Cwd $cwd
  }

  $modeRule = if ($mode -eq "read") {
    @"
Read-only: do not create, edit, delete, stage, commit, merge, or push files.
The orchestrator/broker already captured the exact worktree baseline. Do not repeat
repository AGENTS.md sync or Git lifecycle commands such as fetch, pull, checkout,
branch, commit, merge, or push. Do not use shell, Git commands, or run tests in read
mode: headless dontAsk rejects approval-gated commands. Inspect only with built-in
read_file, grep, and list tools. The orchestrator owns diff selection and runs every check.
"@
  } else {
    "Implement only this task in the assigned worktree. Do not commit, merge, push, or delete the worktree."
  }
  $prompt = Build-RolePrompt -Role $role -Task $task -Mode $mode -ModeRule $modeRule -Cwd $cwd `
    -BarPath $barPath -PackageId $packageId -Blind $blind

  $grok = Get-Command grok.exe -ErrorAction SilentlyContinue
  if (-not $grok) { $grok = Get-Command grok -ErrorAction SilentlyContinue }
  if (-not $grok) { throw "grok CLI not found on PATH" }

  $jobDir = Join-Path $script:BrokerJobs $jobId
  New-Item -ItemType Directory -Force -Path $jobDir | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $jobDir "prompt.md"), $prompt, [System.Text.UTF8Encoding]::new($false))
  $created = Get-NowIso
  $round = if ($a.Named['round']) { [int]$a.Named['round'] } elseif ($resumeJob) { [int](Get-OptionalProperty $resumeJob "round" 1) } else { 1 }
  $job = [ordered]@{
    version = 3
    id = $jobId
    project = $projectPaths.Slug
    worker = $worker
    owner = if ($a.Named['owner']) { [string]$a.Named['owner'] } else { "orch:$($projectPaths.Slug)" }
    role = $displayRole
    fleet_role = $role
    package_id = $packageId
    bar_path = $barPath
    blind = $blind
    round = $round
    task = $task
    mode = $mode
    cwd = $cwd
    requested_cwd = $requestedCwd
    branch = $branch
    worktree = $worktreeMode
    session_id = $sessionId
    resume_session = $resumeSession
    resume_job_id = $resumeJobId
    grok_path = $grok.Source
    model = if ($a.Named['model']) { [string]$a.Named['model'] } else { "" }
    reasoning_effort = $effort
    max_turns = $maxTurns
    finalize_attempts = 2
    finalize_turns = 3
    # Headless workers cannot answer approval prompts. Read uses dontAsk; edit uses
    # bypassPermissions so isolated worktree edits are not cancelled mid-write.
    permission_mode = if ($a.Named['permission-mode']) {
      [string]$a.Named['permission-mode']
    } elseif ($mode -eq "read") {
      "dontAsk"
    } else {
      "bypassPermissions"
    }
    allow_web = [bool]$a.Named['allow-web']
    output_schema = New-CompactOutputSchema -Role $role
    baseline_git = $baselineGit
    project_events = $projectPaths.Events
    created = $created
  }
  Write-JsonAtomic (Join-Path $jobDir "job.json") $job
  Write-JsonAtomic (Join-Path $jobDir "status.json") ([ordered]@{
    id = $jobId
    state = "queued"
    created = $created
    updated = $created
  })

  if ($packageId) {
    $pkgDir = Join-Path $projectPaths.Root "gauntlet\packages"
    New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
    $pkgPath = Join-Path $pkgDir "$packageId.json"
    $existing = Read-JsonFile $pkgPath $null
    $builderJobId = if ($existing) { [string](Get-OptionalProperty $existing "builder_job_id" "") } else { "" }
    $criticJobId = if ($existing) { [string](Get-OptionalProperty $existing "critic_job_id" "") } else { "" }
    $pkgState = if ($existing) { [string](Get-OptionalProperty $existing "state" "planned") } else { "planned" }
    if ($role -eq "critic") {
      $criticJobId = $jobId
      $pkgState = "critiquing"
    } else {
      # New builder/scout invalidates prior critic for this package (clear critic_job_id)
      $builderJobId = $jobId
      $criticJobId = ""
      $pkgState = "building"
      # Resume/revise rounds must keep "revising" — do not clobber revising → building
      # when Cmd-Revise (or --resume / round>1) submits the next builder job.
      $existingState = if ($existing) { [string](Get-OptionalProperty $existing "state" "") } else { "" }
      if (($resumeJob -and $round -gt 1) -or ($existingState -eq "revising")) {
        $pkgState = "revising"
      }
    }
    # Package round: job metadata keeps $round; package must not regress on critic attach
    # without an explicit --round (defaults to 1 only when package has no prior round).
    $pkgRound = if ($a.Named['round']) {
      [int]$a.Named['round']
    } elseif ($role -eq "critic" -and $existing) {
      [int](Get-OptionalProperty $existing "round" 1)
    } else {
      $round
    }
    # Prefer existing package bar_path when this submit omitted --bar
    $pkgBarPath = if ($barPath) {
      $barPath
    } elseif ($existing) {
      [string](Get-OptionalProperty $existing "bar_path" "")
    } else {
      ""
    }
    $pkg = [ordered]@{
      id = $packageId
      state = $pkgState
      round = $pkgRound
      builder_job_id = $builderJobId
      critic_job_id = $criticJobId
      bar_path = $pkgBarPath
      updated = $created
    }
    # Preserve optional human_override across rebuild/critic attach
    if ($existing) {
      $humanOverride = Get-OptionalProperty $existing "human_override" $null
      if ($null -ne $humanOverride -and [string]$humanOverride -ne "") {
        $pkg["human_override"] = $humanOverride
      }
    }
    Write-JsonAtomic $pkgPath $pkg
  }

  New-Item -ItemType Directory -Force -Path $script:BrokerQueue | Out-Null
  $queueTmp = Join-Path $script:BrokerQueue "$jobId.tmp"
  $queuePath = Join-Path $script:BrokerQueue "$jobId.job"
  [System.IO.File]::WriteAllText($queueTmp, $jobId)
  Move-Item -LiteralPath $queueTmp -Destination $queuePath -Force

  Append-Event -EventsPath $projectPaths.Events -Event @{
    type = "broker.job.submitted"
    project = $projectPaths.Slug
    worker = $worker
    job_id = $jobId
    role = $role
    package_id = $packageId
    status = "queued"
    message = "Fleet v3 $role job queued"
    action = "note"
  } | Out-Null

  if ((Get-BrokerProcessId) -le 0) {
    Cmd-BrokerStart -Tokens @(
      "--max-workers-per-project", [string]$script:DefaultMaxWorkersPerProject,
      "--max-workers-total", [string]([Math]::Min($script:DefaultMaxWorkersTotal, $script:MaxSlotsCeiling))
    )
  }
  $pkgOut = if ($packageId) { " package=$packageId" } else { "" }
  Write-Output "SUBMITTED id=$jobId role=$role mode=$mode turns=$maxTurns effort=$effort$pkgOut cwd=$cwd"
}

function Cmd-Poll {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  $positionals = @($a.Positional)
  $projectFilter = if ($a.Named['project']) { Get-Slug ([string]$a.Named['project']) } else { "" }
  $ownerFilter = if ($a.Named['owner']) { [string]$a.Named['owner'] } else { "" }
  $showDetails = [bool]$a.Named['details']
  if ($positionals.Count -eq 0) {
    if (-not (Test-Path -LiteralPath $script:BrokerJobs)) {
      Write-Output "JOBS none"
      return
    }
    $items = @(Get-ChildItem -LiteralPath $script:BrokerJobs -Directory |
      Sort-Object Name -Descending)
    $shown = 0
    foreach ($item in $items) {
      $job = Read-JsonFile (Join-Path $item.FullName "job.json")
      if ($projectFilter -and [string](Get-OptionalProperty $job "project" "") -ne $projectFilter) { continue }
      if ($ownerFilter -and [string](Get-OptionalProperty $job "owner" "") -ne $ownerFilter) { continue }
      $status = Read-JsonFile (Join-Path $item.FullName "status.json")
      $result = Read-JsonFile (Join-Path $item.FullName "result.json")
      $state = if ($result) { [string](Get-OptionalProperty $result "review_state" "unknown") } elseif ($status) { [string](Get-OptionalProperty $status "state" "unknown") } else { "unknown" }
      $summary = if ($result) { [string](Get-OptionalProperty $result "summary" "") } else { "" }
      if ($summary.Length -gt 180) { $summary = $summary.Substring(0, 180) }
      $projectName = [string](Get-OptionalProperty $job "project" "")
      Write-Output "JOB id=$($item.Name) project=$projectName state=$state summary=$summary"
      $shown++
      if ($shown -ge 10) { break }
    }
    return
  }

  $jobDir = Resolve-BrokerJobDir $positionals[0]
  $job = Read-JsonFile (Join-Path $jobDir "job.json")
  $status = Read-JsonFile (Join-Path $jobDir "status.json")
  $result = Read-JsonFile (Join-Path $jobDir "result.json")
  $jobId = Split-Path -Leaf $jobDir
  if ($result) {
    Write-Output "JOB id=$jobId state=$([string](Get-OptionalProperty $result 'review_state' 'unknown')) status=$([string](Get-OptionalProperty $result 'status' 'unknown'))"
    Write-Output "SUMMARY $([string](Get-OptionalProperty $result 'summary' ''))"
    $findings = @((Get-OptionalProperty $result "findings" @()))
    $files = @((Get-OptionalProperty $result "changed_files" @()))
    $tests = @((Get-OptionalProperty $result "tests" @()))
    Write-Output "EVIDENCE findings=$($findings.Count) files=$($files.Count) tests=$($tests.Count)"
    if ($showDetails) {
      foreach ($finding in $findings) {
        Write-Output "FINDING [$([string](Get-OptionalProperty $finding 'confidence' 'low'))] $([string](Get-OptionalProperty $finding 'title' '')) | $([string](Get-OptionalProperty $finding 'evidence' '')) | NEXT $([string](Get-OptionalProperty $finding 'recommendation' ''))"
      }
      if ($files.Count -gt 0) { Write-Output "FILES $($files -join '; ')" }
      if ($tests.Count -gt 0) { Write-Output "TESTS $($tests -join '; ')" }
    }
    $blocker = [string](Get-OptionalProperty $result "blocker" "")
    if ($blocker) { Write-Output "BLOCKER $blocker" }
    $usage = Get-OptionalProperty $result "usage" $null
    if ($usage) {
      Write-Output "GROK usage_in=$([int64](Get-OptionalProperty $usage 'input_tokens' 0)) usage_out=$([int64](Get-OptionalProperty $usage 'output_tokens' 0)) turns=$([int64](Get-OptionalProperty $usage 'turns' 0)) attempts=$([int](Get-OptionalProperty $result 'attempts' 1))"
    }
    Write-Output "CWD $([string](Get-OptionalProperty $job 'cwd' ''))"
  } else {
    $state = if ($status) { [string](Get-OptionalProperty $status "state" "unknown") } else { "unknown" }
    Write-Output "JOB id=$jobId state=$state cwd=$([string](Get-OptionalProperty $job 'cwd' ''))"
  }
}

function Cmd-Revise {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet revise <job-id> --task <focused correction> [--from-critic <job>] [--round N]" }
  $task = if ($a.Named['task']) { [string]$a.Named['task'] } else { throw "--task is required" }
  $jobDir = Resolve-BrokerJobDir $a.Positional[0]
  $job = Read-JsonFile (Join-Path $jobDir "job.json")
  $result = Read-JsonFile (Join-Path $jobDir "result.json")
  if (-not $job -or -not $result) { throw "Revision requires a completed Fleet job" }
  if (-not [string](Get-OptionalProperty $result "session_id" "")) { throw "Revision job has no resumable session" }
  if (-not (Test-Path -LiteralPath ([string](Get-OptionalProperty $job "cwd" "")))) {
    throw "Revision worktree is missing"
  }

  if ($a.Named['from-critic']) {
    $criticDir = Resolve-BrokerJobDir ([string]$a.Named['from-critic'])
    $criticResult = Read-JsonFile (Join-Path $criticDir "result.json")
    if ($criticResult) {
      $revs = @(Get-OptionalProperty $criticResult "required_revisions" @())
      if ($revs.Count -eq 0 -and $criticResult.required_revisions) { $revs = @($criticResult.required_revisions) }
      $revText = if ($revs.Count -gt 0) { ($revs | ForEach-Object { "- $_" }) -join "`n" } else { [string](Get-OptionalProperty $criticResult "summary" "") }
      $task = @"
$task

## Critic required revisions (Gauntlet)
$revText
"@
    }
  }

  $oldRound = [int](Get-OptionalProperty $job "round" 1)
  $round = if ($a.Named['round']) { [int]$a.Named['round'] } else { $oldRound + 1 }
  if ($round -gt 3) { throw "Anti-thrash: package/job round $round exceeds max 3. Escalate to human." }

  $packageId = [string](Get-OptionalProperty $job "package_id" "")
  $barPath = [string](Get-OptionalProperty $job "bar_path" "")

  $submitTokens = [System.Collections.Generic.List[string]]::new()
  foreach ($value in @(
    [string](Get-OptionalProperty $job "project" ""),
    [string](Get-OptionalProperty $job "worker" ""),
    "--task", $task,
    "--resume", [string](Get-OptionalProperty $job "id" ""),
    "--mode", [string](Get-OptionalProperty $job "mode" "edit"),
    "--worktree", "current",
    "--owner", [string](Get-OptionalProperty $job "owner" ""),
    "--role", [string](Get-OptionalProperty $job "role" ""),
    "--round", [string]$round
  )) {
    $submitTokens.Add($value)
  }
  if ($packageId) { $submitTokens.Add("--package"); $submitTokens.Add($packageId) }
  if ($barPath) { $submitTokens.Add("--bar"); $submitTokens.Add($barPath) }
  if ($a.Named['max-turns']) {
    $submitTokens.Add("--max-turns")
    $submitTokens.Add([string]$a.Named['max-turns'])
  }
  if ($a.Named['effort']) {
    $submitTokens.Add("--effort")
    $submitTokens.Add([string]$a.Named['effort'])
  }
  if ($packageId) {
    $projectPaths = Require-Project ([string](Get-OptionalProperty $job "project" ""))
    $pkgPath = Join-Path $projectPaths.Root "gauntlet\packages\$packageId.json"
    if (Test-Path -LiteralPath $pkgPath) {
      $pkg = Read-JsonFile $pkgPath
      $pkg | Add-Member -NotePropertyName state -NotePropertyValue "revising" -Force
      $pkg | Add-Member -NotePropertyName round -NotePropertyValue $round -Force
      $pkg | Add-Member -NotePropertyName updated -NotePropertyValue (Get-NowIso) -Force
      Write-JsonAtomic $pkgPath $pkg
    }
  }
  Cmd-Submit -Tokens $submitTokens.ToArray()
}

function Cmd-Cancel {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet cancel <job-id>" }
  $jobDir = Resolve-BrokerJobDir $a.Positional[0]
  $jobId = Split-Path -Leaf $jobDir
  [System.IO.File]::WriteAllText((Join-Path $jobDir "cancel.request"), (Get-NowIso))
  Write-Output "CANCEL requested id=$jobId"
}

function Cmd-Review {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet review <job-id> --decision accept|revise|reject [--note <text>] [--override]" }
  $decision = if ($a.Named['decision']) { ([string]$a.Named['decision']).ToLowerInvariant() } else { throw "--decision is required" }
  if ($decision -notin @("accept", "revise", "reject")) { throw "--decision must be accept, revise, or reject" }
  $note = if ($a.Named['note']) { [string]$a.Named['note'] } else { "" }
  $override = [bool]$a.Named['override']
  $jobDir = Resolve-BrokerJobDir $a.Positional[0]
  $result = Read-JsonFile (Join-Path $jobDir "result.json")
  if (-not $result) { throw "Job has no result to review" }
  $job = Read-JsonFile (Join-Path $jobDir "job.json")

  $criticDecision = ""
  $packageId = if ($job) { [string](Get-OptionalProperty $job "package_id" "") } else { "" }
  $projectPaths = $null
  if ($job) {
    $projectPaths = Require-Project ([string](Get-OptionalProperty $job "project" ""))
    if ($packageId) {
      # Prefer fleet_role; older/partial jobs may only have role. Normalize free-form labels.
      $roleRaw = [string](Get-OptionalProperty $job "fleet_role" "")
      if ([string]::IsNullOrWhiteSpace($roleRaw)) {
        $roleRaw = [string](Get-OptionalProperty $job "role" "")
      }
      $jobFleetRole = $roleRaw.ToLowerInvariant()
      if ($jobFleetRole -notin @("builder", "critic", "planner", "scout")) {
        if ($roleRaw -match 'critic') { $jobFleetRole = "critic" }
        elseif ($roleRaw -match 'plan') { $jobFleetRole = "planner" }
        elseif ($roleRaw -match 'scout|recon|audit') { $jobFleetRole = "scout" }
        else { $jobFleetRole = "builder" }  # empty/unknown + package_id → builder (fail-closed)
      }
      $isGauntletBuilder = ($jobFleetRole -eq "builder")

      $pkgPath = Join-Path $projectPaths.Root "gauntlet\packages\$packageId.json"
      $pkgExists = Test-Path -LiteralPath $pkgPath
      if ($pkgExists) {
        $pkg = Read-JsonFile $pkgPath
        $criticId = [string](Get-OptionalProperty $pkg "critic_job_id" "")
        if ($criticId) {
          $criticDir = Join-Path $script:BrokerJobs $criticId
          $criticResult = if (Test-Path $criticDir) { Read-JsonFile (Join-Path $criticDir "result.json") } else { $null }
          if ($criticResult) {
            $criticDecision = ([string](Get-OptionalProperty $criticResult "decision" "")).ToLowerInvariant()
            if (-not $criticDecision) {
              $sum = [string](Get-OptionalProperty $criticResult "summary" "")
              if ($sum -match '\b(pass|revise|reject|escalate)\b') { $criticDecision = $Matches[1].ToLowerInvariant() }
            }
          }
        }
      }

      # Gauntlet accept gate (fail-closed). Runs even when package JSON is missing so
      # package_id builders cannot skip the critic path. Non-package jobs stay ungated.
      if ($decision -eq "accept" -and -not $override) {
        if ($criticDecision -and $criticDecision -ne "pass") {
          throw "Gauntlet gate: package $packageId critic decision=$criticDecision (need pass). Use --override --note `"human override`" to accept anyway."
        }
        if (-not $criticDecision -and $isGauntletBuilder) {
          $why = if (-not $pkgExists) {
            "package JSON missing at gauntlet/packages/$packageId.json (no critic pass recorded)"
          } else {
            "has no critic pass yet"
          }
          throw "Gauntlet gate: package $packageId $why. Run fleet gauntlet or pass --override."
        }
      }
    }
  }

  $review = [ordered]@{
    version = 3
    job_id = Split-Path -Leaf $jobDir
    decision = $decision
    note = $note
    override = $override
    critic_decision = $criticDecision
    package_id = $packageId
    reviewed = Get-NowIso
  }
  Write-JsonAtomic (Join-Path $jobDir "review.json") $review
  $status = Read-JsonFile (Join-Path $jobDir "status.json")
  if (-not $status) { $status = [pscustomobject]@{} }
  $status | Add-Member -NotePropertyName state -NotePropertyValue $decision -Force
  $status | Add-Member -NotePropertyName updated -NotePropertyValue (Get-NowIso) -Force
  Write-JsonAtomic (Join-Path $jobDir "status.json") $status
  if ($job -and $projectPaths) {
    if ($packageId) {
      $pkgPath = Join-Path $projectPaths.Root "gauntlet\packages\$packageId.json"
      if (Test-Path -LiteralPath $pkgPath) {
        $pkg = Read-JsonFile $pkgPath
        $pkgState = if ($decision -eq "accept") { "passed" } elseif ($decision -eq "revise") { "revising" } else { "failed" }
        $pkg | Add-Member -NotePropertyName state -NotePropertyValue $pkgState -Force
        if ($override) { $pkg | Add-Member -NotePropertyName human_override -NotePropertyValue $note -Force }
        $pkg | Add-Member -NotePropertyName updated -NotePropertyValue (Get-NowIso) -Force
        Write-JsonAtomic $pkgPath $pkg
      }
    }
    Append-Event -EventsPath $projectPaths.Events -Event @{
      type = "broker.job.reviewed"
      project = $projectPaths.Slug
      worker = [string](Get-OptionalProperty $job "worker" "")
      job_id = [string](Get-OptionalProperty $job "id" "")
      package_id = $packageId
      status = $decision
      message = $note
      override = $override
      action = if ($decision -eq "revise") { "revise" } else { "note" }
    } | Out-Null
  }
  $ov = if ($override) { " override=true" } else { "" }
  Write-Output "REVIEW id=$($review.job_id) decision=$decision$ov critic=$criticDecision"
}

function Cmd-Home {
  Ensure-FleetHome
  Write-Output $script:FleetHome
}

function Get-ProjectWaveDir {
  param($ProjectPaths)
  return (Join-Path $ProjectPaths.Root "waves")
}

function Get-LatestWaveId {
  param($ProjectPaths)
  $marker = Join-Path $ProjectPaths.Root "waves\LATEST.txt"
  if (Test-Path -LiteralPath $marker) {
    return (Get-Content -LiteralPath $marker -Raw).Trim()
  }
  $dir = Get-ProjectWaveDir $ProjectPaths
  if (-not (Test-Path -LiteralPath $dir)) { return "" }
  $latest = Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending |
    Select-Object -First 1
  if ($latest) { return $latest.Name }
  return ""
}

function Resolve-WavePlanPath {
  param(
    [string]$WaveId,
    $ProjectPaths = $null
  )
  if ($ProjectPaths) {
    $local = Join-Path $ProjectPaths.Root "waves\$WaveId\plan.json"
    if (Test-Path -LiteralPath $local) { return $local }
  }
  $global = Join-Path $script:WavesRoot "$WaveId\plan.json"
  if (Test-Path -LiteralPath $global) { return $global }
  throw "Wave plan not found for id '$WaveId'"
}

function Cmd-GauntletBar {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet gauntlet-bar <project> --goal <text>" }
  $p = Require-Project $a.Positional[0]
  $goal = if ($a.Named['goal']) { [string]$a.Named['goal'] } else {
    $meta = Read-JsonFile $p.Meta
    [string](Get-OptionalProperty $meta "goal" "Define a concrete quality bar")
  }
  $gDir = Join-Path $p.Root "gauntlet"
  New-Item -ItemType Directory -Force -Path $gDir | Out-Null
  $barPath = Join-Path $gDir "BAR.md"
  $tpl = Join-Path $script:TemplatesDir "BAR.md"
  $body = if (Test-Path -LiteralPath $tpl) {
    (Get-Content -LiteralPath $tpl -Raw) `
      -replace '\{\{GOAL\}\}', $goal `
      -replace '\{\{PROJECT\}\}', $p.Slug `
      -replace '\{\{UPDATED\}\}', (Get-NowIso)
  } else {
    @"
# Quality bar — $($p.Slug)

Updated: $(Get-NowIso)

## Goal
$goal

## Non-negotiables
- (list hard requirements)

## Acceptance evidence
- [ ] Focused tests green for touched modules
- [ ] Concrete file:line proof for each claim
- [ ] No protect-rail violations

## Fail examples (looks done but isn't)
- Empty theater / rename-only diffs
- Missing tests for behavioral changes

## Protect rails
- See PROTECT.md if present
"@
  }
  if (-not (Test-Path -LiteralPath $barPath) -or $a.Named['force']) {
    [System.IO.File]::WriteAllText($barPath, $body, [System.Text.UTF8Encoding]::new($false))
  }
  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "GAUNTLET bar ready: $barPath"
  Write-Output "BAR $barPath"
}

function Cmd-Wave {
  param([string[]]$Tokens)
  if (-not $Tokens -or $Tokens.Count -lt 1) {
    throw "Usage: fleet wave plan|start|status|halt ..."
  }
  $sub = $Tokens[0].ToLowerInvariant()
  $rest = @()
  if ($Tokens.Count -gt 1) { $rest = $Tokens[1..($Tokens.Count - 1)] }
  switch ($sub) {
    "plan" { Cmd-WavePlan -Tokens $rest; break }
    "start" { Cmd-WaveStart -Tokens $rest; break }
    "status" { Cmd-WaveStatus -Tokens $rest; break }
    "halt" { Cmd-WaveHalt -Tokens $rest; break }
    default { throw "Unknown wave subcommand '$sub'. Use plan|start|status|halt" }
  }
}

function Cmd-WavePlan {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet wave plan <project> --goal <text> [--bar path] [--parents 16] [--slots 4]" }
  $p = Require-Project $a.Positional[0]
  $meta = Read-JsonFile $p.Meta
  $goal = if ($a.Named['goal']) { [string]$a.Named['goal'] } else { [string](Get-OptionalProperty $meta "goal" "") }
  if ([string]::IsNullOrWhiteSpace($goal)) { throw "--goal is required (or set project goal via init)" }
  $parents = if ($a.Named['parents']) { [int]$a.Named['parents'] } else { 16 }
  $slots = if ($a.Named['slots']) { [int]$a.Named['slots'] } else { 4 }
  if ($parents -lt 1 -or $parents -gt 24) { throw "--parents must be 1..24" }
  if ($slots -lt 1 -or $slots -gt 4) { throw "--slots must be 1..4 (depth-1 leaf cap)" }
  $totalSlots = $parents * $slots
  if ($totalSlots -gt $script:MaxSlotsCeiling) {
    throw "parents*slots ($totalSlots) exceeds GROK_FLEET_MAX_SLOTS ($($script:MaxSlotsCeiling))"
  }

  $barPath = if ($a.Named['bar']) { [string]$a.Named['bar'] } else { Join-Path $p.Root "gauntlet\BAR.md" }
  if (-not (Test-Path -LiteralPath $barPath)) {
    Cmd-GauntletBar -Tokens @($p.Slug, "--goal", $goal)
    $barPath = Join-Path $p.Root "gauntlet\BAR.md"
  }

  $waveId = if ($a.Named['wave-id']) { [string]$a.Named['wave-id'] } else { "w" + (Get-Date -Format "yyyyMMdd-HHmmss") }
  $waveDir = Join-Path $p.Root "waves\$waveId"
  $globalWaveDir = Join-Path $script:WavesRoot $waveId
  New-Item -ItemType Directory -Force -Path $waveDir, $globalWaveDir | Out-Null

  $lanesPath = Join-Path $p.Root "lanes.json"
  $lanes = @()
  if (Test-Path -LiteralPath $lanesPath) {
    $lanesDoc = Read-JsonFile $lanesPath
    if ($lanesDoc.lanes) { $lanes = @($lanesDoc.lanes) }
    elseif ($lanesDoc -is [System.Array]) { $lanes = @($lanesDoc) }
  }
  $isolateWorktrees = -not [bool]$a.Named['shared-cwd']
  $baseCwd = [string]$meta.cwd
  $wtRoot = Join-Path $script:BrokerRoot "worktrees\$($p.Slug)\waves"
  if ($lanes.Count -eq 0) {
    # Expand to requested parent count; isolate each lane in its own worktree when possible.
    $lanes = @()
    for ($i = 1; $i -le $parents; $i++) {
      $laneCwd = $baseCwd
      $laneId = "p-lane$i"
      if ($isolateWorktrees) {
        $laneCwd = Join-Path $wtRoot "$waveId-$laneId"
      }
      $lanes += [pscustomobject]@{
        id = $laneId
        name = "lane$i"
        cwd = $laneCwd
        source_cwd = $baseCwd
        isolate = $isolateWorktrees
        mission = "$goal (lane $i of $parents - pick a non-overlapping surface subset; own worktree)"
        protect = "Follow PROTECT.md if present. No merge to main. No commit/push unless parent gate passes. Coordinate file ownership with other lanes."
        children = @("leaf-a", "leaf-b", "leaf-c", "leaf-d")
      }
    }
  }

  $selected = @($lanes | Select-Object -First $parents)
  if ($selected.Count -lt $parents -and $lanes.Count -gt 0) {
    # If lanes.json has fewer entries than requested, clone with unique ids + worktrees.
    $seed = $lanes[0]
    while ($selected.Count -lt $parents) {
      $n = $selected.Count + 1
      $laneId = "p-extra$n"
      $seedCwd = [string](Get-OptionalProperty $seed "cwd" $baseCwd)
      $laneCwd = if ($isolateWorktrees) { Join-Path $wtRoot "$waveId-$laneId" } else { $seedCwd }
      $selected += [pscustomobject]@{
        id = $laneId
        name = "extra$n"
        cwd = $laneCwd
        source_cwd = $seedCwd
        isolate = $isolateWorktrees
        mission = "$(Get-OptionalProperty $seed 'mission' $goal) (expanded lane $n)"
        protect = [string](Get-OptionalProperty $seed "protect" "Follow PROTECT.md")
        children = @(Get-OptionalProperty $seed "children" @("leaf-a", "leaf-b", "leaf-c", "leaf-d"))
      }
    }
  }

  # Materialize isolated git worktrees for lanes that request isolation / missing cwd
  foreach ($lane in $selected) {
    $laneCwd = [string](Get-OptionalProperty $lane "cwd" "")
    $src = [string](Get-OptionalProperty $lane "source_cwd" $baseCwd)
    $wantIso = [bool](Get-OptionalProperty $lane "isolate" $false)
    if (-not $wantIso) { continue }
    if (Test-Path -LiteralPath $laneCwd) { continue }
    if (-not (Test-Path -LiteralPath $src)) { continue }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $repoRootOut = @(& git -C $src rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -eq 0 -and $repoRootOut.Count -gt 0) {
      $repoRoot = ([string]$repoRootOut[0]).Trim()
      $parentDir = Split-Path -Parent $laneCwd
      if ($parentDir) { New-Item -ItemType Directory -Force -Path $parentDir | Out-Null }
      $branch = "grok-fleet/$($p.Slug)/$waveId/$([string]$lane.id)"
      $null = & git -C $repoRoot worktree add --quiet -b $branch $laneCwd HEAD 2>&1
      if (-not (Test-Path -LiteralPath $laneCwd)) {
        $null = & git -C $repoRoot worktree add --quiet $laneCwd HEAD 2>&1
      }
      if (-not (Test-Path -LiteralPath $laneCwd)) {
        # Fall back to shared cwd if worktree failed
        $lane | Add-Member -NotePropertyName cwd -NotePropertyValue $src -Force
      }
    } else {
      # Non-git project: use unique directory copy is too heavy; share source and warn via mission
      $lane | Add-Member -NotePropertyName cwd -NotePropertyValue $src -Force
    }
    $ErrorActionPreference = $prevEap
  }
  $plan = [ordered]@{
    version = 3
    wave_id = $waveId
    project = $p.Slug
    goal = $goal
    bar_path = $barPath
    parents = $parents
    slots = $slots
    total_slots = ($selected.Count * $slots)
    hours = if ($a.Named['hours']) { [double]$a.Named['hours'] } else { 2 }
    max_rounds = 3
    state = "planned"
    created = (Get-NowIso)
    project_events = $p.Events
    wave_events = (Join-Path $waveDir "events.jsonl")
    wave_dir = $waveDir
    global_wave_dir = $globalWaveDir
    lanes = @($selected | ForEach-Object {
      $id = [string](Get-OptionalProperty $_ "id" ("p-" + [guid]::NewGuid().ToString("N").Substring(0, 6)))
      $kids = @(Get-OptionalProperty $_ "children" @("a", "b", "c", "d"))
      if ($kids.Count -gt $slots) { $kids = $kids[0..($slots - 1)] }
      while ($kids.Count -lt $slots) { $kids += "leaf-$($kids.Count + 1)" }
      [ordered]@{
        id = $id
        name = [string](Get-OptionalProperty $_ "name" $id)
        cwd = [string](Get-OptionalProperty $_ "cwd" $meta.cwd)
        mission = [string](Get-OptionalProperty $_ "mission" $goal)
        protect = [string](Get-OptionalProperty $_ "protect" "No protect rails specified.")
        children = @($kids)
      }
    })
  }

  $planPath = Join-Path $waveDir "plan.json"
  Write-JsonAtomic $planPath $plan
  Write-JsonAtomic (Join-Path $globalWaveDir "plan.json") $plan
  New-Item -ItemType File -Force -Path $plan.wave_events | Out-Null
  Set-Content -LiteralPath (Join-Path $p.Root "waves\LATEST.txt") -Value $waveId -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $script:WavesRoot "LATEST.txt") -Value $waveId -Encoding UTF8

  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "WAVE planned $waveId parents=$($selected.Count) slots=$slots bar=$barPath"
  Append-Event -EventsPath $p.Events -Event @{
    type = "wave.planned"
    project = $p.Slug
    wave_id = $waveId
    message = "Wave plan ready ($($selected.Count)x$slots)"
    action = "note"
  } | Out-Null

  Write-Output "WAVE_PLAN id=$waveId parents=$($selected.Count) slots=$slots total=$($plan.total_slots)"
  Write-Output "  plan: $planPath"
  Write-Output "  bar:  $barPath"
}

function Cmd-WaveStart {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet wave start <project> [--wave-id id] [--hours 2] [--dry-run]" }
  $p = Require-Project $a.Positional[0]
  $waveId = if ($a.Named['wave-id']) { [string]$a.Named['wave-id'] } else { Get-LatestWaveId $p }
  if (-not $waveId) { throw "No wave plan found. Run: fleet wave plan $($p.Slug) --goal `"...`"" }
  $planPath = Resolve-WavePlanPath -WaveId $waveId -ProjectPaths $p
  $plan = Read-JsonFile $planPath
  $hours = if ($a.Named['hours']) { [double]$a.Named['hours'] } else { [double](Get-OptionalProperty $plan "hours" 2) }
  $dryRun = [bool]$a.Named['dry-run']

  # Scripts always live next to fleet.ps1; data may be under GROK_FLEET_HOME.
  $runner = Join-Path $PSScriptRoot "fleet-wave-runner.ps1"
  if (-not (Test-Path -LiteralPath $runner)) { throw "Missing wave runner: $runner" }

  if ($dryRun) {
    Write-Output "WAVE_START dry-run id=$waveId plan=$planPath hours=$hours"
    Write-Output "  Would WMI-detach: fleet-wave-runner.ps1 -PlanPath $planPath -Hours $hours"
    return
  }

  $workDir = $PSScriptRoot
  $commandLine = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "$env:GROK_FLEET_HOME=''{0}''; & ''{1}'' -PlanPath ''{2}'' -Hours {3}"' -f `
    $script:FleetHome.Replace("'", "''"), $runner.Replace("'", "''"), $planPath.Replace("'", "''"), $hours

  $startup = New-CimInstance -ClassName Win32_ProcessStartup -Namespace "root\cimv2" -ClientOnly -Property @{
    ShowWindow = [uint16]0
  }
  $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
    CommandLine = $commandLine
    CurrentDirectory = $workDir
    ProcessStartupInformation = $startup
  }
  if ($created.ReturnValue -ne 0) { throw "Failed to start wave runner: WMI return $($created.ReturnValue)" }

  $plan | Add-Member -NotePropertyName state -NotePropertyValue "running" -Force
  $plan | Add-Member -NotePropertyName runner_pid -NotePropertyValue ([int]$created.ProcessId) -Force
  $plan | Add-Member -NotePropertyName started -NotePropertyValue (Get-NowIso) -Force
  Write-JsonAtomic $planPath $plan
  $globalPlan = Join-Path $script:WavesRoot "$waveId\plan.json"
  if (Test-Path -LiteralPath (Split-Path $globalPlan)) { Write-JsonAtomic $globalPlan $plan }

  Prepend-FleetUpdate -FleetMdPath $p.FleetMd -Line "WAVE started $waveId pid=$($created.ProcessId) hours=$hours"
  Append-Event -EventsPath $p.Events -Event @{
    type = "wave.started"
    project = $p.Slug
    wave_id = $waveId
    message = "Wave runner detached pid=$($created.ProcessId)"
    action = "note"
  } | Out-Null

  Write-Output "WAVE_START id=$waveId pid=$($created.ProcessId) plan=$planPath"
  Write-Output "  Monitor: Get-Content -Wait -Tail 5 '$($plan.wave_events)'"
}

function Cmd-WaveStatus {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  $waveId = if ($a.Positional.Count -ge 1) { $a.Positional[0] } else { "" }
  if (-not $waveId -and (Test-Path (Join-Path $script:WavesRoot "LATEST.txt"))) {
    $waveId = (Get-Content (Join-Path $script:WavesRoot "LATEST.txt") -Raw).Trim()
  }
  if (-not $waveId) { throw "Usage: fleet wave status [wave-id]" }
  $planPath = $null
  try { $planPath = Resolve-WavePlanPath -WaveId $waveId } catch {
    # try project roots
    Get-ChildItem -LiteralPath $script:ProjectsDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $cand = Join-Path $_.FullName "waves\$waveId\plan.json"
      if (Test-Path -LiteralPath $cand) { $planPath = $cand }
    }
    if (-not $planPath) { throw $_ }
  }
  $plan = Read-JsonFile $planPath
  $state = [string](Get-OptionalProperty $plan "state" "unknown")
  $runnerPid = [int](Get-OptionalProperty $plan "runner_pid" 0)
  $alive = if ($runnerPid -gt 0) { Test-ProcessIdAlive $runnerPid } else { $false }
  Write-Output "WAVE id=$waveId state=$state runner_pid=$runnerPid alive=$alive"
  Write-Output "  project=$([string](Get-OptionalProperty $plan 'project' '')) parents=$([string](Get-OptionalProperty $plan 'parents' '')) slots=$([string](Get-OptionalProperty $plan 'slots' ''))"
  Write-Output "  plan=$planPath"
  $waveDir = [string](Get-OptionalProperty $plan "wave_dir" "")
  if ($waveDir -and (Test-Path -LiteralPath $waveDir)) {
    $parents = @(Get-ChildItem -LiteralPath $waveDir -Directory -ErrorAction SilentlyContinue)
    $done = 0
    foreach ($dir in $parents) {
      if (Test-Path (Join-Path $dir.FullName "RESULT.md")) { $done++ }
    }
    Write-Output "  parent_dirs=$($parents.Count) with_RESULT=$done"
  }
}

function Cmd-WaveHalt {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  $waveId = if ($a.Positional.Count -ge 1) { $a.Positional[0] } else {
    if (Test-Path (Join-Path $script:WavesRoot "LATEST.txt")) {
      (Get-Content (Join-Path $script:WavesRoot "LATEST.txt") -Raw).Trim()
    } else { "" }
  }
  if (-not $waveId) { throw "Usage: fleet wave halt [wave-id] [--force]" }
  $force = [bool]$a.Named['force']
  $planPath = Resolve-WavePlanPath -WaveId $waveId
  $plan = Read-JsonFile $planPath
  $waveDir = [string](Get-OptionalProperty $plan "wave_dir" (Join-Path $script:WavesRoot $waveId))
  New-Item -ItemType Directory -Force -Path $waveDir | Out-Null
  $stopPath = Join-Path $waveDir "stop.request"
  [System.IO.File]::WriteAllText($stopPath, (Get-NowIso))
  $plan | Add-Member -NotePropertyName state -NotePropertyValue "halt_requested" -Force
  Write-JsonAtomic $planPath $plan

  $killed = 0
  if ($force -and (Test-Path -LiteralPath $waveDir)) {
    Get-ChildItem -LiteralPath $waveDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
      $pidFile = Join-Path $_.FullName "wrapper.pid"
      if (-not (Test-Path -LiteralPath $pidFile)) { return }
      $raw = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue).Trim()
      $procId = 0
      if (-not [int]::TryParse($raw, [ref]$procId) -or $procId -le 0) { return }
      try {
        $null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
          CommandLine = "cmd.exe /c taskkill /PID $procId /T /F"
          CurrentDirectory = $env:TEMP
        }
        $killed++
      } catch {
        try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue; $killed++ } catch { }
      }
    }
    # Also stop runner if known
    $runnerPid = [int](Get-OptionalProperty $plan "runner_pid" 0)
    if ($runnerPid -gt 0) {
      try {
        $null = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
          CommandLine = "cmd.exe /c taskkill /PID $runnerPid /T /F"
          CurrentDirectory = $env:TEMP
        }
      } catch { try { Stop-Process -Id $runnerPid -Force -ErrorAction SilentlyContinue } catch { } }
    }
    $plan | Add-Member -NotePropertyName state -NotePropertyValue "halted" -Force
    Write-JsonAtomic $planPath $plan
  }

  Write-Output "WAVE_HALT id=$waveId stop=$stopPath force=$force killed=$killed"
  if (-not $force) {
    Write-Output "  Runner will kill parent trees after ~20s grace. Use --force to kill now."
  }
}

function Cmd-Gauntlet {
  param([string[]]$Tokens)
  $a = Parse-NamedArgs $Tokens
  if ($a.Positional.Count -lt 1) { throw "Usage: fleet gauntlet <project> [--package id]" }
  $p = Require-Project $a.Positional[0]
  $barPath = Join-Path $p.Root "gauntlet\BAR.md"
  if (-not (Test-Path -LiteralPath $barPath)) {
    throw "Missing quality bar. Run: fleet gauntlet-bar $($p.Slug) --goal `"...`""
  }
  $pkgFilter = if ($a.Named['package']) { Get-Slug ([string]$a.Named['package']) } else { "" }
  $pkgRoot = Join-Path $p.Root "gauntlet\packages"
  if (-not (Test-Path -LiteralPath $pkgRoot)) {
    Write-Output "GAUNTLET no packages under $pkgRoot"
    return
  }
  $packages = @(Get-ChildItem -LiteralPath $pkgRoot -Filter "*.json" -File)
  $submitted = 0
  foreach ($file in $packages) {
    $pkg = Read-JsonFile $file.FullName
    $id = [string](Get-OptionalProperty $pkg "id" ([IO.Path]::GetFileNameWithoutExtension($file.Name)))
    if ($pkgFilter -and $id -ne $pkgFilter) { continue }
    $state = [string](Get-OptionalProperty $pkg "state" "")
    $builderId = [string](Get-OptionalProperty $pkg "builder_job_id" "")
    $criticId = [string](Get-OptionalProperty $pkg "critic_job_id" "")
    if (-not $builderId) { continue }

    $builderDir = Join-Path $script:BrokerJobs $builderId
    $builderResult = if (Test-Path $builderDir) { Read-JsonFile (Join-Path $builderDir "result.json") } else { $null }
    if (-not $builderResult) {
      Write-Output "PACKAGE $id waiting on builder $builderId"
      continue
    }

    # If critic already finished, surface decision
    if ($criticId) {
      $criticDir = Join-Path $script:BrokerJobs $criticId
      $criticResult = if (Test-Path $criticDir) { Read-JsonFile (Join-Path $criticDir "result.json") } else { $null }
      if ($criticResult) {
        $decision = [string](Get-OptionalProperty $criticResult "decision" "")
        if (-not $decision) {
          # try parse from summary
          $sum = [string](Get-OptionalProperty $criticResult "summary" "")
          if ($sum -match '\b(pass|revise|reject|escalate)\b') { $decision = $Matches[1].ToLowerInvariant() }
        }
        Write-Output "PACKAGE $id critic=$criticId decision=$decision summary=$([string](Get-OptionalProperty $criticResult 'summary' ''))"
        $autoRevise = -not [bool]$a.Named['no-auto-revise']
        if ($decision -eq "pass") {
          $pkg | Add-Member -NotePropertyName state -NotePropertyValue "passed" -Force
          Write-Output "  SUGGEST review $builderId --decision accept (critic pass)"
        } elseif ($decision -eq "revise") {
          $round = [int](Get-OptionalProperty $pkg "round" 1)
          if ($round -ge 3) {
            $pkg | Add-Member -NotePropertyName state -NotePropertyValue "escalated" -Force
            Append-Event -EventsPath $p.Events -Event @{
              type = "package.thrash"
              project = $p.Slug
              package_id = $id
              job_id = $criticId
              status = "escalated"
              message = "Anti-thrash: 3 rounds exhausted"
              action = "orchestrator_review"
            } | Out-Null
            Write-Output "  THRASH package $id escalated after $round rounds"
          } else {
            $pkg | Add-Member -NotePropertyName state -NotePropertyValue "revising" -Force
            Append-Event -EventsPath $p.Events -Event @{
              type = "critic.failed"
              project = $p.Slug
              package_id = $id
              job_id = $criticId
              status = $decision
              message = [string](Get-OptionalProperty $criticResult "summary" "")
              action = "orchestrator_review"
            } | Out-Null
            $revs = @()
            try { $revs = @($criticResult.required_revisions) } catch { $revs = @() }
            if ($revs.Count -eq 0) { $revs = @([string](Get-OptionalProperty $criticResult "summary" "Address critic findings")) }
            $revTask = "Gauntlet revise round $($round + 1) for package $id. Apply ONLY:`n" + (($revs | ForEach-Object { "- $_" }) -join "`n")
            if ($autoRevise) {
              try {
                $builderJobMeta = Read-JsonFile (Join-Path $builderDir "job.json")
                $bRole = if ($builderJobMeta) { ([string](Get-OptionalProperty $builderJobMeta "fleet_role" "builder")).ToLowerInvariant() } else { "builder" }
                $bMode = if ($builderJobMeta) { ([string](Get-OptionalProperty $builderJobMeta "mode" "edit")).ToLowerInvariant() } else { "edit" }
                # Scouts/read jobs cannot implement critic fixes via resume (mode stays read).
                # Promote to a fresh edit builder. Always --worktree current (parity with Cmd-Revise):
                # non-git projects have no isolated worktree; Cmd-Submit also falls back to current
                # when git rev-parse fails (see edit+auto path: "using --worktree current").
                if ($bRole -in @("scout", "planner", "critic") -or $bMode -eq "read") {
                  Write-Output "  AUTO-REVISE promotes scout/read package $id to edit builder"
                  $fixWorker = "$id-fix"
                  $promoteArgs = [System.Collections.Generic.List[string]]::new()
                  foreach ($tok in @(
                    $p.Slug, $fixWorker,
                    "--role", "builder",
                    "--mode", "edit",
                    "--worktree", "current",
                    "--package", $id,
                    "--bar", $barPath,
                    "--round", [string]($round + 1),
                    "--task", $revTask
                  )) { $promoteArgs.Add($tok) }
                  $origCwd = if ($builderJobMeta) { [string](Get-OptionalProperty $builderJobMeta "cwd" "") } else { "" }
                  if ($origCwd -and (Test-Path -LiteralPath $origCwd)) {
                    $promoteArgs.Add("--cwd")
                    $promoteArgs.Add($origCwd)
                  }
                  Cmd-Submit -Tokens $promoteArgs.ToArray()
                } else {
                  Write-Output "  AUTO-REVISE builder $builderId from critic $criticId"
                  Cmd-Revise -Tokens @($builderId, "--task", $revTask, "--from-critic", $criticId, "--round", [string]($round + 1))
                }
                # Cmd-Submit/Cmd-Revise already wrote package (new builder_job_id, round, cleared critic).
                # Re-read so the final Write-JsonAtomic below does not stomp those fields with stale $pkg.
                $freshPkg = Read-JsonFile $file.FullName
                if ($freshPkg) {
                  $pkg = $freshPkg
                  $pkg | Add-Member -NotePropertyName state -NotePropertyValue "revising" -Force
                }
              } catch {
                Write-Output "  AUTO-REVISE failed: $_"
                Write-Output "  SUGGEST revise $builderId --from-critic $criticId --task `"...`""
              }
            } else {
              Write-Output "  SUGGEST revise $builderId --from-critic $criticId"
            }
          }
        } elseif ($decision -in @("reject", "escalate")) {
          $pkg | Add-Member -NotePropertyName state -NotePropertyValue $(if ($decision -eq "escalate") { "escalated" } else { "failed" }) -Force
          Append-Event -EventsPath $p.Events -Event @{
            type = "critic.failed"
            project = $p.Slug
            package_id = $id
            job_id = $criticId
            status = $decision
            message = [string](Get-OptionalProperty $criticResult "summary" "")
            action = "orchestrator_review"
          } | Out-Null
          Write-Output "  SUGGEST review $builderId --decision reject (critic $decision)"
        }
        $pkg | Add-Member -NotePropertyName updated -NotePropertyValue (Get-NowIso) -Force
        Write-JsonAtomic $file.FullName $pkg
        continue
      }
    }

    if ($state -eq "critiquing" -and $criticId) {
      Write-Output "PACKAGE $id critic running $criticId"
      continue
    }
    if ($state -in @("passed", "failed", "escalated")) { continue }

    # Submit blind critic for ready builder — artifact pointers only (no CoT).
    # Critic must run in the builder worktree/cwd so it sees the actual diff, not the project root.
    $builderJob = Read-JsonFile (Join-Path $builderDir "job.json")
    $builderCwd = if ($builderJob) { [string](Get-OptionalProperty $builderJob "cwd" "") } else { "" }
    if (-not $builderCwd -or -not (Test-Path -LiteralPath $builderCwd)) {
      $builderCwd = [string](Get-OptionalProperty (Read-JsonFile $p.Meta) "cwd" "")
    }
    $findingsCount = 0
    try { $findingsCount = @($builderResult.findings).Count } catch { $findingsCount = 0 }
    $changedHint = ""
    try { $changedHint = (@($builderResult.changed_files) -join ", ") } catch { $changedHint = "" }
    $testsHint = ""
    try { $testsHint = (@($builderResult.tests) -join ", ") } catch { $testsHint = "" }
    $resultPath = Join-Path $builderDir "result.json"
    $task = @"
Blind Gauntlet critique for package $id.
Judge builder job $builderId against the quality bar only.
You are running in the builder worktree: $builderCwd
Read app source here (not the project root unless they are the same).
Artifact pointers (not authority): $resultPath ; findings_count=$findingsCount; changed_files=$changedHint; tests=$testsHint.
Do NOT read builder prompt.md, stdout logs, or chain-of-thought. Re-verify evidence on disk in this cwd.
Return decision pass|revise|reject|escalate with score, required_revisions, blockers[], and file:line evidence.
"@
    $workerName = "$id-crit"
    $submitArgs = @(
      $p.Slug, $workerName,
      "--role", "critic",
      "--mode", "read",
      "--package", $id,
      "--bar", $barPath,
      "--blind",
      "--task", $task
    )
    if ($builderCwd) {
      $submitArgs += @("--cwd", $builderCwd)
    }
    Cmd-Submit -Tokens $submitArgs
    $submitted++
  }
  if ($submitted -eq 0 -and -not $pkgFilter) {
    Write-Output "GAUNTLET no new critic jobs needed (builders not ready or packages empty)"
  } elseif ($submitted -gt 0) {
    Write-Output "GAUNTLET submitted $submitted critic job(s)"
  }
}

# --- dispatch ---
Ensure-FleetHome
$cmd = $Command.ToLowerInvariant()
switch ($cmd) {
  "help" { Cmd-Help; break }
  "-h" { Cmd-Help; break }
  "--help" { Cmd-Help; break }
  "init" { Cmd-Init -Tokens $Rest; break }
  "list" { Cmd-List; break }
  "status" { Cmd-Status -Tokens $Rest; break }
  "broker-start" { Cmd-BrokerStart -Tokens $Rest; break }
  "broker-status" { Cmd-BrokerStatus; break }
  "broker-stop" { Cmd-BrokerStop; break }
  "submit" { Cmd-Submit -Tokens $Rest; break }
  "revise" { Cmd-Revise -Tokens $Rest; break }
  "poll" { Cmd-Poll -Tokens $Rest; break }
  "cancel" { Cmd-Cancel -Tokens $Rest; break }
  "review" { Cmd-Review -Tokens $Rest; break }
  "wave" { Cmd-Wave -Tokens $Rest; break }
  "gauntlet-bar" { Cmd-GauntletBar -Tokens $Rest; break }
  "gauntlet" { Cmd-Gauntlet -Tokens $Rest; break }
  "spawn" { Cmd-Spawn -Tokens $Rest; break }
  "prompt" { Cmd-Prompt -Tokens $Rest; break }
  "complete" { Cmd-Complete -Tokens $Rest; break }
  "event" { Cmd-Event -Tokens $Rest; break }
  "observe" { Cmd-Observe -Tokens $Rest; break }
  "watch" { Cmd-Watch -Tokens $Rest; break }
  "heartbeat" { Cmd-Heartbeat -Tokens $Rest; break }
  "register-orch" { Cmd-RegisterOrch -Tokens $Rest; break }
  "inbox" { Cmd-Inbox -Tokens $Rest; break }
  "home" { Cmd-Home; break }
  default {
    Write-Error "Unknown command '$Command'. Run: fleet help"
    exit 1
  }
}

