#Requires -Version 5.1
<#
  Durable single-parent runner.
  Always writes exitcode + heartbeat. Uses --prompt-file (no Start-Process argv mangling).
#>
param(
  [Parameter(Mandatory = $true)][string]$OutDir,
  [Parameter(Mandatory = $true)][string]$Cwd,
  [string]$Grok = "",
  [switch]$Yolo
)
$ErrorActionPreference = "Continue"
if (-not $Grok) { $Grok = (Get-Command grok).Source }

$bootPath = Join-Path $OutDir "BOOT.txt"
$instrPath = Join-Path $OutDir "INSTRUCTIONS.md"
$stdout = Join-Path $OutDir "stdout.log"
$stderr = Join-Path $OutDir "stderr.log"
$exitPath = Join-Path $OutDir "exitcode.txt"
$hbPath = Join-Path $OutDir "heartbeat.json"
$startedPath = Join-Path $OutDir "STARTED.md"

function Write-Hb([string]$phase) {
  $o = @{
    ts = (Get-Date).ToUniversalTime().ToString("o")
    phase = $phase
    pid = $PID
  } | ConvertTo-Json -Compress
  [System.IO.File]::WriteAllText($hbPath, $o)
}

try {
  Set-Location -LiteralPath $Cwd
  # Ensure real node/npm on PATH for child agents (WMI Create lacks interactive fnm PATH).
  # Never leave resolution to C:\Windows\System32\npm (0-byte OpenWith stub).
  $fnmRoot = Join-Path $env:LOCALAPPDATA "fnm_multishells"
  if (Test-Path $fnmRoot) {
    $nb = Get-ChildItem $fnmRoot -Directory -EA SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Where-Object { Test-Path (Join-Path $_.FullName "node.exe") } |
      Select-Object -First 1 -ExpandProperty FullName
    if ($nb) { $env:PATH = "$nb;$env:PATH" }
  }
  [System.IO.File]::WriteAllText($startedPath, "started $(Get-Date -Format o) pid=$PID")
  Write-Hb "starting"

  if (-not (Test-Path -LiteralPath $bootPath)) { throw "Missing BOOT.txt" }

  # Heartbeat job while grok runs
  $hbJob = Start-Job -ScriptBlock {
    param($path)
    while ($true) {
      $o = @{ ts = (Get-Date).ToUniversalTime().ToString("o"); phase = "running" } | ConvertTo-Json -Compress
      [System.IO.File]::WriteAllText($path, $o)
      Start-Sleep -Seconds 15
    }
  } -ArgumentList $hbPath

  $argList = [System.Collections.Generic.List[string]]::new()
  $argList.Add("--prompt-file")
  $argList.Add($bootPath)
  $argList.Add("--cwd")
  $argList.Add($Cwd)
  $argList.Add("--output-format")
  $argList.Add("plain")
  $argList.Add("--no-auto-update")
  if ($Yolo) { $argList.Add("--yolo") }

  # ProcessStartInfo with separate argv entries (no re-parse)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Grok
  $psi.WorkingDirectory = $Cwd
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  # PS 5.1: Arguments as escaped string
  function Esc([string]$s) {
    if ($null -eq $s) { return '""' }
    if ($s -notmatch '[\s"]') { return $s }
    return '"' + ($s.Replace('"', '\"')) + '"'
  }
  $psi.Arguments = (($argList | ForEach-Object { Esc $_ }) -join ' ')

  $proc = New-Object System.Diagnostics.Process
  $proc.StartInfo = $psi
  [void]$proc.Start()
  Write-Hb "grok_pid_$($proc.Id)"

  # Async drain so buffers never fill and deadlock
  $outBuilder = New-Object System.Text.StringBuilder
  $errBuilder = New-Object System.Text.StringBuilder
  $outHandler = {
    if (-not [string]::IsNullOrEmpty($EventArgs.Data)) {
      [void]$Event.MessageData.AppendLine($EventArgs.Data)
      Add-Content -LiteralPath $Event.MessageData2 -Value $EventArgs.Data -ErrorAction SilentlyContinue
    }
  }
  # simpler: ReadToEnd after Wait - for long runs use async events
  $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
  $stderrTask = $proc.StandardError.ReadToEndAsync()
  $proc.WaitForExit()
  $outText = $stdoutTask.Result
  $errText = $stderrTask.Result
  if ($outText) { [System.IO.File]::WriteAllText($stdout, $outText) }
  if ($errText) { [System.IO.File]::WriteAllText($stderr, $errText) }

  $code = $proc.ExitCode
  [System.IO.File]::WriteAllText($exitPath, "$code")
  Write-Hb "exited_$code"
}
catch {
  [System.IO.File]::WriteAllText($exitPath, "ERR:$($_.Exception.Message)")
  Add-Content -LiteralPath $stderr -Value $_.ToString()
  Write-Hb "error"
}
finally {
  if ($hbJob) { Stop-Job $hbJob -ErrorAction SilentlyContinue; Remove-Job $hbJob -Force -ErrorAction SilentlyContinue }
  Write-Hb "wrapper_done"
}
