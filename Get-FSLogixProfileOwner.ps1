<#
.SYNOPSIS
    "Sidder" equivalent for FSLogix profile containers.
    Parses FSLogix VHD(X) profile folder/file names and reports the SID + username
    encoded in them, for either supported naming convention - and optionally
    checks whether each account is enabled, disabled, or deleted in AD.

.DESCRIPTION
    FSLogix profile containers are named using one of two conventions:

      Default:                      S-1-5-21-...-1234_John.Doe
      FlipFlopProfileDirectoryName: John.Doe_S-1-5-21-...-1234

    This script detects the SID inside the name (regardless of position), splits
    off the username portion, and optionally:
      - resolves the SID to its current NTAccount name (-ResolveSID)
      - queries AD for the account status (-CheckADStatus): Enabled / Disabled /
        Not in AD (deleted / orphaned).

.PARAMETER Path
    Root folder containing FSLogix profile containers
    (e.g. \\fileserver\FSLogixProfiles$).

.PARAMETER IncludeFiles
    Also recurse into each profile folder and parse the inner Profile_<SID>.vhd(x)
    / ODFC_<SID>.vhd(x) files, not just the top-level container folder.

.PARAMETER ResolveSID
    Translate each SID to its NTAccount name and flag mismatches against the name
    embedded in the folder.

.PARAMETER CheckADStatus
    Query Active Directory for each SID and report Enabled / Disabled / Not in AD.
    Uses the ActiveDirectory RSAT module if present, otherwise a Global Catalog
    search (no RSAT required). The machine must be able to reach a domain controller.

.PARAMETER ExportCsv
    Optional path to write the results out as CSV.

.EXAMPLE
    .\Get-FSLogixProfileOwner.ps1 -Path "\\fileserver\FSLogixProfiles$"

.EXAMPLE
    .\Get-FSLogixProfileOwner.ps1 -Path "D:\FSLogix" -CheckADStatus

.EXAMPLE
    .\Get-FSLogixProfileOwner.ps1 -Path "D:\FSLogix" -CheckADStatus -ExportCsv .\report.csv
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [switch]$IncludeFiles,

    [switch]$ResolveSID,

    [switch]$CheckADStatus,

    [string]$ExportCsv
)

$sidPattern             = 'S-1-\d+(?:-\d+)+'
$script:adCache         = @{}
$script:adModuleChecked = $false
$script:adModuleAvailable = $false

function Get-FSLogixIdentity {
    param([string]$Name)

    $baseName = $Name -replace '\.(vhd|vhdx)$', ''
    $baseName = $baseName -replace '^(Profile|ODFC)_', ''

    if ($baseName -notmatch $sidPattern) { return $null }
    $sid = $Matches[0]

    if ($baseName.StartsWith($sid)) {
        $remainder = $baseName.Substring($sid.Length)
        $format    = 'SID_Username'
    }
    elseif ($baseName.EndsWith($sid)) {
        $remainder = $baseName.Substring(0, $baseName.Length - $sid.Length)
        $format    = 'Username_SID'
    }
    else {
        $remainder = $baseName.Replace($sid, '')
        $format    = 'Unrecognized'
    }

    [PSCustomObject]@{
        SID      = $sid
        Username = $remainder.Trim('_')
        Format   = $format
    }
}

function Get-ContainerSizeGB {
    param($Item)
    try {
        if ($Item.PSIsContainer) {
            $disks = Get-ChildItem -Path $Item.FullName -Recurse -File -Include '*.vhd', '*.vhdx' -ErrorAction SilentlyContinue
            if ($disks) {
                $bytes = ($disks | Measure-Object -Property Length -Sum).Sum
                return [math]::Round($bytes / 1GB, 2)
            }
            return $null
        }
        return [math]::Round($Item.Length / 1GB, 2)
    }
    catch { return $null }
}

function Get-ADAccountStatus {
    param([string]$Sid)

    if ($script:adCache.ContainsKey($Sid)) { return $script:adCache[$Sid] }

    $result = [PSCustomObject]@{ Status = 'Unknown'; Account = '' }

    try { $sidObj = New-Object System.Security.Principal.SecurityIdentifier($Sid) }
    catch {
        $result.Status = 'Invalid SID'
        $script:adCache[$Sid] = $result
        return $result
    }

    if (-not $script:adModuleChecked) {
        $script:adModuleAvailable = [bool](Get-Module -ListAvailable -Name ActiveDirectory)
        $script:adModuleChecked   = $true
    }

    # Preferred: ActiveDirectory module
    if ($script:adModuleAvailable) {
        try {
            Import-Module ActiveDirectory -ErrorAction Stop -WarningAction SilentlyContinue
            $u = Get-ADUser -Identity $Sid -Properties Enabled -ErrorAction Stop
            $result.Account = $u.SamAccountName
            $result.Status  = if ($u.Enabled) { 'Enabled' } else { 'Disabled' }
            $script:adCache[$Sid] = $result
            return $result
        }
        catch {
            if ($_.Exception.GetType().Name -eq 'ADIdentityNotFoundException') {
                $result.Status = 'Not in AD'
                $script:adCache[$Sid] = $result
                return $result
            }
        }
    }

    # Fallback: Global Catalog directory search (no RSAT required)
    try {
        $bytes = New-Object 'byte[]' $sidObj.BinaryLength
        $sidObj.GetBinaryForm($bytes, 0)
        $escaped = ($bytes | ForEach-Object { '\{0:x2}' -f $_ }) -join ''

        $rootDse  = New-Object System.DirectoryServices.DirectoryEntry('LDAP://RootDSE')
        $forestDn = $rootDse.Properties['rootDomainNamingContext'].Value
        if (-not $forestDn) { throw 'No forest naming context (machine not domain-joined?)' }

        $searcher = New-Object System.DirectoryServices.DirectorySearcher
        $searcher.SearchRoot = New-Object System.DirectoryServices.DirectoryEntry("GC://$forestDn")
        $searcher.Filter     = "(objectSid=$escaped)"
        [void]$searcher.PropertiesToLoad.Add('userAccountControl')
        [void]$searcher.PropertiesToLoad.Add('sAMAccountName')

        $found = $searcher.FindOne()
        if ($null -eq $found) {
            $result.Status = 'Not in AD'
        }
        else {
            if ($found.Properties['samaccountname'].Count) {
                $result.Account = [string]$found.Properties['samaccountname'][0]
            }
            $uac = [int]$found.Properties['useraccountcontrol'][0]
            $result.Status = if (($uac -band 2) -ne 0) { 'Disabled' } else { 'Enabled' }
        }
    }
    catch {
        $result.Status = 'AD query error'
    }

    $script:adCache[$Sid] = $result
    return $result
}

if (-not (Test-Path -Path $Path)) {
    throw "Path '$Path' was not found or is not accessible."
}

$items = @(Get-ChildItem -Path $Path -Directory -ErrorAction SilentlyContinue)

if ($IncludeFiles) {
    $items += Get-ChildItem -Path $Path -Recurse -File -Include '*.vhd', '*.vhdx' -ErrorAction SilentlyContinue
}

$results = foreach ($item in $items) {
    $identity = Get-FSLogixIdentity -Name $item.BaseName

    if (-not $identity) {
        Write-Warning "Could not find a SID in '$($item.Name)' - skipped."
        continue
    }

    $resolvedAccount = $null
    $mismatch        = $false
    $adStatus        = $null

    if ($ResolveSID) {
        try {
            $ntAccount       = (New-Object System.Security.Principal.SecurityIdentifier($identity.SID)).Translate([System.Security.Principal.NTAccount])
            $resolvedAccount = $ntAccount.Value
            $shortResolved   = ($resolvedAccount -split '\\')[-1]
            if ($identity.Username -and ($shortResolved -ne $identity.Username)) { $mismatch = $true }
        }
        catch {
            $resolvedAccount = 'UNRESOLVED'
        }
    }

    if ($CheckADStatus) {
        $ad       = Get-ADAccountStatus -Sid $identity.SID
        $adStatus = $ad.Status
        if (-not $resolvedAccount -and $ad.Account) { $resolvedAccount = $ad.Account }
        if ($ad.Account -and $identity.Username -and
            ((($ad.Account -split '\\')[-1]) -ne $identity.Username)) { $mismatch = $true }
    }

    [PSCustomObject]@{
        Path            = $item.FullName
        SID             = $identity.SID
        UsernameInName  = $identity.Username
        NamingFormat    = $identity.Format
        ResolvedAccount = $resolvedAccount
        ADStatus        = $adStatus
        Mismatch        = $mismatch
        IsFile          = -not $item.PSIsContainer
        SizeGB          = Get-ContainerSizeGB -Item $item
    }
}

$results = $results | Sort-Object UsernameInName

$results | Format-Table -AutoSize

if ($CheckADStatus) {
    $disabled = @($results | Where-Object { $_.ADStatus -eq 'Disabled' }).Count
    $orphan   = @($results | Where-Object { $_.ADStatus -eq 'Not in AD' }).Count
    Write-Host ("`nAD summary: {0} disabled, {1} not in AD (orphaned) out of {2} profile(s)." -f `
        $disabled, $orphan, @($results).Count) -ForegroundColor Cyan
}

if ($ExportCsv) {
    $results | Export-Csv -Path $ExportCsv -NoTypeInformation -Encoding UTF8
    Write-Host "Exported $(@($results).Count) rows to $ExportCsv" -ForegroundColor Green
}
