<#
.SYNOPSIS
    Download, configure, firewall-check, start Tftpd64 on Windows, and optionally send DS211j U-Boot TFTP commands over UART.

.DESCRIPTION
    This helper script is shipped with the Synology DS211j GitHub Release.
    It automates setting up a read-only TFTP server (Tftpd64 Portable) on Windows and
    sending the RAM-only U-Boot TFTP boot commands over a locally connected UART bridge (e.g. RP2040):
      1. Verifies release assets (uImage / u-boot-chainload.uImage and optional SHA256SUMS.txt).
      2. Downloads Tftpd64 Portable (v4.74) from GitHub Releases and verifies its SHA-256 checksum.
      3. Detects the active local IPv4 network interface to bind TFTP to.
      4. Checks Windows Defender Firewall for inbound UDP rules on the active network profile
         and asks for confirmation before applying any firewall configuration change (with UAC if needed).
      5. Generates an isolated Tftpd64 INI configuration (TFTP Server only, Read-Only, no DHCP/DNS/Syslog)
         and launches tftpd64.exe with the right parameters.
      6. Detects the connected UART bridge COM port (115200 8N1), waits for the U-Boot prompt
         (interrupting autoboot automatically), sends the selected RAM-only TFTP commands with
         UART-safe pacing, verifies tftpboot succeeded before running bootm, and opens a live
         interactive serial console (Ctrl+] to exit).

.PARAMETER TftpRoot
    Directory containing the DS211j release assets (default: directory of this script).

.PARAMETER BindIp
    Local IPv4 address to bind the TFTP server to (optional; auto-detected if omitted).

.PARAMETER Port
    UDP port for the TFTP server (default: 69).

.PARAMETER NasIp
    IPv4 address for the Synology DS211j in U-Boot (default: auto-derived from BindIp subnet or 192.168.1.50).

.PARAMETER RootDev
    Root block device for Linux bootargs (default: /dev/sda1).

.PARAMETER InstallDir
    Directory where Tftpd64 Portable and its INI file are stored (default: %LOCALAPPDATA%\ds211j-tftpd64).

.PARAMETER SerialPort
    COM port of the connected UART bridge (e.g. COM4). Auto-detected if omitted.

.PARAMETER BaudRate
    UART baud rate (default: 115200).

.PARAMETER BootMode
    RAM-only U-Boot sequence to send over UART: 'uImage' (Linux 6.6) or 'chainload' (new U-Boot).
    If omitted, the script prompts interactively.

.PARAMETER SkipSerial
    Start Tftpd64 and print the U-Boot guide without opening the serial port.

.PARAMETER SkipFirewallCheck
    Skip checking and configuring Windows Defender Firewall.

.PARAMETER RemoveFirewallRule
    Remove the Windows Firewall rule created by this script and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1 -BindIp 192.168.1.10 -NasIp 192.168.1.50 -SerialPort COM4 -BootMode uImage

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\start-tftp-windows.ps1 -RemoveFirewallRule
#>
[CmdletBinding()]
param(
    [string]$TftpRoot = $PSScriptRoot,
    [string]$BindIp = '',
    [ValidateRange(1, 65535)]
    [int]$Port = 69,
    [string]$NasIp = '',
    [string]$RootDev = '/dev/sda1',
    [string]$InstallDir = '',
    [string]$SerialPort = '',
    [ValidateRange(9600, 1000000)]
    [int]$BaudRate = 115200,
    [ValidateSet('', 'uImage', 'chainload')]
    [string]$BootMode = '',
    [switch]$SkipSerial,
    [switch]$SkipFirewallCheck,
    [switch]$RemoveFirewallRule,
    [switch]$ConfigureFirewallOnly,
    [string]$FirewallProgramPath = '',
    [string]$FirewallProfile = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Pinned official Tftpd64 Portable release (https://github.com/PJO2/tftpd64/releases/tag/v4.74)
$Tftpd64Version = 'v4.74'
$Tftpd64ZipName = 'tftpd64_portable_v4.74.zip'
$Tftpd64Url     = "https://github.com/PJO2/tftpd64/releases/download/$Tftpd64Version/$Tftpd64ZipName"
$Tftpd64Sha256  = '3AD38A71C0D7D42915429F8F02945E27BCF88161AD1028980D1364AF8F76BF22'

$FwRuleName     = 'DS211j TFTP Server (Tftpd64 UDP)'
$FwRuleGroup    = 'DS211j TFTP Helper'

function Write-Info {
    param([string]$Message)
    Write-Host "[TFTP] $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[ OK ] $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[WARN] $Message" -ForegroundColor Yellow
}

function Write-Err {
    param([string]$Message)
    Write-Host "[ERR ] $Message" -ForegroundColor Red
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PowerShellExecutable {
    $currentProcess = Get-Process -Id $PID -ErrorAction SilentlyContinue
    if ($currentProcess -and $currentProcess.Path) {
        return $currentProcess.Path
    }
    return 'powershell.exe'
}

function Read-YesNo {
    param(
        [string]$Prompt,
        [bool]$DefaultYes = $true
    )
    $suffix = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $answer = Read-Host "$Prompt $suffix"
        if ([string]::IsNullOrWhiteSpace($answer)) {
            return $DefaultYes
        }
        switch ($answer.Trim().ToLowerInvariant()) {
            'y'    { return $true }
            'yes'  { return $true }
            'j'    { return $true }
            'ja'   { return $true }
            'n'    { return $false }
            'no'   { return $false }
            'nein' { return $false }
            default { Write-Warn "Please answer Y or N." }
        }
    }
}

function ConvertTo-FirewallProfileName {
    param([string]$NetworkCategory)
    switch ($NetworkCategory) {
        'DomainAuthenticated' { return 'Domain' }
        'Private'             { return 'Private' }
        'Public'              { return 'Public' }
        default               { return 'Private' }
    }
}

function Test-ProfileMatch {
    param(
        [string]$RuleProfile,
        [string]$TargetProfile
    )
    if ([string]::IsNullOrWhiteSpace($RuleProfile) -or $RuleProfile -eq 'Any') {
        return $true
    }
    $parts = $RuleProfile -split ',' | ForEach-Object { $_.Trim() }
    return ($parts -contains 'Any') -or ($parts -contains $TargetProfile)
}

function Test-PortMatch {
    param(
        $LocalPort,
        [int]$TargetPort
    )
    if ($null -eq $LocalPort) {
        return $false
    }
    foreach ($entry in @($LocalPort)) {
        $text = [string]$entry
        if ($text -eq 'Any' -or $text -eq [string]$TargetPort) {
            return $true
        }
        if ($text -match '^(\d+)-(\d+)$') {
            $low = [int]$Matches[1]
            $high = [int]$Matches[2]
            if ($TargetPort -ge $low -and $TargetPort -le $high) {
                return $true
            }
        }
    }
    return $false
}

function Get-FirewallStatusForTftpd {
    param(
        [string]$ProgramPath,
        [int]$TftpPort,
        [string]$ProfileName
    )

    $result = [PSCustomObject]@{
        FirewallEnabled = $false
        HasAllowRule    = $false
        AllowRules      = @()
        BlockRules      = @()
        Error           = $null
    }

    try {
        $fwProfile = Get-NetFirewallProfile -Name $ProfileName -ErrorAction Stop
        $result.FirewallEnabled = [bool]$fwProfile.Enabled
    }
    catch {
        $result.Error = $_.Exception.Message
        return $result
    }

    if (-not $result.FirewallEnabled) {
        return $result
    }

    $normalizedProgram = $ProgramPath.ToLowerInvariant()
    $allowRules = New-Object System.Collections.Generic.List[object]
    $blockRules = New-Object System.Collections.Generic.List[object]

    # 1. Check rules scoped to tftpd64.exe (covers both UDP 69 and ephemeral transfer ports)
    try {
        $appFilters = Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Program -and (
                    $_.Program.ToLowerInvariant() -eq $normalizedProgram -or
                    [Environment]::ExpandEnvironmentVariables($_.Program).ToLowerInvariant() -eq $normalizedProgram
                )
            }

        foreach ($af in @($appFilters)) {
            $rules = @(Get-NetFirewallRule -AssociatedNetFirewallApplicationFilter $af -ErrorAction SilentlyContinue)
            foreach ($rule in $rules) {
                if (-not $rule -or [string]$rule.Enabled -ne 'True' -or [string]$rule.Direction -ne 'Inbound') {
                    continue
                }
                if (-not (Test-ProfileMatch -RuleProfile ([string]$rule.Profile) -TargetProfile $ProfileName)) {
                    continue
                }
                $pf = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue | Select-Object -First 1
                $proto = if ($pf) { [string]$pf.Protocol } else { 'Any' }
                if ($proto -ne 'UDP' -and $proto -ne 'Any') {
                    continue
                }
                if ($pf -and -not (Test-PortMatch -LocalPort $pf.LocalPort -TargetPort $TftpPort)) {
                    continue
                }

                if ([string]$rule.Action -eq 'Block') {
                    $blockRules.Add($rule)
                }
                elseif ([string]$rule.Action -eq 'Allow') {
                    $allowRules.Add($rule)
                }
            }
        }
    }
    catch {
        $result.Error = $_.Exception.Message
    }

    # 2. Check port-specific inbound UDP rules (any program) for UDP port $TftpPort
    try {
        $portFilters = Get-NetFirewallPortFilter -ErrorAction SilentlyContinue |
            Where-Object {
                ($_.Protocol -eq 'UDP' -or $_.Protocol -eq 'Any') -and
                $_.LocalPort -ne 'Any' -and
                (Test-PortMatch -LocalPort $_.LocalPort -TargetPort $TftpPort)
            }

        foreach ($pf in @($portFilters)) {
            $rules = @(Get-NetFirewallRule -AssociatedNetFirewallPortFilter $pf -ErrorAction SilentlyContinue)
            foreach ($rule in $rules) {
                if (-not $rule -or [string]$rule.Enabled -ne 'True' -or [string]$rule.Direction -ne 'Inbound') {
                    continue
                }
                if (-not (Test-ProfileMatch -RuleProfile ([string]$rule.Profile) -TargetProfile $ProfileName)) {
                    continue
                }
                $af = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($af -and $af.Program -and $af.Program -ne 'Any') {
                    continue
                }

                if ([string]$rule.Action -eq 'Block') {
                    if (-not ($blockRules | Where-Object { $_.Name -eq $rule.Name })) {
                        $blockRules.Add($rule)
                    }
                }
                elseif ([string]$rule.Action -eq 'Allow') {
                    if (-not ($allowRules | Where-Object { $_.Name -eq $rule.Name })) {
                        $allowRules.Add($rule)
                    }
                }
            }
        }
    }
    catch {
        # Best effort; keep results from application filter check
    }

    $result.AllowRules = $allowRules.ToArray()
    $result.BlockRules = $blockRules.ToArray()
    $result.HasAllowRule = ($result.AllowRules.Count -gt 0)
    return $result
}

function Invoke-ConfigureFirewall {
    param(
        [string]$ProgramPath,
        [int]$TftpPort,
        [string]$ProfileName
    )

    if (-not (Test-IsAdministrator)) {
        Write-Err "Administrator privileges are required to modify Windows Firewall rules."
        exit 1
    }

    Write-Info "Configuring Windows Defender Firewall for Tftpd64..."

    # Remove any previous rule created by this helper script
    Get-NetFirewallRule -DisplayName $FwRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue

    # Disable any conflicting inbound Block rule specifically targeting this tftpd64.exe
    $status = Get-FirewallStatusForTftpd -ProgramPath $ProgramPath -TftpPort $TftpPort -ProfileName $ProfileName
    foreach ($blockRule in $status.BlockRules) {
        $af = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $blockRule -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($af -and $af.Program -and $af.Program.ToLowerInvariant() -eq $ProgramPath.ToLowerInvariant()) {
            Write-Warn "Disabling conflicting Block rule: $($blockRule.DisplayName)"
            Disable-NetFirewallRule -Name $blockRule.Name -ErrorAction Stop
        }
    }

    New-NetFirewallRule `
        -DisplayName $FwRuleName `
        -Group $FwRuleGroup `
        -Direction Inbound `
        -Action Allow `
        -Protocol UDP `
        -Program $ProgramPath `
        -Profile $ProfileName `
        -Enabled True `
        -Description "Allow inbound UDP traffic (port $TftpPort and ephemeral TFTP transfer ports) for Tftpd64 during Synology DS211j RAM boot." | Out-Null

    Write-Ok "Created Windows Firewall rule '$FwRuleName' (Inbound UDP Allow, Profile: $ProfileName)."
}

function Invoke-RemoveFirewall {
    if (-not (Test-IsAdministrator)) {
        Write-Info "Requesting Administrator privileges (UAC) to remove firewall rule '$FwRuleName'..."
        $psExe = Get-PowerShellExecutable
        $argList = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', "`"$PSCommandPath`"",
            '-RemoveFirewallRule'
        )
        $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    }

    $existing = @(Get-NetFirewallRule -DisplayName $FwRuleName -ErrorAction SilentlyContinue)
    if ($existing.Count -eq 0) {
        Write-Info "No Windows Firewall rule named '$FwRuleName' was found."
        return
    }

    $existing | Remove-NetFirewallRule -ErrorAction Stop
    Write-Ok "Removed Windows Firewall rule '$FwRuleName'."
}

function Verify-ReleaseAssets {
    param([string]$RootDir)

    Write-Info "Checking DS211j release assets in: $RootDir"
    $uImagePath = Join-Path $RootDir 'uImage'
    $chainloadPath = Join-Path $RootDir 'u-boot-chainload.uImage'
    $sumsPath = Join-Path $RootDir 'SHA256SUMS.txt'

    $foundAny = $false
    if (Test-Path -LiteralPath $uImagePath) {
        $sizeKB = [math]::Round((Get-Item -LiteralPath $uImagePath).Length / 1KB, 1)
        Write-Ok "Found uImage ($sizeKB KiB)"
        $foundAny = $true
    }
    else {
        Write-Warn "uImage not found in $RootDir"
    }

    if (Test-Path -LiteralPath $chainloadPath) {
        $sizeKB = [math]::Round((Get-Item -LiteralPath $chainloadPath).Length / 1KB, 1)
        Write-Ok "Found u-boot-chainload.uImage ($sizeKB KiB)"
        $foundAny = $true
    }

    if (-not $foundAny) {
        Write-Warn "Neither uImage nor u-boot-chainload.uImage was found in '$RootDir'."
        Write-Warn "Place the downloaded release assets in '$RootDir' or pass -TftpRoot <folder>."
    }

    if (Test-Path -LiteralPath $sumsPath) {
        Write-Info "Verifying present files against SHA256SUMS.txt..."
        $checked = 0
        $mismatches = 0
        foreach ($line in Get-Content -LiteralPath $sumsPath) {
            if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
                $expectedHash = $Matches[1].ToUpperInvariant()
                $fileName = $Matches[2]
                $filePath = Join-Path $RootDir $fileName
                if (Test-Path -LiteralPath $filePath) {
                    $actualHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToUpperInvariant()
                    $checked++
                    if ($actualHash -ne $expectedHash) {
                        Write-Err "SHA-256 MISMATCH for ${fileName}!"
                        Write-Err "  Expected: $expectedHash"
                        Write-Err "  Actual:   $actualHash"
                        $mismatches++
                    }
                }
            }
        }
        if ($mismatches -gt 0) {
            throw "SHA-256 verification failed for $mismatches file(s) in $RootDir. Aborting."
        }
        if ($checked -gt 0) {
            Write-Ok "SHA-256 checksums verified for $checked present release file(s)."
        }
    }
}

function Install-Tftpd64Portable {
    param([string]$TargetDir)

    $existingExe = Get-ChildItem -Path $TargetDir -Filter 'tftpd64.exe' -Recurse -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($existingExe) {
        Write-Ok "Using cached Tftpd64: $($existingExe.FullName)"
        return $existingExe.FullName
    }

    if (-not (Test-Path -LiteralPath $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }

    $zipPath = Join-Path $TargetDir $Tftpd64ZipName
    Write-Info "Downloading Tftpd64 Portable ($Tftpd64Version) from GitHub Releases..."
    Write-Info "  URL: $Tftpd64Url"

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {
        # Ignore if already using system default TLS 1.2/1.3
    }

    Invoke-WebRequest -Uri $Tftpd64Url -OutFile $zipPath -UseBasicParsing

    Write-Info "Verifying SHA-256 checksum of $Tftpd64ZipName..."
    $actualSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualSha256 -ne $Tftpd64Sha256) {
        Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
        throw "SHA-256 checksum mismatch for ${Tftpd64ZipName}! Expected $Tftpd64Sha256, got $actualSha256."
    }
    Write-Ok "SHA-256 verified ($actualSha256)."

    $extractDir = Join-Path $TargetDir 'bin'
    Write-Info "Extracting Tftpd64 to $extractDir..."
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

    $exe = Get-ChildItem -Path $extractDir -Filter 'tftpd64.exe' -Recurse | Select-Object -First 1
    if (-not $exe) {
        throw "tftpd64.exe was not found inside $Tftpd64ZipName after extraction."
    }

    Write-Ok "Installed Tftpd64 Portable: $($exe.FullName)"
    return $exe.FullName
}

function Select-NetworkInterface {
    param([string]$RequestedIp)

    $upAdapters = @{}
    foreach ($adapter in @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })) {
        $upAdapters[$adapter.ifIndex] = $adapter
    }

    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($ip in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        if ($ip.IPAddress -like '127.*' -or $ip.IPAddress -like '169.254.*') {
            continue
        }
        if (-not $upAdapters.ContainsKey($ip.InterfaceIndex)) {
            continue
        }
        $connProfile = Get-NetConnectionProfile -InterfaceIndex $ip.InterfaceIndex -ErrorAction SilentlyContinue |
            Select-Object -First 1
        $netCategory = if ($connProfile) { [string]$connProfile.NetworkCategory } else { 'Private' }
        $adapter = $upAdapters[$ip.InterfaceIndex]

        $candidates.Add([PSCustomObject]@{
            InterfaceIndex  = $ip.InterfaceIndex
            InterfaceAlias  = $ip.InterfaceAlias
            Description     = $adapter.InterfaceDescription
            IPAddress       = $ip.IPAddress
            NetworkCategory = $netCategory
            FirewallProfile = ConvertTo-FirewallProfileName -NetworkCategory $netCategory
        })
    }

    if (-not [string]::IsNullOrWhiteSpace($RequestedIp)) {
        $match = $candidates | Where-Object { $_.IPAddress -eq $RequestedIp } | Select-Object -First 1
        if ($match) {
            return $match
        }
        Write-Warn "Requested IP '$RequestedIp' was not matched to an active adapter; using it anyway (assuming Private firewall profile)."
        return [PSCustomObject]@{
            InterfaceIndex  = $null
            InterfaceAlias  = 'Manual'
            Description     = 'User-specified IP'
            IPAddress       = $RequestedIp
            NetworkCategory = 'Private'
            FirewallProfile = 'Private'
        }
    }

    if ($candidates.Count -eq 0) {
        throw "No active IPv4 network interface found. Connect Ethernet/LAN or pass -BindIp <IP>."
    }

    if ($candidates.Count -eq 1) {
        return $candidates[0]
    }

    Write-Info "Multiple active IPv4 interfaces detected:"
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        Write-Host ("  [{0}] {1,-16} ({2} - {3}, Profile: {4})" -f ($i + 1), $c.IPAddress, $c.InterfaceAlias, $c.Description, $c.FirewallProfile)
    }

    while ($true) {
        $choice = Read-Host "Select interface for TFTP server [1-$($candidates.Count)] (default: 1)"
        if ([string]::IsNullOrWhiteSpace($choice)) {
            return $candidates[0]
        }
        $idx = 0
        if ([int]::TryParse($choice.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $candidates.Count) {
            return $candidates[$idx - 1]
        }
        Write-Warn "Invalid selection. Enter a number between 1 and $($candidates.Count)."
    }
}

function Write-Tftpd64Ini {
    param(
        [string]$IniPath,
        [string]$BaseDirectory,
        [string]$LocalIp,
        [int]$TftpPort
    )

    # Services=1 -> TFTP Server ONLY (explicitly disables DHCP, DNS, Syslog, SNTP)
    # SecurityLevel=3 -> SECURITY_READONLY (clients may only read files from BaseDirectory)
    $iniContent = @"
[DHCP]
Lease_NumLeases=0
[TFTPD32]
BaseDirectory=$BaseDirectory
TftpPort=$TftpPort
Hide=0
WinSize=0
Negociate=1
PXECompatibility=0
DirText=0
ShowProgressBar=1
Timeout=3
MaxRetransmit=6
SecurityLevel=3
UnixStrings=1
Beep=0
VirtualRoot=0
MD5=0
LocalIP=$LocalIp
Services=1
TftpLogFile=
SaveSyslogFile=
PipeSyslogMsg=0
LowestUDPPort=0
HighestUDPPort=0
MulticastPort=0
MulticastAddress=
PersistantLeases=0
DHCP Ping=0
DHCP LocalIP=
Max Simultaneous Transfers=10
UseEventLog=0
Support for port Option=0
Keep transfer Gui=5
Ignore ack for last TFTP packet=0
Enable IPv4=1
Enable IPv6=0
"@

    $iniContent | Set-Content -LiteralPath $IniPath -Encoding ASCII
    Write-Ok "Wrote Tftpd64 configuration: $IniPath"
}

function Test-UdpPortInUse {
    param([int]$UdpPort)
    $endpoints = @(Get-NetUDPEndpoint -LocalPort $UdpPort -ErrorAction SilentlyContinue)
    if ($endpoints.Count -eq 0) {
        return
    }
    foreach ($ep in $endpoints) {
        $procName = 'unknown'
        if ($ep.OwningProcess) {
            $p = Get-Process -Id $ep.OwningProcess -ErrorAction SilentlyContinue
            if ($p) { $procName = $p.ProcessName }
        }
        Write-Warn "UDP port $UdpPort is already bound on $($ep.LocalAddress) by process '$procName' (PID $($ep.OwningProcess))."
    }
    Write-Warn "If Tftpd64 cannot bind UDP port $UdpPort, close the existing server or pass -Port <port>."
}

function Get-UBootCommandSet {
    param(
        [string]$Mode,
        [string]$ServerIp,
        [string]$TargetNasIp,
        [string]$TargetRootDev
    )

    if ($Mode -eq 'chainload') {
        return [PSCustomObject]@{
            Mode        = 'chainload'
            Description = 'Chainload new U-Boot via TFTP (RAM only, no SPI flash write)'
            TftpFile    = 'u-boot-chainload.uImage'
            SetupCmds   = @(
                "setenv ipaddr $TargetNasIp",
                "setenv serverip $ServerIp"
            )
            TftpCmd     = 'tftpboot 0x01000000 u-boot-chainload.uImage'
            BootCmd     = 'bootm 0x01000000'
        }
    }

    return [PSCustomObject]@{
        Mode        = 'uImage'
        Description = 'Boot Linux 6.6 uImage via TFTP from stock U-Boot (RAM only, no SPI flash write)'
        TftpFile    = 'uImage'
        SetupCmds   = @(
            "setenv ipaddr $TargetNasIp",
            "setenv serverip $ServerIp",
            "setenv bootargs `"console=ttyS0,115200 root=$TargetRootDev rw rootwait`""
        )
        TftpCmd     = 'tftpboot 0x02000000 uImage'
        BootCmd     = 'bootm 0x02000000'
    }
}

function Show-UBootGuide {
    param(
        [string]$ServerIp,
        [string]$TargetNasIp,
        [string]$TargetRootDev,
        [string]$RootDir
    )

    Write-Host ""
    Write-Host "========================================================================" -ForegroundColor DarkCyan
    Write-Host " Synology DS211j - RAM-Only TFTP Boot Commands ($BaudRate 8N1 UART)" -ForegroundColor Cyan
    Write-Host "========================================================================" -ForegroundColor DarkCyan
    Write-Host " TFTP Server IP : $ServerIp (UDP port $Port, Read-Only)"
    Write-Host " TFTP Root Dir  : $RootDir"
    Write-Host " WARNING        : Commands below boot from RAM only (no SPI flash write)." -ForegroundColor Yellow
    Write-Host ""
    Write-Host " Option A - Boot Linux 6.6 uImage directly from stock U-Boot (RAM only):"
    Write-Host " ------------------------------------------------------------------------"
    Write-Host " setenv ipaddr $TargetNasIp"
    Write-Host " setenv serverip $ServerIp"
    Write-Host " setenv bootargs `"console=ttyS0,115200 root=$TargetRootDev rw rootwait`""
    Write-Host " tftpboot 0x02000000 uImage"
    Write-Host " bootm 0x02000000"
    Write-Host ""
    Write-Host " Option B - Test new U-Boot via TFTP chainload (RAM only, no flash):"
    Write-Host " ------------------------------------------------------------------------"
    Write-Host " setenv ipaddr $TargetNasIp"
    Write-Host " setenv serverip $ServerIp"
    Write-Host " tftpboot 0x01000000 u-boot-chainload.uImage"
    Write-Host " bootm 0x01000000"
    Write-Host ""
    Write-Host " Cleanup: To remove the Windows Firewall rule after testing, run:"
    Write-Host "   powershell -ExecutionPolicy Bypass -File `"$PSCommandPath`" -RemoveFirewallRule"
    Write-Host "========================================================================" -ForegroundColor DarkCyan
}

function Test-SerialPortTypeAvailable {
    try {
        $null = [System.IO.Ports.SerialPort]
        return $true
    }
    catch {
        return $false
    }
}

function Test-ConsoleKeyAvailable {
    try {
        return [Console]::KeyAvailable
    }
    catch {
        return $false
    }
}

function Get-SerialPortCandidates {
    $portNames = @([System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object -Unique)
    if ($portNames.Count -eq 0) {
        return @()
    }

    $pnpMap = @{}
    try {
        $pnpDevices = @(Get-CimInstance Win32_PnPEntity -Filter "Name LIKE '%(COM%)'" -ErrorAction SilentlyContinue)
        foreach ($dev in $pnpDevices) {
            if ($dev.Name -match '\((COM\d+)\)') {
                $comName = $Matches[1]
                $pnpMap[$comName] = [PSCustomObject]@{
                    Description = [string]$dev.Name
                    DeviceID    = [string]$dev.PNPDeviceID
                }
            }
        }
    }
    catch {
        # Best effort; fall back to bare COM port names
    }

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($name in $portNames) {
        $desc = $name
        $devId = ''
        if ($pnpMap.ContainsKey($name)) {
            $desc = $pnpMap[$name].Description
            $devId = $pnpMap[$name].DeviceID
        }

        # Rank RP2040 (VID_2E8A) highest, then common USB-UART bridges
        $priority = 50
        if ($devId -match 'VID_2E8A' -or $desc -match 'Pico|RP2040') {
            $priority = 1
        }
        elseif ($desc -match 'USB Serial|CP210|FTDI|CH340|PL2303|UART') {
            $priority = 10
        }

        $list.Add([PSCustomObject]@{
            PortName    = $name
            Description = $desc
            DeviceID    = $devId
            Priority    = $priority
        })
    }

    return @($list | Sort-Object -Property Priority, PortName)
}

function Select-SerialPortCandidate {
    param([string]$RequestedPort)

    $candidates = @(Get-SerialPortCandidates)

    if (-not [string]::IsNullOrWhiteSpace($RequestedPort)) {
        $normalized = $RequestedPort.Trim().ToUpperInvariant()
        $match = $candidates | Where-Object { $_.PortName -eq $normalized } | Select-Object -First 1
        if ($match) {
            return $match
        }
        Write-Warn "Requested serial port '$normalized' was not found in active COM ports; attempting to open it anyway."
        return [PSCustomObject]@{
            PortName    = $normalized
            Description = "$normalized (Manual)"
            DeviceID    = ''
            Priority    = 0
        }
    }

    if ($candidates.Count -eq 0) {
        Write-Warn "No serial COM ports detected on this PC. Connect the RP2040 UART bridge or pass -SerialPort COMx."
        return $null
    }

    if ($candidates.Count -eq 1) {
        Write-Info "Detected UART bridge: $($candidates[0].Description)"
        return $candidates[0]
    }

    Write-Info "Multiple serial COM ports detected:"
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        $tag = if ($c.Priority -eq 1) { ' [RP2040]' } else { '' }
        Write-Host ("  [{0}] {1,-6} - {2}{3}" -f ($i + 1), $c.PortName, $c.Description, $tag)
    }

    while ($true) {
        $choice = Read-Host "Select COM port for DS211j UART [1-$($candidates.Count)] (default: 1, or 'S' to skip)"
        if ([string]::IsNullOrWhiteSpace($choice)) {
            return $candidates[0]
        }
        if ($choice.Trim().ToLowerInvariant() -eq 's') {
            return $null
        }
        $idx = 0
        if ([int]::TryParse($choice.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $candidates.Count) {
            return $candidates[$idx - 1]
        }
        Write-Warn "Invalid selection. Enter 1-$($candidates.Count) or S to skip."
    }
}

function Select-UBootBootMode {
    param(
        [string]$RequestedMode,
        [string]$RootDir
    )

    if (-not [string]::IsNullOrWhiteSpace($RequestedMode)) {
        return $RequestedMode
    }

    $hasUImage = Test-Path -LiteralPath (Join-Path $RootDir 'uImage')
    $hasChainload = Test-Path -LiteralPath (Join-Path $RootDir 'u-boot-chainload.uImage')

    Write-Host ""
    Write-Info "Select RAM-only U-Boot TFTP sequence to send over UART:"
    Write-Host ("  [A] Boot Linux 6.6 uImage (Option A){0}" -f $(if ($hasUImage) { '' } else { ' [uImage missing in TFTP root!]' }))
    Write-Host ("  [B] Chainload new U-Boot (Option B){0}" -f $(if ($hasChainload) { '' } else { ' [u-boot-chainload.uImage missing in TFTP root!]' }))
    Write-Host "  [S] Skip sending over UART (keep Tftpd64 running only)"

    while ($true) {
        $choice = Read-Host "Choice [A/B/S] (default: A)"
        if ([string]::IsNullOrWhiteSpace($choice)) {
            return 'uImage'
        }
        switch ($choice.Trim().ToLowerInvariant()) {
            'a'         { return 'uImage' }
            'uimage'    { return 'uImage' }
            'b'         { return 'chainload' }
            'chainload' { return 'chainload' }
            's'         { return '' }
            'skip'      { return '' }
            default     { Write-Warn "Please enter A, B, or S." }
        }
    }
}

function Test-IsUBootPrompt {
    param([string]$Buffer)
    if ([string]::IsNullOrEmpty($Buffer)) {
        return $false
    }
    # Match Synology stock U-Boot ('Marvell>> ') or upstream U-Boot ('=> ', 'ds109> ')
    return ($Buffer -match '(?m)(Marvell>>|=>|ds109>|ds211j>)\s*$')
}

function Send-SerialTextPaced {
    param(
        [System.IO.Ports.SerialPort]$PortObj,
        [string]$Text,
        [int]$CharDelayMs = 3
    )

    foreach ($ch in $Text.ToCharArray()) {
        $PortObj.Write([string]$ch)
        if ($CharDelayMs -gt 0) {
            Start-Sleep -Milliseconds $CharDelayMs
        }
    }
}

function Read-SerialAvailable {
    param(
        [System.IO.Ports.SerialPort]$PortObj,
        [System.Text.StringBuilder]$Accumulator
    )

    $chunk = $PortObj.ReadExisting()
    if (-not [string]::IsNullOrEmpty($chunk)) {
        Write-Host -NoNewline $chunk
        if ($null -ne $Accumulator) {
            [void]$Accumulator.Append($chunk)
        }
    }
    return $chunk
}

function Wait-ForUBootPrompt {
    param(
        [System.IO.Ports.SerialPort]$PortObj,
        [int]$TimeoutSeconds = 90,
        [bool]$SendAutobootInterrupt = $true
    )

    $buf = New-Object System.Text.StringBuilder
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastInterruptMs = -1000

    # First probe once with CR in case U-Boot is already at the prompt
    $PortObj.Write("`r")
    Start-Sleep -Milliseconds 150
    [void](Read-SerialAvailable -PortObj $PortObj -Accumulator $buf)
    if (Test-IsUBootPrompt -Buffer $buf.ToString()) {
        return [PSCustomObject]@{ PromptFound = $true; Output = $buf.ToString(); Aborted = $false }
    }

    if ($SendAutobootInterrupt) {
        Write-Host ""
        Write-Info "Waiting for U-Boot prompt (power on or reboot the DS211j now)..."
        Write-Info "Press [S] to send commands anyway, or [Esc] to cancel UART automation."
    }

    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $chunk = Read-SerialAvailable -PortObj $PortObj -Accumulator $buf
        $text = $buf.ToString()

        if (Test-IsUBootPrompt -Buffer $text) {
            return [PSCustomObject]@{ PromptFound = $true; Output = $text; Aborted = $false }
        }

        if ($SendAutobootInterrupt) {
            $shouldInterrupt = $false
            if ($chunk -match 'Hit any key|autoboot|stop') {
                $shouldInterrupt = $true
            }
            elseif (($sw.ElapsedMilliseconds - $lastInterruptMs) -ge 400) {
                $shouldInterrupt = $true
            }
            if ($shouldInterrupt) {
                $PortObj.Write(" ")
                $lastInterruptMs = $sw.ElapsedMilliseconds
            }
        }

        if (Test-ConsoleKeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq [ConsoleKey]::Escape) {
                Write-Host ""
                Write-Warn "Cancelled waiting for U-Boot prompt."
                return [PSCustomObject]@{ PromptFound = $false; Output = $text; Aborted = $true }
            }
            if ($SendAutobootInterrupt -and ($key.KeyChar -eq 's' -or $key.KeyChar -eq 'S')) {
                Write-Host ""
                Write-Warn "Forcing command send without waiting for prompt."
                return [PSCustomObject]@{ PromptFound = $true; Output = $text; Aborted = $false }
            }
        }

        Start-Sleep -Milliseconds 30
    }

    return [PSCustomObject]@{ PromptFound = $false; Output = $buf.ToString(); Aborted = $false }
}

function Invoke-UBootCommand {
    param(
        [System.IO.Ports.SerialPort]$PortObj,
        [string]$Command,
        [int]$TimeoutSeconds = 10,
        [bool]$WaitForPrompt = $true
    )

    # Flush any stale output before sending
    [void](Read-SerialAvailable -PortObj $PortObj -Accumulator $null)

    Send-SerialTextPaced -PortObj $PortObj -Text $Command -CharDelayMs 3
    $PortObj.Write("`r")

    if (-not $WaitForPrompt) {
        return [PSCustomObject]@{ PromptFound = $false; Output = ''; Aborted = $false }
    }

    $buf = New-Object System.Text.StringBuilder
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        [void](Read-SerialAvailable -PortObj $PortObj -Accumulator $buf)
        $text = $buf.ToString()

        # Require at least one newline after our echoed command before matching the next prompt
        if ($text -match "`n" -and (Test-IsUBootPrompt -Buffer $text)) {
            return [PSCustomObject]@{ PromptFound = $true; Output = $text; Aborted = $false }
        }

        if (Test-ConsoleKeyAvailable) {
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq [ConsoleKey]::Escape) {
                Write-Host ""
                Write-Warn "Interrupted waiting for command completion."
                return [PSCustomObject]@{ PromptFound = $false; Output = $text; Aborted = $true }
            }
        }

        Start-Sleep -Milliseconds 25
    }

    return [PSCustomObject]@{ PromptFound = $false; Output = $buf.ToString(); Aborted = $false }
}

function Start-InteractiveSerialConsole {
    param([System.IO.Ports.SerialPort]$PortObj)

    Write-Host ""
    Write-Info "Live UART console attached on $($PortObj.PortName) ($($PortObj.BaudRate) 8N1). Press Ctrl+] to disconnect."
    Write-Host "------------------------------------------------------------------------" -ForegroundColor DarkGray

    while ($PortObj.IsOpen) {
        [void](Read-SerialAvailable -PortObj $PortObj -Accumulator $null)

        while (Test-ConsoleKeyAvailable) {
            $key = [Console]::ReadKey($true)
            # Ctrl+] (ASCII 29 / GS) exits console cleanly
            if ([int]$key.KeyChar -eq 29) {
                Write-Host ""
                Write-Info "Disconnected from $($PortObj.PortName)."
                return
            }
            if ($key.Key -eq [ConsoleKey]::Enter) {
                $PortObj.Write("`r")
            }
            elseif ($key.Key -eq [ConsoleKey]::Backspace) {
                $PortObj.Write([char]8)
            }
            elseif ($key.KeyChar -ne [char]0) {
                $PortObj.Write([string]$key.KeyChar)
            }
        }

        Start-Sleep -Milliseconds 15
    }
}

function Invoke-SerialUBootSequence {
    param(
        [string]$PortName,
        [int]$Baud,
        [psobject]$CmdSet,
        [string]$RootDir
    )

    $tftpFilePath = Join-Path $RootDir $CmdSet.TftpFile
    if (-not (Test-Path -LiteralPath $tftpFilePath)) {
        Write-Warn "Expected TFTP file '$($CmdSet.TftpFile)' is NOT present in '$RootDir'!"
        if (-not (Read-YesNo -Prompt "Continue sending UART commands anyway?" -DefaultYes $false)) {
            return
        }
    }

    $portObj = New-Object System.IO.Ports.SerialPort(
        $PortName,
        $Baud,
        [System.IO.Ports.Parity]::None,
        8,
        [System.IO.Ports.StopBits]::One
    )
    $portObj.Handshake    = [System.IO.Ports.Handshake]::None
    $portObj.DtrEnable    = $true
    $portObj.RtsEnable    = $true
    $portObj.Encoding     = [System.Text.Encoding]::ASCII
    $portObj.NewLine      = "`r"
    $portObj.ReadTimeout  = 100
    $portObj.WriteTimeout = 2000

    try {
        Write-Info "Opening serial port $PortName at $Baud 8N1 (DTR/RTS enabled for RP2040 USB-CDC)..."
        $portObj.Open()
        Write-Ok "Connected to $PortName."

        $waitResult = Wait-ForUBootPrompt -PortObj $portObj -TimeoutSeconds 90 -SendAutobootInterrupt $true
        if ($waitResult.Aborted) {
            return
        }
        if (-not $waitResult.PromptFound) {
            Write-Host ""
            Write-Warn "Timed out waiting for U-Boot prompt on $PortName."
            if (Read-YesNo -Prompt "Open live UART console anyway?" -DefaultYes $true) {
                Start-InteractiveSerialConsole -PortObj $portObj
            }
            return
        }

        Write-Host ""
        Write-Ok "U-Boot prompt detected! Sending: $($CmdSet.Description)"

        foreach ($cmd in $CmdSet.SetupCmds) {
            $res = Invoke-UBootCommand -PortObj $portObj -Command $cmd -TimeoutSeconds 5 -WaitForPrompt $true
            if ($res.Aborted) {
                return
            }
            if (-not $res.PromptFound) {
                Write-Host ""
                Write-Warn "No U-Boot prompt after '$cmd'; continuing carefully."
            }
        }

        Write-Host ""
        Write-Info "Starting TFTP transfer: $($CmdSet.TftpCmd) (timeout: 90s)..."
        $tftpRes = Invoke-UBootCommand -PortObj $portObj -Command $CmdSet.TftpCmd -TimeoutSeconds 90 -WaitForPrompt $true
        if ($tftpRes.Aborted) {
            return
        }

        $tftpOut = $tftpRes.Output
        $tftpFailed = (-not $tftpRes.PromptFound) -or
            ($tftpOut -match 'TFTP error|Retry count exceeded|File not found|not defined|Abort') -or
            ($tftpOut -notmatch 'Bytes transferred|done')

        if ($tftpFailed) {
            Write-Host ""
            Write-Err "TFTP transfer did not complete cleanly. Skipping '$($CmdSet.BootCmd)' for safety!"
            Write-Warn "Check Ethernet link, DS211j/PC subnet, and Windows Firewall, then retry in the UART console."
            Start-InteractiveSerialConsole -PortObj $portObj
            return
        }

        Write-Host ""
        Write-Ok "TFTP transfer completed! Booting from RAM: $($CmdSet.BootCmd)"
        [void](Invoke-UBootCommand -PortObj $portObj -Command $CmdSet.BootCmd -WaitForPrompt $false)

        # Stay attached so the user sees the full Linux / U-Boot boot log and can interact directly
        Start-InteractiveSerialConsole -PortObj $portObj
    }
    finally {
        if ($portObj -and $portObj.IsOpen) {
            try { $portObj.Close() } catch {}
        }
        if ($portObj) {
            $portObj.Dispose()
        }
    }
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
if ($ConfigureFirewallOnly) {
    if ([string]::IsNullOrWhiteSpace($FirewallProgramPath) -or [string]::IsNullOrWhiteSpace($FirewallProfile)) {
        Write-Err "-ConfigureFirewallOnly requires -FirewallProgramPath and -FirewallProfile."
        exit 1
    }
    Invoke-ConfigureFirewall -ProgramPath $FirewallProgramPath -TftpPort $Port -ProfileName $FirewallProfile
    exit 0
}

if ($RemoveFirewallRule) {
    Invoke-RemoveFirewall
    exit 0
}

if ([string]::IsNullOrWhiteSpace($TftpRoot)) {
    $TftpRoot = (Get-Location).Path
}
if (-not (Test-Path -LiteralPath $TftpRoot -PathType Container)) {
    Write-Err "TFTP root directory does not exist: $TftpRoot"
    exit 1
}
$resolvedTftpRoot = (Resolve-Path -LiteralPath $TftpRoot).Path

if ([string]::IsNullOrWhiteSpace($InstallDir)) {
    $baseAppData = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $resolvedTftpRoot }
    $InstallDir = Join-Path $baseAppData 'ds211j-tftpd64'
}

Write-Host ""
Write-Info "Synology DS211j Windows TFTP Server & UART Launcher"
Write-Info "TFTP Root : $resolvedTftpRoot"

# 1. Check release files & optional SHA256SUMS.txt
Verify-ReleaseAssets -RootDir $resolvedTftpRoot

# 2. Download & verify Tftpd64 Portable
$tftpd64Exe = Install-Tftpd64Portable -TargetDir $InstallDir

# 3. Select network interface & bind IP
$selectedNet = Select-NetworkInterface -RequestedIp $BindIp
Write-Ok "Selected network interface: $($selectedNet.InterfaceAlias) ($($selectedNet.IPAddress), Firewall profile: $($selectedNet.FirewallProfile))"

# Derive default NAS IP in the same /24 subnet if not explicitly passed
if ([string]::IsNullOrWhiteSpace($NasIp)) {
    if ($selectedNet.IPAddress -match '^(\d+\.\d+\.\d+)\.(\d+)$') {
        $hostOctet = if ($Matches[2] -eq '50') { '51' } else { '50' }
        $NasIp = "$($Matches[1]).$hostOctet"
    }
    else {
        $NasIp = '192.168.1.50'
    }
}

# 4. Windows Firewall check & interactive config change request
if (-not $SkipFirewallCheck) {
    Write-Info "Checking Windows Defender Firewall (Profile: $($selectedNet.FirewallProfile), UDP port $Port)..."
    $fwStatus = Get-FirewallStatusForTftpd `
        -ProgramPath $tftpd64Exe `
        -TftpPort $Port `
        -ProfileName $selectedNet.FirewallProfile

    if ($fwStatus.Error) {
        Write-Warn "Could not fully inspect Windows Firewall: $($fwStatus.Error)"
    }
    elseif (-not $fwStatus.FirewallEnabled) {
        Write-Ok "Windows Firewall is disabled for profile '$($selectedNet.FirewallProfile)'. No configuration change needed."
    }
    elseif ($fwStatus.HasAllowRule -and $fwStatus.BlockRules.Count -eq 0) {
        $ruleNames = ($fwStatus.AllowRules | ForEach-Object { $_.DisplayName }) -join ', '
        Write-Ok "Windows Firewall already allows inbound UDP for Tftpd64 ($ruleNames)."
    }
    else {
        Write-Host ""
        Write-Warn "Windows Firewall configuration change is needed for TFTP transfers!"
        if ($fwStatus.BlockRules.Count -gt 0) {
            $blockNames = ($fwStatus.BlockRules | ForEach-Object { $_.DisplayName }) -join ', '
            Write-Warn "  Blocking rule(s) detected : $blockNames"
        }
        if (-not $fwStatus.HasAllowRule) {
            Write-Warn "  Missing inbound UDP Allow rule for Tftpd64 on profile '$($selectedNet.FirewallProfile)'."
        }
        Write-Host ""
        Write-Host "  Proposed Windows Firewall change:" -ForegroundColor White
        Write-Host "    Rule Name : $FwRuleName"
        Write-Host "    Direction : Inbound"
        Write-Host "    Action    : Allow"
        Write-Host "    Protocol  : UDP (port $Port + ephemeral TFTP transfer ports)"
        Write-Host "    Program   : $tftpd64Exe"
        Write-Host "    Profile   : $($selectedNet.FirewallProfile)"
        if ($selectedNet.FirewallProfile -eq 'Public') {
            Write-Warn "  Note: Your network is currently set to 'Public'. Consider switching your home LAN to 'Private' in Windows Settings."
        }
        Write-Host ""

        if (Read-YesNo -Prompt "Apply this Windows Firewall configuration change now?" -DefaultYes $true) {
            if (Test-IsAdministrator) {
                Invoke-ConfigureFirewall -ProgramPath $tftpd64Exe -TftpPort $Port -ProfileName $selectedNet.FirewallProfile
            }
            else {
                Write-Info "Requesting Administrator privileges (UAC) to apply firewall rule..."
                $psExe = Get-PowerShellExecutable
                $argList = @(
                    '-NoProfile',
                    '-ExecutionPolicy', 'Bypass',
                    '-File', "`"$PSCommandPath`"",
                    '-ConfigureFirewallOnly',
                    '-FirewallProgramPath', "`"$tftpd64Exe`"",
                    '-FirewallProfile', $selectedNet.FirewallProfile,
                    '-Port', $Port
                )
                try {
                    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Verb RunAs -Wait -PassThru
                    if ($proc.ExitCode -ne 0) {
                        Write-Warn "Elevated firewall configuration exited with code $($proc.ExitCode)."
                    }
                }
                catch {
                    Write-Warn "UAC elevation was cancelled or failed: $($_.Exception.Message)"
                }
            }

            # Re-verify firewall rule after configuration attempt
            $fwRecheck = Get-FirewallStatusForTftpd `
                -ProgramPath $tftpd64Exe `
                -TftpPort $Port `
                -ProfileName $selectedNet.FirewallProfile
            if ($fwRecheck.HasAllowRule -and $fwRecheck.BlockRules.Count -eq 0) {
                Write-Ok "Firewall re-check passed: inbound UDP is now allowed for Tftpd64."
            }
            else {
                Write-Warn "Firewall re-check still shows missing Allow rule or active Block rule. TFTP requests may time out."
            }
        }
        else {
            Write-Warn "Firewall configuration was NOT changed. DS211j TFTP requests (UDP $Port) may be blocked."
            if (-not (Read-YesNo -Prompt "Start Tftpd64 anyway?" -DefaultYes $true)) {
                Write-Info "Aborted by user."
                exit 0
            }
        }
    }
}
else {
    Write-Info "Skipping Windows Firewall check (-SkipFirewallCheck)."
}

# 5. Check if UDP port is already bound
Test-UdpPortInUse -UdpPort $Port

# 6. Write isolated Tftpd64 INI (TFTP Server only, Read-Only, bound to selected IP)
$iniPath = Join-Path $InstallDir 'ds211j-tftpd32.ini'
Write-Tftpd64Ini `
    -IniPath $iniPath `
    -BaseDirectory $resolvedTftpRoot `
    -LocalIp $selectedNet.IPAddress `
    -TftpPort $Port

# 7. Start Tftpd64 with explicit INI path
Write-Info "Starting Tftpd64..."
$env:TFTP_INI = $iniPath
$tftpProc = Start-Process -FilePath $tftpd64Exe -ArgumentList @('-i', "`"$iniPath`"") -WorkingDirectory $resolvedTftpRoot -PassThru
Write-Ok "Tftpd64 started (PID $($tftpProc.Id)). Keep the Tftpd64 window open during U-Boot TFTP transfer."

# 8. Print DS211j U-Boot copy-paste guide
Show-UBootGuide `
    -ServerIp $selectedNet.IPAddress `
    -TargetNasIp $NasIp `
    -TargetRootDev $RootDev `
    -RootDir $resolvedTftpRoot

# 9. Optional integrated UART bridge command sender + live serial console
if (-not $SkipSerial) {
    if (-not (Test-SerialPortTypeAvailable)) {
        Write-Warn "System.IO.Ports.SerialPort is not available in this PowerShell runtime."
        Write-Warn "Run this script with Windows PowerShell 5.1 (powershell.exe) for built-in COM port support."
    }
    else {
        $selectedPort = Select-SerialPortCandidate -RequestedPort $SerialPort
        if ($selectedPort) {
            $chosenMode = Select-UBootBootMode -RequestedMode $BootMode -RootDir $resolvedTftpRoot
            if (-not [string]::IsNullOrWhiteSpace($chosenMode)) {
                $cmdSet = Get-UBootCommandSet `
                    -Mode $chosenMode `
                    -ServerIp $selectedNet.IPAddress `
                    -TargetNasIp $NasIp `
                    -TargetRootDev $RootDev
                Invoke-SerialUBootSequence `
                    -PortName $selectedPort.PortName `
                    -Baud $BaudRate `
                    -CmdSet $cmdSet `
                    -RootDir $resolvedTftpRoot
            }
            else {
                Write-Info "Skipped UART command sending. Tftpd64 remains running."
            }
        }
    }
}
