#Requires -Version 7
<#
.SYNOPSIS
    One read-only poll of every cluster in an upgrade-watcher run. Writes raw CLI output to JSON.

.DESCRIPTION
    Called in a loop by app.py. Reads <run>\config.json (written by Start-UpgradeWatcher.ps1),
    runs only show/sysstat commands through the workspace <cluster>-ssh functions, and writes
    one JSON document that app.py parses. Nothing here changes cluster state.

.PARAMETER WatcherConfig
    Path to the run's config.json.

.PARAMETER WatcherOut
    Path of the JSON file to write.

.NOTES
    Variable names are prefixed on purpose: profile1.ps1 / Load-Config.ps1 are dot-sourced into this
    scope and use their own $Config, so a parameter called -Config breaks cluster-function generation.
#>
param(
    [Parameter(Mandatory)][string]$WatcherConfig,
    [Parameter(Mandatory)][string]$WatcherOut
)

$ErrorActionPreference = 'Continue'
$wCfg = Get-Content -LiteralPath $WatcherConfig -Raw | ConvertFrom-Json
Set-Location $wCfg.workspace
. .\profile1.ps1 *>$null
$cfg = $wCfg

function Invoke-Show([string]$Cluster, [string]$Command) {
    try { (& "$Cluster-ssh" -Command $Command 2>&1) -join "`n" }
    catch { "ERR: $($_.Exception.Message)" }
}

$res = [ordered]@{}
foreach ($c in $cfg.clusters) {
    $name = $c.name

    $res["$name|upgrade"] = Invoke-Show $name ('set -rows 0; cluster image show-update-progress; cluster image show; ' +
        'storage failover show -fields possible,state-description; vserver services ndmp status -fields data-state,data-bytes-processed')

    $res["$name|health"] = Invoke-Show $name ('set -rows 0 -showseparator ~; system health status show; ' +
        'system health alert show -fields node,alert-id,perceived-severity; system node show -fields node,health,uptime; ' +
        'system node environment sensors show -fields node,name,type,state,value,units; ' +
        'set -privilege advanced -confirmations off; cluster ring show -fields node,unitname,online; ' +
        'vserver show -type data -fields vserver,subtype,operational-state; ' +
        'network interface show -role data -fields vserver,lif,data-protocol,status-admin,status-oper; ' +
        'vserver nfs show -fields vserver,access; vserver cifs show -fields vserver,status-admin; ' +
        'vserver iscsi show -fields vserver,status-admin')

    foreach ($n in $c.nodes) {
        $res["$name|util|$n"] = Invoke-Show $name ("node run -node $n -command sysstat -x -c 1 1; " +
            "set -privilege advanced -confirmations off; statistics show-periodic -object node -instance $n -iterations 1 -interval 1")
    }
}

# Optional: node utilisation / performance capacity from Active IQ Unified Manager.
$um = [ordered]@{}
if ($cfg.umScript -and (Test-Path -LiteralPath $cfg.umScript)) {
    try {
        $names = @($cfg.clusters | ForEach-Object { $_.name.ToLower() })
        foreach ($n in (& $cfg.umScript get datacenter/cluster/nodes -All 6>$null)) {
            if ($names -notcontains "$($n.cluster.name)".ToLower()) { continue }
            $m = & $cfg.umScript get ($n._links.self.href + '/metrics') -Query 'interval=1h' 6>$null
            $s = $m.samples | Select-Object -First 1
            if ($s) { $um[$n.name] = [ordered]@{ util = $s.utilization_percent; pcap = $s.performance_capacity.used_percent; ts = "$($s.timestamp)" } }
        }
    } catch { $um['_error'] = $_.Exception.Message }
}
$res['um'] = $um
$res['polled'] = (Get-Date -Format 'HH:mm:ss')
$res | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $WatcherOut -Encoding utf8
