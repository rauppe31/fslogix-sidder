# FSLogix Profile Owner Lookup

A small PowerShell toolset to identify **who owns an FSLogix profile container** by
decoding the SID and username from its name — and to check whether that account is
still **enabled, disabled, or deleted** in Active Directory.

Think of it as a *Sidder* equivalent for FSLogix. The usual RDS/VHD profile tools
don't understand FSLogix naming, because FSLogix embeds the SID and username
directly in the folder/disk name (in one of two layouts). This tool parses both
layouts and, optionally, cross-checks each SID against AD.

Ships in three forms:

| File | What it is |
|------|------------|
| `Get-FSLogixProfileOwner.ps1` | Command-line version (scriptable, CSV export) |
| `Get-FSLogixProfileOwnerGUI.ps1` | Graphical version (folder picker, grid, colour-coded results) |
| `Build-Exe.ps1` | One-step build script that compiles the GUI into a standalone `.exe` |

> **Disclaimer:** This is an independent, community tool. It is not affiliated with
> or endorsed by Microsoft or the FSLogix product team.

---

## Features

- **Understands both FSLogix naming conventions**, auto-detecting where the SID sits:
  - Default: `S-1-5-21-3511233809-4050159162-2976918090-5130_John.Doe`
  - `FlipFlopProfileDirectoryName` enabled: `John.Doe_S-1-5-21-3511233809-4050159162-2976918090-5130`
- **Parses inner disk files too** — `Profile_<SID>.vhd(x)` and `ODFC_<SID>.vhd(x)` — not just the container folder.
- **Resolves the SID to its current account name** and flags mismatches against the name baked into the folder.
- **Active Directory status check** — reports `Enabled`, `Disabled`, or `Not in AD` (deleted / orphaned) per profile.
  - Uses the **ActiveDirectory RSAT module** when available, otherwise falls back to a **Global Catalog search** (no RSAT required).
- **Reports container size** by summing the `.vhd(x)` disk(s) inside each profile folder.
- **CSV export** for reporting and cleanup planning.
- **GUI extras:** folder picker (defaults to the current folder), live filter, colour-coded rows, and double-click a row to open the container in Explorer.

---

## Requirements

- **Windows** with **Windows PowerShell 5.1** or **PowerShell 7+**.
- Read access to the FSLogix profile share.
- For the AD status check (`-CheckADStatus` / the GUI checkbox):
  - The machine must be **domain-joined or able to reach a domain controller**.
  - The running account needs **read access to AD**.
  - Optional but preferred: the **ActiveDirectory RSAT module**. Without it, the Global Catalog fallback is used automatically.
- To build the `.exe`: the **[ps2exe](https://github.com/MScholtes/PS2EXE)** module (auto-installed by `Build-Exe.ps1`).

---

## Getting started

```powershell
git clone https://github.com/rauppe31/fslogix-sidder.git
cd fslogix-sidder
```

If scripts are blocked by execution policy, run them for the current process only:

```powershell
powershell -ExecutionPolicy Bypass -File .\Get-FSLogixProfileOwner.ps1 -Path "\\fileserver\FSLogixProfiles$"
```

---

## Command-line usage

```powershell
.\Get-FSLogixProfileOwner.ps1 -Path <folder> [-IncludeFiles] [-ResolveSID] [-CheckADStatus] [-ExportCsv <path>]
```

### Parameters

| Parameter | Description |
|-----------|-------------|
| `-Path` | **(Required)** Root folder containing the FSLogix profile containers. |
| `-IncludeFiles` | Also recurse into each folder and parse the inner `Profile_<SID>.vhd(x)` / `ODFC_<SID>.vhd(x)` files. |
| `-ResolveSID` | Translate each SID to its NTAccount name and flag name mismatches. |
| `-CheckADStatus` | Query AD for each account: `Enabled` / `Disabled` / `Not in AD`. |
| `-ExportCsv` | Write the results to the given CSV path. |

### Examples

```powershell
# Basic scan of a profile share
.\Get-FSLogixProfileOwner.ps1 -Path "\\fileserver\FSLogixProfiles$"

# Check AD status and export a report
.\Get-FSLogixProfileOwner.ps1 -Path "D:\FSLogix" -CheckADStatus -ExportCsv .\report.csv

# Full detail: inner disks, name resolution, AD status
.\Get-FSLogixProfileOwner.ps1 -Path "D:\FSLogix" -IncludeFiles -ResolveSID -CheckADStatus
```

When `-CheckADStatus` is used, a summary line reports how many profiles are disabled
or orphaned.

---

## GUI usage

```powershell
powershell -STA .\Get-FSLogixProfileOwnerGUI.ps1
```

(`-STA` is only needed when running the raw script; the compiled `.exe` handles it automatically.)

1. The **Profile folder** box defaults to the current directory — change it with **Browse…** or by typing a path and pressing **Enter**.
2. Optionally tick **Include inner .vhd(x) files**, **Resolve SID to name**, and/or **Check AD account status**.
3. Click **Scan**.
4. Use the **Filter** box to narrow results, **double-click** a row to open its folder in Explorer, and **Export CSV…** to save.

### Row colours (with AD check enabled)

| Colour | Meaning |
|--------|---------|
| 🟥 Red | Account not found in AD (deleted / orphaned profile) |
| 🟧 Amber | Account exists but is disabled |
| ⬜ Grey | AD could not be queried for this SID |
| 🌸 Pink | Folder name doesn't match the resolved account name |

---

## Building the EXE

Run once on any Windows machine (both files in the same folder):

```powershell
powershell -ExecutionPolicy Bypass -File .\Build-Exe.ps1
```

This installs `ps2exe` if needed and produces **`FSLogixProfileOwner.exe`** next to the
scripts, built with `-noConsole` so it launches as a clean GUI with no console window.
Distribute the single `.exe` — the build tooling is not needed on the machines that run it.

---

## Output columns

| Column | Description |
|--------|-------------|
| `Username` / `UsernameInName` | Username portion decoded from the container name. |
| `SID` | Security Identifier decoded from the container name. |
| `NamingFormat` | `SID_Username`, `Username_SID` (FlipFlop), or `Unrecognized`. |
| `ResolvedAccount` | Account name from SID resolution / AD lookup. |
| `ADStatus` | `Enabled`, `Disabled`, `Not in AD`, `AD query error`, or `Invalid SID`. |
| `Mismatch` | `True` if the folder name doesn't match the resolved account. |
| `IsFile` | `True` for an inner disk file, `False` for a container folder. |
| `SizeGB` | On-disk size of the container's `.vhd(x)` disk(s). |
| `Path` | Full path to the container. |

---

## Notes & limitations

- **`SizeGB` for dynamic VHDX** reflects the *current on-disk footprint*, not the disk's maximum configured size.
- **`Not in AD`** means the SID resolved to no live AD object — typically a deleted account, but it can also appear for local (non-domain) SIDs, so confirm before deleting anything.
- **Cross-domain forests:** the AD module path and the Global Catalog fallback both search the forest; results still depend on the running account's permissions.
- The tools are **read-only** — they never modify or delete profile containers. Any cleanup based on the results is up to you.

---

## Contributing

Issues and pull requests are welcome. Please describe your environment (OS, PowerShell
version, RSAT present or not) when reporting a problem.

## AI Disclaimer

This software is fully generated by Claude AI and is provided as is. With absolutely no warranty.
