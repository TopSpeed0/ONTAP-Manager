# Share Migration — Domain Migration Tool

Automates SMB share export/import and CIFS domain migration for NetApp ONTAP SVMs.

## Modes

| Mode | Description |
|------|-------------|
| `Export` | Export all SMB shares + ACLs to JSON snapshot |
| `Import` | Import shares + ACLs from snapshot |
| `Sync` | Export + Import in one pass (idempotent) |
| `DomainMigration` | Full domain move: Export → Delete CIFS → DNS → PDC → Create CIFS → Import |
| `Rollback` | Reverse a failed migration: Delete CIFS → PDC → DNS → Create CIFS → Import |
| `TestCredentials` | Validate domain admin credentials via LDAP |
| `ResetCifsPassword` | Reset CIFS machine account password |

## Usage

```powershell
# Via Script Manager (GUI)
Start-ScriptManager

# Direct invocation
.\scripts\share-migration\Invoke-ShareMigration.ps1 -Mode DomainMigration
.\scripts\share-migration\Invoke-ShareMigration.ps1 -Mode Rollback
.\scripts\share-migration\Invoke-ShareMigration.ps1 -Mode Rollback -SnapshotPath <path>
```

### Share Migration Manager (GUI)

`Start-ShareMigManager.ps1` opens the themed WPF console for editing config and running modes.

```powershell
# Dev / interactive — console stays visible (use this while developing)
.\scripts\share-migration\Start-ShareMigManager.ps1

# Visible with a specific config file
.\scripts\share-migration\Start-ShareMigManager.ps1 -Path .\Config_shareMig.json.bak

# Production — hide the console so only the themed window (green ⚡ taskbar icon) shows
.\scripts\share-migration\Start-ShareMigManager.ps1 -HideConsole

# Fully detached launch (shortcut-friendly)
Start-Process pwsh -WindowStyle Hidden -ArgumentList '-File', '.\scripts\share-migration\Start-ShareMigManager.ps1', '-HideConsole'
```

| Parameter | Purpose |
|-----------|---------|
| `-Path` | Config file to open (defaults to `Config_shareMig.json`) |
| `-HideConsole` | Hides the owning console window; the taskbar button then uses the app icon instead of the pwsh icon. Omit it during development so your terminal stays visible. |

Import in the GUI supports a **Target** selector: `Source` re-applies shares/ACLs to the source
SVM and source AD (share recovery), `Destination` applies them to the destination SVM and
destination AD (cross-domain migration). Foreign-domain group ACLs and protected groups
(`Domain Admins`, `Enterprise Admins`, `Administrators`) are skipped automatically.

## Configuration

- **`Config_shareMig.json`** — Live config (gitignored)
- **`Config_shareMig.template.json`** — Template with documentation comments

Key fields:

| Field | Purpose |
|-------|---------|
| `SourceDomainController` | Array of DC IPs for preferred-DC setup (must be IPs, not FQDNs) |
| `SourceDefaultSiteName` | AD site name for CIFS `-DefaultSite` parameter |
| `SourceDiscoveryMode` | Explicit override: `all`, `site`, or `none` (null = auto) |
| `SourceOrganizationalUnit` | OU for computer account (e.g. `CN=Computers`) |
| `SourceNetbiosAlias` | NetBIOS alias registered during CIFS create |
| `DestinationDiscoveryMode` | Same as above, for destination domain |
| `AutoRegisterSPN` | When true, registers missing alias HOST SPNs after a successful CIFS join using the configured domain credential; conflicts stop before share import. |
| `ForceAdReplication` | Opt-in. Pushes the old domain's partition forest-wide (`repadmin /syncall … /e /P` equivalent) from an auto-discovered DC (parent PDC → parent DCs → subdomain PDC/DCs) over WinRM, so the join isn't blocked by GC replication lag. |

## Iron Rules — CIFS Domain Migration Order

These rules are **non-negotiable**. Violating the order causes RPC timeouts, stale AD objects, or domain join failures.

### DomainMigration (Source → Destination)

```
1. EXPORT shares (backup before any destructive action)
   └─ SPN PRE-CHECK (GC of the destination DC): HOST/<cifs> and alias SPNs may only be
      owned by the source CIFS account or a same-name destination account — otherwise
      abort BEFORE stopping CIFS
2. DELETE CIFS while DNS still points to CURRENT domain
   ├─ ONTAP needs the current domain's DCs to cleanly leave AD
   └─ If DNS is changed first → RPC timeout → dirty leave → stale computer object
3. CHANGE DNS to destination domain servers
4. SET preferred DC + discovery-mode for destination domain
   ├─ Clear source domain's preferred DCs
   └─ Set discovery-mode BEFORE creating CIFS (affects DC discovery during join)
5. CREATE CIFS in destination domain
   ├─ Remove stale source-domain computer account (LDAP)
   ├─ WAIT until the destination DC's Global Catalog no longer shows the SPNs on the
   │  deleted source account (-SpnReleaseTimeoutMinutes, default 60)
   ├─ Uses -DefaultSite, -NetbiosAlias, -OrganizationalUnit, -Force
   └─ Must happen AFTER DNS + PDC are configured for the new domain
6. CONFIRM preferred DC (post-join verification)
7. IMPORT shares from snapshot
```

### Rollback (Destination → Source)

```
1. DELETE CIFS while DNS still points to CURRENT (destination) domain
   ├─ Use DESTINATION credentials (that's the domain we're leaving)
   └─ Same rule: delete BEFORE changing DNS
2. SET preferred DC + discovery-mode for source domain
   ├─ Clear destination domain's preferred DCs
   ├─ Add source domain DCs (full array)
   └─ Set discovery-mode (may differ from auto-logic — use explicit config)
3. RESTORE DNS to source domain servers
4. CREATE CIFS in source domain
   ├─ Uses source site, OU, aliases from config
   ├─ If stale destination-domain computer object exists → delete it (LDAP)
   └─ WAIT until the source DC's Global Catalog no longer shows its SPNs
5. IMPORT shares from snapshot
```

## NetBIOS Alias and SPN Registration

When a CIFS server uses a NetBIOS alias, Kerberos requires matching HOST SPNs.
Set `AutoRegisterSPN` to `true` to register them automatically after a successful
CIFS join. The script uses the configured domain credential, checks each SPN's
current owner before writing, and stops before share import if it finds a conflict
or cannot register an SPN.

With `AutoRegisterSPN` set to `false`, the script logs manual commands using
duplicate-safe `SETSPN -S` syntax instead.

SPN reads/writes and stale-account cleanup use plain LDAP (TCP 389) and the Global
Catalog (TCP 3268), not AD Web Services (TCP 9389), so they work against DCs where
9389 is firewalled.

## "LDAP Error: A constraint violation occurred" on CIFS join

```
Failed to create the Active Directory machine account "<CIFS>". Reason: LDAP Error: A constraint violation occurred
  [ 85] Created a machine account in the domain
  [108] FAILURE: Could not modify account 'cn=<CIFS>,CN=Computers,...': Constraint violation
```

Not a credential or permission problem. AD enforces **forest-wide SPN uniqueness**.
When the source and destination domains are in the same forest (e.g. child
`SITE.CORP.LOCAL` → parent `CORP.LOCAL`), the short SPN `HOST/<CIFS>` is identical
in both domains. ONTAP creates the account (step 85), then fails writing the SPNs
(step 108) because the joining DC's Global Catalog still shows the **deleted**
source-domain account owning `HOST/<CIFS>`. Cross-site GC replication can take
15–180 minutes.

The workflow now waits for the GC to release the SPNs before joining and logs a
`repadmin /syncall <source DC> <source NC> /e /P /d` hint to push the deletion
immediately.

Set `ForceAdReplication: true` (GUI: *Force AD replication…*) to run that push
automatically on the first conflict. No run host is configured: it is discovered at
runtime (DC locator + LDAP, no ADWS) and tried over WinRM (TCP 5985) in this order:
parent-domain PDC emulator → other parent DCs (PDC site first) → subdomain PDC →
other subdomain DCs. The sync API is bound with the stored credential inside the
WinRM session (no double-hop, no password on a command line). A credential-level
failure skips to the next domain; unreachable replication partners are warnings.
The GC poll alone decides when the join proceeds.

Manual check:

```powershell
# Forest-wide owners as seen by the joining DC's GC (LDAP 3268)
$s = [adsisearcher]::new([adsi]"GC://<dest DC IP>", '(servicePrincipalName=HOST/<CIFS>)'); $s.FindAll().Path
```

### Why This Order?

| Wrong Order | Failure Mode |
|-------------|-------------|
| DNS change → then CIFS delete | RPC timeout — ONTAP can't reach old DCs to leave domain cleanly |
| CIFS create → then set PDC/discovery-mode | Join may use wrong DC, wrong site, or fail entirely |
| Skip export → migrate | No rollback possible if something fails |
| Use FQDN in preferred DC | `Add-NcCifsPreferredDomainController` rejects hostnames — IP only |

### Stale AD Computer Objects

The DomainMigration and Rollback modes remove a stale same-name computer object in
the domain being left (via LDAP), then wait for its SPN release to replicate to the
joining DC's Global Catalog. Manual equivalent if needed:

```powershell
# Check if stale object exists
Get-ADComputer -Identity "<CifsServerName>" -Server "<DC>" -Credential $cred

# Remove it (required before re-joining)
Remove-ADComputer -Identity "<CifsServerName>" -Server "<DC>" -Credential $cred -Confirm:$false
```

## LDAP Signing Requirement (ADV190023)

Microsoft Security Advisory [ADV190023](https://portal.msrc.microsoft.com/en-us/security-guidance/advisory/ADV190023) changed the default for Active Directory Domain Controllers to **require LDAP signing**. When DCs enforce this, ONTAP's `Add-NcCifsServer` (domain join) fails with:

```
LDAP Error: The user has insufficient access rights
LDAP constraint violation occurred, which may indicate the supplied user
has insufficient privilege to add an account in the specified organizational unit
```

This error is misleading — it is **not** a permissions problem. The real cause is that ONTAP is sending unsigned LDAP requests.

### How the Script Handles It

`Start-ShareMigCifs` automatically checks `session-security-for-ad-ldap` on the vserver before joining. If set to `none`, it auto-upgrades to `sign`. This is backward-compatible — DCs that don't require signing still accept signed connections.

### Manual Fix (if needed)

```
# Check current setting
::*> cifs security show -vserver <vserver> -fields session-security-for-ad-ldap

# Set to sign
::*> cifs security modify -vserver <vserver> -session-security-for-ad-ldap sign

# Or via PowerShell ZAPI
Set-NcCifsSecurity -VserverContext <vserver> -SessionSecurityForAdLdap 'sign'
```

### References

- [LDAP Error: Strong authentication required (troubleshooting)](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/LDAP_Error__Strong_authentication_is_required_due_to_new_Signing_and_Sealing_Requirements)
- [How to set ONTAP to use LDAP Signing or Sealing for CIFS/NFS](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/How_to_set_ONTAP_to_use_LDAP_Signing_or_Sealing_for_CIFS_NFS)
- [LDAP signing and sealing concepts (NetApp docs)](https://docs.netapp.com/us-en/ontap/smb-admin/ldap-signing-sealing-concepts-concept.html)
- [Microsoft ADV190023 — LDAP Channel Binding and Signing](https://portal.msrc.microsoft.com/en-us/security-guidance/advisory/ADV190023)

### Error Signatures

When DCs enforce LDAP signing and ONTAP `session-security-for-ad-ldap` is `none`, you may see:

| Error Message | Context |
|---------------|---------|
| `LDAP Error: Strong authentication is required` | `cifs setup` / `Add-NcCifsServer` |
| `Strong(er) authentication required` | LDAP connection during domain join |
| `LDAP constraint violation ... insufficient privilege to add an account` | Misleading — looks like permissions, actually unsigned LDAP |
| `Unable to connect to <DC> through the <IP> interface` | DC rejects the unsigned LDAP bind |

### Alternative Solutions (if `sign` doesn't work)

1. **LDAPS** (ONTAP 9.5+): `cifs security modify -vserver <vserver> -use-ldaps-for-ad-ldap true`
2. **LDAP over TLS (StartTLS)**: `cifs security modify -vserver <vserver> -use-start-tls-for-ad-ldap true`
3. **Seal** (encrypts + signs): `cifs security modify -vserver <vserver> -session-security-for-ad-ldap seal`
4. **Disable DC requirement** (not recommended): Disable LDAP signing requirement in Domain GPO or DC registry

> **Since the Microsoft October 2026 DC updates (NetApp SU628 / CONTAP-821088), `sign` or `seal` is mandatory.**
> With `none`, ONTAP binds with a `cifs/<dc>` ticket and patched DCs reject it (`LDAP Error (49) Invalid credentials`,
> `The GSSAPI target name does not match any LDAP SPN's registered for this server`). Options 1, 2 and 4 above do not
> fix that on their own: keep `sign`/`seal` even with LDAPS/StartTLS, and relaxing the GPO has no effect. See
> [KnownIssues/ldap-invalid-credentials-oct-2026-dc-update-session-security-none.md](../../KnownIssues/ldap-invalid-credentials-oct-2026-dc-update-session-security-none.md).

## Discovery Mode Logic

The script determines discovery-mode using this priority:

1. **Explicit config** (`SourceDiscoveryMode` / `DestinationDiscoveryMode`) — always wins
2. **Auto-logic** (if config is null):
   - Site name set → `site`
   - DC set but no site → `none`
   - Neither → `all`

Use explicit mode when AD topology doesn't match auto-logic (e.g., subnets moved to another domain's Sites & Services).

## Files

```
scripts/share-migration/
├── Invoke-ShareMigration.ps1    # Main script (all modes)
├── README.md                    # This file
├── exports/                     # JSON snapshots (gitignored)
└── logs/                        # Execution logs (gitignored)
Config_shareMig.json             # Live config (workspace root, gitignored)
Config_shareMig.template.json    # Template with comments
```
