# ONTAP Observability — Measured Retention and Field Gotchas

Field-measured behaviour, not documentation theory. Verified on **ONTAP 9.16.1P5** (AFF-A1K source, FAS destination) during a September 2026 performance investigation. Re-verify on other releases before relying on the numbers.

The companion file `cluster-ontap-reference.md` covers architecture and command syntax from the ONTAP 9 docs. This file covers what the platform will and will not actually tell you.

---

## 1. REST metric retention — the requested interval is not the sample spacing

Endpoints: `/api/cluster/metrics`, `/api/storage/volumes/{uuid}/metrics`, `/api/cluster/nodes/{uuid}/metrics`, `/api/storage/aggregates/{uuid}/metrics`

| `interval=` | Window actually returned | Observed spacing | Samples |
|---|---|---|---|
| `15s` | ~1 hour | 15 s | — |
| `1h` | **~1 hour** (not hourly samples over a long window) | 15 s | — |
| `1d` | ~24 hours | — | — |
| `1w` | **7 days** | **30 minutes** | 336 |
| `1m` | **30 days** | **2 hours** | 360 |

Consequences:

- Anything older than ~24 hours needs `1w` or `1m`. **Nothing reaches beyond 30 days.**
- `interval` selects the *retention tier*, not the granularity. Always record and report the **observed** first/last timestamp and spacing, never the requested interval.
- Timestamps come back as UTC (`...Z`). PowerShell's `[datetime]` cast converts to local on parse — do not add an offset again on top of that.

```powershell
# window probe before trusting any series
$m = Invoke-RestMethod -Uri "$base/storage/volumes/$uuid/metrics?interval=1w&fields=timestamp,latency,iops&order_by=timestamp%20asc&max_records=1000" -Headers $h -SkipCertificateCheck
"{0} samples, {1} -> {2}" -f $m.records.Count, [datetime]$m.records[0].timestamp, [datetime]$m.records[-1].timestamp
```

## 2. These endpoints are performance-only — there is no space history

`latency`, `iops`, `throughput`. **No capacity or space time-series exists on the array.** `volume show` gives current state only.

If you need "how full was this volume on date X", the only source is **AIQUM** (Active IQ Unified Manager). Its REST API answers on 443 and requires its own credential — the ONTAP cluster credentials do not work against it.

Also: **`/api/svm/svms/{uuid}/metrics` does not exist** — returns `"API not found", code 3`. Aggregate per-SVM figures from the member volumes, or use aggregate-level metrics.

## 3. EMS: the query APIs keep hours, the node log files keep weeks

`/api/support/ems/events` and `event log show` only see an in-memory window: measured at **~11–14 hours** (about 4,096 entries per node at all severities). An incident older than half a day is gone **from those interfaces**, but not from the node.

```powershell
# oldest/newest retained by the API, cheaply
$o = Invoke-RestMethod -Uri "$base/support/ems/events?fields=time&max_records=1&order_by=time%20asc"  -Headers $h -SkipCertificateCheck
$n = Invoke-RestMethod -Uri "$base/support/ems/events?fields=time&max_records=1&order_by=time%20desc" -Headers $h -SkipCertificateCheck
```

**The full EMS history is in each node's log files, readable through the SPI**, with no diag or systemshell needed:

```
https://<cluster_mgmt>/spi/<node>/etc/log/             # directory listing
  ems                      current file
  ems.log.NNNNNNNNNN       rotated weekly — measured back ~2 months (early Aug → early Oct)
```

- Format: one record per event, `<LR d="13Sep2026 00:20:08" n="<node>" ...>` followed by an event tag with underscores instead of dots (`<fabriclink_retry_delay_1 linkid="8" objstore="..." error="..."/>`), then `</LR>`. Parse the `d=` timestamp plus the tag name, and you get per-day counts for any event.
- The `d=` timestamps are **node local time** (unlike the SPI directory listing, which shows America/New_York; see gotcha 18).
- All severities are included (NOTICE/INFORMATIONAL too), so nothing is hidden by the `event log show` default filter (gotcha 14).
- This answered a support question ("any `fabriclink.retry.delay` since date X?") three days after the fact. `event log show` alone could not have.

Rule: for anything older than ~12 h, pull `ems.log.*` from the SPI before saying the EMS evidence is gone. AutoSupport and AIQUM remain the alternatives.

Useful event to know: `nblade.execsOverLimit` fires when a client exceeds the **128 in-flight request** ceiling to a given LIF — a real signature of client-side NFS concurrency saturation.

## 4. Reading node log files without diag or systemshell

Works at `advanced` privilege:

```
set -priv advanced
system node run -node <node> -command "rdfile /etc/log/mlog/crs.log"
```

Note the live mlog files rotate fast — `crs.log` was observed holding only ~14 hours. For anything older, the file is in an AutoSupport bundle (`CRS-MLOG-TXT.GZ`), not on the node.

## 5. A FlexClone refresh destroys the clone's metric history

`netapp_dataops_cli clone volume --refresh`, and any delete-and-recreate cycle, gives the clone a **new UUID**. Its `/storage/volumes/{uuid}/metrics` history dies with the old UUID.

For nightly-refreshed clones you therefore cannot retrieve yesterday's per-volume I/O. Capture it the same day, or fall back to **aggregate-level** metrics, which survive.

## 6. `volume move` on a FlexClone splits it — and ONTAP offers the target without warning

A FlexClone shares blocks only within its parent's aggregate. Moving it to another aggregate forces a **full split**.

`volume move target-aggr show` will happily list a different aggregate as eligible for a FlexClone with **no warning at all**. Check before moving anything:

```
volume clone show -vserver <svm> -fields volume,parent-volume,parent-snapshot,split-estimate
```

`split-estimate` is the block copy you would incur. Observed case: a 4.29 TB split-estimate offered as a routine move target.

## 7. Deprecated NFSv3 transfer-size parameters are cosmetic — do not chase them

At `advanced` privilege an SVM commonly shows:

```
vserver nfs show -vserver <svm> -fields tcp-max-xfer-size,v3-tcp-max-read-size,v3-tcp-max-write-size
  tcp-max-xfer-size     262144
  v3-tcp-max-read-size  65536
  v3-tcp-max-write-size 65536
```

**`tcp-max-xfer-size` governs. The `v3-tcp-max-*` pair is deprecated and not honoured.**

Verified empirically: a Linux client mounting such an SVM negotiates `rsize=262144,wsize=262144`. Do not read `65536` as a 64 KB ceiling, do not "fix" it, and do not let it block a client-side `rsize`/`wsize` increase. Confirm from the client instead:

```bash
grep <lif-ip> /proc/mounts     # authoritative: what was actually negotiated
```

## 8. QoS — `*-fixed` policies may be user-defined, and `Is Shared` changes everything

`extreme-fixed` / `performance-fixed` / `value-fixed` can exist as **user-defined** policy groups alongside the built-in adaptive `extreme` / `performance` / `value`. Do not assume a name implies adaptive behaviour.

```
qos policy-group show -policy-group <name>
    Policy Group Class: user-defined
    Maximum Throughput: 50000IOPS,1.53GB/s
    Is Shared: false            <-- decisive
```

- `Is Shared: false` — **each** workload in the group gets its own ceiling
- `Is Shared: true` — all workloads **share** one ceiling

Never infer throttling from the presence of a policy. Measure it:

```
qos statistics volume latency show -vserver <svm> -volume <vol> -iterations 2
```

The **`QoS Max`** column is the delay actually being applied. `0ms` means the ceiling is not being hit.

## 9. The latency breakdown localises a LIF/volume placement mismatch

`qos statistics volume latency show` splits total latency into `Network | Cluster | Data | Disk | QoS Max | QoS Min | NVRAM | Cloud | FlexCache | SM Sync | VA | AVSCAN`.

A non-zero **`Cluster`** component means **indirect data access** — the client's LIF is on a different node than the volume, so every operation crosses the cluster interconnect.

Measured example: `Cluster` = 81–86 µs out of a 358–439 µs total (~20 %) for a volume whose LIF was on the partner node, against `Cluster` = 0 for a volume co-located with its LIF. This is the cleanest way to quantify the cost of a placement mismatch before proposing a `volume move` or a LIF migration.

## 10. `snapmirror abort` does not stop the schedule

`abort` kills the running transfer only. The schedule launches the next one within seconds, and subsequent commands then fail with `operation status is "Aborting"` followed by `"Transferring"`.

To take the scheduler out of the picture:

```
snapmirror modify -destination-path <path> -schedule ""    # reversible, deterministic
snapmirror quiesce -destination-path <path>                # then wait for status: Quiesced
```

Restore the schedule afterwards — a repaired relationship with `-schedule ""` never updates again, silently. See [SVM-DR table sis known issue](../../../../KnownIssues/svmdr-resync-fails-unable-to-generate-baseline-table-sis.md).

## 11. `snapmirror break` does not activate an SVM-DR destination

`break` makes the destination volumes writeable. The destination SVM stays `Admin State: stopped` / `Operational State: stopped`, subtype `dp-destination`, and its LIFs stay `oper down` (even with `status-admin: up`).

Activation requires an explicit `vserver start`. This matters for `identity-preserve true` pairs where the DR SVM holds the **same LIF addresses as production** — those addresses come up only at `vserver start`, so break/resync carries no duplicate-address risk, while `vserver stop <source>` + `vserver start <destination>` (the failover steps) certainly does.

## 12. Cluster timezone vs API timezone

ONTAP CLI output is in the cluster's configured timezone (`cluster date show`), while the REST metrics API returns UTC. When correlating CLI timestamps, log files and API series in one table, convert once and state which zone the table is in.

## 13. `sis-space-saved` does not report Auto Adaptive Compression — a volume can look 0% and be saving 2.9:1

On AFF, the inline compression that actually does the work is **Auto Adaptive Compression**. It is
accounted for in the volume's *footprint*, not in the SIS counters. `volume efficiency show` and the
`sis-space-saved*` / `compression-space-saved*` fields cover **volume-level dedupe and compression
only**, so a volume carrying heavy AAC savings reports zero.

Measured case, an Oracle archive-log volume:

```
volume show -volume <vol> -fields sis-space-saved,sis-space-saved-percent,compression-space-saved
    sis-space-saved           39.26MB
    sis-space-saved-percent   0%
    compression-space-saved   0B         <-- reads as "efficiency is doing nothing here"
```

The same volume, asked properly:

```
volume show-footprint -vserver <svm> -volume <vol>
    Volume Data Footprint                                  1.75TB
    Total Footprint                                        1.82TB
    Footprint Data Reduction by Auto Adaptive Compression  1.21TB     <-- ~2.9:1
    Total Deduplication Footprint                          10.08GB
    Effective Total after Footprint Data Reduction         625.6GB
```

Dedupe really was worthless on that data (10 GB of footprint, 39 MB saved). Compression was saving
**1.21 TB**. Acting on the first output alone would disable compression on a volume where it returns
almost 3:1, and the volume would then grow roughly three times faster with no warning: existing
blocks are not rehydrated, so the loss appears only in new writes, weeks later.

**Rule: never conclude a volume saves nothing from `volume efficiency show`.** Check
`volume show-footprint` and read `Footprint Data Reduction by Auto Adaptive Compression` before
turning anything off. Aggregate-wide the same split shows in
`aggr show-efficiency -aggregate <aggr>`, where `Volume Compression Savings ratio` counts only the
SIS path and can sit near 1.03:1 while AAC is doing multiples of that underneath.

### SnapMirror destinations: settings are shown, efficiency state is `Disabled`, AAC still applies

A DP destination reports `state: Disabled` because efficiency *operations* cannot run while it is a
destination, yet its settings stay populated and compression is still applied to what arrives:

```
volume efficiency show -vserver <dest-svm> -volume <vol> \
    -fields state,compression,inline-compression,storage-efficiency-mode,inline-dedupe
    state                    Disabled
    compression              true
    inline-compression       true
    storage-efficiency-mode  efficient
    inline-dedupe            false
```

So there is nothing to "also run" on the destination after changing efficiency on the source, and
attempting it is rejected. Confirm the destination is benefiting with `show-footprint` on that copy
instead. In the measured case the destination reported **780.9 GB** of AAC savings against the
source's 1.21 TB on an identical 1.82 TB footprint. The two copies differ because of snapshot block
sharing, not because compression behaves differently.

## 14. `event log show` hides NOTICE and below — and the CLI ring is ~4,096 entries

Without `-severity *` (at diagnostic privilege), `event log show` returns only **ERROR and above**. On a busy A1K pair that hid `wafl.zombie.susp.vol.limit` (NOTICE, fired 384 times in 12 h on every FlexGroup constituent) and `fg.heurist.squelch.changed` (NOTICE, 655 times). Both were central to the incident.

```
set -privilege diagnostic
event log show -severity * -time >"10/04/2026 00:00:00" -fields time,node,severity,message-name,event
event log show -severity * -message-name wafl.zombie.susp.vol.limit
```

- The `event log show` window was **4,096 entries ≈ 12.5 h** at all severities. For older events, use the node EMS log files from the SPI (gotcha 3), which keep weeks.
- Range syntax is `-time "MM/DD/YYYY HH:MM:SS".."MM/DD/YYYY HH:MM:SS"`, with **no spaces around `..`**. With spaces, it fails with "Must have values on either side of '..'".
- `-message-name a*|b*` patterns combined with `-severity *` sometimes return nothing. Dump the window to a file and grep it locally instead.

## 15. The audit log is the change history — it keeps months

`security audit log show` retained **two months** (from early August to October) on the same cluster where `event log show` kept 12 hours. EMS *events* are also kept for weeks in the node log files (gotcha 3), but EMS records what happened, not who changed what. It records CLI (ssh), REST/System Manager (http, including the request body), ONTAPI and SNMP. For "what changed before it broke", use the audit log, not EMS.

```
security audit log show -input *route*create*|*route*delete* -fields timestamp,node,application,username,input,state
security audit log show -timestamp "Tue Sep 15 15:30:00 2026".."Tue Sep 15 18:30:00 2026" -fields timestamp,application,username,input,state
```

- The filter is `-input`. `-command-pattern` does not exist.
- REST changes are logged with the **object UUID, not the name**. Searching `*<volname>*` misses `PATCH /api/storage/volumes/<uuid>`.
- Every command is logged twice, as `Pending` then `Success`. Filter out `Pending`.
- In the measured case, the decisive line (`network route delete ...`) matched the replication stop time to **5 seconds**.

## 16. S3 per-operation response codes — use a statistics sample (there is no `-raw`)

`statistics show -object object_store_server -raw` is invalid. Take a short sample instead. It's the only way to prove, for example, "every PUT gets 503 while GET gets 200" from the storage side.

```
set -privilege advanced
statistics start -object object_store_server -sample-id s3chk
# wait 30–60 s
statistics show -sample-id s3chk        # look at *_response_status_codes, *_total, *_failed, latency histograms
statistics stop -sample-id s3chk
statistics samples delete -sample-id s3chk
```

A rejection in **under 1 ms** (`put_object_process_time_histogram` all in `<600us`) at a low request rate means a policy- or state-level refusal, not overload. The counters are per S3 server instance; check `node_name`.

## 17. CLI field names that look right but are rejected (9.16.1)

| Tried | Error | Use |
|---|---|---|
| `volume show -fields style-extended` | invalid argument | `volume-style-extended` |
| `volume show -fields is-fenced` / `uuid` / `instance-uuid` | invalid argument | `-instance` and read the fields, or REST |
| `bucket show -fields incomplete-multipart-upload-count` / `role` | invalid argument | `bucket show -instance` (advanced) |
| `security certificate show -fields subject-alternative-name` | invalid argument | Pull the cert over TLS and read the SAN extension client-side |
| `network interface show -service-policy default-intercluster` on a cluster with custom policies | no entries | List all admin-SVM LIFs; intercluster LIFs may use `custom-system-*` policies |
| `security login show -fields hash-function` (admin privilege) | invalid argument | `set -privilege advanced` first (9.16.1P15) |
| `vserver services ndmp status -fields user` | invalid argument | Not exposed. The `Vserver` column shows the login scope (admin SVM = cluster-wide user) |
| `event log show ... -rows 40` | invalid argument | No `-rows`. Filter by `-message-name`/`-time` and trim client-side |
| `event log show -time >10/15/2026` | invalid value | The time part is mandatory: `-time >"10/15/2026 00:00:00"` |
| `vserver show -fields state` | invalid argument | `operational-state` (and `subtype` for `dp-destination`) |

When a script flags failures by matching `Error:` in output, note that `snapmirror show -instance` contains the field labels `Transfer Error:` and `Last Transfer Error:`. Match `^Error:` or `is not a recognized`/`invalid argument` instead.

## 18. sktrace via the SPI — rotates in seconds, baseline is Err+Warn, times are New York

When NetApp asks for an S3 (or any) `debug sktrace` capture:

- **Baseline is not "all off".** For S3, S3_CMD, S3_PCP and S3_AUTH the default is `Err` and `Warn` **enabled**. The usual "disable" instruction (`-level * -enabled false`) leaves error tracing off afterwards. Save `debug sktrace tracepoint show -node <n>` first, and re-enable `Err`/`Warn` when you're done.
- **`sktrace.log` can rotate every 6–15 seconds** on a busy node: ~110–128 MB files, flooded in the measured case by `WAFLREMOTE_EXCEPTION ... WRC_EVICT_MESSAGE_FAIL status=12`, ~145K lines/s. By the time you fetch `sktrace.log`, your trace window is already in the rotated files `sktrace.log.NNNNNNNNNN`, and those get overwritten within minutes. Download them **immediately and in parallel**.
- **The SPI directory listing shows times in `America/New_York`**, not cluster time. Convert the trace window before choosing files. A file's timestamp is when it was **closed**, so it covers from the previous file's timestamp up to its own.
- Trace tags are **mixed case**: `S3_Info`, `S3_CMD_Err`, `S3_AUTH_Dbg`, `CSS_EXCEPTION`. A filter like `S3[A-Z_]*` misses most of them. Use `\]\s+((?:S3|CSS)[A-Za-z0-9_]*):`.
- 2.4 GB of raw sktrace zipped to 116 MB (`tar.exe -a -c -f x.zip ...` on Windows). Upload through NetApp's authenticated file upload page, using the case number. Attach a small S3/CSS-only extract to the email as well.

```powershell
# list + pull rotated files overlapping a window (SPI, Basic auth, PS7)
$idx = (Invoke-WebRequest "https://<cluster_mgmt>/spi/<node>/etc/log/mlog/" -Credential $c -Authentication Basic -SkipCertificateCheck).Content
# parse "sktrace.log.NNNNNNNNNN  <Day Mon d HH:mm:ss> America/New_York <yyyy> <size>"; keep files whose span overlaps the window
# then Start-ThreadJob per file -> Invoke-WebRequest -OutFile
```

## 19. `mgwd.log` via the SPI — FabricLink (SnapMirror S3) errors never reach EMS as errors

SnapMirror S3 / FabricLink problems show up in `/etc/log/mlog/mgwd.log` as `ERR: fabriclink: ...` lines. In EMS they appear at most as `fabriclink.retry.delay` (NOTICE, hidden by default). On ~25 MB/node `mgwd.log` covers about a day. Grep for `fabriclink` **and** `ERR:|fail|create_link`; the rest is DEBUG noise.

Example of a failure line worth reporting: `ERR: fabriclink: get_endpoint_types ... Fabriclink ep-type check failed with error: Failed to get information for object store "00000000-0000-0000-0000-000000000000"`. A null object-store UUID points at a FabricLink row with no valid object-store config. Compare `snapmirror object-store config show` with `snapmirror show` (see [KnownIssues/s3-put-503-css-error-12-stale-fabriclink.md](../../../../KnownIssues/s3-put-503-css-error-12-stale-fabriclink.md)).

## 20. `statistics lif show` does not count NDMP data — use `ifstat` port deltas

Measured on 9.16.1P15, during four active NDMP dumps (Vserver-scope, CAB) with no SnapMirror transfer running. The sessions' `data-bytes-processed` moved **about 537 MB/s** in total, but `statistics lif show -lif *_ic*` showed the intercluster LIFs at **under 1 MB/s**. Over the same window, the intercluster VLAN **port** under those LIFs transmitted **about 405 MB/s** on the node hosting three of the volumes, which matched their 408 MB/s. NDMP data does leave on the intercluster port, but LIF statistics do not count it.

```
# NDMP throughput: two readings, timed by the cluster clock (not the ssh "Last login" line)
cluster date show -node <node>
vserver services ndmp status -fields session-id,data-path,data-bytes-processed
# ... wait >= 120 s, repeat both, divide the deltas by the interval

# Wire throughput per port: two ifstat snapshots, same interval
system node run -node <node> -command "ifstat <ifgrp>-<vlan>"
```

- `ifstat` totals are **rounded** (`12779m` frames, `190t` bytes), so take deltas over **at least 2 minutes**. On a port with a large lifetime total, use **frames** rather than bytes.
- `ifstat` **Bytes/second** and **Frames/second** are **lifetime averages** since the counters were last reset, not current rates.
- A nodeshell `"ifstat a; ifstat b; ifstat c"` chain can silently drop one of the ports. Check that every port you asked for appears in the output.
- Before attributing port traffic to NDMP, rule out SnapMirror on the same intercluster port: `snapmirror list-destinations -fields status,transfer-progress` on the source, and `snapmirror show -fields status` on the destination.
