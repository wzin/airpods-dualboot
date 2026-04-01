#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Extracts Bluetooth LE pairing keys from the Windows registry.

.DESCRIPTION
    Reads LTK, ERand, EDIV, IRK, CSRK and related values for all BLE-paired
    devices from HKLM\SYSTEM\CurrentControlSet\Services\BTHPORT\Parameters\Keys.

    These registry keys are ACL-protected and readable only by the SYSTEM
    account, so the script must be launched via PsExec:

        PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File extract-bt-keys.ps1

    Copy the printed output block(s) to your Linux system and feed them to
    the companion import script.
#>

$ErrorActionPreference = "Stop"

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
if ($currentIdentity.User.Value -ne 'S-1-5-18') {
    Write-Host "ERROR: This script must run as SYSTEM, not just Administrator." -ForegroundColor Red
    Write-Host "Current user: $($currentIdentity.Name)"
    Write-Host ""
    Write-Host "Run with: PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File extract-bt-keys.ps1"
    exit 1
}

function Format-Mac {
    param([string]$raw)
    # raw: "aabbccddeeff"  ->  "AA:BB:CC:DD:EE:FF"
    if ($raw -notmatch '^[0-9A-Fa-f]{12}$') {
        Write-Warning "Format-Mac: unexpected input '$raw' (not 12 hex chars); returning as-is"
        return $raw
    }
    $upper = $raw.ToUpper()
    return ($upper -split '(?<=\G.{2})(?=.)') -join ':'
}

function Format-KeyHex {
    param([byte[]]$bytes)
    # byte array -> uppercase hex string, no separators
    return ($bytes | ForEach-Object { $_.ToString("X2") }) -join ''
}

function Convert-ERandToDecimal {
    param([byte[]]$bytes)
    # 8-byte little-endian array -> UInt64 decimal string
    if ($bytes.Length -ne 8) {
        throw "Convert-ERandToDecimal: expected 8 bytes, got $($bytes.Length)"
    }
    return [BitConverter]::ToUInt64($bytes, 0).ToString()
}

$regBase = "HKLM:\SYSTEM\CurrentControlSet\Services\BTHPORT\Parameters\Keys"

if (-not (Test-Path $regBase)) {
    Write-Error "Registry path not found: $regBase"
    exit 1
}

$adapterKeys = Get-ChildItem -Path $regBase -ErrorAction SilentlyContinue

if (-not $adapterKeys) {
    Write-Host ""
    Write-Host "No Bluetooth adapters found under $regBase."
    Write-Host ""
    Write-Host "If you expected keys here, make sure you are running as SYSTEM:"
    Write-Host "    PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File extract-bt-keys.ps1"
    exit 1
}

$foundAny = $false

foreach ($adapterKey in $adapterKeys) {
    $adapterMacRaw = $adapterKey.PSChildName
    $adapterMac = Format-Mac $adapterMacRaw

    $deviceKeys = Get-ChildItem -Path $adapterKey.PSPath -ErrorAction SilentlyContinue

    foreach ($deviceKey in $deviceKeys) {
        $deviceMacRaw = $deviceKey.PSChildName
        $deviceMac = Format-Mac $deviceMacRaw

        $props = Get-ItemProperty -Path $deviceKey.PSPath

        # BLE devices have an LTK value; classic BR/EDR devices do not
        if ($null -eq $props.LTK) {
            continue
        }

        $ltk      = Format-KeyHex $props.LTK
        $erandRaw = $props.ERand
        $ediv     = if ($null -ne $props.EDIV) { $props.EDIV } else { 0 }
        $keyLen   = $props.KeyLength
        $irkRaw   = $props.IRK
        $csrkRaw  = $props.CSRK

        # ERand is stored as a byte array (REG_BINARY, 8 bytes, LE)
        if ($erandRaw -is [byte[]]) {
            $erand = Convert-ERandToDecimal $erandRaw
        } else {
            # Fallback: already a numeric type
            $erand = [uint64]$erandRaw
        }

        # Default KeyLength to 16 when Windows stores 0
        if ($keyLen -eq 0 -or $null -eq $keyLen) {
            $keyLen = 16
        }

        $irk  = if ($irkRaw)  { Format-KeyHex $irkRaw  } else { "" }
        $csrk = if ($csrkRaw) { Format-KeyHex $csrkRaw } else { "" }

        Write-Host ""
        Write-Host "=== BT KEYS ($deviceMac) ==="
        Write-Host "ADAPTER_MAC=$adapterMac"
        Write-Host "DEVICE_MAC=$deviceMac"
        Write-Host "LTK=$ltk"
        Write-Host "ERAND=$erand"
        Write-Host "EDIV=$ediv"
        Write-Host "ENC_SIZE=$keyLen"
        Write-Host "IRK=$irk"
        Write-Host "CSRK=$csrk"
        Write-Host "=== END ==="

        $foundAny = $true
    }
}

if ($foundAny) {
    Write-Host ""
    Write-Host "Copy the block(s) above and transfer to your Linux system."
} else {
    Write-Host ""
    Write-Host "No BLE devices with pairing keys were found."
    Write-Host ""
    Write-Host "Possible reasons:"
    Write-Host "  1. No BLE devices have been paired on this machine."
    Write-Host "  2. The script is not running as SYSTEM — the keys are ACL-protected."
    Write-Host "     Run via PsExec to gain SYSTEM privileges:"
    Write-Host "       PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File extract-bt-keys.ps1"
}
