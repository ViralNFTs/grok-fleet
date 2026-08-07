#Requires -Version 5.1
param(
  [Parameter(Mandatory = $false)]
  [string]$WaveId,
  [int]$IntervalSec = 20
)
$ErrorActionPreference = "Continue"
$wavesRoot = Join-Path $env:USERPROFILE ".grok\fleet\waves"
if (-not $WaveId) {
  $WaveId = (Get-ChildItem $wavesRoot -Directory | Sort-Object LastWriteTime -Descending | Select-Object -First 1).Name
}
$root = Join-Path $wavesRoot $WaveId
$manifestPath = Join-Path $root "manifest.json"
if (-not (Test-Path $manifestPath)) { throw "No manifest at $manifestPath" }
$m = Get-Content $manifestPath -Raw | ConvertFrom-Json
Write-Output ("WAVE_MONITOR start wave=" + $WaveId + " interval=" + $IntervalSec)

function Get-ParentStatus($p) {
  $outDir = $p.out
  $wrapperAlive = $false
  try { $wrapperAlive = [bool](Get-Process -Id ([int]$p.pid) -ErrorAction Stop) } catch { $wrapperAlive = $false }
  $stdout = Join-Path $outDir "stdout.log"
  $stderr = Join-Path $outDir "stderr.log"
  $result = Join-Path $outDir "RESULT.md"
  $exitf = Join-Path $outDir "exitcode.txt"
  $slen = if (Test-Path $stdout) { (Get-Item $stdout).Length } else { 0 }
  $elen = if (Test-Path $stderr) { (Get-Item $stderr).Length } else { 0 }
  $hasResult = Test-Path $result
  $exit = if (Test-Path $exitf) { (Get-Content $exitf -Raw).Trim() } else { "" }
  # count grok children roughly via recent processes is hard; report files instead
  return [pscustomobject]@{
    id = $p.id
    wrapper_alive = $wrapperAlive
    stdout_bytes = $slen
    stderr_bytes = $elen
    has_result = $hasResult
    exit = $exit
  }
}

$done = $false
while (-not $done) {
  $rows = @()
  $allDone = $true
  foreach ($p in $m.parents) {
    $st = Get-ParentStatus $p
    $rows += $st
    if (-not $st.has_result) { $allDone = $false }
    $line = "PARENT id=$($st.id) alive=$($st.wrapper_alive) result=$($st.has_result) stdout=$($st.stdout_bytes) stderr=$($st.stderr_bytes) exit=$($st.exit)"
    Write-Output $line
  }
  $hub = Join-Path $root "events.jsonl"
  if (Test-Path $hub) {
    $tail = Get-Content $hub -Tail 5 -ErrorAction SilentlyContinue
    foreach ($t in $tail) { Write-Output ("EVENT " + $t) }
  }
  if ($allDone) {
    Write-Output "WAVE_COMPLETE all parents have RESULT.md"
    $done = $true
    break
  }
  Write-Output ("WAVE_TICK waiting..." + (Get-Date).ToString("o"))
  Start-Sleep -Seconds $IntervalSec
}
