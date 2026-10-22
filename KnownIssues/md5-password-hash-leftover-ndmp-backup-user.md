# "MD5 algorithm is used to hash the passwords of accounts" — Leftover SVM NDMP Backup User — Known Issue

## Symptoms
- Active IQ Unified Manager raises the warning event **MD5 algorithm is used to hash the passwords of accounts** on a cluster. It comes back after being resolved, on every poll.
- With an SVM-DR pair, **both** clusters raise it: the source and the DR cluster.

## Environment
- ONTAP 9.16.1P15, AIQUM 9.18P3. The SVM is protected by SVM-DR with identity preserved.
- NDMP is in Vserver-scope with CAB. The backup application (Commvault) authenticates with a **cluster-wide** user on the admin SVM.

## Root Cause
One local account still had a password hashed with MD5. ONTAP hashes new passwords with SHA-512, so an MD5 hash means the password has never been reset since an old release. In this case it was an **SVM-scoped NDMP backup user** (`vsadmin-backup`, ssh/password) on the data SVM. Identity-preserving SVM-DR copied the account, hash included, so the DR cluster's copy of the SVM raised the same warning.

The account was unused. The backup application had switched to the cluster-wide NDMP path long before.

## Diagnosis

```
# 1. Which accounts are MD5? hash-function is an ADVANCED field ("invalid argument" at admin)
set -privilege advanced
security login show -fields hash-function,role,is-account-locked
#    -> look for hash-function = md5 ("unknown" on the built-in autosupport user is normal)

# 2. Is the account used for NDMP? An SVM-scoped login shows the DATA SVM in the Vserver column;
#    a cluster-wide login shows the admin SVM
vserver services ndmp status
vserver services ndmp status -instance          # NDMP Client Address = backup application host

# 3. Any trace of it in the logs?
event log show -message-name ndmp*
security audit log show -user *<user>* -fields timestamp,node,application,command,state
```

What step 3 cannot prove: EMS through the CLI keeps hours, and a successful NDMP login is not written to EMS or the audit log by username. Only the node's `ndmpd.log` records it. So also check the backup application for NDMP clients defined against the SVM itself, not the cluster, before removing the account.

## Fix
Do one of these, run by the storage admin. Both change production.

- **Delete the account** on the source SVM, if it is unused. This is the cleanest fix. SVM-DR replicates the deletion to the DR copy.
- **Reset its password**, if it is still needed. ONTAP rehashes it with SHA-512. The NDMP password is **generated from the user password**, so regenerate it (`vserver services ndmp generate-password`) and update the backup application at the same time.

Verify: `security login show -fields hash-function` shows no `md5` on either cluster after the next SVM-DR update, and the UM event does not come back after the next poll.

## Related
- [.github/skills/ndmp-copy/references/ndmp-scope-lif-cab.md](../.github/skills/ndmp-copy/references/ndmp-scope-lif-cab.md): NDMP scope, LIF type, CAB, and backup user roles.
- NetApp docs: *Enable backup users for ONTAP NDMP authentication*. Cluster-wide roles are `admin`/`backup` and SVM roles `vsadmin`/`vsadmin-backup`. AD users cannot authenticate NDMP.
