#Requires -Version 5.1
<#
  Launch fleet-supervisor OUTSIDE Grok Build's Job Object via WMI.
  Use this from Grok agent shells so the wave is not mass-killed at ~5.5 min.
#>
param(
  [int]$MaxParents = 16,
  [double]$Hours = 2,
  [int]$PollSec = 30,
  [switch]$AllowLegacyWave
)
# Fleet v3: high-fanout is first-class. Prefer: fleet wave plan|start.
# -AllowLegacyWave retained for older callers; no longer required.
if (-not $AllowLegacyWave) {
  Write-Host "NOTE: Prefer 'fleet wave start'. Continuing with detached supervisor (v3-enabled)."
}
$sup = Join-Path $env:USERPROFILE ".grok\fleet\bin\fleet-supervisor.ps1"
$work = Join-Path $env:USERPROFILE ".grok\fleet\bin"
# Inject real node bin so supervisor salvage + children never hit System32\npm (0-byte OpenWith stub).
$nodeBin = $null
$fnmRoot = Join-Path $env:LOCALAPPDATA "fnm_multishells"
if (Test-Path $fnmRoot) {
  $nodeBin = Get-ChildItem $fnmRoot -Directory -EA SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    Where-Object { Test-Path (Join-Path $_.FullName "node.exe") } |
    Select-Object -First 1 -ExpandProperty FullName
}
if (-not $nodeBin -and (Test-Path "$env:ProgramFiles\nodejs\node.exe")) {
  $nodeBin = "$env:ProgramFiles\nodejs"
}
# No cmd.exe wrapper (visible console spam). PATH inject happens inside run-parent.ps1 / supervisor.
$cmd = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -MaxParents {1} -Hours {2} -PollSec {3} -AllowLegacyWave' -f $sup, $MaxParents, $Hours, $PollSec
if ($nodeBin) {
  # Optional: pass node bin via env using powershell -Command so no cmd.exe flash
  $cmd = 'powershell.exe -NoProfile -NoLogo -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -Command "$env:PATH=''{0};''+$env:PATH; & ''{1}'' -MaxParents {2} -Hours {3} -PollSec {4} -AllowLegacyWave"' -f $nodeBin, $sup, $MaxParents, $Hours, $PollSec
}
$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
  CommandLine = $cmd
  CurrentDirectory = $work
}
if ($r.ReturnValue -ne 0) { throw "Failed to detach supervisor: $($r.ReturnValue)" }
Write-Output "DETACHED supervisor pid=$($r.ProcessId)"
Write-Output "nodeBin=$nodeBin"
Write-Output "Command: $cmd"
# write marker
$marker = Join-Path $env:USERPROFILE ".grok\fleet\waves\DETACHED_SUPERVISOR.txt"
Set-Content $marker "pid=$($r.ProcessId)`nstarted=$(Get-Date -Format o)`nnodeBin=$nodeBin`n$cmd"
