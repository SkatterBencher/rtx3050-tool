# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  For the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) only.
  Sets VBIOS power row 16 to a chosen wattage on top of mVolt's BIOS override, restarts the GPU and verifies it.
.DESCRIPTION
  Row 16 (stock 37.5 W, sense channel 18) is a hardware threshold that causes the clock slowdown on this card. It may
  protect the core regulator: RAISING IT REMOVES MARGIN. Go up in small steps and watch current and temperatures.
  There is no upper cap: any value that fits the 32-bit milliwatt field is accepted (the VBIOS uses 5001 W in other
  rows that appear to be switched off). Values above 37.5 W ask for confirmation.
  Writes romOverride0C (checksum), 0D and 0E (row 16 rated and maximum) in the GPU's driver key; 37.5 removes them.
  Nothing is flashed. The value persists across reboots until you set 37.5. After the GPU restart, load your settings
  in mVolt+. Works only on the override read on 30 Nov 2026 (VBIOS 94.06.37.00.ed).

  If the GPU or display does not come back: Safe Mode, then double-click row16_revert.reg (next to this script).
.EXAMPLE
  .\Set-Row16.ps1                      # show the current value
.EXAMPLE
  .\Set-Row16.ps1 -Watts 40            # set 40 W, restart the GPU, verify
.EXAMPLE
  .\Set-Row16.ps1 -Watts 37.5          # back to the original override
.EXAMPLE
  .\Set-Row16.ps1 -Watts 40 -DryRun    # show the bytes, write nothing
#>
[CmdletBinding()]
param(
    [double]$Watts,                                    # omit to show the current state
    [switch]$DryRun,
    [int]$SettleSeconds = 15
)
$ErrorActionPreference = 'Stop'
$originalImage = '36FA8CFE15DF8EFDC5F1DD5B0A492407CB78B26B9CAF4CCF217C42AC4ECDB24D'
$stockMw = 37500; $stockChecksum = 0x63
$ratedAt = 0x8814B; $maxAt = 0x8814F; $checksumAt = 0x8A1FF      # offsets in the VBIOS image
$version = [byte[]](0x94, 0x06, 0x37, 0x00, 0xED)
# The 12 mVolt records this script never touches (offset, length, data).
$untouched = [ordered]@{
    romOverride00 = '04 55 08 00 04 10 67 9c 49'; romOverride01 = '08 55 08 00 04 10 67 9c 49'
    romOverride02 = '0c 55 08 00 04 10 67 9c 49'; romOverride03 = '1c 55 08 00 04 00 b1 9e 49'
    romOverride04 = '20 55 08 00 04 00 b1 9e 49'; romOverride05 = '24 55 08 00 04 00 b1 9e 49'
    romOverride06 = '4c 55 08 00 04 00 b1 9e 49'; romOverride07 = '50 55 08 00 04 00 b1 9e 49'
    romOverride08 = '54 55 08 00 04 00 b1 9e 49'; romOverride09 = '6d 7d 08 00 04 e0 93 04 00'
    romOverride0A = '76 80 08 00 04 e0 93 04 00'; romOverride0B = '7a 80 08 00 04 e0 93 04 00'
}

function Get-Hex($bytes) { ($bytes | ForEach-Object { $_.ToString('x2') }) -join ' ' }
function New-Record([int]$offset, [byte[]]$data) {
    [byte[]]($version + [BitConverter]::GetBytes([uint32]$offset) + [byte]$data.Length + $data)
}
# The three records for a row 16 value. The image checksum is additive, so it follows from the change in the 8 bytes.
function Get-Records([long]$mw) {
    $new = [BitConverter]::GetBytes([uint32]$mw); $old = [BitConverter]::GetBytes([uint32]$stockMw)
    $delta = 2 * (($new | Measure-Object -Sum).Sum - ($old | Measure-Object -Sum).Sum)
    $checksum = [byte]((($stockChecksum - $delta) % 256 + 256) % 256)
    $records = [ordered]@{ romOverride0C = New-Record $checksumAt ([byte[]]@($checksum)) }
    if ($mw -ne $stockMw) { $records.romOverride0D = New-Record $ratedAt $new; $records.romOverride0E = New-Record $maxAt $new }
    $records
}

$class = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$keys = @(Get-ChildItem $class -ErrorAction SilentlyContinue | Where-Object PSChildName -match '^\d{4}$' |
        Where-Object { (Get-ItemProperty $_.PSPath).MatchingDeviceId -match 'ven_10de&dev_2507' })
if (-not (Get-PnpDevice -Class Display -PresentOnly | Where-Object InstanceId -like 'PCI\VEN_10DE&DEV_2507&SUBSYS_35533842*')) {
    throw 'This tool is only for the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) (10DE:2507, subsystem 3842:3553). Nothing written.'
}
if ($keys.Count -ne 1) { throw "Expected exactly one driver key for the RTX 3050, found $($keys.Count)." }
$key = $keys[0]; $path = $key.PSPath

# The row 16 value the registry holds, in mW. Throws if the override is not in a state this script understands.
function Get-RegistryValue {
    $item = Get-Item $path
    $names = @($item.GetValueNames() | Where-Object { $_ -match '^romOverride[0-9A-Fa-f]{2}$' -or $_ -eq 'vbios' })
    foreach ($n in $untouched.Keys) {
        if ($names -notcontains $n -or (Get-Hex $item.GetValue($n)) -ne ((Get-Hex $version) + ' ' + $untouched[$n])) { throw "$n differs from the recorded override (changed by mVolt or another tool). Nothing written." }
    }
    $mw = $stockMw
    if ($names -contains 'romOverride0D') {
        $d = $item.GetValue('romOverride0D')
        if ($d.Length -ne 14) { throw 'romOverride0D has an unexpected format. Nothing written.' }
        $mw = [long][BitConverter]::ToUInt32($d, 10)
    }
    $expected = Get-Records $mw
    if ($names.Count -ne $untouched.Count + $expected.Count) { throw "Unexpected override records: $($names -join ', '). Nothing written." }
    foreach ($n in $expected.Keys) { if ($names -notcontains $n -or (Get-Hex $item.GetValue($n)) -ne (Get-Hex $expected[$n])) { throw "$n is not consistent with a row 16 value of $mw mW. Nothing written." } }
    $mw
}

# The row 16 value of the running image, in mW. Runs in a child process because the GPU may just have been restarted.
function Get-RunningValue {
    $code = @'
$ProgressPreference = 'SilentlyContinue'
Add-Type @"
using System; using System.Runtime.InteropServices; using System.Security.Cryptography;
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
    uint rated = BitConverter.ToUInt32(b, 0x8814B), max = BitConverter.ToUInt32(b, 0x8814F);
    // Put the stock bytes back: the rest of the image must then be the original one.
    BitConverter.GetBytes(37500u).CopyTo(b, 0x8814B); BitConverter.GetBytes(37500u).CopyTo(b, 0x8814F); b[0x8A1FF] = 0x63;
    return rated + " " + max + " " + BitConverter.ToString(SHA256.Create().ComputeHash(b)).Replace("-", "");
  }
}
"@
[Rom]::Read()
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    # A failed read must return nothing, not stop the script: the revert below depends on it. Windows PowerShell turns
    # the child's redirected error output into a terminating error under 'Stop'.
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -OutputFormat Text -EncodedCommand $encoded 2>$null | Select-Object -Last 1
    $parts = "$out" -split ' '
    if ($parts.Count -ne 3) { return $null }
    if ($parts[2] -ne $originalImage -or $parts[0] -ne $parts[1]) { return $null }
    [long]$parts[0]
}
function Restart-Gpu {
    $device = @(Get-PnpDevice -Class Display -PresentOnly | Where-Object InstanceId -like 'PCI\VEN_10DE&DEV_2507*')
    if ($device.Count -ne 1) { throw "Expected one RTX 3050 display device, found $($device.Count)." }
    Write-Host 'Restarting the GPU (the screen may blank)...' -ForegroundColor Yellow
    & pnputil.exe /restart-device $device[0].InstanceId | Out-Host
    Start-Sleep -Seconds $SettleSeconds
}
function Set-Registry([long]$mw) {
    $records = Get-Records $mw
    if ($mw -eq $stockMw) { foreach ($n in 'romOverride0D', 'romOverride0E') { Remove-ItemProperty $path -Name $n -ErrorAction SilentlyContinue } }
    # Row records first, checksum last.
    foreach ($n in @($records.Keys | Sort-Object -Descending)) { New-ItemProperty $path -Name $n -PropertyType Binary -Value $records[$n] -Force | Out-Null }
    if ((Get-RegistryValue) -ne $mw) { throw 'Registry read-back does not match.' }
}
function Format-Watts($mw) { if ($null -eq $mw) { 'unknown' } else { '{0} W' -f ($mw / 1000) } }

$registry = Get-RegistryValue
$running = Get-RunningValue
Write-Host "row 16 in registry : $(Format-Watts $registry)"
Write-Host "row 16 running     : $(Format-Watts $running)"
if (-not $PSBoundParameters.ContainsKey('Watts')) { return }

if (-not ($Watts -ge 0 -and $Watts -le 4294967)) { throw 'The VBIOS field holds at most 4294967 W.' }
$target = [long][math]::Round($Watts * 1000)
if ($target -lt 33000) { throw 'Use at least 33 W (row 17 is 32.5 W and row 16 should stay above it).' }
Write-Host "target             : $(Format-Watts $target)"
(Get-Records $target).GetEnumerator() | ForEach-Object { Write-Host "  $($_.Key) = $(Get-Hex $_.Value)" }
if ($target -eq $stockMw) { Write-Host '  romOverride0D and 0E are removed' }
if ($DryRun) { Write-Host 'Dry run: nothing written.'; return }

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')) { throw 'Run this from an administrator PowerShell.' }
if ($target -eq $registry -and $target -eq $running) { Write-Host 'Already set and running.'; return }
if ($null -eq $running) { throw 'The running image could not be read or is not the expected one. Nothing written.' }
$load = Get-Process furmark -ErrorAction SilentlyContinue
if ($load) { throw 'Close FurMark first.' }
if ($target -gt $stockMw) {
    Write-Host 'This RAISES a hardware limit that may protect the core regulator.' -ForegroundColor Yellow
    if ((Read-Host "Type YES to set row 16 to $(Format-Watts $target)") -cne 'YES') { Write-Host 'Nothing changed.'; return }
}
$backupDir = Join-Path $PSScriptRoot 'vbios\backups'
New-Item -ItemType Directory -Force $backupDir | Out-Null
$backup = Join-Path $backupDir ('driverkey_{0:yyyyMMdd-HHmmss}_row16_{1}.reg' -f (Get-Date), $registry)
& reg.exe export ($key.Name -replace '^HKEY_LOCAL_MACHINE', 'HKLM') $backup /y | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not back up the driver key. Nothing written.' }

Set-Registry $target
Restart-Gpu
$now = Get-RunningValue
for ($i = 0; $i -lt 5 -and $now -ne $target; $i++) { Start-Sleep -Seconds 5; $now = Get-RunningValue }
if ($now -ne $target) {
    Write-Host "The running image shows $(Format-Watts $now), not $(Format-Watts $target). Going back to 37.5 W." -ForegroundColor Red
    Set-Registry $stockMw
    Restart-Gpu
    Write-Host "row 16 running     : $(Format-Watts (Get-RunningValue))   (if this is not 37.5 W, restart Windows)"
    exit 1
}
Write-Host "Done: row 16 is $(Format-Watts $now). Now load your settings in mVolt+." -ForegroundColor Green
Write-Host "Backup of the previous key: $backup"
