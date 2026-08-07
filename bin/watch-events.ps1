#Requires -Version 5.1
<#
.SYNOPSIS
  Robust fleet event tailer for Grok monitor tool.
  Survives file delete/recreate (common when re-initing a project).
  Each new JSONL line is printed to stdout (one wake event per line).
#>
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$EventsPath,

  [int]$PollMs = 500
)

$ErrorActionPreference = "Continue"
$dir = Split-Path -Parent $EventsPath
$file = Split-Path -Leaf $EventsPath

if (-not (Test-Path -LiteralPath $dir)) {
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
}
if (-not (Test-Path -LiteralPath $EventsPath)) {
  New-Item -ItemType File -Force -Path $EventsPath | Out-Null
}

$offset = 0
try {
  $offset = (Get-Item -LiteralPath $EventsPath).Length
} catch {
  $offset = 0
}

# Emit a ready marker so the orchestrator knows the watch is live
Write-Output ("{0}" -f (@{ type = "fleet.watch_ready"; path = $EventsPath; ts = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json -Compress))

while ($true) {
  try {
    if (-not (Test-Path -LiteralPath $EventsPath)) {
      Start-Sleep -Milliseconds $PollMs
      if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
      }
      if (-not (Test-Path -LiteralPath $EventsPath)) {
        New-Item -ItemType File -Force -Path $EventsPath | Out-Null
      }
      $offset = 0
      continue
    }

    $len = (Get-Item -LiteralPath $EventsPath).Length
    if ($len -lt $offset) {
      # truncated / recreated
      $offset = 0
    }
    if ($len -gt $offset) {
      $fs = [System.IO.File]::Open($EventsPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
      try {
        $fs.Seek($offset, [System.IO.SeekOrigin]::Begin) | Out-Null
        $reader = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true, 4096, $true)
        try {
          while ($null -ne ($line = $reader.ReadLine())) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
              Write-Output $line
            }
          }
          $offset = $fs.Position
        } finally {
          $reader.Dispose()
        }
      } finally {
        $fs.Dispose()
      }
    }
  } catch {
    # keep watching
  }
  Start-Sleep -Milliseconds $PollMs
}
