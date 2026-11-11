# System Manager login limited to specific SVMs (ONTAP 9.5)

Goal: one account that logs in to the cluster's System Manager (`https://<cluster>/sysmgr/`) and can fully manage only some SVMs.

## Why a cluster account, not an SVM account
- On 9.5, System Manager accepts **cluster-level logins only**. An account created inside the SVM (`-vserver <data-svm>`, like `vsadmin`) cannot log in to it. SVM admins use the CLI or ZAPI/REST on the SVM management LIF.
- So the account lives on the **admin SVM**, with a custom role whose command directories carry a `-query` that limits them to the wanted SVMs.

## Role template

```
security login role create -vserver <cluster> -role <role> -cmddirname DEFAULT -access none
security login role create -vserver <cluster> -role <role> -cmddirname "vserver"           -access all -query "-vserver <svm1>|<svm2>"
security login role create -vserver <cluster> -role <role> -cmddirname "volume"            -access all -query "-vserver <svm1>|<svm2>"
security login role create -vserver <cluster> -role <role> -cmddirname "lun"               -access all -query "-vserver <svm1>|<svm2>"
security login role create -vserver <cluster> -role <role> -cmddirname "network interface" -access all -query "-vserver <svm1>|<svm2>"
security login role create -vserver <cluster> -role <role> -cmddirname "vserver delete"    -access none
security login role create -vserver <cluster> -role <role> -cmddirname "cluster"           -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "system node"       -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "storage aggregate" -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "storage disk"      -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "snapmirror"        -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "job"               -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "event"             -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "statistics"        -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "security login password" -access all
security login role create -vserver <cluster> -role <role> -cmddirname "security login role show-user-capability" -access readonly
security login role create -vserver <cluster> -role <role> -cmddirname "set"               -access all
```

The read-only cluster, node, aggregate and disk entries are needed for System Manager pages to load and for the volume-create aggregate picker.

## Account

```
security login create -vserver <cluster> -user-or-group-name <user> -application http   -authentication-method password -role <role>
security login create -vserver <cluster> -user-or-group-name <user> -application ontapi -authentication-method password -role <role>
```

- **Both `http` and `ontapi` are required** for System Manager 9.5. With `http` only, the login fails or pages stay empty.
- The password is prompted interactively. Reset later with `security login password -vserver <cluster> -username <user>`.
- Leave `require-initial-passwd-update` off for a GUI user: with it on, the GUI login is refused until the password is changed over SSH or the console.

## Pitfalls
- **`vserver create`, `vserver modify` and `vserver show` share ONE role entry on 9.5.** Creating, modifying or deleting any one of them prints `This operation will also affect the following commands` and applies to all three; the next one returns `duplicate entry`. Setting `vserver create` to `none` therefore also hides every SVM from System Manager. Do not add a `vserver create` entry: the `-query` on `vserver` already prevents creating any other SVM name, and the allowed names already exist. Only `vserver delete` can be blocked separately.
- `security login role show-user-capability` on 9.5 rejects `-vserver` and `-username`. Test by logging in instead.
- Verify with `security login role show -role <role> -cmddirname vserver*`: expect `vserver` (with the query, `all`) and `vserver delete` (`none`) only.
