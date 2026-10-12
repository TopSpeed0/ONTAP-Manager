<#
.SYNOPSIS
    Offline regression tests for duplicate-safe Share Migration SPN registration.

.DESCRIPTION
    Extracts Register-ShareMigAliasSpns from Invoke-ShareMigration.ps1 and runs
    it against mocked Active Directory cmdlets. No ONTAP or AD connection occurs.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$scriptPath = Join-Path $repoRoot 'scripts\share-migration\Invoke-ShareMigration.ps1'

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw ($parseErrors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; '
}

$helperNames = @(
    'Register-ShareMigAliasSpns'
    'Wait-ShareMigSpnRelease'
    'Get-ShareMigSpnConflicts'
    'Format-ShareMigSpnConflicts'
    'Get-ShareMigCifsSpns'
    'ConvertTo-ShareMigDomainDn'
    'Get-ShareMigDnDomain'
    'ConvertTo-ShareMigLdapFilterValue'
    'Resolve-ShareMigJoinIdentity'
    'Invoke-ShareMigAdReplicationPush'
    'Import-ShareMigration'
    'Test-ShareMigAdConnection'
)
foreach ($helperName in $helperNames) {
    $helper = @($ast.FindAll({
        param($node)
        $node.GetType().Name -eq 'FunctionDefinitionAst' -and $node.Name -eq $helperName
    }, $true))[0]
    if (-not $helper) {
        throw "$helperName was not found in Invoke-ShareMigration.ps1."
    }
    . ([scriptblock]::Create($helper.Extent.Text))
}

$pass = 0
$fail = 0
function Test-Case {
    param([string]$Name, [scriptblock]$Body)

    try {
        $result = & $Body
        if ($result -eq $true) {
            Write-Host "  PASS  $Name" -ForegroundColor Green
            $script:pass++
        } else {
            Write-Host "  FAIL  $Name -> $result" -ForegroundColor Red
            $script:fail++
        }
    } catch {
        Write-Host "  FAIL  $Name -> $($_.Exception.Message)" -ForegroundColor Red
        $script:fail++
    }
}

function Reset-AdMocks {
    $script:loggedMessages = [System.Collections.Generic.List[string]]::new()
    $script:registeredSpns = [System.Collections.Generic.List[string]]::new()
    $script:spnOwners = @{}
    $script:ownerQueue = $null
    $script:sleepCalls = 0
    $script:targetComputer = [pscustomobject]@{
        DistinguishedName = 'CN=SMB-TS1,CN=Computers,DC=SITE,DC=EXAMPLE,DC=LOCAL'
        SamAccountName = 'SMB-TS1$'
        servicePrincipalName = @()
    }
}

function Write-ShareMigLog {
    param([string]$Message, [string]$Level)
    $script:loggedMessages.Add("[$Level] $Message")
}

function Get-ShareMigAdComputerLdap {
    param($DomainController, $Domain, $Name, $Credential)
    return $script:targetComputer
}

function Find-ShareMigSpnOwners {
    param($DomainController, $Spns, $Credential)
    # ownerQueue simulates successive GC polls (replication catching up)
    $owners = if ($null -ne $script:ownerQueue) {
        $next = if ($script:ownerQueue.Count -gt 0) { $script:ownerQueue.Dequeue() } else { @() }
        @($next)
    } else {
        foreach ($spn in $Spns) {
            if ($script:spnOwners.ContainsKey($spn)) {
                foreach ($o in @($script:spnOwners[$spn])) {
                    [pscustomobject]@{ Spn = $spn; DistinguishedName = $o.DistinguishedName; SamAccountName = $o.SamAccountName }
                }
            }
        }
    }
    return @($owners | Where-Object { $_ -and ($Spns -contains $_.Spn) })
}

function Add-ShareMigSpnLdap {
    param($DomainController, $DistinguishedName, $Spn, $Credential)
    $script:registeredSpns.Add($Spn)
    $script:targetComputer.servicePrincipalName = @($script:targetComputer.servicePrincipalName) + $Spn
}

function Start-Sleep {
    param($Seconds)
    $script:sleepCalls++
}

$testCredential = [pscredential]::new('test@example.invalid', (ConvertTo-SecureString 'unused' -AsPlainText -Force))
$expectedSpns = @('HOST/TSTALIAS1', 'HOST/TSTALIAS1.SITE.EXAMPLE.LOCAL')

Write-Host "`n=== Share Migration SPN Registration ===" -ForegroundColor Cyan

Test-Case 'missing alias SPNs are registered with the configured AD credential' {
    Reset-AdMocks
    $result = Register-ShareMigAliasSpns -CifsServerName 'SMB-TS1' -Aliases 'TSTALIAS1' -Domain 'SITE.EXAMPLE.LOCAL' -DomainController '192.0.2.10' -Credential $testCredential
    if (-not $result.Success -or $result.Registered -ne 2) { return "unexpected result: $($result | ConvertTo-Json -Compress)" }
    if ((@($script:registeredSpns | Sort-Object) -join ',') -ne ($expectedSpns -join ',')) { return "registered: $($script:registeredSpns -join ', ')" }
    return $true
}

Test-Case 'SPNs already owned by the target computer are not added again' {
    Reset-AdMocks
    $script:targetComputer.servicePrincipalName = $expectedSpns
    $result = Register-ShareMigAliasSpns -CifsServerName 'SMB-TS1' -Aliases 'TSTALIAS1' -Domain 'SITE.EXAMPLE.LOCAL' -DomainController '192.0.2.10' -Credential $testCredential
    if (-not $result.Success -or $result.AlreadyPresent -ne 2 -or $result.Registered -ne 0) { return "unexpected result: $($result | ConvertTo-Json -Compress)" }
    if ($script:registeredSpns.Count -ne 0) { return "unexpected additions: $($script:registeredSpns -join ', ')" }
    return $true
}

Test-Case 'a conflicting alias SPN stops all new registrations' {
    Reset-AdMocks
    $script:spnOwners['HOST/TSTALIAS1'] = [pscustomobject]@{ DistinguishedName = 'CN=OtherServer,CN=Computers,DC=SITE,DC=EXAMPLE,DC=LOCAL'; SamAccountName = 'OtherServer$' }
    $result = Register-ShareMigAliasSpns -CifsServerName 'SMB-TS1' -Aliases 'TSTALIAS1' -Domain 'SITE.EXAMPLE.LOCAL' -DomainController '192.0.2.10' -Credential $testCredential
    if ($result.Success -or $result.Conflicts -ne 1) { return "unexpected result: $($result | ConvertTo-Json -Compress)" }
    if ($script:registeredSpns.Count -ne 0) { return "partial additions: $($script:registeredSpns -join ', ')" }
    if (-not ($script:loggedMessages -match 'SPN conflict: HOST/TSTALIAS1')) { return 'conflict was not logged' }
    return $true
}

Write-Host "`n=== Share Migration SPN Release (cross-domain GC replication) ===" -ForegroundColor Cyan

# Same NetBIOS name in a sibling/child domain of the same forest: DN suffix overlaps the parent domain.
$childDomainOwner  = [pscustomobject]@{ Spn = 'HOST/SMB-TS1'; DistinguishedName = 'CN=SMB-TS1,CN=Computers,DC=CHILD,DC=EXAMPLE,DC=LOCAL'; SamAccountName = 'SMB-TS1$' }
$parentDomainOwner = [pscustomobject]@{ Spn = 'HOST/SMB-TS1'; DistinguishedName = 'CN=SMB-TS1,CN=Computers,DC=EXAMPLE,DC=LOCAL'; SamAccountName = 'SMB-TS1$' }

Test-Case 'DN domain extraction keeps the full child-domain suffix' {
    $d = Get-ShareMigDnDomain -DistinguishedName 'CN=SMB-TS1,CN=Computers,DC=CHILD,DC=EXAMPLE,DC=LOCAL'
    if ($d -ne 'DC=CHILD,DC=EXAMPLE,DC=LOCAL') { return "got '$d'" }
    return $true
}

Test-Case 'LDAP filter values are escaped' {
    $v = ConvertTo-ShareMigLdapFilterValue -Value 'a*b(c)d\e'
    if ($v -ne 'a\2ab\28c\29d\5ce') { return "got '$v'" }
    return $true
}

Test-Case 'join SPN list covers CIFS name and aliases (short + FQDN)' {
    $spns = @(Get-ShareMigCifsSpns -Names 'SMB-TS1', 'TSTALIAS1' -Domain 'EXAMPLE.LOCAL')
    $expected = 'HOST/SMB-TS1,HOST/SMB-TS1.EXAMPLE.LOCAL,HOST/TSTALIAS1,HOST/TSTALIAS1.EXAMPLE.LOCAL'
    if (($spns -join ',') -ne $expected) { return "got $($spns -join ',')" }
    return $true
}

Test-Case 'same-name account in the joining domain is allowed (ONTAP reuses it)' {
    Reset-AdMocks
    $script:ownerQueue = [System.Collections.Generic.Queue[object]]::new()
    $script:ownerQueue.Enqueue(@($parentDomainOwner))
    Wait-ShareMigSpnRelease -DomainController '192.0.2.10' -CifsServerName 'SMB-TS1' -Domain 'EXAMPLE.LOCAL' -Credential $testCredential -TimeoutMinutes 1 -PollSeconds 0
    if ($script:sleepCalls -ne 0) { return "unexpected wait ($script:sleepCalls polls)" }
    return $true
}

Test-Case 'deleted source-domain account still on the GC is waited out until replication removes it' {
    Reset-AdMocks
    $script:ownerQueue = [System.Collections.Generic.Queue[object]]::new()
    $script:ownerQueue.Enqueue(@($childDomainOwner))
    $script:ownerQueue.Enqueue(@($childDomainOwner))
    $script:ownerQueue.Enqueue(@())
    Wait-ShareMigSpnRelease -DomainController '192.0.2.10' -CifsServerName 'SMB-TS1' -Domain 'EXAMPLE.LOCAL' -Credential $testCredential -TimeoutMinutes 5 -PollSeconds 0 -ReplicationHint 'repadmin /syncall x'
    if ($script:sleepCalls -ne 2) { return "expected 2 waits, got $script:sleepCalls" }
    if (-not ($script:loggedMessages -match 'DC=CHILD,DC=EXAMPLE,DC=LOCAL')) { return 'conflicting owner was not logged' }
    if (@($script:loggedMessages -match 'repadmin /syncall x').Count -ne 1) { return 'replication hint should be logged exactly once' }
    return $true
}

Test-Case 'SPN release wait times out with a clear error instead of attempting the join' {
    Reset-AdMocks
    $script:spnOwners['HOST/SMB-TS1'] = $childDomainOwner
    try {
        Wait-ShareMigSpnRelease -DomainController '192.0.2.10' -CifsServerName 'SMB-TS1' -Domain 'EXAMPLE.LOCAL' -Credential $testCredential -TimeoutMinutes 0 -PollSeconds 0
        return 'expected a timeout exception'
    } catch {
        if ($_.Exception.Message -notmatch 'not free on GC 192\.0\.2\.10' -or $_.Exception.Message -notmatch 'DC=CHILD') { return "unexpected message: $($_.Exception.Message)" }
    }
    return $true
}

Test-Case 'pre-check allows source + destination CIFS accounts but flags any other owner' {
    Reset-AdMocks
    $script:spnOwners['HOST/SMB-TS1']   = @($childDomainOwner, $parentDomainOwner)
    $script:spnOwners['HOST/TSTALIAS1'] = [pscustomobject]@{ DistinguishedName = 'CN=OLDFS,CN=Computers,DC=EXAMPLE,DC=LOCAL'; SamAccountName = 'OLDFS$' }
    $spns = @(Get-ShareMigCifsSpns -Names 'SMB-TS1', 'TSTALIAS1' -Domain 'EXAMPLE.LOCAL')
    $conflicts = @(Get-ShareMigSpnConflicts -DomainController '192.0.2.10' -Spns $spns -Credential $testCredential -AllowedAccounts 'SMB-TS1@CHILD.EXAMPLE.LOCAL', 'SMB-TS1@EXAMPLE.LOCAL')
    if ($conflicts.Count -ne 1 -or $conflicts[0].SamAccountName -ne 'OLDFS$') { return "unexpected conflicts: $($conflicts | ConvertTo-Json -Compress)" }
    return $true
}

Test-Case 'join identity prefers configured name, then snapshot, and falls back to config alias' {
    $pair = [pscustomobject]@{ DestinationCifsServerName = $null; DestinationVserver = 'SVM1' }
    $snap = [pscustomobject]@{ CifsServerName = 'SMB-TS1'; NetbiosAliases = @() }
    $id = Resolve-ShareMigJoinIdentity -Pair $pair -ExportedPair $snap -FallbackAlias 'TSTALIAS1'
    if ($id.CifsName -ne 'SMB-TS1' -or $id.SourceCifsName -ne 'SMB-TS1' -or (@($id.Aliases) -join ',') -ne 'TSTALIAS1') { return "unexpected: $($id | ConvertTo-Json -Compress)" }
    $pair.DestinationCifsServerName = 'NEW-TS1'
    $id = Resolve-ShareMigJoinIdentity -Pair $pair -ExportedPair $snap
    if ($id.CifsName -ne 'NEW-TS1' -or $id.SourceCifsName -ne 'SMB-TS1') { return "unexpected: $($id | ConvertTo-Json -Compress)" }
    return $true
}

Write-Host "`n=== Share Migration forced AD replication (auto-discovered run host) ===" -ForegroundColor Cyan

$parentCred = [pscredential]::new('admin@PARENT.EXAMPLE', (ConvertTo-SecureString 'unused' -AsPlainText -Force))
$childCred  = [pscredential]::new('admin@CHILD.PARENT.EXAMPLE', (ConvertTo-SecureString 'unused' -AsPlainText -Force))
$pushArgs = @{ SourceDsa = 'DC1.CHILD.PARENT.EXAMPLE'; NamingContext = 'DC=CHILD,DC=PARENT,DC=EXAMPLE'; DomainCredentials = @{ 'CHILD.PARENT.EXAMPLE' = $childCred; 'PARENT.EXAMPLE' = $parentCred } }

function Reset-PushMocks {
    $script:invokedHosts = [System.Collections.Generic.List[string]]::new()
    $script:unreachable = @()
    $script:winrmFail = @()
    $script:remoteResult = @{}
    $script:candidates = @(
        [pscustomobject]@{ HostName = 'pdc.parent.example';  Domain = 'PARENT.EXAMPLE';       Role = 'PDC emulator'; Credential = $parentCred }
        [pscustomobject]@{ HostName = 'dc2.parent.example';  Domain = 'PARENT.EXAMPLE';       Role = 'DC (Hub)';     Credential = $parentCred }
        [pscustomobject]@{ HostName = 'pdc.child.example';   Domain = 'CHILD.PARENT.EXAMPLE'; Role = 'PDC emulator'; Credential = $childCred }
    )
}
function Get-ShareMigReplicationHostCandidates { param($DomainCredentials) $script:candidates }
function Test-ShareMigTcpPort { param($HostName, $Port, $TimeoutMs) -not ($script:unreachable -contains $HostName) }
function Invoke-Command {
    param($ComputerName, $Credential, $ScriptBlock, $ArgumentList, $ErrorAction)
    $script:invokedHosts.Add($ComputerName)
    if ($script:winrmFail -contains $ComputerName) { throw "WinRM cannot complete the operation on $ComputerName" }
    if ($script:remoteResult.ContainsKey($ComputerName)) { return $script:remoteResult[$ComputerName] }
    return [pscustomobject]@{ RunHost = $ComputerName; Errors = @(); Fatal = $null }
}

Test-Case 'push runs on the parent-domain PDC emulator first' {
    Reset-AdMocks; Reset-PushMocks
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if (-not $ok -or ($script:invokedHosts -join ',') -ne 'pdc.parent.example') { return "hosts: $($script:invokedHosts -join ',')" }
    return $true
}

Test-Case 'unreachable/failed WinRM falls back to another DC of the same domain' {
    Reset-AdMocks; Reset-PushMocks
    $script:unreachable = @('pdc.parent.example')
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if (-not $ok -or ($script:invokedHosts -join ',') -ne 'dc2.parent.example') { return "hosts: $($script:invokedHosts -join ',')" }
    Reset-AdMocks; Reset-PushMocks
    $script:winrmFail = @('pdc.parent.example')
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if (-not $ok -or ($script:invokedHosts -join ',') -ne 'pdc.parent.example,dc2.parent.example') { return "hosts: $($script:invokedHosts -join ',')" }
    return $true
}

Test-Case 'credential-level failure skips the rest of that domain and falls back to the subdomain' {
    Reset-AdMocks; Reset-PushMocks
    $script:remoteResult['pdc.parent.example'] = [pscustomobject]@{ RunHost = 'PDC'; Errors = @(); Fatal = 'Access is denied.' }
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if (-not $ok -or ($script:invokedHosts -join ',') -ne 'pdc.parent.example,pdc.child.example') { return "hosts: $($script:invokedHosts -join ',')" }
    return $true
}

Test-Case 'unreachable replication partners are warnings, not failures' {
    Reset-AdMocks; Reset-PushMocks
    $script:remoteResult['pdc.parent.example'] = [pscustomobject]@{ RunHost = 'PDC'; Errors = @('BRDC -> X: The RPC server is unavailable.'); Fatal = $null }
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if (-not $ok) { return 'push should report success' }
    if (-not ($script:loggedMessages -match '^\[WARN\] Replication partner error \(ignored\): BRDC')) { return 'partner error not logged as WARN' }
    return $true
}

Test-Case 'no reachable run host returns $false without throwing' {
    Reset-AdMocks; Reset-PushMocks
    $script:unreachable = @('pdc.parent.example', 'dc2.parent.example', 'pdc.child.example')
    $ok = Invoke-ShareMigAdReplicationPush @pushArgs
    if ($ok -or $script:invokedHosts.Count -ne 0) { return "unexpected: ok=$ok hosts=$($script:invokedHosts -join ',')" }
    return $true
}

Test-Case 'SPN wait forces replication once on the first conflict, then re-checks immediately' {
    Reset-AdMocks; Reset-PushMocks
    $script:ownerQueue = [System.Collections.Generic.Queue[object]]::new()
    $script:ownerQueue.Enqueue(@($childDomainOwner))
    $script:ownerQueue.Enqueue(@($childDomainOwner))
    $script:ownerQueue.Enqueue(@())
    Wait-ShareMigSpnRelease -DomainController '192.0.2.10' -CifsServerName 'SMB-TS1' -Domain 'EXAMPLE.LOCAL' -Credential $testCredential -TimeoutMinutes 5 -PollSeconds 0 -ReplicationPush $pushArgs
    if ($script:invokedHosts.Count -ne 1) { return "push ran $($script:invokedHosts.Count) times" }
    if ($script:sleepCalls -ne 1) { return "expected 1 wait after the push, got $script:sleepCalls" }
    return $true
}

Test-Case 'SPN wait does not force replication when no conflict exists' {
    Reset-AdMocks; Reset-PushMocks
    Wait-ShareMigSpnRelease -DomainController '192.0.2.10' -CifsServerName 'SMB-TS1' -Domain 'EXAMPLE.LOCAL' -Credential $testCredential -TimeoutMinutes 1 -PollSeconds 0 -ReplicationPush $pushArgs
    if ($script:invokedHosts.Count -ne 0) { return 'push should not run' }
    return $true
}

Write-Host "`n=== Share Migration import target / AD Web Services fallback ===" -ForegroundColor Cyan

# GUI launches workflow modes with the default -Target Both
$Target = 'Both'
$emptySnapshot = Join-Path ([System.IO.Path]::GetTempPath()) "sharemig-test-$([guid]::NewGuid()).json"
'{ "Pairs": [] }' | Set-Content -LiteralPath $emptySnapshot
$emptyConfig = [pscustomobject]@{ ShareMigration = [pscustomobject]@{ GroupNamePrefix = 'X'; Pairs = @() } }
function Get-ADDomain { param($Server, $Credential, $ErrorAction) $script:adDomainServer = $Server; [pscustomobject]@{ NetBIOSName = 'EXAMPLE' } }

Test-Case 'workflow import with an explicit target works even when -Target is Both' {
    $null = Import-ShareMigration -SnapshotFile $emptySnapshot -Config $emptyConfig -WorkspaceRoot $repoRoot -ImportTarget Destination
    return $true
}

Test-Case 'plain Import mode with -Target Both is still rejected' {
    try {
        $null = Import-ShareMigration -SnapshotFile $emptySnapshot -Config $emptyConfig -WorkspaceRoot $repoRoot
        return 'expected an exception'
    } catch {
        if ($_.Exception.Message -notmatch 'Target Both is not supported') { return "unexpected: $($_.Exception.Message)" }
    }
    return $true
}

Test-Case 'AD connection keeps the configured DC when AD Web Services is reachable' {
    Reset-AdMocks; Reset-PushMocks
    $dc = Test-ShareMigAdConnection -Domain 'PARENT.EXAMPLE' -PreferredController '192.0.2.10' -Credential $parentCred
    if ($dc -ne '192.0.2.10' -or $script:adDomainServer -ne '192.0.2.10') { return "got $dc" }
    return $true
}

Test-Case 'AD connection falls back to a discovered DC (PDC first) when 9389 is blocked on the configured DC' {
    Reset-AdMocks; Reset-PushMocks
    $script:unreachable = @('192.0.2.10', 'pdc.parent.example')
    $script:ShareMigLogFile = 'mock.log'
    $dc = Test-ShareMigAdConnection -Domain 'PARENT.EXAMPLE' -PreferredController '192.0.2.10' -Credential $parentCred
    $script:ShareMigLogFile = $null
    if ($dc -ne 'dc2.parent.example') { return "got $dc" }
    if (-not ($script:loggedMessages -match 'AD DC for group operations in PARENT\.EXAMPLE: dc2\.parent\.example .*192\.0\.2\.10 has no AD Web Services')) { return 'fallback was not logged' }
    return $true
}

Test-Case 'startup fallback is deferred to the log header instead of printing before it' {
    Reset-AdMocks; Reset-PushMocks
    $script:unreachable = @('192.0.2.10')
    $script:ShareMigAdDcNote = $null
    $dc = Test-ShareMigAdConnection -Domain 'PARENT.EXAMPLE' -PreferredController '192.0.2.10' -Credential $parentCred
    if ($dc -ne 'pdc.parent.example') { return "got $dc" }
    if ($script:loggedMessages.Count -ne 0) { return "logged early: $($script:loggedMessages -join ' | ')" }
    if ($script:ShareMigAdDcNote -notmatch 'PDC emulator; 192\.0\.2\.10 has no AD Web Services') { return "note: $script:ShareMigAdDcNote" }
    return $true
}

Remove-Item -LiteralPath $emptySnapshot -ErrorAction SilentlyContinue

Write-Host "`nTotal: $pass passed, $fail failed" -ForegroundColor $(if ($fail -eq 0) { 'Green' } else { 'Red' })
if ($fail -gt 0) { exit 1 }