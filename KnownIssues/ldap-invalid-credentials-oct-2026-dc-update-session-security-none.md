# LDAP bind to AD fails with "Invalid Credentials" after the October 2026 DC updates (session-security-for-ad-ldap = none) — Known Issue

NetApp Support Bulletin **SU628**, bug **CONTAP-821088**. Impact Critical: possible loss of data access.

## Symptoms
- Shortly after the domain controllers get the Microsoft October 2026 cumulative update, SVMs can no longer open **new** LDAP connections to AD. Existing binds keep working, so the failure shows up gradually (on reconnect, DC failover, node reboot, takeover/giveback, LIF move).
- `Invalid Credentials` / LDAP error 49 on the bind. DCs get marked unavailable for LDAP; EMS shows `secd.conn.auth.failure` or `secd.ldap.noServers`.
- What breaks is everything that needs an AD LDAP lookup: CIFS server create/modify, AD domain discovery, name mapping, user/group lookups, NFS UNIX identity mapping through AD LDAP.
- Plain SMB logon (Kerberos or NTLM) often still works. Logons with UPN or FQDN-style names can fail, because they trigger extra AD lookups over LDAP.
- secd log signature:
  ```
  LDAP security level is NONE, attempting bind using SPNEGO
  ... Kerberos ticket request for cifs/<dc-fqdn> ...
  ldap_sasl_bind_s returned 49
  The GSSAPI target name does not match any LDAP SPN's registered for this server
  LDAP Error (49) Invalid credentials
  ```

## Environment
- Any ONTAP release without the CONTAP-821088 fix, SVM joined to AD.
- DCs patched with the October 13, 2026 cumulative update: KB5126646 (Server 2025), KB5126655 (2022), KB5126651 (2019), KB5126868 (2016).
- `vserver cifs security` → `session-security-for-ad-ldap` = `none`. This is the **ONTAP default**, so every SVM that was never changed is exposed.
- Also exposed: NFS-only SVMs with an LDAP client config that binds to AD (`-bind-as-cifs-server true`, or `-bind-dn` + `-ad-domain`) and `-session-security none`, LDAPS (636) included.

## Root Cause
With session security `none`, ONTAP does the SASL/GSSAPI bind with a Kerberos ticket for the DC's **CIFS** SPN (`cifs/<dc-fqdn>`). The October 2026 update makes the DC accept LDAP binds only with a ticket for its **LDAP** SPN (`ldap/<dc-fqdn>`), so the bind is rejected. With `sign` or `seal`, ONTAP already asks for the `ldap/` ticket and the bind succeeds.

The DC checks this only at bind time. That is why already-open connections survive and the outage arrives later, at the next rebind.

**Not a fix:** setting the DC GPO *Domain controller: LDAP server signing requirements* to *None*. That policy is about signing; this change is about which SPN the ticket is for. Do not suggest relaxing the GPO.

## Diagnosis

```
# 1. Which SVMs are exposed? (none = exposed)
vserver cifs security show -fields session-security-for-ad-ldap,use-ldaps-for-ad-ldap,use-start-tls-for-ad-ldap

# 2. LDAP client configs that bind to AD (NFS / name services)
vserver services name-service ldap client show -fields bind-as-cifs-server,ad-domain,bind-dn,session-security
vserver services name-service ldap client config show        # which client config each SVM uses

# 3. Does a new bind work right now? (diag)
set -privilege diag
secd connections test -node <node> -vserver <svm>

# 4. EMS
event log show -message-name secd.conn.auth.failure|secd.ldap.noServers
```

PowerShell (NetApp.ONTAP), fleet-wide:

```powershell
. .\profile1.ps1
Get-NcCifsSecurity | Select-Object Vserver, SessionSecurityForAdLdap, UseLdapsForAdLdap, UseStartTlsForAdLdap
```

`Get-NcCifsSecurity` returns nothing for an SVM that has no CIFS server; check those SVMs through the LDAP client config (step 2) instead.

## Fix
Two options. Both change production, so the storage admin runs them.

**A. Workaround — set session security to `sign` (or `seal`) on every exposed SVM.** It can be done before or after the DCs are patched. Doing it before the patch is better.

```
vserver cifs security modify -vserver <svm> -session-security-for-ad-ldap sign
vserver cifs domain discovered-servers reset-servers -vserver <svm>

# only if the SVM has an LDAP client that binds to AD:
vserver services name-service ldap client modify -vserver <svm> -client-config <cfg> -session-security sign

set -privilege diag
secd connections test -node <node> -vserver <svm>
```

PowerShell equivalent for the CIFS part: `Set-NcCifsSecurity -VserverContext <svm> -SessionSecurityForAdLdap 'sign'`.

- `sign` and `seal` both work. `seal` also encrypts the LDAP payload and costs a little more CPU.
- **Prerequisite:** sign/seal uses Kerberos to the DCs, so every DC needs a correct **A and PTR** record in the DNS the SVM uses. A missing or wrong PTR gives a different GSSAPI failure: `Cannot determine realm for numeric host address` or `Server not found in Kerberos database`. Check the PTRs (and DC list from `vserver cifs domain discovered-servers show`) before changing the setting.
- Impact: does not reset the machine account password, needs no domain credentials, and does not drop existing SMB sessions. NFS clients notice nothing until their next LDAP-dependent operation.
- SVM-DR: `vserver cifs security` is part of the SVM config. With identity-preserve the DR SVM inherits the change on the next update; verify on the destination after the transfer. Without identity-preserve, set it on the DR SVM too.

**B. Permanent fix — upgrade ONTAP to a release with CONTAP-821088.**

| Release family | Fixed in | Availability (per SU628, Nov 2026) |
|---|---|---|
| 9.14.1 | 9.14.1P19 | ETA Jan 2027 |
| 9.15.1 | 9.15.1P21 | ETA late Nov 2026 |
| 9.16.1 | 9.16.1P17 | ETA Jan 2027 |
| 9.17.1 | 9.17.1P12 | ETA early Nov 2026 |
| 9.18.1 | 9.18.1P9 | ETA late Nov 2026 |
| 9.19.1 | 9.19.1P4 | Released 29 Oct 2026 |

ETAs move. Re-check SU628 before planning an upgrade around them. Until the fixed P-release is installed, option A is the only protection, and it is worth keeping afterwards anyway.

## Related
- NetApp: [SU628](https://kb.netapp.com/Support_Bulletins/Customer_Bulletins/SU628), [CONTAP-821088](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-Issues/CONTAP-821088), [October 2026 LDAP Invalid Credentials after DC updates — Resolution Guide](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/October_2026_LDAP_Invalid_Credentials_after_DC_updates_Resolution_Guide).
- NetApp: [How to set ONTAP to use LDAP Signing or Sealing for CIFS/NFS](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/How_to_set_ONTAP_to_use_LDAP_Signing_or_Sealing_for_CIFS_NFS), [Impact of enabling LDAP signing and sealing on an AD-joined file server](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/Impact_of_enabling_LDAP_signing_and_sealing_when_using_ONTAP_as_an_Active_Directory%E2%80%93joined_file_server), [Are PTR records required for LDAP servers secured with signing or sealing?](https://kb.netapp.com/on-prem/ontap/da/NAS/NAS-KBs/Are_PTR_records_required_for_LDAP_servers_secured_with_LDAP_Signing_or_Sealing).
- Workspace: [.github/skills/svm-management/SKILL.md](../.github/skills/svm-management/SKILL.md) (CIFS join pitfall 7) and [scripts/share-migration/README.md](../scripts/share-migration/README.md) (the older ADV190023 signing requirement, which `Start-ShareMigCifs` already handles by switching `none` to `sign`).
