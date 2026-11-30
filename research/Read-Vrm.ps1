# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  Reads uP9512R voltage controller registers through the GPU's I2C interface. Register reads only.
.DESCRIPTION
  Talks to one I2C address (default 0x25). It first looks on ports 0-7 for the controller's ID (register 0x28 = 0x2B,
  0x27 = 0x00, datasheet uP9512R-DS-F0000) and reads nothing else unless that matches. It contains no I2C write call:
  the only byte sent to the device is the register address of each read. Never write register 0x39 (SMBus lock).
.EXAMPLE
  .\Read-Vrm.ps1                      # find the controller and dump its registers once
  .\Read-Vrm.ps1 -Watch -Seconds 30   # poll fault flags and current, report what was seen
#>
[CmdletBinding()]
param(
    [ValidateRange(8, 119)][int]$Address = 0x25,    # 7-bit
    [ValidateRange(-1, 7)][int]$Port = -1,          # -1 = try ports 0-7
    [switch]$Watch,
    [int]$Seconds = 30,
    [ValidateRange(20, 5000)][int]$IntervalMs = 100
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Assert-Card.ps1')

if (-not ('VrmI2c' -as [type])) {
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class VrmI2c {
  [DllImport("nvapi64.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn([Out] IntPtr[] h, out int n);
  [StructLayout(LayoutKind.Sequential)] struct Info {   // NV_I2C_INFO_V3
    public uint version; public uint displayMask; public byte isDdcPort; public byte devAddress;
    public IntPtr regAddress; public uint regAddrSize; public IntPtr data; public uint size;
    public uint speed; public int speedKhz; public byte portId; public uint isPortIdSet;
  }
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int ReadFn(IntPtr h, ref Info info);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int ReadExFn(IntPtr h, ref Info info, ref uint extra);

  static IntPtr gpu, regBuf, dataBuf;
  static ReadFn read; static ReadExFn readEx;

  static T Fn<T>(uint id) where T : class {
    IntPtr p = nvapi_QueryInterface(id);
    if (p == IntPtr.Zero) return null;
    return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
  }
  public static void Init() {
    if (Fn<InitFn>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
    IntPtr[] all = new IntPtr[64]; int n;
    if (Fn<EnumFn>(0xE5AC921F)(all, out n) != 0 || n == 0) throw new Exception("No NVIDIA GPU found");
    gpu = all[0];
    read = Fn<ReadFn>(0x2FDE12C5);       // NvAPI_I2CRead
    readEx = Fn<ReadExFn>(0x4D7B0709);   // NvAPI_I2CReadEx (undocumented)
    regBuf = Marshal.AllocHGlobal(1); dataBuf = Marshal.AllocHGlobal(1);
  }
  // Reads one byte. Returns the value, or the (negative) NvAPI status.
  public static int Read(bool extended, int port, int address7, int register) {
    Marshal.WriteByte(regBuf, (byte)register); Marshal.WriteByte(dataBuf, 0);
    Info i = new Info();
    i.version = (uint)(Marshal.SizeOf(typeof(Info)) | (3 << 16));
    i.devAddress = (byte)(address7 << 1);
    i.regAddress = regBuf; i.regAddrSize = 1; i.data = dataBuf; i.size = 1;
    i.speed = 0xFFFF; i.speedKhz = 4;    // 100 kHz
    i.portId = (byte)port; i.isPortIdSet = 1;
    int status; uint extra = 0;
    if (extended) { if (readEx == null) return -3; status = readEx(gpu, ref i, ref extra); }
    else { if (read == null) return -3; status = read(gpu, ref i); }
    if (status != 0) return status < 0 ? status : -1000 - status;
    return Marshal.ReadByte(dataBuf);
  }
}
'@
}
[VrmI2c]::Init()

$ports = if ($Port -ge 0) { @($Port) } else { 0..7 }
$found = $null
foreach ($extended in $false, $true) {
    foreach ($p in $ports) {
        $device = [VrmI2c]::Read($extended, $p, $Address, 0x28)
        $call = if ($extended) { 'I2CReadEx' } else { 'I2CRead' }
        $shown = if ($device -ge 0) { '0x{0:X2}' -f $device } else { "status $device" }
        Write-Host "$call port ${p}: register 0x28 -> $shown"
        if ($device -eq 0x2B -and [VrmI2c]::Read($extended, $p, $Address, 0x27) -eq 0) { $found = @{ Extended = $extended; Port = $p }; break }
    }
    if ($found) { break }
}
if (-not $found) { Write-Warning ('No uP9512R ID at address 0x{0:X2}. Nothing else was read.' -f $Address); exit 1 }
Write-Host ('uP9512R found: address 0x{0:X2}, port {1}' -f $Address, $found.Port)

function Read-Register($register) { [VrmI2c]::Read($found.Extended, $found.Port, $Address, $register) }
function Get-Faults($value) {
    $names = @{ 7 = 'OTP'; 6 = 'TotalOCP'; 5 = 'ChannelOCL'; 4 = 'OVP'; 3 = 'UVP' }
    ($names.Keys | Sort-Object -Descending | Where-Object { $value -band (1 -shl $_) } | ForEach-Object { $names[$_] }) -join '+'
}

if (-not $Watch) {
    $registers = [ordered]@{
        0x20 = 'channel OCL gain, phases 4/3'; 0x21 = 'channel OCL gain, phases 2/1'; 0x22 = 'channel OCL threshold (x10 mV)'
        0x23 = 'total OCP ratio'; 0x24 = 'OCP delay / UV / OV'; 0x2A = 'misc2 (offset, auto phase)'; 0x2C = 'IOUT (IMON, x10 mV)'
        0x2D = 'VOUT (x10 mV)'; 0x33 = 'OTP control and more'; 0x35 = 'per-phase OCL flags'; 0x38 = 'AC load line / OCL min / average rate'
        0x39 = 'SMBus lock state'; 0x3B = 'fault flags and active phases'; 0x3C = 'protection enables'; 0x3D = 'IOUT average (x10 mV)'
    }
    # Decode the value shown in the dump: reading 0x3B a second time can return something else.
    $f = -1
    foreach ($register in $registers.Keys) {
        $v = Read-Register $register
        if ($register -eq 0x3B) { $f = $v }
        $text = if ($v -ge 0) { '0x{0:X2}  {1,3}' -f $v, $v } else { "status $v" }
        Write-Host ('  reg 0x{0:X2}  {1,-12} {2}' -f $register, $text, $registers[[object]$register])
    }
    if ($f -ge 0) { Write-Host ('  faults: {0}; active phases: {1}' -f $(if ($f -band 0xF8) { Get-Faults $f } else { 'none' }), (($f -band 7) + 1)) }
    return
}

$clock = [Diagnostics.Stopwatch]::StartNew()
$samples = 0; $errors = 0; $faultSeen = 0; $faultSamples = 0; $phaseSeen = 0; $phaseSamples = 0; $iMax = 0; $vMin = 255; $vMax = 0; $shownAt = -1
while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
    $f = Read-Register 0x3B; $ph = Read-Register 0x35; $i = Read-Register 0x2C; $v = Read-Register 0x2D
    if ($f -lt 0 -or $ph -lt 0 -or $i -lt 0 -or $v -lt 0) { $errors++ }
    else {
        $samples++
        $faultSeen = $faultSeen -bor ($f -band 0xF8); if ($f -band 0xF8) { $faultSamples++ }
        $phaseSeen = $phaseSeen -bor $ph; if ($ph) { $phaseSamples++ }
        if ($i -gt $iMax) { $iMax = $i }; if ($v -lt $vMin) { $vMin = $v }; if ($v -gt $vMax) { $vMax = $v }
        if ([int]$clock.Elapsed.TotalSeconds -ne $shownAt) {
            $shownAt = [int]$clock.Elapsed.TotalSeconds
            Write-Host ('{0,3}s  3B=0x{1:X2} {2,-18} 35=0x{3:X2}  IOUT {4,3}  VOUT {5:N2} V' -f $shownAt, $f, (Get-Faults $f), $ph, $i, ($v / 100))
        }
    }
    Start-Sleep -Milliseconds $IntervalMs
}
Write-Host ''
Write-Host "$samples good samples, $errors with read errors"
Write-Host ('fault flags seen: {0} (in {1} samples)' -f $(if ($faultSeen) { Get-Faults $faultSeen } else { 'none' }), $faultSamples)
Write-Host ('per-phase OCL bits seen: 0x{0:X2} (in {1} samples)' -f $phaseSeen, $phaseSamples)
Write-Host ('IOUT peak {0} (x10 mV on IMON); VOUT {1:N2} to {2:N2} V' -f $iMax, ($vMin / 100), ($vMax / 100))
