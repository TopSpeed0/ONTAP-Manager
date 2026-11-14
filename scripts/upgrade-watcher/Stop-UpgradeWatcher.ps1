#Requires -Version 7
<#
.SYNOPSIS
    Stop an upgrade-watcher dashboard (the latest run by default). The run folder is kept.
#>
param([string]$RunDir)

$here = $PSScriptRoot
if (-not $RunDir) {
    $cur = Join-Path $here 'runs\current.txt'
    if (-not (Test-Path $cur)) { Write-Host 'No current watcher run.'; return }
    $RunDir = (Get-Content $cur -Raw).Trim()
}
$pidFile = Join-Path $RunDir 'pid.txt'
if (-not (Test-Path $pidFile)) { Write-Host "No pid.txt in $RunDir"; return }
$procId = [int](Get-Content $pidFile -Raw)
$proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
if ($proc -and $proc.ProcessName -match 'python') {
    Stop-Process -Id $procId
    Write-Host "Stopped watcher dashboard (pid $procId). Run folder kept: $RunDir"
} else {
    Write-Host "Watcher pid $procId is not running."
}
Remove-Item $pidFile -ErrorAction SilentlyContinue
