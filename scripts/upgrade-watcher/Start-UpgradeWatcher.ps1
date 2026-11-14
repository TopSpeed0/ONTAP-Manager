#Requires -Version 7
<#
.SYNOPSIS
    Start a read-only upgrade watch (dashboard + run folder) for one or more ONTAP clusters.

.DESCRIPTION
    For each cluster: checks the <cluster>-ssh function exists, discovers the nodes, the current
    version and the image repository, and resolves the target version. Then writes a run folder
    (scripts/upgrade-watcher/runs/<stamp>/config.json) and starts app.py in the background.

    The dashboard only runs show/sysstat commands. It never starts, pauses, resumes or cancels an
    update, and never takes over or gives back. Every upgrade step stays with the administrator.

.PARAMETER Clusters
    Comma-separated cluster names as known to the workspace (config.json), e.g. "clusterA,clusterB".

.PARAMETER Target
    Optional. One version for all clusters ("9.16.1P16HF2"), or per cluster
    ("clusterA=9.16.1P16HF2,clusterB=9.14.1P18HF1"). When omitted, the newest image in each
    cluster's repository that differs from the running version is used.

.PARAMETER UmScript
    Optional path to an Active IQ Unified Manager REST driver that supports
    `get <path> -All` and `get <path> -Query <q>` (adds node utilisation / performance capacity).
    Defaults to $env:UPGRADE_WATCHER_UM_SCRIPT when set.

.EXAMPLE
    ./Start-UpgradeWatcher.ps1 -Clusters "clusterA,clusterB"

.EXAMPLE
    ./Start-UpgradeWatcher.ps1 -Clusters "clusterA" -Target "9.16.1P16HF2" -Port 5056 -Title "Weekend NDU"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Clusters,
    [string]$Target,
    [int]$Port = 5055,
    [int]$PollSeconds = 20,
    [string]$Title,
    [string]$RunName,
    [string]$UmScript = $env:UPGRADE_WATCHER_UM_SCRIPT
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$workspace = (Resolve-Path (Join-Path $here '..\..')).Path
Set-Location $workspace
. .\profile1.ps1 *>$null

function ConvertTo-OntapVersionKey([string]$v) {
    # 9.16.1P16HF2 -> comparable "009.016.001.016.002"; 9.16.1 -> P/HF = 0
    if ($v -notmatch '^(\d+)\.(\d+)\.(\d+)(?:P(\d+))?(?:[A-Z]+(\d+))?') { return $null }
    '{0:D3}.{1:D3}.{2:D3}.{3:D3}.{4:D3}' -f [int]$Matches[1], [int]$Matches[2], [int]$Matches[3],
        [int]("0$($Matches[4])"), [int]("0$($Matches[5])")
}

function Invoke-Show([string]$Cluster, [string]$Command) {
    (& "$Cluster-ssh" -Command $Command 2>&1) | ForEach-Object { "$_" }
}

# Target map
$targetMap = @{}
$targetAll = $null
if ($Target) {
    if ($Target -match '=') {
        foreach ($pair in $Target.Split(',')) { $k, $v = $pair.Split('=', 2); $targetMap[$k.Trim()] = $v.Trim() }
    } else { $targetAll = $Target.Trim() }
}

$clusterList = @($Clusters.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$out = @()
foreach ($c in $clusterList) {
    if (-not (Get-Command "$c-ssh" -ErrorAction SilentlyContinue)) {
        throw "No '$c-ssh' function. Check the cluster name against config.json (Get-OntapTargetClusters)."
    }
    $show = Invoke-Show $c 'set -rows 0; cluster image show; cluster image package show-repository'
    $nodes = @(); $current = @{}; $repo = @()
    foreach ($line in $show) {
        # Node rows: "<node>  <version>  <install date time>"
        if ($line -match '^(\S+)\s+(\d+\.\d+\.\d+\S*)\s+\d+/\d+/\d{4}') { $nodes += $Matches[1]; $current[$Matches[1]] = $Matches[2] }
    }
    # Repository rows are "<version>  <build date time>" with no node name in front.
    foreach ($line in $show) { if ($line -match '^\s*(\d+\.\d+\.\d+\S*)\s+\d+/\d+/\d{4}') { $repo += $Matches[1] } }
    $nodes = @($nodes | Where-Object { $_ -notmatch '^\d+\.\d+' } | Select-Object -Unique)
    if (-not $nodes) { throw "Could not read the node list of '$c' (cluster image show)." }

    $tgt = if ($targetMap[$c]) { $targetMap[$c] } elseif ($targetAll) { $targetAll } else {
        $runKey = @($current.Values | ForEach-Object { ConvertTo-OntapVersionKey $_ } | Sort-Object -Descending)[0]
        $cand = @($repo | Where-Object { (ConvertTo-OntapVersionKey $_) -gt $runKey } | Sort-Object { ConvertTo-OntapVersionKey $_ } -Descending)
        if (-not $cand) { throw "No image newer than the running version in '$c' repository. Load it (cluster image package get) or pass -Target." }
        $cand[0]
    }
    if ($repo -notcontains $tgt -and @($current.Values) -notcontains $tgt) {
        Write-Warning "$c : target $tgt is not in the image repository yet."
    }
    $out += [ordered]@{ name = $c; target = $tgt; nodes = $nodes; current = $current; repository = $repo }
}

# Flask present?
python -c "import flask" 2>$null
if ($LASTEXITCODE -ne 0) { throw "Python Flask is missing. Install it: python -m pip install flask" }

# Port free?
try { $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port); $l.Start(); $l.Stop() }
catch { throw "Port $Port is in use (another watcher running?). Stop it with Stop-UpgradeWatcher.ps1 or pass -Port." }

$stamp = if ($RunName) { $RunName } else { Get-Date -Format 'yyyyMMdd-HHmm' }
$runDir = Join-Path $here "runs\$stamp"
New-Item -ItemType Directory -Force $runDir | Out-Null
if (-not $Title) { $Title = "ONTAP upgrade watch - $(Get-Date -Format 'dd-MMM HH:mm')" }

[ordered]@{
    workspace   = $workspace
    title       = $Title
    started     = (Get-Date).ToString('s')
    pollSeconds = $PollSeconds
    port        = $Port
    umScript    = $UmScript
    clusters    = $out
} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $runDir 'config.json') -Encoding utf8
if (-not (Test-Path (Join-Path $runDir 'updates.jsonl'))) { New-Item -ItemType File (Join-Path $runDir 'updates.jsonl') | Out-Null }

$p = Start-Process python -ArgumentList @("`"$here\app.py`"", '--run', "`"$runDir`"", '--port', $Port) `
    -WindowStyle Hidden -PassThru -RedirectStandardError (Join-Path $runDir 'app.err.log') -RedirectStandardOutput (Join-Path $runDir 'app.out.log')
$p.Id | Set-Content (Join-Path $runDir 'pid.txt')
$runDir | Set-Content (Join-Path $here 'runs\current.txt')

[pscustomobject]@{
    Url      = "http://localhost:$Port"
    RunDir   = $runDir
    Log      = (Join-Path $runDir 'updates.jsonl')
    Pid      = $p.Id
    Clusters = ($out | ForEach-Object { "$($_.name): $(($_.current.Values | Select-Object -Unique) -join '/') -> $($_.target) ($($_.nodes -join ', '))" }) -join '; '
}
