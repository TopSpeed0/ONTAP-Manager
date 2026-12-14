---
name: ontap-cluster-info
description: 'Gather and display NetApp ONTAP cluster information. Use when: cluster health check, show cluster status, list volumes, list aggregates, list LIFs, list SVMs, cluster inventory, node status, disk info, network info, show ports, show interfaces, SAS diagnostics, shelf health, disk paths, single-path disks, broken disks, storage errors, list files in a volume, browse directories, list directory contents, what is in this volume or share, find a file in a volume, list qtrees, volume explore, file-directory show, Read-NcDirectory, REST files endpoint. Quick reconnaissance of cluster state.'
argument-hint: 'Specify what info to gather (e.g., volumes, LIFs, aggregates, SVMs)'
---

# ONTAP Cluster Information Gathering

## When to Use
- Quick health check or status overview of a cluster
- Listing volumes, LIFs, aggregates, SVMs, or nodes
- Checking disk, network, or port information
- Any "show me" or "list" request about the cluster

## Key Concepts (from ONTAP 9 docs)
- **Cluster** = 1-24 nodes (12 for SAN) organized in HA pairs
- **HA pair**: two nodes with automatic takeover/giveback for fault tolerance
- **Aggregate (Local Tier)**: pool of disks assigned to a node; hosts FlexVol/FlexGroup volumes
- **SVM**: virtual server that owns volumes and LIFs; serves data to clients
- **LIF**: logical network endpoint (IP + port) that can migrate between nodes
- Storage hierarchy: Cluster → Nodes → Aggregates → Volumes → LUNs/Files
- Protocols: NFS, SMB/CIFS, iSCSI, FC, NVMe, S3
- For detailed reference, see [ONTAP 9 Cluster Reference](./references/cluster-ontap-reference.md)
- **Listing files or browsing directories inside a volume** — read
  [Browse files and directories](./references/ontap-browse-files-and-directories.md) first.
  There is no `ls` at admin privilege: `vserver security file-directory show -path /<junction>/*`
  walks the **whole subtree** at every depth, and the only true single-level listing is the REST
  endpoint `GET /api/storage/volumes/{uuid}/files/{path}`. The reference also flags that
  `volume explore` is **not** confirmed read-only, and names three `Get-Nc*` cmdlets in common
  circulation that do not exist.

## Procedure

### Step 0 — Identify Target Cluster
Ask the user which cluster to query if not specified:
- **<cluster-name>** → prefer native `Get-Nc*` cmdlets; fall back to `<cluster-ssh>` or `Get-<Prefix>Csv`
- **<cluster-name>** → use `<cluster-ssh>`

### Common Queries

#### Cluster & Node Info
```powershell
# Cluster identity — preferred: Get-NcCluster
Get-NcCluster
<cluster-ssh> -Command "cluster show"

# Node details — preferred: Get-NcNode (fallback below if unavailable)
Get-NcNode
Get-<Prefix>Csv -Command "node show -fields node,model,serial-number,uptime,health"

# Cluster health
<cluster-ssh> -Command "system health status show"
```

#### Volume Information
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcVol
Get-<Prefix>Csv -Command "vol show -fields vserver,volume,size,used,percent-used,aggregate,state,type"
```

#### Aggregate Information
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcAggr
Get-<Prefix>Csv -Command "aggr show -fields aggregate,size,usedsize,availsize,node,state"
```

#### SVM (Vserver) Information
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcVserver
Get-<Prefix>Csv -Command "vserver show -fields vserver,type,state,allowed-protocols,admin-state"
```

#### Network Interfaces (LIFs)
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcNetInterface
Get-<Prefix>Csv -Command "net int show -fields vserver,lif,role,curr-node,curr-port,address,status-oper"
```

#### Network Ports
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcNetPort
Get-<Prefix>Csv -Command "net port show -fields node,port,link,speed,mtu,health-status"
```

#### Disk Information
```powershell
# Preferred — native cmdlet
Get-NcDisk
# Fallback — only if Get-NcDisk is unavailable
<cluster-ssh> -Command "disk show -fields disk,type,container-type,position,owner"
```

#### SnapMirror Relationships
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcSnapmirror
Get-<Prefix>Csv -Command "snapmirror show -fields source-path,destination-path,state,status,healthy,schedule"
```

#### Snapshot Policies
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcSnapshotPolicy
Get-<Prefix>Csv -Command "snapshot policy show -fields policy,enabled,schedule,count"
```

#### Export Policies & Rules
```powershell
# Preferred — native cmdlets (fallback: CSV wrapper if unavailable)
Get-NcExportPolicy
Get-NcExportRule
Get-<Prefix>Csv -Command "export-policy show -fields vserver,policy"
Get-<Prefix>Csv -Command "export-policy rule show -fields vserver,policyname,clientmatch,protocol,rorule,rwrule"
```

#### LUN Information
```powershell
# Preferred — native cmdlet (fallback: CSV wrapper if unavailable)
Get-NcLun
Get-<Prefix>Csv -Command "lun show -fields vserver,path,size,mapped,serial-number"
```

## SAS / Disk / Shelf Diagnostics

Use `Get-SasDiag` for comprehensive SAS connectivity diagnostics on any cluster.
Script location: `scripts/disk/sas-diag.ps1`.

```powershell
# Dot-source to load the function (self-contained — loads Load-Config.ps1 internally)
. .\scripts\disk\sas-diag.ps1

# Run on any cluster by alias (console output only)
Get-SasDiag <alias>
Get-SasDiag <alias> -Shelf 2

# Best: export structured JSON (parsed ONTAP fields → proper objects)
Get-SasDiag <alias> -Json          # → <alias>_SAS_diag.json
Get-SasDiag <alias> -Json -Shelf 1  # → <alias>_SAS_diag.json

# Raw text CSV export (legacy)
Get-SasDiag <alias> -Export        # → <alias>_SAS_diag.csv
```

**Prefer `-Json`** — it re-runs each `-fields` command with ONTAP CSV separator and parses into structured objects (proper column names and rows). Non-`-fields` commands store cleaned text lines. The JSON file has: `Cluster`, `Timestamp`, and `Checks` (keyed by step number + name).

### What it checks (11 steps)
1. Storage disk paths (all disks)
2. SAS port status per node
3. Shelf IOM module health
4. Single-path disks
5. Broken / failed disks
6. EMS events — SAS / shelf / IOM errors (last 7d)
7. Active system health alerts
8. SAS error counters
9. Disk path detail (specific shelf or all)
10. Node HW / subsystem status
11. Shelf port detail

### Supported clusters
Any cluster defined in `config.json`. The function resolves by `cluster` and uses `FallbackIP` if set.

The function verifies SSH connectivity before running. No ZAPI / profile dependency.

## Cluster Connectivity Testing

Use `Test-NetappROUser.ps1` to verify ONTAP credentials across all clusters.
Script location: `scripts/testing/Test-NetappROUser.ps1`.

```powershell
# Test default read-only user (ONTAP_ROUser from config.json)
.\scripts\testing\Test-NetappROUser.ps1

# Test a specific user
.\scripts\testing\Test-NetappROUser.ps1 -UserName admin
```

Connects via `Connect-NcController` (ZAPI) to each cluster in `$ONTAP_Clusters`. Auto-loads password from `credentials/<UserName>.cred` if present, otherwise prompts interactively. Outputs a table: Cluster, Status (OK/FAILED), Version, Name.

## Tips
- Prefer native `Get-Nc*` cmdlets (e.g. `Get-NcVol`, `Get-NcVserver`, `Get-NcAggr`) for structured objects; use `Get-<Prefix>Csv` only as a fallback when no cmdlet exists
- Pipe results to `| ft` (Format-Table) for clean console display
- Pipe to `| Where-Object { $_.vserver -eq "svm_name" }` to filter by SVM
- Pipe to `| Export-Csv -Path "output.csv"` to save results
