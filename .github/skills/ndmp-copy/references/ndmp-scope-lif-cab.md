# NDMP Scope, LIF Type and CAB — What a Backup Application Can Reach

Source: NetApp KB *How to identify which resources are available through NDMP based on LIF type* (ONTAP 9). Paraphrased and checked against a live **ONTAP 9.16.1P15** AFF-A1K pair that a backup application (Commvault) backs up over NDMP. The measured parts are marked.

## 1. Identify the setup (all read-only)

```
# Which IP does the backup application connect to? Map it to a LIF and its role.
network interface show -address <ip-configured-in-backup-app> -fields vserver,lif,role,service-policy,curr-node,curr-port

# Scope
system services ndmp node-scope-mode status        # "disabled" = Vserver-scope

# CAB (Cluster Aware Backup) = NDMP extension 0x2050
vserver services ndmp extensions show              # "Is Extension 0x2050 Enabled: true"

# LIF types used for the DATA connection, in order
vserver services ndmp show -vserver <admin_svm> -fields preferred-interface-role,authtype,enable
vserver services ndmp show -fields enable           # which SVMs have NDMP on
```

## 2. What each LIF type reaches

**Node-scope** (7-Mode style; not cluster-aware). You must use absolute paths, and a volume or LIF move means the backup policy has to be updated. The tape devices are always the ones on the node hosting the LIF.

| LIF used for control | Volumes reachable |
|---|---|
| Node-mgmt | Volumes on that node |
| Data | Volumes on the node hosting the data LIF |
| Cluster-mgmt | Volumes on the node hosting the cluster-mgmt LIF |
| Intercluster | Volumes on the node hosting the intercluster LIF |

**Vserver-scope**, with and without CAB. CAB needs ONTAP 8.2+ and support in the backup application.

| LIF used for control | Without CAB: volumes / tapes | With CAB: volumes / tapes |
|---|---|---|
| Node-mgmt | that node's volumes / that node's tapes | that node's volumes / that node's tapes |
| Data | that SVM's volumes **on that node** / none | **all** volumes of that SVM / none |
| Cluster-mgmt | volumes on the cluster-mgmt LIF's node / none | **all volumes in the cluster / all tapes** |
| Intercluster | volumes on the intercluster LIF's node / that node's tapes | **all volumes in the cluster / all tapes** |

A typical symptom of the wrong combination: **backups of volumes on one node fail while the other node works.** For example, Vserver-scope without CAB, with the backup application pointed at the cluster-mgmt LIF.

## 3. The data connection is a separate path from the control connection

- With CAB, the control connection can land on any node. The **data connection is opened from the node that hosts the volume**, through a LIF of the first type in `preferred-interface-role` that exists on that node.
- The KB states the failure case for data-LIF control: no LIF of the preferred types on the volume's node means the control connection works but the data connection fails.
- **Measured (cluster-mgmt control, CAB on, `preferred-interface-role intercluster,cluster-mgmt,node-mgmt`):** the dump data left through the **intercluster VLAN port of each volume's own node**. The node-02 port transmitted about 405 MB/s for three sessions whose `data-bytes-processed` added up to about 408 MB/s, while control sat on node-01's cluster-mgmt LIF. So NDMP backups share the intercluster ports with SnapMirror.
- If a node loses its intercluster LIFs, the data connection falls back to cluster-mgmt, which exists on one node only, and then to node-mgmt, usually on `e0M` at 1 GbE.

## 4. Reading `vserver services ndmp status`

```
vserver services ndmp status                                   # one row per session
vserver services ndmp status -instance                         # full detail
vserver services ndmp status -fields session-id,data-path,data-state,data-con-addr,data-bytes-processed
```

| Field | Meaning |
|---|---|
| `Vserver` | **Scope of the login.** The admin SVM means a cluster-wide user (`admin`/`backup` role). A data SVM means an SVM-scoped user (`vsadmin`/`vsadmin-backup`). |
| `Node` | The node holding the **control** session, **not** the volume's node. Check `volume show -fields node` for the data side. |
| `NDMP Client Address` | The backup application's control host. |
| `Data Server Connect Address` | Where the filer sends the dump: a media-agent / mover IP. It is often on the intercluster/backup VLAN, not the client's VLAN. |
| `Data Bytes Processed` | A cumulative counter. Take two readings with `cluster date show` and divide by the interval for real MB/s. Do not use the ssh "Last login" time. |

EMS `ndmp.ctrl.on.e0m` ("control connection ... on port e0M, low bandwidth") only means the **control** connection landed on the cluster-mgmt LIF on `e0M`. It says nothing about the data path, which is usually fine. Pointing the backup application at an intercluster LIF silences it, but intercluster LIFs don't fail over across nodes the way cluster-mgmt does.

## 5. Backup users

- Cluster-wide NDMP: roles `admin` or `backup`, created on the **admin SVM**. Vserver-scope with CAB through cluster-mgmt or intercluster uses this user.
- SVM-scoped NDMP: roles `vsadmin` or `vsadmin-backup`, created on the data SVM. A session appears under that SVM's name.
- The NDMP password is **generated** from the user's password (`vserver services ndmp generate-password`). Changing the user password changes the NDMP password and breaks the backup application until it is updated.
- **Active Directory users cannot authenticate NDMP.** Use local, NIS or LDAP users.
- For a leftover SVM-scoped backup user flagged for MD5, see [KnownIssues/md5-password-hash-leftover-ndmp-backup-user.md](../../../../KnownIssues/md5-password-hash-leftover-ndmp-backup-user.md).

## 6. Measuring NDMP throughput on the wire

`statistics lif show` does **not** count NDMP data. It showed the intercluster LIFs under 1 MB/s while their port moved about 400 MB/s. Use per-port `ifstat` deltas instead. See gotcha 20 in [ontap-observability-gotchas.md](../../ontap-cluster-info/references/ontap-observability-gotchas.md#20-statistics-lif-show-does-not-count-ndmp-data--use-ifstat-port-deltas).
