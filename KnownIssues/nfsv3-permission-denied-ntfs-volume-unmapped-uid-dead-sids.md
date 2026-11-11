# NFSv3 "Permission denied" on an NTFS-style volume — unmapped UID and dead domain SIDs — Known Issue

## Symptoms
- A Linux client mounts an NFSv3 export without error, but `ls <mountpoint>` returns `Permission denied`, even as root.
- Or: root can read and write, but the application's service user (a normal uid such as 1000) is denied **everywhere**, including the top of the mount.
- `ls -l` shows `root`/`nobody` owners and `drwx------`, which tells you nothing: on an NTFS-style volume the mode bits are synthetic.

## Environment
- ONTAP 9.5 (applies to later releases too). SVM serving both SMB and NFS; volumes with `security-style ntfs`.
- The SVM's `passwd` and `group` name services are `files` only (no LDAP/NIS).
- A unix-to-win name-mapping rule maps every UNIX user to one Windows account: pattern `(.+)` → `<DOMAIN>\<account>`.
- The data was migrated from an old AD domain that no longer exists.

## Root Cause
On an NTFS volume every NFS request is checked against the Windows ACL, as the Windows user the UNIX user maps to. Two separate things broke that:

1. **Dead SIDs in the ACL.** The folders granted full control to the *old* domain's Administrator (-500) and Domain Admins (-512) by SID. After the domain was retired those SIDs resolve to nothing, so the mapped Windows account (a member of the *current* Domain Admins) matched no ACE.
2. **The UID has no name on the SVM.** Name mapping works on user **names**. With `passwd: files`, a uid that is not in the SVM's local `unix-user` table cannot be turned into a name, so the mapping rule never runs and the request is denied. `root` (uid 0) works only because it is a built-in local user. The negative lookup is cached.

## Diagnosis

```
# Name services and local users
vserver services name-service ns-switch show -vserver <svm>
vserver services unix-user show -vserver <svm>
vserver name-mapping show -vserver <svm>

# How does a uid / a Windows account resolve? (diag)
set -privilege diagnostic
diag secd authentication translate -node <node> -vserver <svm> -uid <uid>
#   "Unable to retrieve UNIX username for UID <uid>" / "found in Name Service Negative Cache" = cause 2
vserver services access-check authentication show-creds -vserver <svm> -win-name <DOMAIN>\<account>
#   lists the Windows groups the mapped account really has

# What does the folder's ACL contain?
vserver security file-directory show -vserver <svm> -path /<junction>/<folder>
#   "Could not find Windows SID 'S-1-5-21-...-500'" lines = dead SIDs (cause 1)
```

## Fix
Both are additive; neither changes existing access.

1. **ACL** — grant the current group the dead SIDs used to stand for, from a Windows host, as a member of a group with Full Control on the folder:
   ```
   icacls \\<cifs-server>\<share> /grant "<DOMAIN>\Domain Admins:(OI)(CI)F" /T /C /Q
   ```
   See `.github/skills/share-migration/references/smb-acl-bulk-changes.md` for `/T` vs inheritance vs `/reset`, NTFSSecurity, and progress checks.
2. **UID** — add a local UNIX user (and group) for every non-root uid the client uses:
   ```
   vserver services unix-group create -vserver <svm> -name <name> -id <gid>
   vserver services unix-user  create -vserver <svm> -user <name> -id <uid> -primary-gid <gid>
   ```
   Clearing the cache was not needed in practice. On 9.5, `diag secd cache clear` takes `userid-to-name` / `username-to-info`, not `unix-user-by-*`; some entries clear only through `vserver services name-service cache unix-user`.

Verify on the client as the service user: `su -s /bin/sh <user> -c "ls <mnt>; touch <mnt>/.t && rm <mnt>/.t"`.

## Security note
A `(.+)` → privileged-account mapping makes **root on every client the export allows** an administrator on that SVM's data. Prefer a dedicated service account in the right AD groups as the mapping target; changing the rule affects every NFS client of the SVM, so plan it.

## Related
- [.github/skills/svm-management/references/nfs-linux-client-checklist.md](../.github/skills/svm-management/references/nfs-linux-client-checklist.md): the Linux side of the same job.
