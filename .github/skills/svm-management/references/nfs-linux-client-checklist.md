# Linux NFSv3 client checklist (incl. end-of-life Debian)

## Before mounting — read only
```bash
mount | grep <mountpoint>; ls -la <mountpoint>     # what lives there now? a mount hides it
grep -v '^#' /etc/fstab                            # existing entries on or under the mount point
crontab -l; grep -rl <mountpoint> /etc/cron* /root/*.sh 2>/dev/null   # who writes there
dmesg | grep -iE 'cifs|nfs' | tail                 # earlier mount failures
```
- **Never mount over a directory that holds other mounts.** `/mnt` often contains local disks (`/mnt/<data>`); an NFS mount on `/mnt` hides them and breaks the service using them. Mount on the subdirectory the jobs already use.
- Check the export policy names the client's IP: `export-policy rule show -vserver <svm> -policyname <policy>`. A one-host clientmatch per volume is common.

## Client package
| Distro | Package | Check |
|---|---|---|
| Debian / Ubuntu | `nfs-common` | `ls -l /sbin/mount.nfs` |
| RHEL / CentOS / OL | `nfs-utils` | same |

`mount: wrong fs type, bad option, bad superblock ... /sbin/mount.<type> helper` = the package is missing.

## Mount and fstab
```bash
mount -t nfs -o vers=3,proto=tcp,hard <lif-ip>:/<junction>[/<subdir>] <mountpoint>
```
```
<lif-ip>:/<junction>[/<subdir>]  <mountpoint>  nfs  vers=3,proto=tcp,hard,_netdev  0 0
```
- NFSv3 can mount a subdirectory of a volume; the subdirectory must exist.
- **fstab syntax is `host:/path`, not `//host/path`.** A CIFS-style line with type `nfs` fails at boot even though a manual mount worked. Test with `mount -fav`.
- If the folder is renamed on the storage, the running mount keeps working (file handle) but fstab fails on the next boot. Update and remount.

## Permission denied after a successful mount
On an NTFS-style volume this is a storage-side mapping/ACL problem, not Linux. See [KnownIssues/nfsv3-permission-denied-ntfs-volume-unmapped-uid-dead-sids.md](../../../../KnownIssues/nfsv3-permission-denied-ntfs-volume-unmapped-uid-dead-sids.md). Test as **the service user**, not only root: `su -s /bin/sh <user> -c "ls <mnt>"`.

## End-of-life Debian, only 443 open
- Debian 8 (jessie) and 9 (stretch) packages exist only on `archive.debian.org`:
  ```
  deb https://archive.debian.org/debian <codename> main
  deb https://archive.debian.org/debian-security <codename>/updates main
  ```
  `apt-get -o Acquire::Check-Valid-Until=false update`. Remove `<codename>-updates` / `-backports` lines; they don't exist there.
- Port 80 blocked → apt needs HTTPS. On stretch that is a separate package. Check `ls /usr/lib/apt/methods/https`. If missing, fetch the `.deb` matching the installed apt version (`apt-cache policy apt`) with `wget` and `dpkg -i` it. Point releases such as 1.4.11 are in the **debian-security** pool (`/debian-security/pool/updates/main/a/apt/`), not `/debian/pool/`.
- A TLS-inspecting firewall may or may not intercept `archive.debian.org`; if it presents its public certificate (verify return 0), no internal CA is needed. Check first: `openssl s_client -connect archive.debian.org:443 | grep issuer`.
- The host's own cron `apt-get update` can hang on port 80 and hold `/var/lib/apt/lists/lock`. Stopping that process is harmless.
- An internal Artifactory "ubuntu" remote is not a Debian repo; do not mix it into Debian sources.

## Cleanup when replacing CIFS with NFS
Remove the old CIFS fstab lines and credential files, and search for leftover plain-text passwords: commented fstab lines, `*.bak` copies of fstab, `/root/.smbcredentials`, `~/.viminfo`, shell history.
```bash
grep -rl '<old-password>' /etc /root /home 2>/dev/null
```
