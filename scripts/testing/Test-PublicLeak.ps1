<#
.SYNOPSIS
    Find real site data in files that git publishes, before it reaches the public repository.
.DESCRIPTION
    Collects the real values that live only in gitignored files - config.json, Config_*.json,
    credentials\credentials.json - plus the Windows user and domain names and any extra words
    listed in leak-terms-local.txt (gitignored, one term per line). Then searches for them in:
      (default)  every tracked file in the working tree
      -Staged    the lines added in the staged diff (run before git commit)
      -History   every commit reachable from origin/main (what GitHub already has)
    Values that also appear in a *.template.json file count as placeholders and are skipped.
    Secret values are never printed; the config key that holds them is shown instead.
.PARAMETER Root
    Workspace root that holds the gitignored files. Default: two levels above this script.
.EXAMPLE
    .\scripts\testing\Test-PublicLeak.ps1 -Staged
.EXAMPLE
    .\scripts\testing\Test-PublicLeak.ps1 -History
.OUTPUTS
    Exit code 0 when nothing is found, 1 when a real value is found.
#>
[CmdletBinding()]
param(
    [switch]$Staged,
    [switch]$History,
    [string]$Root = (Resolve-Path "$PSScriptRoot\..\..").Path
)

$secretKey  = 'pass|pwd|secret|token|apikey|api_key|privatekey'
$nameKey    = 'cluster|alias|vserver|cifs|server|host|address|ip$|domain|user|netbios|sitename|dfs|share|path|volumes|appid|^src$|^dst$|description|modules'
$skipKey    = '^_comment|credentialname|credentialprefix|api_cred|discoverymode|worksheet|writemode|outputsuffix|pathcolumn|exportroot|logroot|sharefilter|vaultfile|snapmirrorgroup|oupath|organizationalunit|^\w*ou$|groupname'
$generic    = 'true','false','null','none','default','admin','root','test','vault','ndmp','ontap','local',
              'http','https','example','cluster','svm','volume','backup','share','users','domain','documents','code'

$terms = @{}
$placeholders = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$repoNames    = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($p in git -C $Root ls-files) { foreach ($part in $p -split '/') { [void]$repoNames.Add($part) } }
$ignoreFile = Join-Path $Root '.gitignore'
if (Test-Path $ignoreFile) {
    foreach ($line in Get-Content $ignoreFile) { foreach ($part in $line -split '[/*!]+') { if ($part) { [void]$repoNames.Add($part.Trim()) } } }
}

function Get-JsonStrings($node, [string]$path) {
    if ($null -eq $node) { return }
    if ($node -is [string]) { [pscustomobject]@{ Path = $path; Value = $node }; return }
    if ($node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $node.PSObject.Properties) { Get-JsonStrings $p.Value "$path.$($p.Name)" }
        return
    }
    if ($node -is [System.Collections.IEnumerable]) {
        $i = 0; foreach ($n in $node) { Get-JsonStrings $n "$path[$i]"; $i++ }
    }
}

function Add-Term([string]$value, [string]$source) {
    $v = $value.Trim()
    if ($v.Length -lt 4 -or $v -match '[<>{}\s\\/]' -or $generic -contains $v.ToLower()) { return }
    if ($v -match '^[\d.:-]+$' -and $v -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return }
    if ($placeholders.Contains($v)) { return }
    if (-not $terms.ContainsKey($v)) { $terms[$v] = $source }
}

function Add-Value([string]$value, [string]$source) {
    $v = $value.Trim()
    if ($v -match '^\\\\([^\\]+)\\([^\\]+)') { Add-Term $Matches[1] $source; Add-Term $Matches[2] $source }
    if ($v -match '[\\/]') {
        foreach ($seg in $v -split '[\\/]+') {
            if ($seg -match '\d|_' -and $seg -notmatch '\.[A-Za-z0-9]{1,5}$' -and -not $repoNames.Contains($seg)) { Add-Term $seg $source }
        }
        return
    }
    if ($v -match '\s') {
        foreach ($tok in $v -split '[\s,;()]+') { if ($tok -match '[A-Za-z]' -and $tok -match '\d') { Add-Term $tok $source } }
        return
    }
    Add-Term $v $source
    if ($v -match '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' -and $v -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        foreach ($label in $v.Split('.')) { Add-Term $label $source }
    }
}

Get-ChildItem -Path $Root -Filter '*.template.json' -File -ErrorAction SilentlyContinue | ForEach-Object {
    Get-JsonStrings (Get-Content $_.FullName -Raw | ConvertFrom-Json) '' | ForEach-Object { [void]$placeholders.Add($_.Value.Trim()) }
}

foreach ($rel in 'config.json', 'Config_DFSCleanup.json', 'Config_shareMig.json', 'credentials\credentials.json') {
    $file = Join-Path $Root $rel
    if (-not (Test-Path $file)) { continue }
    foreach ($s in Get-JsonStrings (Get-Content $file -Raw | ConvertFrom-Json) $rel) {
        $key = ($s.Path -replace '\[\d+\]', '' -split '\.')[-1]
        if ($key -match $secretKey) { Add-Term $s.Value "<secret: $($s.Path)>"; continue }
        if ($key -match $skipKey -or $key -notmatch $nameKey) { continue }
        Add-Value $s.Value $null
    }
}

foreach ($v in $env:USERNAME, $env:USERDOMAIN, $env:USERDNSDOMAIN) { if ($v) { Add-Value $v $null } }

$extra = Join-Path $Root 'leak-terms-local.txt'
if (Test-Path $extra) {
    Get-Content $extra | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*#' } | ForEach-Object { Add-Term $_ '<leak-terms-local.txt>' }
}

if ($terms.Count -eq 0) { Write-Warning "No real values found under $Root (is config.json present?)."; exit 0 }

$alternation = ($terms.Keys | Sort-Object Length -Descending | ForEach-Object { [regex]::Escape($_) }) -join '|'
$rx = [regex]::new("(?<![A-Za-z0-9])($alternation)(?![A-Za-z0-9])", 'IgnoreCase')
$label = @{}
foreach ($kv in $terms.GetEnumerator()) { $label[$kv.Key.ToLower()] = if ($kv.Value -like '<secret:*') { $kv.Value } else { $kv.Key } }

$hits = [System.Collections.Generic.List[string]]::new()
function Find-InLine([string]$where, [string]$line) {
    foreach ($m in $rx.Matches($line)) { $hits.Add("$where  ->  $($label[$m.Value.ToLower()])") }
}

if ($Staged -or $History) {
    $raw = if ($Staged) { git -C $Root diff --cached -U0 --no-color } else { git -C $Root log -p --no-color --format='commit %h %s' origin/main }
    $commit = ''; $file = ''
    foreach ($line in $raw) {
        if ($line -match '^commit (\w+)') { $commit = $Matches[1]; Find-InLine "commit $commit (message)" $line; continue }
        if ($line -match '^\+\+\+ b/(.+)$') { $file = $Matches[1]; continue }
        if ($line -match '^\+(?!\+\+)') { Find-InLine ("{0}{1}" -f ($(if ($commit) { "$commit " } else { '' })), $file) $line.Substring(1) }
    }
} else {
    foreach ($rel in git -C $Root ls-files) {
        $full = Join-Path $Root $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $bytes = [IO.File]::ReadAllBytes($full)
        if ($bytes.Length -eq 0 -or [Array]::IndexOf($bytes, [byte]0) -ge 0) { continue }
        $n = 0
        foreach ($line in [IO.File]::ReadAllLines($full)) { $n++; Find-InLine "${rel}:$n" $line }
    }
}

$scope = if ($Staged) { 'staged changes' } elseif ($History) { 'origin/main history' } else { 'tracked files' }
if ($hits.Count -eq 0) {
    Write-Host "Clean: no real values from the gitignored files found in $scope ($($terms.Count) terms checked)." -ForegroundColor Green
    exit 0
}
Write-Host "Found $($hits.Count) real value(s) in $scope ($($terms.Count) terms checked):" -ForegroundColor Red
$hits | Sort-Object -Unique | ForEach-Object { Write-Host "  $_" }
exit 1
