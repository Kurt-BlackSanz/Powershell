param(
    [switch]$Fix,
    [switch]$Undo,
    [switch]$All,
    [switch]$Net,
    [switch]$USB,
    [switch]$Sys,
    [switch]$Driver
)

# If no category switches are given, default to -All
if (-not $All -and -not $Net -and -not $USB -and -not $Sys) {
    $All = $true
}

<#
KB5063878-WiFiFix.ps1
- Report Mode (default): KB check, driver check, power management registry keys
- Fix Mode (-Fix):
    * Removes + hides KB5063878 via PSWindowsUpdate
    * Updates Intel Wi-Fi driver if outdated (no reboot, notify user)
    * Fixes power management registry settings (C-states, Wi-Fi, USB)
- Undo Mode (-Undo): Rolls back ONLY power management registry keys
- Logs everything to C:\Temp\KB5063878-WiFiFix.log (overwrites each run)
#>

### Logging ###
$logPath = "C:\Temp\KB5063878-WiFiFix.log"
if (-not (Test-Path "C:\Temp")) { New-Item -Path "C:\Temp" -ItemType Directory -Force | Out-Null }

$script:firstWrite = $true
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','SUCCESS','WARN','ERROR')] [string]$Level = 'INFO'
    )
    $timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "$timestamp [$Level] $Message"

    # Console with colors (safe if console attached; ignored by Kaseya logs)
    switch ($Level) {
        'INFO'    { Write-Host $line -ForegroundColor Gray }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        'WARN'    { Write-Host $line -ForegroundColor Yellow }
        'ERROR'   { Write-Host $line -ForegroundColor Red }
    }

    # Plain text to file
    if ($script:firstWrite) {
        Set-Content -Path $logPath -Value $line
        $script:firstWrite = $false
    } else {
        Add-Content -Path $logPath -Value $line
    }
}

function Write-Section {
    param([string]$Title)
    $line = ""
    Write-Host $line
    Add-Content -Path $logPath -Value $line
    Write-Host $Title -ForegroundColor Cyan
    Add-Content -Path $logPath -Value $Title
}

function Write-Status {
    param(
        [string]$Name,
        [string]$Value,
        [string]$Level = 'INFO'
    )
    $formatted = "{0,-25} : {1}" -f $Name, $Value
    Write-Log -Message $formatted -Level $Level
}

### Mode detection ###
$mode = "Report Mode"
if ($Fix)  { $mode = "Fix Mode" }
if ($Undo) { $mode = "Undo Mode" }

### Machine Info Header ###
$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem

Write-Section "KB5063878-WiFiFix Run ($mode)"
Write-Status -Name "Host" -Value $cs.Name
Write-Status -Name "User" -Value $env:USERNAME
Write-Status -Name "OS"   -Value "$($os.Caption) $($os.Version) ($($os.OSArchitecture))"

# Summary collector
$summary = @{
    KB5063878   = "Not checked"
    Driver      = "Not checked"
    PowerMgmt   = @()
}

### Ensure PSWindowsUpdate (robust under SYSTEM) ###
Write-Section "PSWindowsUpdate Module"

# Force TLS 1.2 for Install-Module on older Windows
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# --- Force NuGet provider install (no prompts) ---
try {
    $nuget = Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue
    if (-not $nuget -or $nuget.Version -lt [version]"2.8.5.201") {
        Write-Log -Message "Installing/forcing NuGet provider (system-wide)..." -Level INFO
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 `
            -Force -Confirm:$false -Scope AllUsers -ErrorAction Stop
        Import-PackageProvider -Name NuGet -Force -ErrorAction Stop
    } else {
        Write-Log -Message "NuGet provider already present (v$($nuget.Version))" -Level SUCCESS
    }
} catch {
    Write-Log -Message "NuGet provider install failed: $($_.Exception.Message)" -Level ERROR
}

# --- Ensure PSGallery repo exists ---
if (-not (Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue)) {
    try {
        Write-Log -Message "Registering PSGallery repository..." -Level INFO
        Register-PSRepository -Default -ErrorAction Stop
    } catch {
        Write-Log -Message "Failed to register PSGallery: $($_.Exception.Message)" -Level ERROR
    }
}

# --- Install PSWindowsUpdate into AllUsers scope ---
$pswu = Get-Module -ListAvailable -Name PSWindowsUpdate | Select-Object -First 1
if (-not $pswu) {
    Write-Log -Message "Installing PSWindowsUpdate module (AllUsers scope)..." -Level INFO
    try {
        Install-Module -Name PSWindowsUpdate -Force -AllowClobber -Scope AllUsers `
            -Repository PSGallery -Confirm:$false -ErrorAction Stop
        $pswu = Get-Module -ListAvailable -Name PSWindowsUpdate | Select-Object -First 1
    } catch {
        Write-Log -Message "Install-Module PSWindowsUpdate failed: $($_.Exception.Message)" -Level ERROR
    }
}

# --- Import module if available ---
if ($pswu) {
    try {
        Import-Module $pswu.Path -Force -ErrorAction Stop
        Write-Log -Message "Imported PSWindowsUpdate from $($pswu.Path)" -Level SUCCESS
    } catch {
        Write-Log -Message "Import PSWindowsUpdate failed: $($_.Exception.Message)" -Level ERROR
    }
} else {
    Write-Log -Message "PSWindowsUpdate module not available after install attempt." -Level ERROR
}


### KB5063878 Check / Fix ###
Write-Section "Checking KB5063878"
$kbInstalled = $null
if (Get-Command -Name Get-WUHistory -ErrorAction SilentlyContinue) {
    $kbInstalled = Get-WUHistory | Where-Object { $_.Title -match "KB5063878" -and $_.Result -eq "Succeeded" }
}
elseif (Get-Command -Name Get-WindowsUpdateHistory -ErrorAction SilentlyContinue) {
    $kbInstalled = Get-WindowsUpdateHistory | Where-Object { $_.Title -match "KB5063878" -and $_.Result -eq "Succeeded" }
}
elseif (Get-Command -Name Get-WUList -ErrorAction SilentlyContinue) {
    # Fallback on some PSWindowsUpdate versions
    $kbInstalled = Get-WUList -IsInstalled | Where-Object { $_.Title -match "KB5063878" }
}
else {
    Write-Log -Message "No update history cmdlet available - skipping KB check." -Level WARN
    $kbInstalled = $null
}

if ($kbInstalled) {
    Write-Log -Message "KB5063878 is installed." -Level INFO
    if ($Fix -and (Get-Command -Name Remove-WindowsUpdate -ErrorAction SilentlyContinue)) {
        Write-Log -Message "Removing and hiding KB5063878..." -Level WARN
        try {
            Remove-WindowsUpdate -KBArticleID KB5063878 -IgnoreReboot -Confirm:$false -ErrorAction Continue | Out-Null
        } catch { Write-Log -Message "Remove-WindowsUpdate error: $($_.Exception.Message)" -Level WARN }
        try {
            Hide-WindowsUpdate -KBArticleID KB5063878 -Hide -Confirm:$false -ErrorAction Continue | Out-Null
        } catch { Write-Log -Message "Hide-WindowsUpdate error: $($_.Exception.Message)" -Level WARN }
        $summary.KB5063878 = "Removed + hidden (reboot not forced)"
    } else {
        $summary.KB5063878 = "Installed"
    }
}
else {
    Write-Log -Message "KB5063878 is NOT installed." -Level INFO
    if ($Fix -and (Get-Command -Name Hide-WindowsUpdate -ErrorAction SilentlyContinue)) {
        Write-Log -Message "Hiding KB5063878 to prevent reinstall..." -Level INFO
        try {
            Hide-WindowsUpdate -KBArticleID KB5063878 -Hide -Confirm:$false -ErrorAction Continue | Out-Null
        } catch { Write-Log -Message "Hide-WindowsUpdate error: $($_.Exception.Message)" -Level WARN }
        $summary.KB5063878 = "Not installed + hidden"
    } else {
        $summary.KB5063878 = "Not installed"
    }
}

### Idle + Teams + Camera Helpers ###
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class IdleTime {
    [DllImport("user32.dll")]
    static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    public static TimeSpan GetIdleTime() {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf(lii);
        GetLastInputInfo(ref lii);
        return TimeSpan.FromMilliseconds(Environment.TickCount - lii.dwTime);
    }
}
"@

function Is-TeamsMeeting {
    $teamsLog = "$env:APPDATA\Microsoft\Teams\logs.txt"
    if (Test-Path $teamsLog) {
        $recent = Get-Content $teamsLog -Tail 200 -ErrorAction SilentlyContinue
        return ($recent -match "InCall|InMeeting")
    }
    return $false
}

function Is-CameraActive {
    $camPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam\NonPackaged"
    $camKeys = Get-ChildItem $camPath -ErrorAction SilentlyContinue
    foreach ($key in $camKeys) {
        try {
            $props = Get-ItemProperty $key.PSPath -ErrorAction Stop
            if ($props.LastUsedTimeStop -eq 0) {
                if ($key.PSChildName -notmatch "SearchUI|LogonUI") {
                    return $true
                }
            }
        } catch {}
    }
    return $false
}

### Intel Wi-Fi Driver Check / Fix ###
Write-Section "Checking Intel Wi-Fi Driver"
$supportedModels = @(
    "BE202","BE201","BE200",
    "AX411","AX211","AX210","AX203","AX201","AX200","AX101",
    "9560","9462","9461","9260"
)
$targetVersion = [version]"23.160.0"
$intelWifiPattern = 'Intel.*(BE202|BE201|BE200|AX411|AX211|AX210|AX203|AX201|AX200|AX101|9560|9462|9461|9260)'

$drv = Get-CimInstance Win32_PnPSignedDriver |
    Where-Object { $_.DeviceName -match $intelWifiPattern } |
    Sort-Object -Property DriverDate -Descending |
    Select-Object -First 1

if ($drv) {
    $deviceName = $drv.DeviceName
    $currentVersion = [version]$drv.DriverVersion
    Write-Status -Name "Device" -Value $deviceName
    Write-Status -Name "Driver Version" -Value "$currentVersion"

    if ($currentVersion -lt $targetVersion) {
        if ($Driver) {
            Write-Log -Message "Driver is outdated - preparing update to $targetVersion..." -Level WARN
            $downloadUrl = "https://downloadmirror.intel.com/863003/WiFi-23.160.0-Driver64-Win10-Win11.exe"
            $exePath = "$env:TEMP\IntelWiFiDriver.exe"
            try {
                Start-BitsTransfer -Source $downloadUrl -Destination $exePath `
                    -DisplayName "Intel Wi-Fi Driver" -Description "Downloading Intel Wi-Fi Driver" `
                    -Priority Foreground

                Write-Log -Message "Waiting for idle/meeting/camera safe window..." -Level INFO
                while ($true) {
                    $idleMinutes = [IdleTime]::GetIdleTime().TotalMinutes
                    $inMeeting   = Is-TeamsMeeting
                    $camOn       = Is-CameraActive

                    if ($idleMinutes -ge 10 -and -not $inMeeting -and -not $camOn) {
                        Write-Log -Message "Safe conditions met - installing..." -Level INFO
                        Start-Process -FilePath $exePath -ArgumentList "-s","-norestart" -Wait
                        $summary.Driver = "Updated to $targetVersion (reboot not forced)"
                        break
                    } else {
                        Write-Log -Message ("Not safe yet (Idle: {0:N1} min, Teams: {1}, Camera: {2}) - retrying in 60s..." `
                            -f $idleMinutes, $inMeeting, $camOn) -Level INFO
                        Start-Sleep -Seconds 60
                    }
                }
            } catch {
                Write-Log -Message "Driver update failed: $($_.Exception.Message)" -Level ERROR
                if (-not $summary.Driver -or $summary.Driver -eq "Not checked") {
                    $summary.Driver = "Update failed"
                }
            }
        }
        else {
            $summary.Driver = "Outdated ($currentVersion) - update available (use -Driver to update)"
        }
    }
    else {
        $summary.Driver = "Up to date ($currentVersion)"
    }
}
else {
    $summary.Driver = "No supported Intel Wi-Fi device found"
}

### Registry paths ###
$powerKey   = "HKLM:\SYSTEM\CurrentControlSet\Control\Power"
$netBaseKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
$usbBaseKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{36FC9E60-C465-11CF-8056-444553540000}"
$usbEnumKey = "HKLM:\SYSTEM\CurrentControlSet\Enum\USB"

### Helper descriptions ###
function Get-CsEnabledDescription($value) {
    switch ($value) {
        0 { return "0 (Connected Standby / Modern Standby Disabled)" }
        1 { return "1 (Connected Standby / Modern Standby Enabled)" }
        default { return "$value (Unknown)" }
    }
}
function Get-PlatformAoAcDescription($value) {
    switch ($value) {
        0 { return "0 (Legacy power settings visible - Power Management tab available)" }
        1 { return "1 (Legacy power settings hidden - Power Management tab unavailable)" }
        default { return "$value (Unknown)" }
    }
}
function Get-PnpcDescription($value) {
    switch ($value) {
        0x10 { return "16 (Power Save: Enabled - computer may turn off device)" }
        0x18 { return "24 (Power Save: Disabled - computer will NOT turn off device)" }
        default { return "$value (Unknown/Other)" }
    }
}
function Get-TransmitPowerDescription($value) {
    switch ($value) {
        1 { return "1 (Lowest)" }
        2 { return "2 (Medium-Low)" }
        3 { return "3 (Medium)" }
        4 { return "4 (Medium-High)" }
        5 { return "5 (Highest)" }
        default { return "$value (Unknown/Other)" }
    }
}
function Supports-SelectiveSuspend {
    $subGUID = "2a737441-1930-4402-8d77-b2bebba308a3" # SUB_USB
    $setGUID = "4faab71a-92e5-4726-b531-224559672d19" # USB Selective Suspend
    $out = powercfg /QUERY SCHEME_CURRENT $subGUID $setGUID 2>&1
    return ($out -notmatch "does not exist")
}

# --- System, Net, USB sections follow ---
if ($All -or $Sys) {
    Write-Section "System Power Keys"
    try {
        if ($Undo) {
            Set-ItemProperty -Path $powerKey -Name "CsEnabled" -Value 0 -Force
            Set-ItemProperty -Path $powerKey -Name "PlatformAoAcOverride" -Value 1 -Force
            Write-Log -Message "Rolled back CsEnabled + PlatformAoAcOverride" -Level INFO
            $summary.PowerMgmt += "System: rolled back CsEnabled/PlatformAoAcOverride"
        }
        elseif ($Fix) {
            Set-ItemProperty -Path $powerKey -Name "CsEnabled" -Value 1 -Force
            Set-ItemProperty -Path $powerKey -Name "PlatformAoAcOverride" -Value 0 -Force
            Write-Log -Message "Ensured CsEnabled=1, PlatformAoAcOverride=0" -Level INFO
            $summary.PowerMgmt += "System: CsEnabled=1, PlatformAoAcOverride=0"
        }
        else {
            $cur1 = (Get-ItemProperty -Path $powerKey -Name "CsEnabled" -ErrorAction SilentlyContinue).CsEnabled
            $cur2 = (Get-ItemProperty -Path $powerKey -Name "PlatformAoAcOverride" -ErrorAction SilentlyContinue).PlatformAoAcOverride
            Write-Status -Name "CsEnabled" -Value (Get-CsEnabledDescription $cur1)
            Write-Status -Name "PlatformAoAcOverride" -Value (Get-PlatformAoAcDescription $cur2)
            $summary.PowerMgmt += "System: CsEnabled=$cur1, PlatformAoAcOverride=$cur2"
        }
    } catch {
        Write-Log -Message "System power keys check failed: $($_.Exception.Message)" -Level WARN
    }
}

if ($All -or $Net) {
    Write-Section "Devices / Adapters"
    $activeAdapters = Get-NetAdapter | Select-Object Name, InterfaceDescription, InterfaceGuid, Status
    $numericSubkeys = @(
        Get-ChildItem $netBaseKey -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' }
    )

    foreach ($subkey in $numericSubkeys) {
        try {
            $props = Get-ItemProperty -Path $subkey.PSPath -ErrorAction Stop
            $adapterModel = $props.AdapterModel
            $netCfgId = $props.NetCfgInstanceId
            if (-not $adapterModel -or -not $netCfgId) { continue }

            $match = $activeAdapters | Where-Object { $_.InterfaceGuid -eq $netCfgId }
            if (-not $match) { continue }

            Write-Log -Message ("Wireless Adapter: {0} ({1})" -f $adapterModel, $match.Name) -Level INFO

            $hasPnP = ($props.PSObject.Properties.Name -contains "PnPCapabilities")
            $curPnP = if ($hasPnP) { $props.PnPCapabilities } else { $null }

            if ($Undo) {
                if ($hasPnP -and $curPnP -ne 0x10) {
                    Set-ItemProperty -Path $subkey.PSPath -Name "PnPCapabilities" -Value 0x10
                    Write-Log -Message "  Rolled back PnPCapabilities to 16" -Level INFO
                    $summary.PowerMgmt += "Network: $adapterModel rolled back PnPCapabilities=16"
                }
            }
            elseif ($Fix) {
                Set-ItemProperty -Path $subkey.PSPath -Name "PnPCapabilities" -Value 0x18 -Force
                Write-Log -Message "  Set PnPCapabilities=24 (disable power save)" -Level INFO
                $summary.PowerMgmt += "Network: $adapterModel PnPCapabilities=24"

                if ($adapterModel -like "Intel(R) Wi-Fi*") {
                    New-ItemProperty -Path $subkey.PSPath -Name "TransmitPower" -Value 4 -PropertyType DWord -Force | Out-Null
                    Write-Log -Message "  Set TransmitPower=4 (Medium-High)" -Level INFO
                    $summary.PowerMgmt += "Network: $adapterModel TransmitPower=4"
                }
            }
            else {
                # --- Report Mode ---
                if ($hasPnP) {
                    Write-Log -Message ("  PnPCapabilities: {0}" -f (Get-PnpcDescription $curPnP)) -Level INFO
                    $summary.PowerMgmt += "Network: $adapterModel PnPCapabilities=$curPnP"
                }
                else {
                    Write-Log -Message "  PnPCapabilities: (Not set)" -Level INFO
                    $summary.PowerMgmt += "Network: $adapterModel PnPCapabilities=(Not set)"
                }

                if ($adapterModel -like "Intel(R) Wi-Fi*") {
                    $curTx = $props.TransmitPower
                    Write-Log -Message ("  TransmitPower: {0}" -f (Get-TransmitPowerDescription $curTx)) -Level INFO
                    if ($null -ne $curTx) {
                        $summary.PowerMgmt += "Network: $adapterModel TransmitPower=$curTx"
                    }
                }
            }
        } catch {}
    }
}


# ----- USB summary (concise rollup; no per-device spam) -----
if ($All -or $USB) {
    Write-Log -Message "USB Devices:" -Level INFO

    $flags = @("PMEnabled","SelectiveSuspendEnabled","IdleEnabled")
    $flagCounts = @{}
    foreach ($f in $flags) {
        $flagCounts[$f] = @{ '0' = 0; '1' = 0; 'Other' = 0 }
    }

    $deviceCount = 0
    Get-ChildItem $usbEnumKey -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $props = Get-ItemProperty -Path $_.PSPath -ErrorAction Stop
            $deviceCount++

            foreach ($f in $flags) {
                if ($props.PSObject.Properties.Name -contains $f) {
                    $cur = $props.$f
                    switch ($cur) {
                        0 { $flagCounts[$f]['0']++ }
                        1 { $flagCounts[$f]['1']++ }
                        default { $flagCounts[$f]['Other']++ }
                    }
                    if ($Undo) { Set-ItemProperty -Path $_.PSPath -Name $f -Value 1 }
                    elseif ($Fix) { Set-ItemProperty -Path $_.PSPath -Name $f -Value 0 }
                }
            }
        } catch {}
    }

    if ($deviceCount -gt 0) {
        Write-Log -Message (" - Devices checked: {0}" -f $deviceCount) -Level INFO
    }

    foreach ($f in $flags) {
        $c = $flagCounts[$f]
        Write-Log -Message (" - {0}: 0={1}; 1={2}; Other={3}" -f $f,$c['0'],$c['1'],$c['Other']) -Level INFO
    }

    # Global USB policy
    if (Supports-SelectiveSuspend) {
        $subGUID = "2a737441-1930-4402-8d77-b2bebba308a3"
        $setGUID = "4faab71a-92e5-4726-b531-224559672d19"
        if ($Undo) {
            powercfg /SETACVALUEINDEX SCHEME_CURRENT $subGUID $setGUID 1 | Out-Null
            powercfg /SETDCVALUEINDEX SCHEME_CURRENT $subGUID $setGUID 1 | Out-Null
            powercfg /S SCHEME_CURRENT | Out-Null
            Write-Log -Message " - Global: selective suspend restored" -Level INFO
        }
        elseif ($Fix) {
            powercfg /SETACVALUEINDEX SCHEME_CURRENT $subGUID $setGUID 0 | Out-Null
            powercfg /SETDCVALUEINDEX SCHEME_CURRENT $subGUID $setGUID 0 | Out-Null
            powercfg /S SCHEME_CURRENT | Out-Null
            Write-Log -Message " - Global: selective suspend disabled" -Level INFO
        }
        else {
            Write-Log -Message " - Global: selective suspend supported (report only)" -Level INFO
        }
    } else {
        Write-Log -Message " - Global: selective suspend not supported" -Level INFO
    }
}


# Extra suspend flags (Enum\USB) -- summarised
$flags = @("PMEnabled","SelectiveSuspendEnabled","IdleEnabled")
$flagCounts = @{}
foreach ($key in $flags) {
    $flagCounts[$key] = @{ '0' = 0; '1' = 0; 'Other' = 0 }
}

Get-ChildItem $usbEnumKey -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        $props = Get-ItemProperty -Path $_.PSPath -ErrorAction Stop
        foreach ($key in $flags) {
            if ($props.PSObject.Properties.Name -contains $key) {
                $cur = $props.$key

                if ($Undo) {
                    Set-ItemProperty -Path $_.PSPath -Name $key -Value 1
                }
                elseif ($Fix) {
                    Set-ItemProperty -Path $_.PSPath -Name $key -Value 0
                }

                switch ($cur) {
                    0 { $flagCounts[$key]['0']++ }
                    1 { $flagCounts[$key]['1']++ }
                    default { $flagCounts[$key]['Other']++ }
                }
            }
        }
    } catch {}
}

# Print summary once
foreach ($key in $flags) {
    $c = $flagCounts[$key]
    if ($c['0'] -gt 0 -or $c['1'] -gt 0 -or $c['Other'] -gt 0) {
        Write-Log -Message (" - {0}: 0={1}; 1={2}; Other={3}" -f $key,$c['0'],$c['1'],$c['Other']) -Level INFO
    }
}



### Summary Report ###
Write-Section "Summary Report"
Write-Status -Name "KB5063878" -Value $summary.KB5063878
Write-Status -Name "Wi-Fi Driver" -Value $summary.Driver

# ----- System summary (unchanged style) -----
if ($All -or $Sys) {
    $sysItems = $summary.PowerMgmt | Where-Object { $_ -like "System:*" }
    if ($sysItems) {
        Write-Log -Message "System Power Keys:" -Level INFO
        $sysItems | ForEach-Object { Write-Log -Message (" - " + $_) -Level INFO }
    }
}

# ----- Network summary (grouped per adapter; no regex quoting issues) -----
if ($All -or $Net) {
    $netItems = $summary.PowerMgmt | Where-Object { $_ -like "Network:*" }
    if ($netItems) {
        Write-Log -Message "Network Adapters:" -Level INFO

        # Map: AdapterName -> @{ PnP = <int>; Tx = <int>; RolledBack = $true/$false }
        $netMap = @{}

        foreach ($line in $netItems) {
            if ($line -like "Network:*") {
                $payload = $line.Substring(8).Trim()   # strip "Network:"

                # Find last space before the key=value part
                $idx = $payload.LastIndexOf(" ")
                if ($idx -gt 0) {
                    $name = $payload.Substring(0, $idx)
                    $rest = $payload.Substring($idx + 1)
                } else {
                    $name = $payload
                    $rest = ""
                }

                if (-not $netMap.ContainsKey($name)) {
                    $netMap[$name] = @{ PnP = $null; Tx = $null; RolledBack = $false }
                }

                if ($rest -match '^PnPCapabilities=(?<val>\d+)$') {
                    $netMap[$name].PnP = [int]$matches['val']
                }
                elseif ($rest -match '^TransmitPower=(?<val>\d+)$') {
                    $netMap[$name].Tx = [int]$matches['val']
                }
                elseif ($rest -match '^rolled back PnPCapabilities=16$') {
                    $netMap[$name].RolledBack = $true
                    if (-not $netMap[$name].PnP) { $netMap[$name].PnP = 16 }
                }
            }
        }


        foreach ($name in ($netMap.Keys | Sort-Object)) {
            $pnp = $netMap[$name].PnP
            $tx  = $netMap[$name].Tx
            $rb  = $netMap[$name].RolledBack

            Write-Log -Message (" - {0}:" -f $name) -Level INFO

            if ($null -ne $pnp) {
                Write-Log -Message ("   PnPCapabilities={0} ({1})" -f $pnp, (Get-PnpcDescription $pnp)) -Level INFO
            } else {
                Write-Log -Message "    PnPCapabilities=(n/a)" -Level INFO
            }

            if ($null -ne $tx) {
                Write-Log -Message ("   Transmit Power = {0}" -f (Get-TransmitPowerDescription $tx)) -Level INFO
            }

            if ($rb) {
                Write-Log -Message "    Rolled back" -Level INFO
            }
        }

    }
    else {
        Write-Log -Message "Network Adapters: none" -Level WARN
    }
}

# ----- USB summary (concise rollup; no per-device spam) -----
if ($All -or $USB) {
    $usbItems = $summary.PowerMgmt | Where-Object { $_ -like "USB:*" -or $_ -like "Global USB:*" }
    if ($usbItems) {
        Write-Log -Message "USB Devices:" -Level INFO

        # Distinct device names (for count only)
        $deviceNames = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($u in $usbItems) {
            if ($u -match '^USB:\s*(?<name>.+?)\s') {
                [void]$deviceNames.Add($matches['name'])
            }
        }
        if ($deviceNames.Count -gt 0) {
            Write-Log -Message (" - Devices checked: {0}" -f $deviceNames.Count) -Level INFO
        }

        # PnPCapabilities distribution
        $pnpCounts = @{ '24' = 0; '16' = 0; 'Not set' = 0 }
        foreach ($u in $usbItems) {
            if ($u -match 'PnPCapabilities=(?<val>\d+|\(Not set\))') {
                $val = $matches['val']
                if ($val -eq '(Not set)') {
                    $key = 'Not set'
                } else {
                    $key = $val
                }
                if (-not $pnpCounts.ContainsKey($key)) { $pnpCounts[$key] = 0 }
                $pnpCounts[$key] += 1
            }
        }
        if (($pnpCounts.Values | Measure-Object -Sum).Sum -gt 0) {
            Write-Log -Message (" - PnPCapabilities: 24={0}; 16={1}; Not set={2}" -f `
                $pnpCounts['24'], $pnpCounts['16'], $pnpCounts['Not set']) -Level INFO
        }


        # Suspend-related registry flags tallies
        $flagList = @('PMEnabled','SelectiveSuspendEnabled','IdleEnabled')
        foreach ($flag in $flagList) {
            $zero = 0; $one = 0
            foreach ($u in $usbItems) {
                if ($u -match ("{0}=(?<v>\d+)" -f [regex]::Escape($flag))) {
                    if ($matches['v'] -eq '0') { $zero++ } elseif ($matches['v'] -eq '1') { $one++ }
                }
            }
            if ($zero -gt 0 -or $one -gt 0) {
                Write-Log -Message (" - {0}: 0={1}; 1={2}" -f $flag, $zero, $one) -Level INFO
            }
        }

        # Global policy lines
        $globalLines = $usbItems | Where-Object { $_ -like "Global USB:*" } | Select-Object -Unique
        foreach ($g in $globalLines) {
            Write-Log -Message (" - " + ($g -replace '^Global USB:\s*', 'Global: ')) -Level INFO
        }
    }
}




