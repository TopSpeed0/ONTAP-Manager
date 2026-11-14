#Requires -Version 7
<#
.SYNOPSIS
    Append one report line to the current upgrade-watcher timeline (used by watcher agents).

.EXAMPLE
    ./Add-WatcherUpdate.ps1 -Source 'clusterA' -Text "clusterA 22:35 - node-02 taken over`nprogress 00:12 of ~01:32"
    Start the first line with the warning sign to make the dashboard card red.
#>
param(
    [Parameter(Mandatory)][string]$Source,
    [Parameter(Mandatory)][string]$Text,
    [string]$RunDir
)
$here = $PSScriptRoot
if (-not $RunDir) { $RunDir = (Get-Content (Join-Path $here 'runs\current.txt') -Raw).Trim() }
$row = [ordered]@{ ts = (Get-Date -Format 'HH:mm'); source = $Source; text = $Text }
Add-Content -LiteralPath (Join-Path $RunDir 'updates.jsonl') -Value ($row | ConvertTo-Json -Compress) -Encoding utf8
