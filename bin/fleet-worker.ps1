#Requires -Version 5.1
<#
  Runs one compact Fleet v2 Grok job.

  The broker launches this wrapper without a console window. The wrapper owns
  the Grok process, streams stdout/stderr directly to files, and writes one
  small normalized result.json for the orchestrator.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$JobDir,
  [switch]$ValidateOnly,
  [switch]$ValidateResultOnly,
  [string]$ContractPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "fleet-git.ps1")

function Get-Field($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) {
    if (-not $Object.Contains($Name) -or $null -eq $Object[$Name]) { return $Default }
    return $Object[$Name]
  }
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

function Quote-WindowsArgument([string]$Value) {
  if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
  if ($Value -notmatch '[\s"]') { return $Value }

  $builder = New-Object System.Text.StringBuilder
  [void]$builder.Append('"')
  $slashes = 0
  foreach ($character in $Value.ToCharArray()) {
    if ($character -eq '\') {
      $slashes++
      continue
    }
    if ($character -eq '"') {
      [void]$builder.Append(('\' * (($slashes * 2) + 1)))
      [void]$builder.Append('"')
      $slashes = 0
      continue
    }
    if ($slashes -gt 0) {
      [void]$builder.Append(('\' * $slashes))
      $slashes = 0
    }
    [void]$builder.Append($character)
  }
  if ($slashes -gt 0) { [void]$builder.Append(('\' * ($slashes * 2))) }
  [void]$builder.Append('"')
  return $builder.ToString()
}

function Convert-ToShortString($Value, [int]$Limit) {
  if ($null -eq $Value) { return "" }
  $text = ([string]$Value).Trim()
  if ($text.Length -le $Limit) { return $text }
  return $text.Substring(0, $Limit)
}

function Convert-ToShortList($Value, [int]$MaxItems, [int]$ItemLimit) {
  $items = New-Object System.Collections.Generic.List[string]
  if ($null -eq $Value) { return $items.ToArray() }
  $source = if ($Value -is [string]) { @($Value) } else { @($Value) }
  foreach ($item in $source) {
    if ($items.Count -ge $MaxItems) { break }
    $short = Convert-ToShortString $item $ItemLimit
    if ($short) { $items.Add($short) }
  }
  return $items.ToArray()
}

function Find-Contract($Object, [int]$Depth = 0) {
  if ($null -eq $Object -or $Depth -gt 6) { return $null }
  if ($Object -is [string]) {
    try { return Find-Contract ($Object | ConvertFrom-Json) ($Depth + 1) } catch { return $null }
  }

  $names = @($Object.PSObject.Properties.Name)
  if (($names -contains "status") -and ($names -contains "summary")) { return $Object }

  foreach ($name in @("structuredOutput", "result", "output", "response", "final", "content", "data", "message", "text")) {
    $prop = $Object.PSObject.Properties[$name]
    if ($null -ne $prop) {
      $found = Find-Contract $prop.Value ($Depth + 1)
      if ($null -ne $found) { return $found }
    }
  }

  if ($Object -is [System.Collections.IEnumerable] -and -not ($Object -is [string])) {
    foreach ($item in $Object) {
      $found = Find-Contract $item ($Depth + 1)
      if ($null -ne $found) { return $found }
    }
  }
  return $null
}

function Find-SessionId($Object, [int]$Depth = 0) {
  if ($null -eq $Object -or $Depth -gt 6 -or $Object -is [string]) { return "" }
  foreach ($name in @("sessionId", "session_id", "session")) {
    $prop = $Object.PSObject.Properties[$name]
    if ($null -ne $prop -and $prop.Value) { return [string]$prop.Value }
  }
  foreach ($prop in $Object.PSObject.Properties) {
    if ($null -ne $prop.Value -and -not ($prop.Value -is [string])) {
      $found = Find-SessionId $prop.Value ($Depth + 1)
      if ($found) { return $found }
    }
  }
  return ""
}

function Convert-ToFindings($Value) {
  $items = [System.Collections.Generic.List[object]]::new()
  foreach ($finding in @($Value)) {
    if ($null -eq $finding -or $items.Count -ge 8) { continue }
    $confidence = ([string](Get-Field $finding "confidence" "low")).ToLowerInvariant()
    if ($confidence -notin @("high", "medium", "low")) { $confidence = "low" }
    $items.Add([ordered]@{
      title = Convert-ToShortString (Get-Field $finding "title" "") 140
      evidence = Convert-ToShortString (Get-Field $finding "evidence" "") 300
      recommendation = Convert-ToShortString (Get-Field $finding "recommendation" "") 300
      confidence = $confidence
    })
  }
  return $items.ToArray()
}

function Test-PlaceholderText([string]$Value) {
  $normalized = (($Value -replace '\s+', ' ').Trim()).ToLowerInvariant()
  return $normalized -match '^(placeholder|placeholder summary|progress|in progress|working|pending|todo|tbd|n/?a|none|no summary)$'
}

function Test-ContractSemantics {
  param(
    $Contract,
    [string]$Mode,
    $GitDelta,
    [string]$Role = ""
  )

  $errors = [System.Collections.Generic.List[string]]::new()
  $hardGitViolation = $false
  $role = ([string]$Role).ToLowerInvariant()
  if ($null -eq $Contract) {
    $errors.Add("No structured result was returned.")
  } else {
    $status = ([string](Get-Field $Contract "status" "")).ToLowerInvariant()
    $summary = Convert-ToShortString (Get-Field $Contract "summary" "") 600
    $findings = @(Convert-ToFindings (Get-Field $Contract "findings" @()))
    $tests = @(Convert-ToShortList (Get-Field $Contract "tests" @()) 8 180)
    $blocker = Convert-ToShortString (Get-Field $Contract "blocker" "") 240
    $changed = @((Get-Field $GitDelta "changed_files" @()))
    $gitAvailable = [bool](Get-Field $GitDelta "available" $false)

    if ($status -notin @("success", "no_change", "blocked", "failed")) {
      $errors.Add("Status must be success, no_change, blocked, or failed.")
    }
    if ($role -eq "critic" -and $status -in @("success", "no_change")) {
      $decision = ([string](Get-Field $Contract "decision" "")).ToLowerInvariant()
      if ($decision -notin @("pass", "revise", "reject", "escalate")) {
        $errors.Add("Critic results require decision pass|revise|reject|escalate.")
      }
      $scoreRaw = Get-Field $Contract "score" $null
      if ($null -eq $scoreRaw -or $scoreRaw -eq "") {
        $errors.Add("Critic results require a numeric score 0-100.")
      } else {
        try {
          $scoreNum = [double]$scoreRaw
          if ($scoreNum -lt 0 -or $scoreNum -gt 100) { $errors.Add("Critic score must be 0-100.") }
        } catch {
          $errors.Add("Critic score must be numeric.")
        }
      }
      $revs = @(Get-Field $Contract "required_revisions" @())
      if ($decision -in @("revise", "reject") -and $revs.Count -eq 0) {
        $errors.Add("Critic revise/reject requires non-empty required_revisions.")
      }
      $blockers = @(Get-Field $Contract "blockers" @())
      if ($decision -in @("revise", "reject", "escalate") -and $blockers.Count -eq 0 -and (-not $blocker -or (Test-PlaceholderText $blocker))) {
        $errors.Add("Critic revise/reject/escalate requires blockers[] (or a concrete blocker string).")
      }
    }
    if (-not $summary -or (Test-PlaceholderText $summary)) {
      $errors.Add("Summary is empty or placeholder text.")
    }
    if ([bool](Get-Field $GitDelta "head_changed" $false)) {
      $errors.Add("Git HEAD changed; workers may not commit or switch revisions.")
      $hardGitViolation = $true
    }
    if ([bool](Get-Field $GitDelta "branch_changed" $false)) {
      $errors.Add("Git branch changed; workers must remain in the assigned worktree branch.")
      $hardGitViolation = $true
    }
    if ([bool](Get-Field $GitDelta "operation_changed" $false)) {
      $errors.Add("Git merge, rebase, cherry-pick, or revert state changed.")
      $hardGitViolation = $true
    }
    if ([bool](Get-Field $GitDelta "root_changed" $false)) {
      $errors.Add("The job Git root changed.")
      $hardGitViolation = $true
    }
    if ($Mode -eq "read" -and $changed.Count -gt 0) {
      $errors.Add("Read job modified Git state: $($changed -join ', ').")
      $hardGitViolation = $true
    }

    if ($status -in @("success", "no_change")) {
      if ($findings.Count -eq 0) {
        $errors.Add("Success and no_change require at least one evidence-backed finding.")
      }
      foreach ($finding in $findings) {
        foreach ($field in @("title", "evidence", "recommendation")) {
          $value = Convert-ToShortString (Get-Field $finding $field "") 300
          if (-not $value -or (Test-PlaceholderText $value)) {
            $errors.Add("Every finding requires concrete title, evidence, and recommendation text.")
            break
          }
        }
      }

      if ($Mode -eq "edit") {
        if (-not $gitAvailable) {
          $errors.Add("Edit result cannot be verified because the cwd is not a Git worktree.")
        } elseif ($status -eq "success" -and $changed.Count -eq 0) {
          $errors.Add("Edit success requires an actual Git diff.")
        } elseif ($status -eq "no_change" -and $changed.Count -gt 0) {
          $errors.Add("Edit no_change contradicts the actual Git diff.")
        }
        if ($tests.Count -eq 0) {
          $errors.Add("Edit success and no_change require an honest test or check result.")
        }
      }
    } elseif ($status -in @("blocked", "failed")) {
      if (-not $blocker -or (Test-PlaceholderText $blocker)) {
        $errors.Add("Blocked and failed results require a concrete blocker.")
      }
    }
  }

  return [pscustomobject]@{
    valid = ($errors.Count -eq 0)
    hard_git_violation = $hardGitViolation
    errors = @($errors.ToArray())
  }
}

function Get-Usage($ParsedOutput) {
  $usageObject = Get-Field $ParsedOutput "usage" $null
  return [ordered]@{
    input_tokens = [int64](Get-Field $usageObject "input_tokens" 0)
    cache_read_input_tokens = [int64](Get-Field $usageObject "cache_read_input_tokens" 0)
    output_tokens = [int64](Get-Field $usageObject "output_tokens" 0)
    reasoning_tokens = [int64](Get-Field $usageObject "reasoning_tokens" 0)
    total_tokens = [int64](Get-Field $usageObject "total_tokens" 0)
    cost_usd = [double](Get-Field $ParsedOutput "total_cost_usd" 0)
    turns = [int](Get-Field $ParsedOutput "num_turns" 0)
  }
}

function Add-Usage($Total, $Next) {
  foreach ($name in @("input_tokens", "cache_read_input_tokens", "output_tokens", "reasoning_tokens", "total_tokens", "turns")) {
    $Total[$name] = [int64]$Total[$name] + [int64]$Next[$name]
  }
  $Total["cost_usd"] = [double]$Total["cost_usd"] + [double]$Next["cost_usd"]
}

function Invoke-GrokAttempt {
  param(
    [string]$GrokPath,
    [string]$SessionId,
    [bool]$Resume,
    [string]$PromptPath,
    [string]$Cwd,
    [string]$SchemaJson,
    [int]$MaxTurns,
    [string]$ReasoningEffort,
    [string]$PermissionMode,
    [bool]$AllowWeb,
    [string]$Model,
    [string]$StdoutPath,
    [string]$StderrPath,
    [string]$GrokPidPath
  )

  $arguments = [System.Collections.Generic.List[string]]::new()
  if ($Resume) {
    $arguments.Add("--resume")
  } else {
    $arguments.Add("--session-id")
  }
  $arguments.Add($SessionId)
  $arguments.Add("--prompt-file")
  $arguments.Add($PromptPath)
  $arguments.Add("--cwd")
  $arguments.Add($Cwd)
  $arguments.Add("--output-format")
  $arguments.Add("json")
  $arguments.Add("--json-schema")
  $arguments.Add($SchemaJson)
  $arguments.Add("--max-turns")
  $arguments.Add($MaxTurns.ToString())
  $arguments.Add("--reasoning-effort")
  $arguments.Add($ReasoningEffort)
  $arguments.Add("--permission-mode")
  $arguments.Add($PermissionMode)
  $arguments.Add("--no-subagents")
  $arguments.Add("--no-memory")
  $arguments.Add("--no-plan")
  $arguments.Add("--verbatim")
  if (-not $AllowWeb) { $arguments.Add("--disable-web-search") }
  if ($Model) {
    $arguments.Add("--model")
    $arguments.Add($Model)
  }

  $processInfo = [System.Diagnostics.ProcessStartInfo]::new()
  $processInfo.FileName = $GrokPath
  $processInfo.WorkingDirectory = $Cwd
  $processInfo.UseShellExecute = $false
  $processInfo.RedirectStandardOutput = $true
  $processInfo.RedirectStandardError = $true
  $processInfo.CreateNoWindow = $true
  $processInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
  $processInfo.Arguments = (($arguments | ForEach-Object { Quote-WindowsArgument $_ }) -join " ")

  $process = [System.Diagnostics.Process]::new()
  $process.StartInfo = $processInfo
  if (-not $process.Start()) { throw "Failed to start grok.exe" }
  [System.IO.File]::WriteAllText($GrokPidPath, [string]$process.Id)

  $stdoutStream = [System.IO.File]::Open($StdoutPath, "Create", "Write", "ReadWrite")
  $stderrStream = [System.IO.File]::Open($StderrPath, "Create", "Write", "ReadWrite")
  try {
    $stdoutCopy = $process.StandardOutput.BaseStream.CopyToAsync($stdoutStream)
    $stderrCopy = $process.StandardError.BaseStream.CopyToAsync($stderrStream)
    $process.WaitForExit()
    $stdoutCopy.GetAwaiter().GetResult()
    $stderrCopy.GetAwaiter().GetResult()
    $exitCode = $process.ExitCode
  }
  finally {
    $stdoutStream.Dispose()
    $stderrStream.Dispose()
    $process.Dispose()
  }

  $parsedOutput = $null
  $contract = $null
  $rawOutput = Get-Content -LiteralPath $StdoutPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
  if ($rawOutput) {
    try {
      $parsedOutput = $rawOutput | ConvertFrom-Json
      $contract = Find-Contract $parsedOutput
    } catch {
      foreach ($line in @($rawOutput -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 30)) {
        try {
          $candidate = $line | ConvertFrom-Json
          $found = Find-Contract $candidate
          if ($null -ne $found) {
            $parsedOutput = $candidate
            $contract = $found
          }
        } catch {}
      }
    }
  }

  return [pscustomobject]@{
    exit_code = $exitCode
    parsed_output = $parsedOutput
    contract = $contract
    session_id = Find-SessionId $parsedOutput
    usage = Get-Usage $parsedOutput
    stdout_path = $StdoutPath
    stderr_path = $StderrPath
  }
}

$jobPath = Join-Path $JobDir "job.json"
$promptPath = Join-Path $JobDir "prompt.md"
$statusPath = Join-Path $JobDir "status.json"
$resultPath = Join-Path $JobDir "result.json"
$stdoutPath = Join-Path $JobDir "stdout.json"
$stderrPath = Join-Path $JobDir "stderr.log"
$grokPidPath = Join-Path $JobDir "grok.pid"

if (-not (Test-Path -LiteralPath $jobPath)) { throw "Missing job.json: $jobPath" }
if (-not (Test-Path -LiteralPath $promptPath)) { throw "Missing prompt.md: $promptPath" }
$job = Get-Content -LiteralPath $jobPath -Raw -Encoding UTF8 | ConvertFrom-Json

$jobId = [string](Get-Field $job "id" "")
$cwd = [string](Get-Field $job "cwd" "")
$mode = ([string](Get-Field $job "mode" "read")).ToLowerInvariant()
$baselineGit = Get-Field $job "baseline_git" $null
$schemaObject = Get-Field $job "output_schema" $null
if (-not $jobId) { throw "job.json has no id" }
if (-not $cwd -or -not (Test-Path -LiteralPath $cwd)) { throw "Job cwd is missing: $cwd" }
if ($null -eq $schemaObject) { throw "job.json has no output_schema" }
if ($mode -notin @("read", "edit")) { throw "job.json has invalid mode: $mode" }
$schemaJson = $schemaObject | ConvertTo-Json -Compress -Depth 16

if ($ValidateOnly) {
  $null = $schemaJson | ConvertFrom-Json
  Write-Output "VALID job=$jobId cwd=$cwd"
  exit 0
}

if ($ValidateResultOnly) {
  if (-not $ContractPath -or -not (Test-Path -LiteralPath $ContractPath)) {
    throw "-ValidateResultOnly requires -ContractPath"
  }
  $contract = Get-Content -LiteralPath $ContractPath -Raw -Encoding UTF8 | ConvertFrom-Json
  $gitAfter = Get-FleetGitSnapshot -Cwd $cwd
  $gitDelta = Compare-FleetGitSnapshot -Before $baselineGit -After $gitAfter
  $roleForValidation = [string](Get-Field $job "fleet_role" (Get-Field $job "role" ""))
  $validation = Test-ContractSemantics -Contract $contract -Mode $mode -GitDelta $gitDelta -Role $roleForValidation
  [ordered]@{
    valid = [bool]$validation.valid
    errors = @($validation.errors)
    changed_files = @((Get-Field $gitDelta "changed_files" @()))
    head_changed = [bool](Get-Field $gitDelta "head_changed" $false)
    branch_changed = [bool](Get-Field $gitDelta "branch_changed" $false)
    operation_changed = [bool](Get-Field $gitDelta "operation_changed" $false)
  } | ConvertTo-Json -Compress -Depth 8
  if ($validation.valid) { exit 0 } else { exit 2 }
}

$started = (Get-Date).ToUniversalTime().ToString("o")
Write-JsonAtomic $statusPath ([ordered]@{
  id = $jobId
  state = "starting"
  wrapper_pid = $PID
  started = $started
  updated = $started
})

$exitCode = -1
$grokProcessId = $null
try {
  $grokPath = [string](Get-Field $job "grok_path" "")
  if (-not $grokPath) {
    $command = Get-Command grok.exe -ErrorAction SilentlyContinue
    if (-not $command) { $command = Get-Command grok -ErrorAction SilentlyContinue }
    if (-not $command) { throw "grok CLI not found" }
    $grokPath = $command.Source
  }
  if (-not (Test-Path -LiteralPath $grokPath)) { throw "grok CLI missing: $grokPath" }

  $resumeSession = [string](Get-Field $job "resume_session" "")
  $resolvedSession = if ($resumeSession) { $resumeSession } else { [string](Get-Field $job "session_id" "") }
  $model = [string](Get-Field $job "model" "")
  $reasoningEffort = [string](Get-Field $job "reasoning_effort" "low")
  $permissionMode = [string](Get-Field $job "permission_mode" "acceptEdits")
  $allowWeb = [bool](Get-Field $job "allow_web" $false)
  $usage = [ordered]@{
    input_tokens = [int64]0
    cache_read_input_tokens = [int64]0
    output_tokens = [int64]0
    reasoning_tokens = [int64]0
    total_tokens = [int64]0
    cost_usd = [double]0
    turns = [int64]0
  }
  $attempts = [System.Collections.Generic.List[object]]::new()

  Write-JsonAtomic $statusPath ([ordered]@{
    id = $jobId
    state = "running"
    wrapper_pid = $PID
    started = $started
    updated = (Get-Date).ToUniversalTime().ToString("o")
  })

  $attemptOutput = @(Invoke-GrokAttempt `
    -GrokPath $grokPath `
    -SessionId $resolvedSession `
    -Resume ([bool]$resumeSession) `
    -PromptPath $promptPath `
    -Cwd $cwd `
    -SchemaJson $schemaJson `
    -MaxTurns ([int](Get-Field $job "max_turns" 12)) `
    -ReasoningEffort $reasoningEffort `
    -PermissionMode $permissionMode `
    -AllowWeb $allowWeb `
    -Model $model `
    -StdoutPath $stdoutPath `
    -StderrPath $stderrPath `
    -GrokPidPath $grokPidPath)
  $attempt = $attemptOutput[-1]
  $attempts.Add($attempt)
  Add-Usage $usage $attempt.usage
  $exitCode = [int]$attempt.exit_code
  if ($attempt.session_id) { $resolvedSession = [string]$attempt.session_id }
  $gitAfter = Get-FleetGitSnapshot -Cwd $cwd
  $gitDelta = Compare-FleetGitSnapshot -Before $baselineGit -After $gitAfter
  $roleForValidation = [string](Get-Field $job "fleet_role" (Get-Field $job "role" ""))
  $validation = Test-ContractSemantics -Contract $attempt.contract -Mode $mode -GitDelta $gitDelta -Role $roleForValidation
  $contract = if ($validation.valid) { $attempt.contract } else { $null }
  $validationErrors = @($validation.errors)
  $hardGitViolation = [bool]$validation.hard_git_violation

  $finalizeAttempts = [int](Get-Field $job "finalize_attempts" 2)
  $finalizeTurns = [int](Get-Field $job "finalize_turns" 3)
  if ($null -eq $contract -and -not $hardGitViolation -and $resolvedSession -and $finalizeAttempts -gt 0) {
    $finalizePromptPath = Join-Path $JobDir "finalize-prompt.md"
    $validationMessage = Convert-ToShortString ($validationErrors -join " ") 800
    $finalizePrompt = @"
Stop exploring and do not call tools. The previous result was rejected: $validationMessage
Return only JSON matching the enforced schema. A success or no_change result needs at least one concrete evidence-backed finding. Edit success needs a real existing Git diff plus an honest test/check result; edit no_change requires no diff. Do not invent changed files or tests. If evidence is insufficient, use blocked with a concrete blocker.
"@
    [System.IO.File]::WriteAllText($finalizePromptPath, $finalizePrompt, [System.Text.UTF8Encoding]::new($false))

    for ($index = 1; $index -le $finalizeAttempts -and $null -eq $contract -and -not $hardGitViolation; $index++) {
      $finalStdout = Join-Path $JobDir "finalize-$index.stdout.json"
      $finalStderr = Join-Path $JobDir "finalize-$index.stderr.log"
      $attemptOutput = @(Invoke-GrokAttempt `
        -GrokPath $grokPath `
        -SessionId $resolvedSession `
        -Resume $true `
        -PromptPath $finalizePromptPath `
        -Cwd $cwd `
        -SchemaJson $schemaJson `
        -MaxTurns $finalizeTurns `
        -ReasoningEffort $reasoningEffort `
        -PermissionMode $permissionMode `
        -AllowWeb $allowWeb `
        -Model $model `
        -StdoutPath $finalStdout `
        -StderrPath $finalStderr `
        -GrokPidPath $grokPidPath)
      $attempt = $attemptOutput[-1]
      $attempts.Add($attempt)
      Add-Usage $usage $attempt.usage
      $exitCode = [int]$attempt.exit_code
      if ($attempt.session_id) { $resolvedSession = [string]$attempt.session_id }
      $gitAfter = Get-FleetGitSnapshot -Cwd $cwd
      $gitDelta = Compare-FleetGitSnapshot -Before $baselineGit -After $gitAfter
      $validation = Test-ContractSemantics -Contract $attempt.contract -Mode $mode -GitDelta $gitDelta -Role $roleForValidation
      $validationErrors = @($validation.errors)
      $hardGitViolation = [bool]$validation.hard_git_violation
      if ($validation.valid) { $contract = $attempt.contract }
    }
  }

  $gitAfter = Get-FleetGitSnapshot -Cwd $cwd
  $gitDelta = Compare-FleetGitSnapshot -Before $baselineGit -After $gitAfter
  $actualChangedFiles = @(Convert-ToShortList (Get-Field $gitDelta "changed_files" @()) 12 160)
  if ($null -eq $contract) {
    $modelStatus = "failed"
    $summary = "Grok did not produce a reviewable result after $($attempts.Count) attempt(s)."
    $findings = @()
    $changedFiles = @($actualChangedFiles)
    $tests = @()
    $blocker = Convert-ToShortString ($validationErrors -join " ") 240
    if (-not $blocker) {
      $lastStderr = [string](Get-Content -LiteralPath ([string]$attempt.stderr_path) -Raw -ErrorAction SilentlyContinue)
      $blocker = Convert-ToShortString $lastStderr 240
    }
  } else {
    $modelStatus = [string](Get-Field $contract "status" "failed")
    $summary = Convert-ToShortString (Get-Field $contract "summary" "") 600
    $findings = Convert-ToFindings (Get-Field $contract "findings" @())
    $changedFiles = @($actualChangedFiles)
    $tests = Convert-ToShortList (Get-Field $contract "tests" @()) 8 180
    $blocker = Convert-ToShortString (Get-Field $contract "blocker" "") 240
  }

  if ($modelStatus -notin @("success", "no_change", "blocked", "failed")) { $modelStatus = "failed" }
  $reviewState = if ($modelStatus -in @("success", "no_change")) { "review" } else { $modelStatus }
  $completed = (Get-Date).ToUniversalTime().ToString("o")
  # Preserve Gauntlet critic fields from the model contract when present
  $criticDecision = if ($null -ne $contract) { ([string](Get-Field $contract "decision" "")).ToLowerInvariant() } else { "" }
  $criticScore = if ($null -ne $contract) { Get-Field $contract "score" $null } else { $null }
  $criticRevs = if ($null -ne $contract) { @(Get-Field $contract "required_revisions" @()) } else { @() }
  $criticBlockers = if ($null -ne $contract) { @(Get-Field $contract "blockers" @()) } else { @() }
  $result = [ordered]@{
    version = 3
    id = $jobId
    project = [string](Get-Field $job "project" "")
    worker = [string](Get-Field $job "worker" "")
    role = [string](Get-Field $job "fleet_role" (Get-Field $job "role" ""))
    status = $modelStatus
    review_state = $reviewState
    exit_code = $exitCode
    summary = $summary
    findings = @($findings)
    changed_files = @($changedFiles)
    tests = @($tests)
    blocker = $blocker
    decision = $criticDecision
    score = $criticScore
    required_revisions = @($criticRevs)
    blockers = @($criticBlockers)
    validation_errors = @($validationErrors)
    git_evidence = [ordered]@{
      available = [bool](Get-Field $gitDelta "available" $false)
      head_unchanged = -not [bool](Get-Field $gitDelta "head_changed" $false)
      branch_unchanged = -not [bool](Get-Field $gitDelta "branch_changed" $false)
      operation_unchanged = -not [bool](Get-Field $gitDelta "operation_changed" $false)
      changed_files = @($actualChangedFiles)
    }
    usage = $usage
    attempts = $attempts.Count
    session_id = $resolvedSession
    cwd = $cwd
    branch = [string](Get-Field $job "branch" "")
    completed = $completed
    stdout_path = [string]$attempt.stdout_path
    stderr_path = [string]$attempt.stderr_path
  }
  Write-JsonAtomic $resultPath $result
  Write-JsonAtomic $statusPath ([ordered]@{
    id = $jobId
    state = $reviewState
    wrapper_pid = $PID
    exit_code = $exitCode
    started = $started
    updated = $completed
  })
}
catch {
  $completed = (Get-Date).ToUniversalTime().ToString("o")
  $message = Convert-ToShortString $_.Exception.Message 320
  $result = [ordered]@{
    version = 2
    id = $jobId
    project = [string](Get-Field $job "project" "")
    worker = [string](Get-Field $job "worker" "")
    status = "failed"
    review_state = "failed"
    exit_code = $exitCode
    summary = $message
    findings = @()
    changed_files = @()
    tests = @()
    blocker = $message
    session_id = [string](Get-Field $job "session_id" "")
    cwd = $cwd
    branch = [string](Get-Field $job "branch" "")
    completed = $completed
    stdout_path = $stdoutPath
    stderr_path = $stderrPath
  }
  Write-JsonAtomic $resultPath $result
  Write-JsonAtomic $statusPath ([ordered]@{
    id = $jobId
    state = "failed"
    wrapper_pid = $PID
    grok_pid = $grokProcessId
    exit_code = $exitCode
    started = $started
    updated = $completed
  })
  Add-Content -LiteralPath $stderrPath -Value ($_.ToString() + [Environment]::NewLine + $_.ScriptStackTrace) -Encoding UTF8 -ErrorAction SilentlyContinue
  exit 1
}
