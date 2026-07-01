<#
.SYNOPSIS
    FSLogix Profile Owner Lookup - GUI edition ("Sidder" equivalent for FSLogix).

.DESCRIPTION
    Graphical tool to scan a folder of FSLogix profile containers and report the
    SID + username encoded in each container name, for both supported naming
    conventions:

        Default:                       S-1-5-21-...-1234_John.Doe
        FlipFlopProfileDirectoryName:  John.Doe_S-1-5-21-...-1234

    In addition to reading the name, it can query Active Directory to report
    whether each account is Enabled, Disabled, or no longer exists (deleted) -
    useful for finding orphaned profile containers you can clean up.

    On launch the path defaults to the current working directory. Point it
    anywhere with Browse, tick the AD check, then export the results to CSV.

    Designed to be compiled to a standalone .exe with ps2exe (see Build-Exe.ps1),
    but also runs directly:  powershell -STA .\Get-FSLogixProfileOwnerGUI.ps1
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------------------
#  Core parsing logic (shared with the CLI version)
# ---------------------------------------------------------------------------
$script:sidPattern        = 'S-1-\d+(?:-\d+)+'
$script:adCache           = @{}
$script:adModuleChecked   = $false
$script:adModuleAvailable = $false

function Get-FSLogixIdentity {
    param([string]$Name)

    $baseName = $Name -replace '\.(vhd|vhdx)$', ''
    $baseName = $baseName -replace '^(Profile|ODFC)_', ''

    if ($baseName -notmatch $script:sidPattern) { return $null }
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

# ---------------------------------------------------------------------------
#  Size of a profile container. For a folder, sums the .vhd(x) disk file(s)
#  inside it (a folder itself has no size); for a file, uses the file length.
#  Note: for dynamic VHDX this is the current on-disk footprint, not the max.
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
#  AD account status: Enabled / Disabled / Not in AD (deleted) / errors
#  Uses the ActiveDirectory module when available, otherwise falls back to a
#  Global-Catalog directory search (no RSAT required).
# ---------------------------------------------------------------------------
function Get-ADAccountStatus {
    param([string]$Sid)

    if ($script:adCache.ContainsKey($Sid)) { return $script:adCache[$Sid] }

    $result = [PSCustomObject]@{ Status = 'Unknown'; Account = '' }

    # Validate the SID string first
    try { $sidObj = New-Object System.Security.Principal.SecurityIdentifier($Sid) }
    catch {
        $result.Status = 'Invalid SID'
        $script:adCache[$Sid] = $result
        return $result
    }

    # Determine (once) whether the ActiveDirectory module is present
    if (-not $script:adModuleChecked) {
        $script:adModuleAvailable = [bool](Get-Module -ListAvailable -Name ActiveDirectory)
        $script:adModuleChecked   = $true
    }

    # --- Preferred path: ActiveDirectory module -----------------------------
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
            # "not found" => account was deleted; anything else falls through
            if ($_.Exception.GetType().Name -eq 'ADIdentityNotFoundException') {
                $result.Status = 'Not in AD'
                $script:adCache[$Sid] = $result
                return $result
            }
        }
    }

    # --- Fallback: Global Catalog directory search (no RSAT needed) ---------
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
            # bit 0x2 = ACCOUNTDISABLE
            $result.Status = if (($uac -band 2) -ne 0) { 'Disabled' } else { 'Enabled' }
        }
    }
    catch {
        $result.Status = 'AD query error'
    }

    $script:adCache[$Sid] = $result
    return $result
}

function Invoke-FSLogixScan {
    param(
        [string]$Path,
        [bool]$IncludeFiles,
        [bool]$ResolveSID,
        [bool]$CheckAD
    )

    $items = @(Get-ChildItem -Path $Path -Directory -ErrorAction SilentlyContinue)
    if ($IncludeFiles) {
        $items += Get-ChildItem -Path $Path -Recurse -File -Include '*.vhd', '*.vhdx' -ErrorAction SilentlyContinue
    }

    $out = New-Object System.Collections.Generic.List[Object]

    foreach ($item in $items) {
        $identity = Get-FSLogixIdentity -Name $item.BaseName
        if (-not $identity) { continue }

        $resolved = ''
        $mismatch = $false
        $adStatus = ''

        if ($ResolveSID) {
            try {
                $nt       = (New-Object System.Security.Principal.SecurityIdentifier($identity.SID)).Translate([System.Security.Principal.NTAccount])
                $resolved = $nt.Value
                $short    = ($resolved -split '\\')[-1]
                if ($identity.Username -and ($short -ne $identity.Username)) { $mismatch = $true }
            }
            catch { $resolved = 'UNRESOLVED' }
        }

        if ($CheckAD) {
            $ad       = Get-ADAccountStatus -Sid $identity.SID
            $adStatus = $ad.Status
            if (-not $resolved -and $ad.Account) { $resolved = $ad.Account }
            if ($ad.Account -and $identity.Username -and
                ((($ad.Account -split '\\')[-1]) -ne $identity.Username)) { $mismatch = $true }
        }

        $out.Add([PSCustomObject]@{
            Username        = $identity.Username
            SID             = $identity.SID
            NamingFormat    = $identity.Format
            ResolvedAccount = $resolved
            ADStatus        = $adStatus
            Mismatch        = $mismatch
            IsFile          = -not $item.PSIsContainer
            SizeGB          = Get-ContainerSizeGB -Item $item
            Path            = $item.FullName
        })
    }

    return $out
}

# ---------------------------------------------------------------------------
#  Form
# ---------------------------------------------------------------------------
$form                 = New-Object System.Windows.Forms.Form
$form.Text            = 'FSLogix Profile Owner Lookup'
$form.Size            = New-Object System.Drawing.Size(1040, 620)
$form.MinimumSize     = New-Object System.Drawing.Size(820, 460)
$form.StartPosition   = 'CenterScreen'
$form.Font            = New-Object System.Drawing.Font('Segoe UI', 9)

$tip = New-Object System.Windows.Forms.ToolTip

# --- Path label
$lblPath          = New-Object System.Windows.Forms.Label
$lblPath.Text     = 'Profile folder:'
$lblPath.Location = New-Object System.Drawing.Point(12, 16)
$lblPath.AutoSize = $true
$form.Controls.Add($lblPath)

# --- Path textbox (defaults to current working directory)
$txtPath          = New-Object System.Windows.Forms.TextBox
$txtPath.Location = New-Object System.Drawing.Point(95, 13)
$txtPath.Size     = New-Object System.Drawing.Size(710, 24)
$txtPath.Anchor   = 'Top, Left, Right'
$txtPath.Text     = (Get-Location).Path
$form.Controls.Add($txtPath)

# --- Browse button
$btnBrowse          = New-Object System.Windows.Forms.Button
$btnBrowse.Text     = 'Browse...'
$btnBrowse.Location = New-Object System.Drawing.Point(815, 12)
$btnBrowse.Size     = New-Object System.Drawing.Size(90, 26)
$btnBrowse.Anchor   = 'Top, Right'
$form.Controls.Add($btnBrowse)

# --- Scan button
$btnScan           = New-Object System.Windows.Forms.Button
$btnScan.Text      = 'Scan'
$btnScan.Location  = New-Object System.Drawing.Point(912, 12)
$btnScan.Size      = New-Object System.Drawing.Size(100, 26)
$btnScan.Anchor    = 'Top, Right'
$btnScan.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
$btnScan.ForeColor = [System.Drawing.Color]::White
$btnScan.FlatStyle = 'Flat'
$form.Controls.Add($btnScan)

# --- Options row
$chkFiles          = New-Object System.Windows.Forms.CheckBox
$chkFiles.Text     = 'Include inner .vhd(x) files'
$chkFiles.Location = New-Object System.Drawing.Point(95, 46)
$chkFiles.AutoSize = $true
$form.Controls.Add($chkFiles)

$chkResolve          = New-Object System.Windows.Forms.CheckBox
$chkResolve.Text     = 'Resolve SID to name'
$chkResolve.Location = New-Object System.Drawing.Point(270, 46)
$chkResolve.AutoSize = $true
$form.Controls.Add($chkResolve)

$chkADStatus          = New-Object System.Windows.Forms.CheckBox
$chkADStatus.Text     = 'Check AD account status'
$chkADStatus.Location = New-Object System.Drawing.Point(430, 46)
$chkADStatus.AutoSize = $true
$form.Controls.Add($chkADStatus)
$tip.SetToolTip($chkADStatus,
    "Queries Active Directory for each SID and reports whether the account is" + [Environment]::NewLine +
    "Enabled, Disabled, or no longer exists (Not in AD / orphaned profile)." + [Environment]::NewLine +
    "Uses the ActiveDirectory RSAT module if installed, otherwise a Global" + [Environment]::NewLine +
    "Catalog search. The machine must be able to reach a domain controller.")

# --- Filter box
$lblFilter          = New-Object System.Windows.Forms.Label
$lblFilter.Text     = 'Filter:'
$lblFilter.Location = New-Object System.Drawing.Point(660, 47)
$lblFilter.AutoSize = $true
$lblFilter.Anchor   = 'Top, Right'
$form.Controls.Add($lblFilter)

$txtFilter          = New-Object System.Windows.Forms.TextBox
$txtFilter.Location = New-Object System.Drawing.Point(705, 44)
$txtFilter.Size     = New-Object System.Drawing.Size(307, 24)
$txtFilter.Anchor   = 'Top, Right'
$form.Controls.Add($txtFilter)

# --- Results grid
$grid                        = New-Object System.Windows.Forms.DataGridView
$grid.Location               = New-Object System.Drawing.Point(12, 78)
$grid.Size                   = New-Object System.Drawing.Size(1000, 460)
$grid.Anchor                 = 'Top, Bottom, Left, Right'
$grid.ReadOnly               = $true
$grid.AllowUserToAddRows     = $false
$grid.AllowUserToDeleteRows  = $false
$grid.SelectionMode          = 'FullRowSelect'
$grid.AutoSizeColumnsMode    = 'Fill'
$grid.RowHeadersVisible      = $false
$grid.BackgroundColor        = [System.Drawing.Color]::White
$grid.AlternatingRowsDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(245, 247, 250)
$form.Controls.Add($grid)

# --- Status bar
$status          = New-Object System.Windows.Forms.Label
$status.Location = New-Object System.Drawing.Point(12, 548)
$status.Size     = New-Object System.Drawing.Size(640, 22)
$status.Anchor   = 'Bottom, Left'
$status.Text     = 'Ready.'
$form.Controls.Add($status)

# --- Export button
$btnExport          = New-Object System.Windows.Forms.Button
$btnExport.Text     = 'Export CSV...'
$btnExport.Location = New-Object System.Drawing.Point(892, 546)
$btnExport.Size     = New-Object System.Drawing.Size(120, 28)
$btnExport.Anchor   = 'Bottom, Right'
$btnExport.Enabled  = $false
$form.Controls.Add($btnExport)

# ---------------------------------------------------------------------------
#  State + helpers
# ---------------------------------------------------------------------------
$script:currentResults = @()

function Update-Grid {
    param($Data)

    $grid.DataSource = $null
    if (-not $Data -or $Data.Count -eq 0) {
        $status.Text = 'No FSLogix profiles found in this folder.'
        return
    }

    $dt = New-Object System.Data.DataTable
    foreach ($col in 'Username','SID','NamingFormat','ResolvedAccount','ADStatus','Mismatch','IsFile','SizeGB','Path') {
        [void]$dt.Columns.Add($col)
    }
    foreach ($row in $Data) {
        [void]$dt.Rows.Add($row.Username, $row.SID, $row.NamingFormat, $row.ResolvedAccount,
                           $row.ADStatus, $row.Mismatch, $row.IsFile, $row.SizeGB, $row.Path)
    }
    $grid.DataSource = $dt

    # Row colouring by AD status (takes priority), then name mismatch
    foreach ($r in $grid.Rows) {
        $ad = [string]$r.Cells['ADStatus'].Value
        if ($ad -eq 'Not in AD') {
            $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 205, 205)   # red  - orphaned
        }
        elseif ($ad -eq 'Disabled') {
            $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 228, 181)   # amber - disabled
        }
        elseif ($ad -eq 'AD query error' -or $ad -eq 'Invalid SID') {
            $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(230, 230, 230)   # grey - could not check
        }
        elseif ($r.Cells['Mismatch'].Value -eq $true) {
            $r.DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(255, 220, 220)   # pink - name mismatch
        }
    }
}

# ---------------------------------------------------------------------------
#  Events
# ---------------------------------------------------------------------------
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Select the folder that contains the FSLogix profile containers'
    if (Test-Path $txtPath.Text) { $dlg.SelectedPath = $txtPath.Text }
    if ($dlg.ShowDialog() -eq 'OK') { $txtPath.Text = $dlg.SelectedPath }
})

$doScan = {
    $path = $txtPath.Text.Trim()
    if (-not (Test-Path -Path $path)) {
        [System.Windows.Forms.MessageBox]::Show("Path not found or not accessible:`n$path",
            'Error', 'OK', 'Error') | Out-Null
        return
    }

    # Always query AD fresh so a re-scan reflects recent enable/disable/delete changes
    $script:adCache = @{}

    $form.Cursor  = 'WaitCursor'
    $status.Text  = if ($chkADStatus.Checked) { 'Scanning and querying AD...' } else { 'Scanning...' }
    $btnScan.Enabled = $false
    $form.Refresh()

    try {
        $script:currentResults = Invoke-FSLogixScan -Path $path `
            -IncludeFiles ([bool]$chkFiles.Checked) `
            -ResolveSID   ([bool]$chkResolve.Checked) `
            -CheckAD      ([bool]$chkADStatus.Checked) | Sort-Object Username

        Update-Grid -Data $script:currentResults

        $count = @($script:currentResults).Count
        if ($chkADStatus.Checked) {
            $disabled = @($script:currentResults | Where-Object { $_.ADStatus -eq 'Disabled' }).Count
            $orphan   = @($script:currentResults | Where-Object { $_.ADStatus -eq 'Not in AD' }).Count
            $status.Text = "$count profile(s) - $disabled disabled, $orphan not in AD (orphaned)."
        }
        elseif ($chkResolve.Checked) {
            $mm = @($script:currentResults | Where-Object { $_.Mismatch }).Count
            $status.Text = "$count profile(s) found - $mm name mismatch(es) highlighted."
        }
        else {
            $status.Text = "$count profile(s) found."
        }
        $btnExport.Enabled = ($count -gt 0)
    }
    catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Scan failed', 'OK', 'Error') | Out-Null
        $status.Text = 'Scan failed.'
    }
    finally {
        $form.Cursor = 'Default'
        $btnScan.Enabled = $true
    }
}
$btnScan.Add_Click($doScan)

# Live filter
$txtFilter.Add_TextChanged({
    $f = $txtFilter.Text.Trim()
    if ([string]::IsNullOrEmpty($f)) {
        Update-Grid -Data $script:currentResults
        return
    }
    $filtered = $script:currentResults | Where-Object {
        $_.Username -like "*$f*" -or $_.SID -like "*$f*" -or
        $_.ResolvedAccount -like "*$f*" -or $_.ADStatus -like "*$f*"
    }
    Update-Grid -Data $filtered
})

# Double-click a row to open the containing folder in Explorer
$grid.Add_CellDoubleClick({
    param($s, $e)
    if ($e.RowIndex -lt 0) { return }
    $p = $grid.Rows[$e.RowIndex].Cells['Path'].Value
    if ($p -and (Test-Path $p)) {
        Start-Process explorer.exe "/select,`"$p`""
    }
})

$btnExport.Add_Click({
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Filter   = 'CSV files (*.csv)|*.csv'
    $dlg.FileName = "FSLogixProfiles_$(Get-Date -Format 'yyyyMMdd_HHmmss').csv"
    if ($dlg.ShowDialog() -eq 'OK') {
        $script:currentResults | Export-Csv -Path $dlg.FileName -NoTypeInformation -Encoding UTF8
        $status.Text = "Exported $(@($script:currentResults).Count) rows to $($dlg.FileName)"
    }
})

# Enter key in the path box triggers a scan
$txtPath.Add_KeyDown({ if ($_.KeyCode -eq 'Enter') { & $doScan; $_.SuppressKeyPress = $true } })

[void]$form.ShowDialog()
