#requires -RunAsAdministrator
<#
.SYNOPSIS
    Deep-cleans Clevo Control Center (UWP/AppX packages, installer entry, services, install folder,
    startup hooks and unsupported configs).
.DESCRIPTION
    Intended for users who want to remove Control Center completely to avoid conflicts.
    Control Center is uninstalled through its UWP/AppX packages and classic installer/MSI entry first.
    CCDCHUService is part of the AcpiBridge driver package and is left untouched.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$RemoveAllCcRegistry
)

$ErrorActionPreference = "Continue"
& (Join-Path $PSScriptRoot "cc-shield.ps1") -WhatIf:$WhatIfPreference

# 1. Uninstall CC UWP/AppX packages for all users.
$patterns = @('CLEVOCO.*', 'Clevo.ControlCenter*', 'ControlCenter')
Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object {
    $name = $_.Name
    $patterns | Where-Object { $name -like $_ }
} | ForEach-Object {
    if ($PSCmdlet.ShouldProcess($_.PackageFullName, "Remove AppX package")) {
        try {
            Remove-AppxPackage -Package $_.PackageFullName -AllUsers -ErrorAction Stop
            Write-Host "Removed UWP package $($_.Name)"
        } catch {
            try { Remove-AppxPackage -Package $_.PackageFullName -ErrorAction Stop; Write-Host "Removed UWP package $($_.Name)" }
            catch { Write-Warning "Remove $($_.Name): $($_.Exception.Message)" }
        }
    }
}

Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object {
    $display = $_.DisplayName
    $patterns | Where-Object { $display -like $_ }
} | ForEach-Object {
    if ($PSCmdlet.ShouldProcess($_.PackageName, "Remove provisioned AppX package")) {
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $_.PackageName -ErrorAction Stop | Out-Null
            Write-Host "Removed provisioned package $($_.DisplayName)"
        } catch { Write-Warning "Remove provisioned $($_.DisplayName): $($_.Exception.Message)" }
    }
}

# 2. Uninstall classic installer/MSI entries for Control Center.
function Test-ReparsePointPath([string]$path) {
    try {
        if (-not (Test-Path -LiteralPath $path)) { return $false }
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        return (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch { return $true }
}

function Test-TreeHasReparsePoint([string]$root) {
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try { $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop } catch { return $true }
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
        if ($item.PSIsContainer) {
            try {
                foreach ($child in Get-ChildItem -LiteralPath $current -Force -ErrorAction Stop) {
                    if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
                    if ($child.PSIsContainer) { $stack.Push($child.FullName) }
                }
            } catch { return $true }
        }
    }
    return $false
}

function Get-SafeCcInstallDirectory([string]$location) {
    if ([string]::IsNullOrWhiteSpace($location)) { return $null }
    try { $full = [IO.Path]::GetFullPath($location).TrimEnd('\') } catch { return $null }
    if ([string]::IsNullOrEmpty($full)) { return $null }
    $pathRoot = [IO.Path]::GetPathRoot($full)
    if (-not $pathRoot -or $full.Length -le $pathRoot.TrimEnd('\').Length) { return $null }
    $allowedRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }
    $allowed = $false
    foreach ($allowedRoot in $allowedRoots) {
        if ($full.StartsWith($allowedRoot + '\', [StringComparison]::OrdinalIgnoreCase)) { $allowed = $true; break }
    }
    if (-not $allowed) { return $null }
    if (Test-TreeHasReparsePoint $full) { return $null }
    return $full
}

$uninstallRoots = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"
)
$ccDirs = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
$legacyCcDir = if (${env:ProgramFiles(x86)}) { Join-Path ${env:ProgramFiles(x86)} "ControlCenter" } else { $null }
$safeLegacy = Get-SafeCcInstallDirectory $legacyCcDir
if ($safeLegacy -and (Test-Path -LiteralPath $safeLegacy)) { [void]$ccDirs.Add($safeLegacy) }

foreach ($root in $uninstallRoots) {
    if (-not (Test-Path $root)) { continue }
    Get-ChildItem $root -ErrorAction SilentlyContinue | ForEach-Object {
        $item = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        if (-not $item) { return }
        $display = [string]$item.DisplayName
        $publisher = [string]$item.Publisher
        if ($display -like "*Clevo Open Control*" -or $display -like "*Killer*" -or $publisher -like "*Rivet*") { return }
        $isCc = ($display -like "*ControlCenter*") -or
                (($display -like "*Control Center*") -and (($publisher -like "*Control Center*") -or ($publisher -like "*Clevo*")))
        if (-not $isCc) { return }

        $location = [string]$item.InstallLocation
        if ($location) {
            $safeLocation = Get-SafeCcInstallDirectory $location
            if ($safeLocation -and (Test-Path -LiteralPath $safeLocation)) { [void]$ccDirs.Add($safeLocation) }
            elseif (-not $safeLocation) { Write-Warning "Skipping unexpected Control Center install folder: $location" }
        }

        if (-not $PSCmdlet.ShouldProcess($display, "Uninstall classic Control Center package")) { return }
        $keyName = $_.PSChildName
        $productCode = if ($keyName -match '^\{.*\}$') { $keyName } else { $null }
        $quiet = [string]$item.QuietUninstallString
        $uninstall = [string]$item.UninstallString
        if ($quiet) {
            & cmd.exe /c $quiet | Out-Null
        } elseif ($productCode) {
            & msiexec.exe /x $productCode /qn /norestart | Out-Null
        } elseif ($uninstall -match 'msiexec') {
            $msiArgs = $uninstall -replace '(?i)/I(?=\s|"|\{|$)', '/X'
            if ($msiArgs -notmatch '(?i)/q') { $msiArgs += ' /qn' }
            if ($msiArgs -notmatch '(?i)/norestart') { $msiArgs += ' /norestart' }
            & cmd.exe /c "$msiArgs" | Out-Null
        } elseif ($uninstall) {
            & cmd.exe /c $uninstall | Out-Null
        }
        Write-Host "Uninstalled $display"
    }
}

# 3. Stop and delete leftover Control Center services (keep CCDCHUService in the driver store).
Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
    $_.Name -notmatch 'DCHU' -and $_.PathName -match '\\ControlCenter\\|\\CLEVOCO\.'
} | ForEach-Object {
    if ($PSCmdlet.ShouldProcess($_.Name, "Stop and remove service")) {
        Stop-Service -Name $_.Name -Force -ErrorAction SilentlyContinue
        & sc.exe delete $_.Name | Out-Null
        Write-Host "Removed service $($_.Name)"
    }
}

# 4. Remove leftover installation folders with retries after services are released.
foreach ($dir in $ccDirs) {
    $safeDir = Get-SafeCcInstallDirectory $dir
    if (-not $safeDir -or -not (Test-Path -LiteralPath $safeDir)) { continue }
    if (-not $PSCmdlet.ShouldProcess($safeDir, "Remove folder")) { continue }
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            Remove-Item -LiteralPath $safeDir -Recurse -Force -ErrorAction Stop
            Write-Host "Removed $safeDir"
            break
        } catch {
            if ($attempt -eq 4) { Write-Warning "Remove ${safeDir}: $($_.Exception.Message)" }
            else { Start-Sleep -Milliseconds 500 }
        }
    }
}

# 5. Remove unsupported Flexikey / CPU OC / GPU OC configurations.
$comboKeyDir = "C:\ComboKey"
$comboKeySafe = (Test-Path -LiteralPath $comboKeyDir -PathType Container) -and -not (Test-ReparsePointPath $comboKeyDir)
if ($comboKeySafe) {
    foreach ($file in @("profile_Flexikey.xml", "profile_CPUOC.xml", "profile_GPUOC.xml", "profile_CPU_OC.xml", "profile_GPU_OC.xml")) {
        $p = Join-Path $comboKeyDir $file
        if (-not (Test-Path -LiteralPath $p -PathType Leaf) -or (Test-ReparsePointPath $p)) { continue }
        if ($PSCmdlet.ShouldProcess($p, "Remove unsupported profile")) {
            Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            Write-Host "Removed $p"
        }
    }
}
foreach ($sub in @(
    "HKCU:\Software\ControlCenter2.0\FlexiKey",
    "HKCU:\Software\ControlCenter2.0\GPU",
    "HKCU:\Software\ControlCenter2.0\CPUOC",
    "HKCU:\Software\ControlCenter2.0\FA"
)) {
    if ((Test-Path $sub) -and $PSCmdlet.ShouldProcess($sub, "Remove unsupported registry config")) {
        Remove-Item $sub -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Removed $sub"
    }
}

if ($RemoveAllCcRegistry) {
    foreach ($sub in @("HKCU:\Software\ControlCenter2.0", "HKCU:\Software\ControlCenter3.0", "HKCU:\Software\ComboKey", "HKCU:\Software\hotkey")) {
        if ((Test-Path $sub) -and $PSCmdlet.ShouldProcess($sub, "Remove CC registry key")) {
            Remove-Item $sub -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "Removed $sub"
        }
    }
}

Write-Host "Control Center deep clean finished. A restart is recommended."
