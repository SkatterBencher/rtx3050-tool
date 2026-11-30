# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  For the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) only.
  Sets VBIOS power row 16 to a chosen wattage with a BIOS override, restarts the GPU and verifies it.
.DESCRIPTION
  Row 16 (stock 37.5 W, sense channel 18) is a hardware threshold that causes the clock slowdown on this card. It may
  protect the core regulator: RAISING IT REMOVES MARGIN. Go up in small steps and watch current and temperatures.
  There is no upper cap: any value that fits the 32-bit milliwatt field is accepted (the VBIOS uses 5001 W in other
  rows that appear to be switched off). Values above 37.5 W ask for confirmation.

  The override is a set of romOverrideNN values in the GPU's driver key (the format mVolt+ uses). The script works on
  the stock VBIOS (94.06.37.00.ed) and on top of existing records, such as mVolt+'s. It changes only the records for
  row 16 and the image checksum, and keeps all others. Nothing is flashed. The value persists across reboots. If
  mVolt+ later changes or resets its BIOS override, run this again. After the GPU restart, load your mVolt+ settings.

  If the GPU or display does not come back: Safe Mode, then double-click row16_revert.reg (next to this script), which
  removes every override record, and restart.
.EXAMPLE
  .\Set-Row16.ps1                      # show the current value
.EXAMPLE
  .\Set-Row16.ps1 -Watts 40            # set 40 W, restart the GPU, verify
.EXAMPLE
  .\Set-Row16.ps1 -Watts 37.5          # back to the stock value
.EXAMPLE
  .\Set-Row16.ps1 -Watts 40 -DryRun    # show the records, write nothing
#>
[CmdletBinding()]
param(
    [double]$Watts,                                    # omit to show the current state
    [switch]$DryRun,
    [int]$SettleSeconds = 15
)
$ErrorActionPreference = 'Stop'
$stockImage = '13EECF87B7C1A41277641960BF1854F46B1F93D769F8F35053190B930EBA9DA0'    # SHA-256, no override
$stockMw = 37500
$imageSize = 565760
$sumStart = 0x29C00; $sumEnd = 0x8A200                # the image whose bytes add up to 0 mod 256
$rowAt = 0x88145; $ratedAt = 0x8814B; $maxAt = 0x8814F; $checksumAt = 0x8A1FF
$version = [byte[]](0x94, 0x06, 0x37, 0x00, 0xED)

function Get-Hex($bytes) { ($bytes | ForEach-Object { $_.ToString('x2') }) -join ' ' }
function New-Record([int]$offset, [byte[]]$data) {
    [byte[]]($version + [BitConverter]::GetBytes([uint32]$offset) + [byte]$data.Length + $data)
}
function Get-Sha256([byte[]]$bytes) { [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '') }
function Get-ImageSum([byte[]]$image) { $sum = 0; for ($i = $sumStart; $i -lt $sumEnd; $i++) { $sum += $image[$i] }; $sum % 256 }
function Format-Watts($mw) { if ($null -eq $mw) { 'unknown' } else { '{0} W' -f ($mw / 1000) } }

# Splits a record into name, offset and data; throws on anything that is not in the expected format.
function ConvertFrom-Record([string]$name, [byte[]]$bytes) {
    if ($bytes.Length -lt 11 -or $bytes.Length -ne 10 + $bytes[9] -or (Get-Hex $bytes[0..4]) -ne (Get-Hex $version)) {
        throw "$name has an unexpected format or another VBIOS version. Nothing written."
    }
    [pscustomobject]@{ Name = $name; Offset = [int][BitConverter]::ToUInt32($bytes, 5); Data = [byte[]]$bytes[10..($bytes.Length - 1)]; Bytes = $bytes }
}

# Checks that the running image is this VBIOS and is what the records describe, so that a checksum can be computed.
function Test-State([byte[]]$image, $records) {
    if ($image.Length -ne $imageSize) { throw 'The running VBIOS has an unexpected size. Nothing written.' }
    # Row 16: class 5 in mW, power channel 18, minimum 1000 mW.
    if (($image[$rowAt] -band 0x1F) -ne 5 -or $image[$rowAt + 1] -ne 18 -or [BitConverter]::ToUInt32($image, $rowAt + 2) -ne 1000) { throw 'Row 16 is not where expected: different VBIOS. Nothing written.' }
    if ((Get-ImageSum $image) -ne 0) { throw 'The running VBIOS checksum is not zero. Nothing written.' }
    foreach ($r in $records) {
        if ($r.Offset + $r.Data.Length -gt $image.Length -or (Get-Hex $image[$r.Offset..($r.Offset + $r.Data.Length - 1)]) -ne (Get-Hex $r.Data)) {
            throw "$($r.Name) is not in the running VBIOS. Restart Windows to apply the registry, then try again. Nothing written."
        }
    }
    if (-not @($records).Count -and (Get-Sha256 $image) -ne $stockImage) {
        throw 'There are no override records, but the running VBIOS is not the stock one. Restart Windows, then try again. Nothing written.'
    }
}

# The new image and the complete new set of records for a row 16 value. Records for other offsets are kept.
function Get-Plan([byte[]]$image, $records, [long]$mw) {
    $ours = @{ $ratedAt = 4; $maxAt = 4; $checksumAt = 1 }
    $seen = @{}
    foreach ($r in $records) {
        foreach ($at in $ours.Keys) {
            if ($r.Offset -lt $at + $ours[$at] -and $at -lt $r.Offset + $r.Data.Length) {
                if ($r.Offset -ne $at -or $r.Data.Length -ne $ours[$at] -or $seen[$at]) { throw "$($r.Name) overlaps row 16 or the checksum in an unexpected way. Nothing written." }
                $seen[$at] = $true
            }
        }
    }
    $new = [byte[]]$image.Clone()
    [BitConverter]::GetBytes([uint32]$mw).CopyTo($new, $ratedAt); [BitConverter]::GetBytes([uint32]$mw).CopyTo($new, $maxAt)
    $new[$checksumAt] = 0
    $new[$checksumAt] = [byte]((256 - (Get-ImageSum $new)) % 256)
    $isStock = (Get-Sha256 $new) -eq $stockImage

    # Which of our three offsets need a record: none for the stock image; no row records for the stock row value.
    $wanted = [ordered]@{}
    if (-not $isStock) {
        if ($mw -ne $stockMw) { $wanted["$ratedAt"] = [byte[]]$new[$ratedAt..($ratedAt + 3)]; $wanted["$maxAt"] = [byte[]]$new[$maxAt..($maxAt + 3)] }
        $wanted["$checksumAt"] = [byte[]]@($new[$checksumAt])
    }
    $list = New-Object Collections.Generic.List[object]
    $placed = @{}
    foreach ($r in $records) {
        if (-not $ours.ContainsKey($r.Offset)) { $list.Add($r.Bytes) }
        elseif ($wanted.Contains("$($r.Offset)")) { $list.Add((New-Record $r.Offset $wanted["$($r.Offset)"])); $placed["$($r.Offset)"] = $true }
    }
    foreach ($key in $wanted.Keys) { if (-not $placed[$key]) { $list.Add((New-Record ([int]$key) $wanted[$key])) } }
    # Names stay consecutive from romOverride00.
    $result = [ordered]@{}
    for ($i = 0; $i -lt $list.Count; $i++) { $result['romOverride{0:X2}' -f $i] = [byte[]]$list[$i] }
    [pscustomobject]@{ Image = $new; Hash = (Get-Sha256 $new); Records = $result }
}

$class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$keys = @(Get-ChildItem $class -ErrorAction SilentlyContinue | Where-Object PSChildName -match '^\d{4}$' |
        Where-Object { (Get-ItemProperty $_.PSPath).MatchingDeviceId -match 'ven_10de&dev_2507' })
if (-not (Get-PnpDevice -Class Display -PresentOnly | Where-Object InstanceId -like 'PCI\VEN_10DE&DEV_2507&SUBSYS_35533842*')) {
    throw 'This tool is only for the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) (10DE:2507, subsystem 3842:3553). Nothing written.'
}
if ($keys.Count -ne 1) { throw "Expected exactly one driver key for the RTX 3050, found $($keys.Count)." }
$key = $keys[0]; $path = $key.PSPath

function Get-OverrideRecords {
    $item = Get-Item $path
    if ($item.GetValueNames() -contains 'vbios') { throw 'The driver key holds a complete VBIOS override ("vbios"). This script does not handle that. Nothing written.' }
    @($item.GetValueNames() | Where-Object { $_ -match '^romOverride[0-9A-Fa-f]{2}$' } | Sort-Object |
            ForEach-Object { ConvertFrom-Record $_ ([byte[]]$item.GetValue($_)) })
}

# The running VBIOS image, or nothing if it cannot be read. Runs in a child process because the GPU may just have been
# restarted.
function Get-RunningImage {
    $code = @'
$ProgressPreference = 'SilentlyContinue'
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Rom {
  [DllImport("nvapi64.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int Init();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int En([Out] IntPtr[] h, out int n);
  [StructLayout(LayoutKind.Sequential)] public struct Img { public uint version; public uint size; public IntPtr buffer; }
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int Get(IntPtr h, ref Img i);
  static T F<T>(uint id) { return (T)(object)Marshal.GetDelegateForFunctionPointer(nvapi_QueryInterface(id), typeof(T)); }
  public static string Read() {
    if (F<Init>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
    IntPtr[] h = new IntPtr[64]; int n; F<En>(0xE5AC921F)(h, out n);
    Img i = new Img(); i.version = 0x00020010; i.size = 0xFA000; i.buffer = Marshal.AllocHGlobal(0xFA000);
    if (F<Get>(0xFC13EE11)(h[0], ref i) != 0) throw new Exception("VBIOS read failed");
    byte[] b = new byte[i.size]; Marshal.Copy(i.buffer, b, 0, b.Length);
    return Convert.ToBase64String(b);
  }
}
"@
[Console]::Out.WriteLine([Rom]::Read())
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    # A failed read must return nothing, not stop the script: the revert below depends on it. Windows PowerShell turns
    # the child's redirected error output into a terminating error under 'Stop'.
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -OutputFormat Text -EncodedCommand $encoded 2>$null | Select-Object -Last 1
    if ("$out".Length -lt 1000) { return }
    , [Convert]::FromBase64String("$out")
}
function Restart-Gpu {
    $device = @(Get-PnpDevice -Class Display -PresentOnly | Where-Object InstanceId -like 'PCI\VEN_10DE&DEV_2507*')
    if ($device.Count -ne 1) { throw "Expected one RTX 3050 display device, found $($device.Count)." }
    Write-Host 'Restarting the GPU (the screen may blank)...' -ForegroundColor Yellow
    & pnputil.exe /restart-device $device[0].InstanceId | Out-Host
    Start-Sleep -Seconds $SettleSeconds
}
# Replaces all override records with the given name = bytes set.
function Set-Registry($wanted) {
    $present = @((Get-Item $path).GetValueNames() | Where-Object { $_ -match '^romOverride[0-9A-Fa-f]{2}$' })
    foreach ($n in $present) { if (-not $wanted.Contains($n)) { Remove-ItemProperty $path -Name $n } }
    foreach ($n in $wanted.Keys) { New-ItemProperty $path -Name $n -PropertyType Binary -Value ([byte[]]$wanted[$n]) -Force | Out-Null }
    $now = @(Get-OverrideRecords)
    if ($now.Count -ne $wanted.Count -or @($now | Where-Object { (Get-Hex $_.Bytes) -ne (Get-Hex $wanted[$_.Name]) }).Count) { throw 'Registry read-back does not match.' }
}
function Get-RowValue($image) { if ($image) { [long][BitConverter]::ToUInt32($image, $ratedAt) } }

$records = @(Get-OverrideRecords)
$image = Get-RunningImage
$row = $records | Where-Object Offset -eq $ratedAt | Select-Object -First 1
$registry = if ($row) { [long][BitConverter]::ToUInt32($row.Data, 0) } else { $stockMw }
Write-Host "override records   : $($records.Count)"
Write-Host "row 16 in registry : $(Format-Watts $registry)"
Write-Host "row 16 running     : $(Format-Watts (Get-RowValue $image))"
if (-not $PSBoundParameters.ContainsKey('Watts')) { return }

if (-not ($Watts -ge 0 -and $Watts -le 4294967)) { throw 'The VBIOS field holds at most 4294967 W.' }
$target = [long][math]::Round($Watts * 1000)
if ($target -lt 33000) { throw 'Use at least 33 W (row 17 is 32.5 W and row 16 should stay above it).' }
if (-not $image) { throw 'The running VBIOS could not be read. If the GPU is lost, restart Windows. Nothing written.' }
Test-State $image $records
$plan = Get-Plan $image $records $target
Write-Host "target             : $(Format-Watts $target)"
Write-Host "records after the change ($($plan.Records.Count)):"
foreach ($n in $plan.Records.Keys) { Write-Host "  $n = $(Get-Hex $plan.Records[$n])" }
if (-not $plan.Records.Count) { Write-Host '  none: stock VBIOS' }
if ($DryRun) { Write-Host 'Dry run: nothing written.'; return }

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')) { throw 'Run this from an administrator PowerShell.' }
$before = Get-Sha256 $image
if ($plan.Hash -eq $before) { Write-Host 'Already set and running.'; return }
$load = Get-Process furmark -ErrorAction SilentlyContinue
if ($load) { throw 'Close FurMark first.' }
if ($target -gt $stockMw) {
    Write-Host 'This RAISES a hardware limit that may protect the core regulator.' -ForegroundColor Yellow
    if ((Read-Host "Type YES to set row 16 to $(Format-Watts $target)") -cne 'YES') { Write-Host 'Nothing changed.'; return }
}
$backupDir = Join-Path $PSScriptRoot 'vbios\backups'
New-Item -ItemType Directory -Force $backupDir | Out-Null
$backup = Join-Path $backupDir ('driverkey_{0:yyyyMMdd-HHmmss}_row16_{1}.reg' -f (Get-Date), (Get-RowValue $image))
& reg.exe export ($key.Name -replace '^HKEY_LOCAL_MACHINE', 'HKLM') $backup /y | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not back up the driver key. Nothing written.' }
$previous = [ordered]@{}; foreach ($r in $records) { $previous[$r.Name] = $r.Bytes }

Set-Registry $plan.Records
Restart-Gpu
$now = Get-RunningImage
for ($i = 0; $i -lt 5 -and -not ($now -and (Get-Sha256 $now) -eq $plan.Hash); $i++) { Start-Sleep -Seconds 5; $now = Get-RunningImage }
if (-not ($now -and (Get-Sha256 $now) -eq $plan.Hash)) {
    Write-Host "The running VBIOS is not the expected one (row 16: $(Format-Watts (Get-RowValue $now))). Restoring the previous records." -ForegroundColor Red
    Set-Registry $previous
    Restart-Gpu
    $now = Get-RunningImage
    if ($now -and (Get-Sha256 $now) -eq $before) { Write-Host 'Previous state restored and running.' }
    else { Write-Host 'Previous records restored in the registry, but not verified as running. Restart Windows.' -ForegroundColor Red }
    exit 1
}
Write-Host "Done: row 16 is $(Format-Watts (Get-RowValue $now)). Now load your settings in mVolt+." -ForegroundColor Green
Write-Host "Backup of the previous key: $backup"
