#Requires -Version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$fleetHome = if ($env:GROK_FLEET_HOME) { $env:GROK_FLEET_HOME } else { Join-Path $env:USERPROFILE ".grok\fleet" }
$bin = Join-Path $fleetHome "bin"
$testsRoot = Join-Path $fleetHome "tests"
$tempRoot = Join-Path $testsRoot (".tmp-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

function Assert-True([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw "ASSERT: $Message" }
}

function Write-ValidationCase {
  param(
    [string]$Name,
    [string]$Mode,
    $Baseline,
    $Contract,
    [string]$Cwd,
    $Schema
  )

  $caseDir = Join-Path $tempRoot $Name
  New-Item -ItemType Directory -Force -Path $caseDir | Out-Null
  [ordered]@{
    version = 2
    id = $Name
    project = "test"
    worker = $Name
    mode = $Mode
    cwd = $Cwd
    session_id = [guid]::NewGuid().ToString()
    baseline_git = $Baseline
    output_schema = $Schema
  } | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath (Join-Path $caseDir "job.json") -Encoding UTF8
  "Return the compact result." | Set-Content -LiteralPath (Join-Path $caseDir "prompt.md") -Encoding UTF8
  $contractPath = Join-Path $caseDir "contract.json"
  $Contract | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $contractPath -Encoding UTF8
  return [pscustomobject]@{ dir = $caseDir; contract = $contractPath }
}

function Invoke-ValidationCase($Case) {
  $output = @(& (Join-Path $bin "fleet-worker.ps1") -JobDir $Case.dir -ValidateResultOnly -ContractPath $Case.contract)
  $exitCode = $LASTEXITCODE
  $result = ($output -join "`n") | ConvertFrom-Json
  return [pscustomobject]@{ exit_code = $exitCode; result = $result }
}

function New-TestContract {
  param(
    [string]$Status = "success",
    [string]$Summary = "Concrete result.",
    $Findings = $null,
    $Tests = $null,
    [string]$Blocker = ""
  )
  if ($null -eq $Findings) {
    $Findings = @([ordered]@{
      title = "Concrete finding"
      evidence = "src/example.ts:10 demonstrates the result."
      recommendation = "Keep the evidence-backed behavior."
      confidence = "high"
    })
  }
  if ($null -eq $Tests) { $Tests = @() }
  return [ordered]@{
    status = $Status
    summary = $Summary
    findings = @($Findings)
    changed_files = @("invented-by-model.txt")
    tests = @($Tests)
    blocker = $Blocker
  }
}

try {
  foreach ($name in @("fleet.ps1", "fleet-broker.ps1", "fleet-worker.ps1", "fleet-git.ps1")) {
    $path = Join-Path $bin $name
    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) "$name has parser errors"
  }

  $jobId = "validation-job"
  $schema = [ordered]@{
    type = "object"
    additionalProperties = $false
    required = @("status", "summary", "findings", "changed_files", "tests", "blocker")
    properties = [ordered]@{
      status = [ordered]@{ type = "string"; enum = @("success", "no_change", "blocked", "failed") }
      summary = [ordered]@{ type = "string"; maxLength = 600 }
      findings = [ordered]@{
        type = "array"
        maxItems = 8
        items = [ordered]@{
          type = "object"
          additionalProperties = $false
          required = @("title", "evidence", "recommendation", "confidence")
          properties = [ordered]@{
            title = [ordered]@{ type = "string"; maxLength = 140 }
            evidence = [ordered]@{ type = "string"; maxLength = 300 }
            recommendation = [ordered]@{ type = "string"; maxLength = 300 }
            confidence = [ordered]@{ type = "string"; enum = @("high", "medium", "low") }
          }
        }
      }
      changed_files = [ordered]@{ type = "array"; maxItems = 12; items = [ordered]@{ type = "string"; maxLength = 160 } }
      tests = [ordered]@{ type = "array"; maxItems = 8; items = [ordered]@{ type = "string"; maxLength = 180 } }
      blocker = [ordered]@{ type = "string"; maxLength = 240 }
    }
  }
  $job = [ordered]@{
    version = 2
    id = $jobId
    project = "test"
    worker = "validation"
    mode = "read"
    cwd = $tempRoot
    session_id = [guid]::NewGuid().ToString()
    output_schema = $schema
  }
  $job | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath (Join-Path $tempRoot "job.json") -Encoding UTF8
  "Return the compact result." | Set-Content -LiteralPath (Join-Path $tempRoot "prompt.md") -Encoding UTF8

  $validationOutput = & (Join-Path $bin "fleet-worker.ps1") -JobDir $tempRoot -ValidateOnly
  Assert-True ($LASTEXITCODE -eq 0) "worker validation failed"
  Assert-True (($validationOutput -join " ") -match "VALID job=$jobId") "worker validation output missing"

  . (Join-Path $bin "fleet-git.ps1")
  $repo = Join-Path $tempRoot "repo"
  New-Item -ItemType Directory -Force -Path $repo | Out-Null
  & git -C $repo init --quiet
  & git -C $repo config user.email "fleet-test@example.invalid"
  & git -C $repo config user.name "Fleet Test"
  "base" | Set-Content -LiteralPath (Join-Path $repo "tracked.txt") -Encoding UTF8
  & git -C $repo add tracked.txt
  & git -C $repo commit --quiet -m "baseline"
  Assert-True ($LASTEXITCODE -eq 0) "temporary Git baseline failed"

  "pre-existing dirty state" | Set-Content -LiteralPath (Join-Path $repo "tracked.txt") -Encoding UTF8
  $dirtyBaseline = Get-FleetGitSnapshot -Cwd $repo
  $validRead = Write-ValidationCase -Name "valid-read" -Mode "read" -Baseline $dirtyBaseline -Contract (New-TestContract) -Cwd $repo -Schema $schema
  $validReadResult = Invoke-ValidationCase $validRead
  Assert-True ($validReadResult.exit_code -eq 0 -and $validReadResult.result.valid) "pre-existing dirty state must not count as a worker mutation: $($validReadResult.result | ConvertTo-Json -Compress)"

  $emptyRead = Write-ValidationCase -Name "empty-read" -Mode "read" -Baseline $dirtyBaseline -Contract (New-TestContract -Findings @()) -Cwd $repo -Schema $schema
  $emptyReadResult = Invoke-ValidationCase $emptyRead
  Assert-True ($emptyReadResult.exit_code -eq 2 -and -not $emptyReadResult.result.valid) "empty read success must be rejected"

  $placeholderRead = Write-ValidationCase -Name "placeholder-read" -Mode "read" -Baseline $dirtyBaseline -Contract (New-TestContract -Summary "placeholder") -Cwd $repo -Schema $schema
  $placeholderReadResult = Invoke-ValidationCase $placeholderRead
  Assert-True ($placeholderReadResult.exit_code -eq 2 -and -not $placeholderReadResult.result.valid) "placeholder result must be rejected"

  "worker mutation" | Set-Content -LiteralPath (Join-Path $repo "tracked.txt") -Encoding UTF8
  $mutatingRead = Write-ValidationCase -Name "mutating-read" -Mode "read" -Baseline $dirtyBaseline -Contract (New-TestContract) -Cwd $repo -Schema $schema
  $mutatingReadResult = Invoke-ValidationCase $mutatingRead
  Assert-True ($mutatingReadResult.exit_code -eq 2 -and -not $mutatingReadResult.result.valid) "read mutation must be rejected"
  Assert-True (@($mutatingReadResult.result.changed_files) -contains "tracked.txt") "read mutation must report the actual path"

  "pre-existing dirty state" | Set-Content -LiteralPath (Join-Path $repo "tracked.txt") -Encoding UTF8
  $cleanEdit = Write-ValidationCase -Name "clean-edit" -Mode "edit" -Baseline $dirtyBaseline -Contract (New-TestContract -Tests @("focused check passed")) -Cwd $repo -Schema $schema
  $cleanEditResult = Invoke-ValidationCase $cleanEdit
  Assert-True ($cleanEditResult.exit_code -eq 2 -and -not $cleanEditResult.result.valid) "edit success without a diff must be rejected"

  $noChangeEdit = Write-ValidationCase -Name "no-change-edit" -Mode "edit" -Baseline $dirtyBaseline -Contract (New-TestContract -Status "no_change" -Tests @("inspection check passed")) -Cwd $repo -Schema $schema
  $noChangeEditResult = Invoke-ValidationCase $noChangeEdit
  Assert-True ($noChangeEditResult.exit_code -eq 0 -and $noChangeEditResult.result.valid) "evidenced edit no_change should remain reviewable"

  $editBaseline = Get-FleetGitSnapshot -Cwd $repo
  "actual edit" | Set-Content -LiteralPath (Join-Path $repo "worker.txt") -Encoding UTF8
  $realEdit = Write-ValidationCase -Name "real-edit" -Mode "edit" -Baseline $editBaseline -Contract (New-TestContract -Tests @("focused check passed")) -Cwd $repo -Schema $schema
  $realEditResult = Invoke-ValidationCase $realEdit
  Assert-True ($realEditResult.exit_code -eq 0 -and $realEditResult.result.valid) "edit success with a real diff should pass"
  Assert-True (@($realEditResult.result.changed_files) -contains "worker.txt") "edit evidence must come from Git, not model-reported paths"

  & git -C $repo add tracked.txt worker.txt
  & git -C $repo commit --quiet -m "forbidden worker commit"
  Assert-True ($LASTEXITCODE -eq 0) "temporary forbidden-commit fixture failed"
  $committedEditResult = Invoke-ValidationCase $realEdit
  Assert-True ($committedEditResult.exit_code -eq 2 -and $committedEditResult.result.head_changed) "worker commit must be rejected"

  $brokerSource = Get-Content -LiteralPath (Join-Path $bin "fleet-broker.ps1") -Raw
  Assert-True ($brokerSource -notmatch '(?i)git\s+(add|commit|merge|push)') "broker must never mutate git"
  Assert-True ($brokerSource -notmatch '(?i)Start-Process\s+.*grok') "broker must not directly Start-Process grok"
  Assert-True ($brokerSource -match 'MaxWorkersPerProject') "broker must enforce per-project capacity"
  Assert-True ($brokerSource -match 'Get-ActiveProjectCount') "broker must count active jobs per project"

  $workerSource = Get-Content -LiteralPath (Join-Path $bin "fleet-worker.ps1") -Raw
  Assert-True ($workerSource -match 'finalize_attempts') "worker must support contract finalization retries"
  Assert-True ($workerSource -match 'Stop exploring and do not call tools') "worker finalization prompt is missing"
  Assert-True ($workerSource -match 'Test-ContractSemantics') "worker semantic result validation is missing"
  Assert-True ($workerSource -match 'actualChangedFiles') "worker must derive edit evidence from Git"

  $fleetSource = Get-Content -LiteralPath (Join-Path $bin "fleet.ps1") -Raw
  Assert-True ($fleetSource -match 'function Cmd-Revise') "fleet revise command is missing"
  Assert-True ($fleetSource -match 'resume_job_id') "revision lineage is missing"

  $null = & (Join-Path $bin "fleet.ps1") poll

  Write-Output "PASS fleet-v2 parser=4 semantics=9 git-evidence=derived revision=reuses-context per-project-capacity=present poll=no-args"
}
finally {
  $resolvedTests = [System.IO.Path]::GetFullPath($testsRoot).TrimEnd('\') + '\'
  $resolvedTemp = [System.IO.Path]::GetFullPath($tempRoot)
  if ($resolvedTemp.StartsWith($resolvedTests, [StringComparison]::OrdinalIgnoreCase)) {
    Remove-Item -LiteralPath $resolvedTemp -Recurse -Force -ErrorAction SilentlyContinue
  }
}
