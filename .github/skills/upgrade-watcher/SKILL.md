---
name: upgrade-watcher
description: 'Read-only watch of ONTAP nondisruptive upgrades (NDU) on one or more clusters: a local dashboard with a 0-100% gauge per cluster, a Health tab (hardware, temperature, cluster ring, NFS/CIFS/iSCSI/S3, CPU/node/disk/network/NVRAM utilisation) and a timeline fed by one read-only watcher agent per cluster. Use when: "-StartWatcher", watch the upgrade, monitor cluster image update, upgrade dashboard, NDU progress, takeover/giveback watch, upgrade night.'
argument-hint: '-StartWatcher <cluster1>,<cluster2>,... [-Target <version> | <cluster>=<version>,...]'
---

# Upgrade Watcher (`-StartWatcher`)

Watch-only tooling for an ONTAP upgrade window. **Every upgrade step stays with the administrator.**
Nothing here runs `cluster image update`, pause/resume/cancel, takeover, giveback, `-override-vetoes`,
revert or any modify/delete command. It reads, reports and flags.

## Invocation

```
/workspace-netapp-code -StartWatcher clusterA,clusterB
/workspace-netapp-code -StartWatcher clusterA,clusterB -Target clusterA=9.16.1P16HF2,clusterB=9.14.1P18HF1
```

Cluster names are the names `config.json` knows (`Get-OntapTargetClusters`), i.e. the ones with a `<cluster>-ssh` function.

## What to do when invoked

1. **Resolve the workspace root** (see the main `SKILL.md`), then start the dashboard:

   ```powershell
   pwsh -NoProfile -File scripts/upgrade-watcher/Start-UpgradeWatcher.ps1 -Clusters "clusterA,clusterB" [-Target ...] [-Port 5055]
   ```

   It discovers each cluster's nodes, running version and image repository, picks the target
   (newest repository image that differs from the running version, unless `-Target` is given),
   writes `scripts/upgrade-watcher/runs/<stamp>/config.json`, and starts `app.py` in the background.
   It prints the URL, the run folder and the timeline file. It refuses to start when a cluster
   has no `<cluster>-ssh` function, Flask is missing, or the port is taken.

   Optional Unified Manager metrics (node utilisation, performance capacity): pass `-UmScript <path>`
   or set `UPGRADE_WATCHER_UM_SCRIPT` to an AIQUM REST driver that supports `get <path> -All` and
   `get <path> -Query <q>`. Without it those two bars show `--`.

2. **Open the dashboard** (`http://localhost:<port>`) in the browser pane if one is available.
   - **Upgrade** tab: one car-style gauge per cluster (0 = not started, 100 = all nodes on target
     and all phases completed; red = failed/paused), the current step, NDMP sessions that would
     block the update, and the timeline of watcher reports.
   - **Health** tab: one compact card per cluster (system health, nodes with temperature/uptime,
     cluster ring, protocol tiles). The **+** on a card opens CPU, node utilisation, performance
     capacity, disk, data network, cluster interconnect, NVRAM/CP time, MB/s and cache figures.
   - One poll round takes ~1-2 min (it runs `sysstat`/`show-periodic` per node), then pauses `pollSeconds`.

3. **Start one background watcher agent per cluster** with the prompt in
   [references/watcher-agent-prompt.md](references/watcher-agent-prompt.md) (fill in the placeholders).
   Each agent checks every 5 minutes, sends a short report to the main session and appends it to
   the timeline with `scripts/upgrade-watcher/Add-WatcherUpdate.ps1`. Start the agents for clusters
   that are not upgrading yet too: they report "not started" until the update begins.

4. **Relay** each report to the user in one or two lines. Treat a report starting with the warning
   sign as something to act on: check it yourself read-only before telling the user what it means
   (see the field notes; several scary-looking events are normal NDU behaviour).

5. **Gates** (tell the user; they decide):
   - Validate first: `cluster image validate -version <target>`, then `cluster image show-update-progress`.
     Errors block; the standard warnings (manual checks, NFS, SAN, ONTAPI, CIFS, CPU) don't.
   - An active NDMP session fails the pre-checks. The gauge shows it.
   - SVM-DR / SnapMirror: upgrade the **destination before the source**; start the source only
     after the destination shows completed and its relationships are healthy again.
   - High CPU (>50%) is a warning: the surviving node carries both workloads during each takeover.

6. **Stop** when done: `scripts/upgrade-watcher/Stop-UpgradeWatcher.ps1` (the run folder is kept).

## Files

| Path | Role |
|---|---|
| `scripts/upgrade-watcher/Start-UpgradeWatcher.ps1` | Discover nodes/versions/target, write run config, start the dashboard |
| `scripts/upgrade-watcher/poll.ps1` | One read-only poll of all clusters (called by `app.py`) |
| `scripts/upgrade-watcher/app.py` | Flask dashboard (gauges, Health tab, timeline API) |
| `scripts/upgrade-watcher/Add-WatcherUpdate.ps1` | Append one report to the run timeline |
| `scripts/upgrade-watcher/Stop-UpgradeWatcher.ps1` | Stop the dashboard |
| `scripts/upgrade-watcher/runs/` | Per-run config, raw poll output, timeline (**gitignored**: real names and events) |
| `references/watcher-agent-prompt.md` | Prompt template for the per-cluster watcher agents |
| `references/ndu-field-notes.md` | What is normal during an NDU and what is not |

## Safety

- Read-only only. Agents and scripts never change the cluster; they say what they see.
- A BMC/SP allows one CLI session: an optional BMC watcher must open, read, and close each time,
  and skip a cycle when the console is in use (see the field notes).
- Do not put real cluster names, IPs or customer data into this skill or its references;
  run data stays in the gitignored `runs/` folder.
