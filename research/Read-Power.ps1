# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  Reads the driver's per-channel power monitor (watts, amps, volts). Read-only.
.DESCRIPTION
  NvAPI PowerMonitorGetInfo (0xC12EB19E, v3, 3240 bytes) and PowerMonitorGetStatus (0xF40238EF, v1, 1436 bytes).
  Layouts from pynvraw (nvapi_api.py), also used by mihir-s-05/hwmon (NvidiaRailsWorker.cs). Private interface.
  Values are the driver's readings: on a shunt-modded card, channels behind a modded shunt read about half.
.EXAMPLE
  .\Read-Power.ps1                                  # one reading of every channel
.EXAMPLE
  .\Read-Power.ps1 -Seconds 4 -Label throttle_1     # sample, then save median / min / max per channel
#>
[CmdletBinding()]
param(
    [ValidateRange(0, 600)][int]$Seconds = 0,
    [ValidateRange(0, 1000)][int]$IntervalMs = 20,
    [string]$Label = 'power',
    [string]$OutDir
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Assert-Card.ps1')
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'logs\power' }

if (-not ('PowerReadV1' -as [type])) {
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class PowerReadV1 {
  [DllImport("nvapi64.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn([Out] IntPtr[] h, out int n);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int BufFn(IntPtr h, byte[] b);
  [DllImport("nvml.dll")] static extern int nvmlInit_v2();
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr d);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerUsage(IntPtr d, out uint mw);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetCurrentClocksThrottleReasons(IntPtr d, out ulong r);
  static IntPtr gpu, dev; static BufFn info, status, clocks;
  static T Fn<T>(uint id) where T : class {
    IntPtr p = nvapi_QueryInterface(id);
    if (p == IntPtr.Zero) return null;
    return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
  }
  public static void Init() {
    if (Fn<InitFn>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
    IntPtr[] all = new IntPtr[64]; int n;
    if (Fn<EnumFn>(0xE5AC921F)(all, out n) != 0 || n == 0) throw new Exception("No NVIDIA GPU found");
    gpu = all[0]; info = Fn<BufFn>(0xC12EB19E); status = Fn<BufFn>(0xF40238EF); clocks = Fn<BufFn>(0x1BD69F49);
    if (info == null || status == null) throw new Exception("This driver lacks the power monitor calls.");
    if (nvmlInit_v2() != 0 || nvmlDeviceGetHandleByIndex_v2(0, out dev) != 0) throw new Exception("NVML init failed");
  }
  public static int InfoStatus, StatusStatus;
  public static byte[] Info() {
    byte[] b = new byte[3240]; BitConverter.GetBytes(0x00030CA8u).CopyTo(b, 0);
    InfoStatus = info(gpu, b); return b;
  }
  public static byte[] Status(uint mask) {
    byte[] b = new byte[1436]; BitConverter.GetBytes(0x0001059Cu).CopyTo(b, 0); BitConverter.GetBytes(mask).CopyTo(b, 4);
    StatusStatus = status(gpu, b); return b;
  }
  // total power W (NVML), HW thermal (0/1), set MHz, effective MHz
  public static double[] State() {
    double[] r = new double[4]; uint mw; ulong m;
    if (nvmlDeviceGetPowerUsage(dev, out mw) == 0) r[0] = mw / 1000.0;
    if (nvmlDeviceGetCurrentClocksThrottleReasons(dev, out m) == 0) r[1] = (m & 0x40) != 0 ? 1 : 0;
    byte[] c = new byte[1156]; BitConverter.GetBytes((uint)(1156 | (2 << 16))).CopyTo(c, 0);
    if (clocks(gpu, c) == 0) { r[2] = BitConverter.ToUInt32(c, 4) / 1000.0; r[3] = BitConverter.ToUInt32(c, 260) / 1000.0; }
    return r;
  }
}
'@
}

[PowerReadV1]::Init()
$info = [PowerReadV1]::Info()
if ([PowerReadV1]::InfoStatus -ne 0) { Write-Warning "PowerMonitorGetInfo returned NvAPI status $([PowerReadV1]::InfoStatus)."; exit 1 }
if (-not $info[4]) { Write-Warning 'The driver reports the power monitor as unsupported.'; exit 1 }
$mask = [BitConverter]::ToUInt32($info, 16)
$channels = @(0..31 | Where-Object { $mask -band ([uint32]1 -shl $_) } | ForEach-Object {
        $at = 40 + 60 * $_
        [pscustomobject]@{ Channel = $_; Type = [BitConverter]::ToUInt32($info, $at + 12); Rail = [BitConverter]::ToUInt32($info, $at + 16); LimitRaw = [BitConverter]::ToUInt32($info, $at + 8) }
    })
Write-Host ('channel mask 0x{0:X8}, total-power channel mask 0x{1:X8}' -f $mask, [BitConverter]::ToUInt32($info, 24))

function Get-Sample {
    $s = [PowerReadV1]::Status($mask)
    if ([PowerReadV1]::StatusStatus -ne 0) { throw "PowerMonitorGetStatus returned NvAPI status $([PowerReadV1]::StatusStatus)." }
    foreach ($c in $channels) {
        $at = 28 + 44 * $c.Channel
        [pscustomobject]@{ Channel = $c.Channel; W = [BitConverter]::ToUInt32($s, $at) / 1000.0; MinW = [BitConverter]::ToUInt32($s, $at + 4) / 1000.0
            MaxW = [BitConverter]::ToUInt32($s, $at + 8) / 1000.0; A = [BitConverter]::ToUInt32($s, $at + 12) / 1000.0; V = [BitConverter]::ToUInt32($s, $at + 16) / 1000000.0 }
    }
}

if ($Seconds -eq 0) {
    $state = [PowerReadV1]::State()
    $sample = @(Get-Sample)
    Write-Host ('NVML total power {0:N2} W' -f $state[0])
    $sample | ForEach-Object { $c = $channels | Where-Object Channel -eq $_.Channel
        [pscustomobject]@{ Ch = $_.Channel; Type = $c.Type; Rail = $c.Rail; W = $_.W; MinW = $_.MinW; MaxW = $_.MaxW; A = $_.A; V = $_.V } } | Format-Table -AutoSize | Out-Host
    return
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$file = Join-Path $OutDir ('{0}.csv' -f ($Label -replace '[^\w.-]', '_'))
$all = New-Object System.Collections.Generic.List[object]
$states = New-Object System.Collections.Generic.List[object]
$clock = [Diagnostics.Stopwatch]::StartNew()
while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
    $state = [PowerReadV1]::State()
    $states.Add($state)
    foreach ($row in Get-Sample) { $row | Add-Member NoteProperty T ([math]::Round($clock.Elapsed.TotalMilliseconds)); $all.Add($row) }
    if ($IntervalMs) { Start-Sleep -Milliseconds $IntervalMs }
}
$all | Export-Csv ($file -replace '\.csv$', '_samples.csv') -NoTypeInformation
function Get-Median($v) { $s = @($v | Sort-Object); [math]::Round($s[[int][math]::Floor($s.Count / 2)], 3) }
$summary = foreach ($c in $channels) {
    $rows = @($all | Where-Object Channel -eq $c.Channel)
    [pscustomobject]@{ channel = $c.Channel; type = $c.Type; rail = $c.Rail
        W_median = Get-Median $rows.W; W_max = ($rows.W | Measure-Object -Maximum).Maximum; W_peakfield = ($rows.MaxW | Measure-Object -Maximum).Maximum
        A_median = Get-Median $rows.A; A_max = ($rows.A | Measure-Object -Maximum).Maximum; V_median = Get-Median $rows.V
        V_min = ($rows.V | Measure-Object -Minimum).Minimum }
}
$summary | Export-Csv $file -NoTypeInformation
$line = 'samples {0}; NVML power median {1} W; HW thermal {2:N0}%; set {3} MHz; effective {4} MHz' -f $states.Count,
    (Get-Median ($states | ForEach-Object { $_[0] })), (100 * ($states | ForEach-Object { $_[1] } | Measure-Object -Average).Average),
    (Get-Median ($states | ForEach-Object { $_[2] })), (Get-Median ($states | ForEach-Object { $_[3] }))
$line | Set-Content ($file -replace '\.csv$', '.txt')
Write-Host $line
$summary | Format-Table -AutoSize | Out-Host
