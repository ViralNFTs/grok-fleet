#Requires -Version 5.1

function Get-FleetGitSnapshot {
  param([Parameter(Mandatory = $true)][string]$Cwd)

  # git writes diagnostics to stderr; with $ErrorActionPreference Stop that can terminate.
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  try {
  $rootOutput = @(& git -C $Cwd rev-parse --show-toplevel 2>$null)
  if ($LASTEXITCODE -ne 0 -or $rootOutput.Count -eq 0) {
    return [ordered]@{
      available = $false
      root = ""
      head = ""
      branch = ""
      operations = @()
      entries = [ordered]@{}
    }
  }

  $root = ([string]$rootOutput[0]).Trim()
  $headOutput = @(& git -C $root rev-parse HEAD 2>$null)
  $head = if ($LASTEXITCODE -eq 0 -and $headOutput.Count -gt 0) { ([string]$headOutput[0]).Trim() } else { "" }
  $branchOutput = @(& git -C $root branch --show-current 2>$null)
  $branch = if ($LASTEXITCODE -eq 0 -and $branchOutput.Count -gt 0) { ([string]$branchOutput[0]).Trim() } else { "" }
  $operations = [System.Collections.Generic.List[string]]::new()
  foreach ($marker in @("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply")) {
    $markerOutput = @(& git -C $root rev-parse --git-path $marker 2>$null)
    if ($LASTEXITCODE -eq 0 -and $markerOutput.Count -gt 0 -and (Test-Path -LiteralPath ([string]$markerOutput[0]))) {
      $operations.Add($marker)
    }
  }

  $paths = @(
    @(& git -C $root -c core.quotepath=false diff --name-only --no-renames HEAD 2>$null) +
    @(& git -C $root -c core.quotepath=false ls-files --others --exclude-standard 2>$null) |
    ForEach-Object { ([string]$_).Trim() } |
    Where-Object { $_ } |
    Sort-Object -Unique
  )

  $entries = [ordered]@{}
  foreach ($relativePath in $paths) {
    $hashOutput = @(& git -C $root hash-object -- $relativePath 2>$null)
    $state = if ($LASTEXITCODE -eq 0 -and $hashOutput.Count -gt 0) {
      ([string]$hashOutput[0]).Trim()
    } else {
      "<missing>"
    }
    $entries[$relativePath] = $state
  }

  return [ordered]@{
    available = $true
    root = $root
    head = $head
    branch = $branch
    operations = @($operations.ToArray())
    entries = $entries
  }
  } finally {
    $ErrorActionPreference = $prevEap
  }
}

function Get-FleetSnapshotEntries {
  param($Snapshot)

  $map = @{}
  if ($null -eq $Snapshot) { return $map }
  $entriesValue = if ($Snapshot -is [System.Collections.IDictionary]) {
    if ($Snapshot.Contains("entries")) { $Snapshot["entries"] } else { $null }
  } else {
    $entries = $Snapshot.PSObject.Properties["entries"]
    if ($null -ne $entries) { $entries.Value } else { $null }
  }
  if ($null -eq $entriesValue) { return $map }

  if ($entriesValue -is [System.Collections.IDictionary]) {
    foreach ($key in $entriesValue.Keys) {
      $map[[string]$key] = [string]$entriesValue[$key]
    }
  } else {
    foreach ($property in $entriesValue.PSObject.Properties) {
      $map[[string]$property.Name] = [string]$property.Value
    }
  }
  return $map
}

function Get-FleetSnapshotValue {
  param(
    $Snapshot,
    [string]$Name,
    $Default = $null
  )
  if ($null -eq $Snapshot) { return $Default }
  if ($Snapshot -is [System.Collections.IDictionary]) {
    if ($Snapshot.Contains($Name)) { return $Snapshot[$Name] }
    return $Default
  }
  $property = $Snapshot.PSObject.Properties[$Name]
  if ($null -ne $property -and $null -ne $property.Value) { return $property.Value }
  return $Default
}

function Compare-FleetGitSnapshot {
  param(
    $Before,
    $After
  )

  $beforeAvailable = [bool](Get-FleetSnapshotValue $Before "available" $false)
  $afterAvailable = [bool](Get-FleetSnapshotValue $After "available" $false)
  if (-not $beforeAvailable -or -not $afterAvailable) {
    return [ordered]@{
      available = $false
      head_changed = $false
      branch_changed = $false
      operation_changed = $false
      root_changed = $false
      changed_files = @()
    }
  }

  $beforeMap = Get-FleetSnapshotEntries $Before
  $afterMap = Get-FleetSnapshotEntries $After
  $paths = @($beforeMap.Keys + $afterMap.Keys | Sort-Object -Unique)
  $changed = [System.Collections.Generic.List[string]]::new()
  foreach ($path in $paths) {
    $beforeState = if ($beforeMap.ContainsKey($path)) { [string]$beforeMap[$path] } else { "<clean>" }
    $afterState = if ($afterMap.ContainsKey($path)) { [string]$afterMap[$path] } else { "<clean>" }
    if ($beforeState -ne $afterState) { $changed.Add([string]$path) }
  }

  return [ordered]@{
    available = $true
    head_changed = ([string](Get-FleetSnapshotValue $Before "head" "") -ne [string](Get-FleetSnapshotValue $After "head" ""))
    branch_changed = ([string](Get-FleetSnapshotValue $Before "branch" "") -ne [string](Get-FleetSnapshotValue $After "branch" ""))
    operation_changed = ((@((Get-FleetSnapshotValue $Before "operations" @())) -join "|") -ne (@((Get-FleetSnapshotValue $After "operations" @())) -join "|"))
    root_changed = ([string](Get-FleetSnapshotValue $Before "root" "") -ne [string](Get-FleetSnapshotValue $After "root" ""))
    changed_files = @($changed.ToArray())
  }
}
