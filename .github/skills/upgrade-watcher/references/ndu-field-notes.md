# NDU field notes: what is normal, what is not

Observed on automated `cluster image update` runs (patch upgrades within one release family,
two-node HA pairs, AFF A-series and C-series). Use them to judge watcher reports before alarming anyone.

## Timing
- Per node: takeover, reboot (BIOS/firmware flash on first boot of the new image), boot, firmware
  steps (NVRAM_FPGA, NVRAM_SSD, NIC, FC), "waiting for giveback", giveback, "waiting for clients to
  stabilize" (~5-10 min). Whole cluster: ~60-80 min against a 92-minute estimate.
- Node back after takeover: ~16-20 min on C-series, **~25 min on larger A-series** (slow BIOS/LOADER/TPM
  firmware phase). Set the watcher's "node not back" threshold accordingly.
- The upgrade order is decided by ONTAP: the node that installs the image first is usually the one that
  stays up, its partner is taken over first.

## Normal during the window (don't escalate)
- **AutoSupport giveback veto**: "Giveback vetoed: AutoSupport collection is still in progress" for up to
  ~20 min after a takeover; the update retries by itself. Override only if AutoSupport is the only veto
  (`storage failover show-giveback`) and it has gone well past 20 min.
- `storage failover show` on the survivor: "Takeover not possible: NVRAM log not synchronized" mid-giveback;
  `cf.fsm.takeoverByPartnerDisabled (unsynchronized log)`; `callhome.hainterconnect.down`.
- Cluster LIFs "not assigned to any port", `callhome.clus.net.degraded`, cluster-LIF ping loss,
  `clus.net.noNeighbors` (switchless pairs): the partner's cluster links are down while it reboots.
- `vifmgr.lifdown.noports` for the rebooting node's **SAN** LIFs: SAN LIFs don't fail over; they come back
  after giveback. Hosts with an iSCSI path to one node only lose storage for that node's takeover.
- `vifmgr.lifs.noredundancy` for node-management LIFs with a single port.
- `cf.hwassist.missedKeepAlive`, "hwassist BMC cfg failed" while the partner boots. Check afterwards that
  `storage failover hwassist show` is active/healthy on both nodes.
- **SSD firmware updates in the background** after boot: one partitioned drive goes offline for ~1 min,
  so every aggregate holding one of its partitions shows `raid_dp, degraded` together. Not a failure unless
  `storage disk show -broken` lists it or it stays degraded for more than a few minutes.
- **Shelf module firmware**: modules are updated one at a time, so `ses.mismatch.fw.version`,
  `ses.status.ModuleError` / SES communication error on one module, and a transient
  `DualControllerHa_Alert` ("shelf not connected to both controllers") appear. Confirm with
  `storage shelf show -connectivity` (paths from both nodes) and `storage shelf show -module` (same firmware);
  a leftover alert can be deleted with `system health alert delete`.
- **BMC/SP firmware** auto-updates after the node boots: the BMC refuses logins ("another user has an active
  CLI session or BMC FW update is in progress") for ~5 min, logs its own reset, `system service-processor show`
  says `rebooting`, then a new fw-version.
- BMC events during the reboot: a short 0 V drop on CPU/DDR rails with `CPU_Hot` during the BIOS-flash power
  cycle, OEM boot-stage records, NVMEM initialisation, a brief `Fan_Override` (full-speed fans) - check temps/PSUs.

## After each cluster completes
- Cluster ports may show `health-status degraded` with `link_flapping` on the node that stayed up (the
  partner's reboots bounced the direct links). Physical counters (`ifstat` CRC = 0) confirm it is not a cable.
  Reset: `network port modify -node <n> -port <p> -ignore-health-status true`, then `false`.
- LIFs left off home when auto-revert is off: `network interface revert`, and consider `-auto-revert true`.
- SnapMirror / SVM-DR: relationships skip a scheduled run during the window; confirm a transfer completed
  after the upgrade.
- `system node autosupport invoke -node * -type all -message "MAINT=END"`.

## Signals that do matter
- PANIC, watchdog reset, a node that does not come back well past the platform's normal time.
- A giveback veto other than AutoSupport, or a giveback that does not progress.
- `storage disk show -broken` not empty, an aggregate degraded for more than a few minutes.
- Back-to-back CPs (`B` column of `sysstat -x` CP_Ty) on the survivor during a takeover: writes are being
  throttled and SAN clients may time out.

## Load interpretation (Health tab)
- The survivor during a takeover runs both workloads: CPU near 100% and CP time near 100% are expected on
  busy systems; validate's "CPU > 50%" warning is about this.
- CPU maxed while disk util is low = controller-bound (more drives won't help); disk util high with CP time
  high = back-end bound.
- ONTAP has no meaningful "RAM %": memory is buffer cache. Use cache age/hit as the pressure signal.
