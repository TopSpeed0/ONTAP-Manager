# ONTAP 9.x — listing files and browsing volume directories

Ordered **safest first**. Every command below was checked against NetApp's published command
reference; anything that could not be sourced is marked. Placeholders only — substitute your own
SVM, volume and node names.

> **The trap that catches everyone: two different path namespaces.**
>
> | takes the **junction path** (`/share/folder`) | takes the **internal path** (`/vol/<vol>/folder`) |
> |---|---|
> | `vserver security file-directory show` | `volume file show-disk-usage` |
> | `vserver security file-directory show-effective-permissions` | `volume file show-filehandle` |
> | | `volume qtree show -qtree-path` |
> | | nodeshell `ls` |
>
> They are not interchangeable and the error when you swap them is unhelpful.
> Always start with `volume show -fields junction-path`.

---

## 0. REST API / System Manager — no elevation, and the only true `ls`

This is not in most cheat sheets and it should be at the top: it is the **only** way to list the
immediate children of one directory and stop. Every CLI method below either walks the whole
subtree or needs elevated privilege.

```
GET /api/storage/volumes/{volume.uuid}/files/{path}
```

- **9.7** for the endpoint; **9.8** for `return_metadata` and all `analytics.*` fields.
  On a 9.7 cluster you get a bare listing only.
- Path is **relative to the volume root** — not `/vol/<vol>/…`, not the junction path.
  URL-encode it: `%2F` for `/`, `%2E` for `.`.
- Never recurses. `recurse=true` exists **only on DELETE**, where it is documented as `rm -rf`.
- Does not cross a volume boundary. A junction appears as a record with `is_junction: true`;
  look up that volume's UUID and start a new call.
- `.` and `..` are always in the listing — filter them client-side.
- A `next` link can appear even when no records remain. Loop until it is absent.
- `403` here is usually RBAC, not the path: 9.12.1 added an `admin-no-fsa` role that blocks this
  endpoint in CLI, REST and System Manager alike.

```powershell
$c = Get-Credential                     # keeps the password out of history
$p = [uri]::EscapeDataString('Folder/Sub')
Invoke-RestMethod -Credential $c -SkipCertificateCheck `
  "https://<cluster-mgmt>/api/storage/volumes/$uuid/files/$p" |
  Select-Object -ExpandProperty records
```

**File System Analytics** — sizes and counts per directory without walking anything:

```
GET /api/storage/volumes/{uuid}/files/{path}?type=directory&fields=analytics
```

- `analytics` is an *expensive property*: it is never returned unless you name it in `fields`.
- `return_metadata=true` returns exactly **one** record (the path itself), so a `type` filter has
  nothing to filter — the two are not combined the way it is often written.
- Enabling FSA costs an initialization scan, ~5–8% free space, and has an I/O impact.
  From **9.17.1** it is on by default for volumes on newly created NAS SVMs.
- `analytics.incomplete_data` (9.12) and `analytics.report_time` (9.17) — check both before
  quoting a number. It is a stored report, not a live scan.

Qtrees: `GET /api/storage/qtrees`. Use `nas.path`; the `path` field is documented as to be deprecated.

---

## 1. Clustershell — admin privilege

### Find where things are first

```
volume show -vserver <svm> -volume <vol> -fields junction-path
volume show -vserver <svm> -junction                       # whole namespace in one shot
volume show -vserver <svm> -fields junction-path,junction-active,junction-parent
volume show -vserver <svm> -volume <vol> -fields node,aggregate
vserver cifs share show -share-name <share> -fields volume,path
```

`-junction` is the better form and is missing from most sheets. The SVM root volume shows no
active junction because it **is** `/`.

### Enumerate a subtree

```
vserver security file-directory show -vserver <svm> -path /<junction_path>/* -fields path
```

**This is a recursive walk of the entire subtree at every depth — not a directory listing.**
NetApp publishes it as a *workaround* in a KB, because the CLI has no command to list share
contents. There is no depth limit and no way to ask for one level. On a share with 180,000 files
you get 180,000 lines held in your CLI session, with no server-side job and a real chance of
hitting the session timeout. Names with spaces come back in double quotes. The wildcard is valid
only as the **last** subcomponent.

> Run it off-hours on anything large. A wildcard scan is a full metadata walk of the namespace —
> the `maxdirsize` index is not a shortcut for it — and it adds protocol latency for clients.

### Security and permissions on one object

```
vserver security file-directory show -vserver <svm> -path /<junction_path>/<object>
vserver security file-directory show -vserver <svm> -path <path> -expand-mask true -lookup-names true
vserver security file-directory show-effective-permissions -vserver <svm> \
    -win-user-name <DOMAIN\user> -path <path> [-share-name <share>]
```

Without a wildcard, `file-directory show` does what it is actually for: owner, group, mode bits,
DOS attributes, DACL/SACL, inode number. `show-effective-permissions` answers "why can this user
not open this folder" and is the most useful command in this section — no wildcards supported.

### Files and qtrees

```
volume file show-disk-usage -vserver <svm> -path /vol/<vol>/<file>      # -h -k -m for units
volume file show-inode -vserver <svm> -volume <vol> -inode-number <id>  # + -snapshot-name <snap>
volume qtree show -vserver <svm> -volume <vol>
volume qtree show -vserver <svm> -qtree-path /vol/<vol>/<qtree>
```

- `volume qtree show`, **not** `qtree show` — the short form only works after you `cd` into the
  `volume` command directory.
- Qtree id 0 (blank) is the volume root, not a real qtree.
- `show-inode` is FlexVol and FlexGroup-constituent only.
- A qtree is a first-level directory with its own security style, oplock and quota settings. It is
  not a separate namespace object, so it appears in `file-directory show` output as a directory.

### What admin privilege cannot do

No `ls`. No timestamps, no per-file size in a listing, no sort, no paging, no depth limit.
For one level only, use §0.

---

## 2. Clustershell — advanced privilege

```
set -privilege advanced
volume file show-filehandle -vserver <svm> -path /vol/<vol>/<file>
set -privilege admin
```

> Commonly filed under "admin — safest". It is not. Both the command and its `-path` parameter are
> documented as **advanced**. Returns flags, snapid, fileid, generation, fsid, msid, dsid and the
> owning constituent (`vol1__0003`). There is no REST or PowerShell equivalent.

---

## 3. Clustershell — diagnostic privilege: `volume explore`

> ### Treat this as the second most dangerous method here, not the third.
>
> It is **not confirmed read-only.** The most detailed public description of it — a veteran NetApp
> community contributor — says it "allows you to alter (i.e. destroy) arbitrary data on your
> disks". NetApp has published nothing confirming or denying a write path, and the command has
> **no entry in the CLI command reference** for 9.10.1, 9.14.1, 9.17.1 or 9.19.1. No man page, no
> parameter metadata, no compatibility promise.
>
> NetApp's own definition of the level: *"Diagnostic commands and parameters are potentially
> disruptive. They are used only by support personnel to diagnose and fix problems."*
>
> Use `-format dir` and `-format inode` only. Never guess a `-format` value — on a command that may
> be able to write, a guessed parameter is not a harmless typo. Prefer §0 or §1 unless you are on a
> support case.

```
set -privilege diagnostic
volume explore -format dir -scope <svm>:<vol>/<folder>
set -privilege admin
```

**Three `-scope` grammars are all attested, and the right one varies:**

| form | source |
|---|---|
| `<vol>/<path>` | NetApp KB examples |
| `<svm>:<vol>/<path>` | community, with working output |
| `<vol>.<fileid>` | NetApp EMS reference — **dot**, for inode lookups |

Slash for a path, dot for a file ID. Inode lookups need `-dump name`, which is what turns the
lookup into a path:

```
volume explore inode <vol>.<fileid> -dump name        # format can be positional
```

- **Bypasses ABE and NTFS/UNIX permissions by design** — confirmed; that is the point of the KB.
  Governance consequence: anyone with diag can enumerate any directory in any volume regardless of
  share ACLs. The command is in the cluster audit log, but the directory read never touches the NAS
  protocol stack, so it does **not** appear in native file auditing.
- Cannot address names containing spaces. Use the 8.3 short name — which `-format dir`
  conveniently prints next to each entry — or the inode.
- Discovering its own options is unsettled: `volume explore help` and `volume explore ?` were each
  reported and each refuted by a different check. It is undocumented; find out on-box.
- `volume explore` is **not** a delete tool. In NetApp's own EMS corrective action it is step 3
  (resolve the name); the removal is step 4, a separate nodeshell `rm -f` at diag.

---

## 4. Nodeshell — the 7-Mode `ls`

**Not deprecated.** `system node run` is in the current 9.19.1 reference and in the "different
ONTAP shells" concept page. Every clustershell CLI diff from 9.6→9.7 through 9.18.1→9.19.1 was
checked: it is not in any removal list.

```
volume show -vserver <svm> -volume <vol> -fields node          # find the owning node FIRST
system node run -node <node> -command "priv set -q advanced; ls -l /vol/<vol>/<folder>"
system node run -node <node> -command "priv set -q diag; ls -l /vol/<vol>/<folder>"   # if advanced is not enough
```

Interactive:

```
system node run -node <node>
  priv set advanced            # NOT `set advanced` — that is clustershell syntax and fails here
  ls -l /vol/<vol>
  priv set admin
  exit
```

> **Node-local, and this is the hard constraint of the whole method.** The reference is explicit
> that nodeshell commands affect only the node named. You can reach any node's nodeshell, but
> `/vol/<vol>` resolves only for volumes in aggregates **that node owns**. Wrong node gives
> `Can't open directory: No such file or directory`.

- `/vol/<vol>` is the node-local WAFL path — it does **not** depend on the junction path and works
  for an unmounted volume.
- Which privilege `ls` needs is not settled: NetApp's own KB example uses `priv set diag`, and
  community reports disagree about what advanced allows. Plan for diag as the fallback.
- Nodeshell `ls` is **undocumented** — in no command reference for any 9.x release. `system node
  run` is stable; the commands inside it carry no promise.
- Same-named volumes from different SVMs on one node appear as `vol1(2)` — type the parentheses.
- Names with spaces break it; fall back to 8.3 or inode.
- No pipes, no redirection, no globbing. `-command` takes one nodeshell command; semicolon chaining
  is blessed as a convenience, not as a shell. It is array-typed, so a **comma in a path may be
  parsed as a separator** — test first.
- One interactive session per node; up to 24 concurrent `-command` sessions per node.
- Unsuitable for FlexGroups — constituents are separate per-node volumes.
- Not available from System Manager.

---

## 5. Systemshell — FreeBSD root on the node

> ### NetApp does not sanction this for customers.
>
> *"The systemshell and the associated diag account are intended for low-level diagnostic purposes.
> Their access requires the diagnostic privilege level and is reserved only for technical support
> to perform troubleshooting tasks."* ONTAP prints its own warning about tools that *"can cause
> irreparable damage to the system if not used properly"*.
>
> You are on the host OS beside WAFL — outside RBAC, outside export policies, outside share ACLs.
>
> **Audit gap:** NetApp's log overview states that `audit.log` records clustershell, nodeshell and
> non-interactive systemshell commands — *"(interactive systemshell commands are not logged)"*.
> An interactive session leaves no record of what was run. If you need an audit trail, run
> non-interactively.

```
set -privilege diagnostic
security login password -username diag          # set the password FIRST
security login unlock -username diag            # then unlock
system node systemshell -node <node>            # `systemshell` is a shortcut for this
  df -h
  ls -la /clus                                  # clusfs — volumes live here
  exit
security login lock -username diag
set -privilege admin
```

Checking the account state uses a **different parameter name**:

```
security login show -user-or-group-name diag -fields is-account-locked
```

`security login show` has **no** `-username` parameter — that exists on `unlock`, `lock`,
`password`, `modify` and `delete`, which is where the confusion comes from.

- The mount point is **`/clus`** (filesystem type `clusfs`), not `/clust`. The per-SVM/per-volume
  layout beneath it is **not documented by NetApp** and is node-local — look before you rely on a
  path. `/mroot` is the node root volume (vol0): system files, logs, cores, config — **not user data**.
- Privilege is **diagnostic**, not advanced. Guides that say advanced describe 8.x or are wrong.
- `system node systemshell` has **no page in the public command reference** (404 at current, 9.14.1
  and 9.12.1). The only NetApp-published worked example is in the Security Hardening TR.
- **MAV (9.11.1+):** `security login password`, `security login unlock` and `set` are protected by
  default, so the whole unlock sequence stalls awaiting a second admin's approval.
- **ASA r2 (9.16.1+):** the entire `volume file` set, plus `volume qtree`, `volume analytics` and
  `volume activity-tracking`, are unsupported — the safer fallbacks are gone there.
- Reads go through the host-OS path, not the data path. Slow, and it loads the node.

---

## 6. PowerShell — NetApp ONTAP Toolkit (`NetApp.ONTAP`)

Verified by importing the real module (9.18.1.2601) and checking each cmdlet by name.

```powershell
Import-Module NetApp.ONTAP
Connect-NcController <cluster> -Credential (Get-Credential) -EnableSSLValidation

Read-NcDirectory /vol/<vol>/<folder>        # -Path is positional, aliased -Name
Get-NcFile       /vol/<vol>/<file>
Get-NcFileUsage  /vol/<vol>/<file>          # = volume file show-disk-usage
Get-NcFileInodeInfo -Volume <vol> -InodeNumber <id>
Get-NcQtree -Volume <vol>
Get-NcVol -Name <vol> -Attributes volume-id-attributes
Get-NcFileDirectorySecurity -Path /<junction_path>/<object>
```

### Three cmdlets in common circulation do not exist

| written as | actual cmdlet |
|---|---|
| `Get-NcFileDiskUsage` | **`Get-NcFileUsage`** (+ `Get-NcFileUsageResult -Cookie` for `-Async`) |
| `Get-NcFileInode` | **`Get-NcFileInodeInfo`** |
| `Get-NcVolFooter` | **`Get-NcVolFootprint`** |

### And three things simply are not there

- **No `-Recurse` anywhere.** Across the whole module only `Initialize-NcObjectProperty` and
  `Invoke-NcCifsBranchCacheHash` have one, and neither browses a namespace. Loop `Read-NcDirectory`
  yourself, skipping `.` and `..` and recursing on `type -eq 'directory'`.
- **No PSDrive provider for cluster-mode.** `Get-PSProvider` after importing returns only the six
  Microsoft built-ins. Forum advice about "the toolkit's PS provider" is 7-Mode `Na*` and does not
  apply to cDOT.
- **No equivalent of `volume explore` or `volume file show-filehandle`.** Reaching diag from
  PowerShell means `Invoke-NcSsh` and raising privilege inside that SSH session.

### Gotchas

- `Read-NcDirectory` / `Get-NcFile` / `Read-NcFile` take the **internal** path `/vol/<vol>/<dir>` —
  NetApp's own example is literally `Read-NcDirectory /vol/vol1`. `Get-NcFileDirectorySecurity`
  takes the **junction** path. Different namespaces, same module.
- One API round trip per directory, no server-side `-Query` filter — only `-Attributes` to trim
  fields. NetApp warns against running the equivalent on a high-file-count volume because of the
  effect on CIFS latency.
- These are **management-API calls, not client I/O**: they bypass NTFS permissions and ABE exactly
  as `volume explore` does. A listing can show folders a Windows user would never see.
- **ONTAPI/ZAPI auto-disable** is the biggest operational risk on this path: from ONTAP 9.14,
  ONTAPI remains active for only 30 days after an upgrade unless re-enabled. Whether these cmdlets
  route over REST or ZAPI on a modern cluster could not be settled — assume ZAPI and check.
- The switch is `-ZapiCall`; `-ONTAPI` survives only as an alias.
- `Na*` cmdlets (`Read-NaDirectory`, `Get-NaQtree`, …) are 7-Mode only and will not work against cDOT.
- `Connect-NcController` does **not** validate the cluster certificate unless you pass
  `-EnableSSLValidation`.
- There is no cmdlet reference on docs.netapp.com — only the HTML help shipped inside the module
  and `Get-Help`.
- Read-only except `Invoke-NcCli -Body`, `Invoke-NcSystemApi` and `Invoke-NcSsh`, each of which can
  carry writes.

---

## Picking one

| want | use |
|---|---|
| one directory's children | §0 REST — the only thing that does this |
| sizes/counts per directory without walking | §0 FSA |
| everything under a path, names only | §1 wildcard — off-hours on a big share |
| why can't this user open it | §1 `show-effective-permissions` |
| scripted inventory | §6 PowerShell loop, or §0 REST |
| a volume with no junction path | §4 nodeshell, or §1 `/vol/` commands |
| support told me to | §3 / §5 |
