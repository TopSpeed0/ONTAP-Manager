# Bulk NTFS ACL changes over SMB (icacls / NTFSSecurity)

Use case: add one ACE (for example `<DOMAIN>\Domain Admins` Full Control) to a whole share tree on an ONTAP CIFS server, without changing anything else.

## Back up first
```
icacls \\<server>\<share>\* /save C:\temp\<share>_acl.txt /T /C /Q
icacls \\<server>\<share> /restore C:\temp\<share>_acl.txt /C          # rollback
```

## Which icacls form
| Command | Effect |
|---|---|
| `icacls <path> /grant "<acct>:(OI)(CI)F"` | Inheritable ACE on the top folder. Windows then **walks the whole tree** pushing the inherited ACE into children that inherit. Slow over SMB; the top folder's ACL is written **last**. |
| `... /grant "<acct>:(OI)(CI)F" /T /C /Q` | Adds an explicit ACE on every folder and file; each item's inheritance setting is untouched. Items that already inherit show it twice (`(I)` and explicit) — harmless. |
| `icacls <path>\* /inheritance:e /T` | Re-enables inheritance everywhere, keeps explicit ACEs. Changes the tree's design; ask first. |
| `icacls <path>\* /reset /T` | **Destructive**: removes every explicit ACE below the top and keeps only inherited ones. Avoid. |

## NTFSSecurity module (PSGallery `NTFSSecurity`, 4.2.4)
Useful commands: `Get-ChildItem2` (long paths > 260), `Add-NTFSAccess`, `Get-NTFSAccess`, `Get-NTFSInheritance`, `Get-NTFSOwner`, `Enable-Privileges`, `Get-Privileges`, `Get-NTFSOrphanedAccess`.

```powershell
Import-Module NTFSSecurity
$path='\\<server>\<share>\<folder>'; $acct='<DOMAIN>\Domain Admins'; $errs=@()
Add-NTFSAccess -Path $path -Account $acct -AccessRights FullControl -AppliesTo ThisFolderSubfoldersAndFiles
Get-ChildItem2 $path -Recurse -Directory -ea SilentlyContinue -ev +errs | Add-NTFSAccess -Account $acct -AccessRights FullControl -AppliesTo ThisFolderSubfoldersAndFiles -ea SilentlyContinue -ev +errs
Get-ChildItem2 $path -Recurse -File      -ea SilentlyContinue -ev +errs | Add-NTFSAccess -Account $acct -AccessRights FullControl -AppliesTo ThisFolderOnly -ea SilentlyContinue -ev +errs
"Errors: $($errs.Count)"
```
- The first `Add-NTFSAccess` alone already propagates to inheriting children (same as the first icacls row). The two recursive lines only matter for items with inheritance disabled.
- `Enable-Privileges` → `Could not enable requested privileges` means the window is **not elevated** (`whoami /groups | findstr Label` shows `Medium Mandatory Level`). UAC strips SeBackup/SeRestore from the filtered token. Use Run as administrator (`High Mandatory Level`).
- Privileges are not always needed: membership of a group that has **Full Control** on the folder already allows changing its ACL.
- An elevated window does not see the user's mapped drive letters; use UNC paths.
- **An SSH session authenticated by key has no network credentials** (double hop), so it cannot open `\\server\share` ("Unable to find the specified file"). Run these from an interactive (RDP) session.

## Watching progress
- On the cluster: `vserver cifs session file show -vserver <svm> -share <share> -fields path` shows the file the run has open right now; `vserver cifs session show -windows-user *<user>*` shows the session is active (`idle-time 0s`).
- From a second window (read only), count top-level folders that already carry the ACE:
  ```powershell
  $dirs = Get-ChildItem2 '\\<server>\<share>\<folder>' -Directory | Sort Name
  while ($true) { $done=@($dirs | ? { Get-NTFSAccess -Path $_.FullName -Account '<acct>' -ea 0 })
    "{0:HH:mm:ss} {1}/{2}" -f (Get-Date),$done.Count,$dirs.Count; if($done.Count -eq $dirs.Count){'DONE';break}; sleep 60 }
  ```
- From ONTAP: `vserver security file-directory show -vserver <svm> -path <path>` — the ACE shows `(Inherited)` on children already passed.
