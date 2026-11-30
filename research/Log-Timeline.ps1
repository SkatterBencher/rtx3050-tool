# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  Logs clocks, limiter flags, temperatures and uP9512R registers on one timeline, with an optional FurMark matrix.
.DESCRIPTION
  Changes no GPU or controller settings: NvAPI/NVML queries and I2C register reads only (the only byte sent to the
  controller is the register address). With -Resolutions it starts and stops FurMark, which loads the GPU.

  Each run has three phases: pre (no load), load, post (no load).
  Output goes to logs\timeline\<time>_<point>\ :
    NN_<name>.csv          every sample
    NN_<name>_events.csv   only samples where a flag or controller fault register changed
    NN_<name>_settings.txt mVolt status (before and after), driver and controller configuration registers
    summary.csv            one row per run and phase
.EXAMPLE
  .\Log-Timeline.ps1 -Point 1100mV
  Runs the default matrix with FurMark. Run it from the desktop of the GPU machine.
.EXAMPLE
  .\Log-Timeline.ps1 -Point 1100mV -Manual
  One run; start and stop the load yourself when told to.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Point,                    # name of the voltage / clock settings you applied
    [string[]]$Resolutions = @('400x300', '800x600', '1024x768', '1920x1080'),
    [switch]$Manual,
    [switch]$NoRepeat,                                       # do not repeat the first resolution at the end
    [ValidateRange(1, 600)][int]$PreSeconds = 10,
    [ValidateRange(1, 600)][int]$LoadSeconds = 20,
    [ValidateRange(1, 600)][int]$PostSeconds = 10,
    [ValidateRange(0, 600)][int]$SettleSeconds = 5,          # start of the load phase left out of the summary
    [ValidateRange(0, 1000)][int]$IntervalMs = 20,
    [int]$VrmPort = 2,
    [int]$VrmAddress = 0x25,
    [switch]$NoVrm,
    [switch]$LetLoadFinish,                                  # let FurMark end by itself so that it writes its score
    [int]$MaxHotspotC = 0,                                   # stop the load above this hotspot temperature (0 = off)
    [int]$MaxIout = 0,                                       # stop the load above this controller IOUT reading (0 = off)
    [string]$Demo = 'furmark-gl',
    [string]$FurMark = 'C:\Program Files\Geeks3D\FurMark2_x64\furmark.exe',
    [string]$MVolt = "$env:USERPROFILE\Downloads\mVolt+.exe",
    [string]$OutDir
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Assert-Card.ps1')
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'logs\timeline' }

if (-not ('Timeline' -as [type])) {
Add-Type @'
using System;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
public static class Timeline {
  [DllImport("nvapi64.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn([Out] IntPtr[] h, out int n);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int BufFn(IntPtr h, byte[] b);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int WordFn(IntPtr h, out uint v);
  [StructLayout(LayoutKind.Sequential)] struct I2cInfo {   // NV_I2C_INFO_V3
    public uint version; public uint displayMask; public byte isDdcPort; public byte devAddress;
    public IntPtr regAddress; public uint regAddrSize; public IntPtr data; public uint size;
    public uint speed; public int speedKhz; public byte portId; public uint isPortIdSet;
  }
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int I2cReadFn(IntPtr h, ref I2cInfo info, ref uint extra);

  [DllImport("nvml.dll")] static extern int nvmlInit_v2();
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr d);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetCurrentClocksThrottleReasons(IntPtr d, out ulong r);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerUsage(IntPtr d, out uint mw);
  [StructLayout(LayoutKind.Sequential)] struct Util { public uint gpu; public uint mem; }
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetUtilizationRates(IntPtr d, out Util u);

  static IntPtr gpu, dev, regBuf, dataBuf;
  static BufFn clocksFn, voltFn, thermFn;
  static WordFn decreaseFn;
  static I2cReadFn i2cRead;
  static int thermMask;

  // Values of the last sample. -1 or NaN = unavailable.
  public static double Set, Eff, Volt, Power, Vout;
  public static int UtilPct, F3B, F35, Iout;
  public static long Mask, Decrease;

  static T Fn<T>(uint id) where T : class {
    IntPtr p = nvapi_QueryInterface(id);
    if (p == IntPtr.Zero) return null;
    return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
  }
  static byte[] Buf(int size, int version) {
    byte[] b = new byte[size];
    BitConverter.GetBytes((uint)(size | (version << 16))).CopyTo(b, 0);
    return b;
  }

  public static void Init() {
    if (Fn<InitFn>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
    IntPtr[] all = new IntPtr[64]; int n;
    if (Fn<EnumFn>(0xE5AC921F)(all, out n) != 0 || n == 0) throw new Exception("No NVIDIA GPU found");
    gpu = all[0];
    clocksFn = Fn<BufFn>(0x1BD69F49);
    voltFn = Fn<BufFn>(0x465F9BCF);
    decreaseFn = Fn<WordFn>(0x7F7F4600);
    i2cRead = Fn<I2cReadFn>(0x4D7B0709);   // NvAPI_I2CReadEx (undocumented)
    thermFn = Fn<BufFn>(0x65FE3AAD);
    BufFn thermInfo = Fn<BufFn>(0x0BC8163D);
    byte[] info = Buf(2736, 2);
    thermMask = (thermInfo != null && thermInfo(gpu, info) == 0) ? BitConverter.ToInt32(info, 4) : 0;
    if (nvmlInit_v2() != 0 || nvmlDeviceGetHandleByIndex_v2(0, out dev) != 0) throw new Exception("NVML init failed");
    if (regBuf == IntPtr.Zero) { regBuf = Marshal.AllocHGlobal(1); dataBuf = Marshal.AllocHGlobal(1); }
  }

  // Reads one controller register: 0-255, or -1 on error.
  public static int ReadRegister(int port, int address7, int register) {
    if (i2cRead == null) return -1;
    Marshal.WriteByte(regBuf, (byte)register); Marshal.WriteByte(dataBuf, 0);
    I2cInfo i = new I2cInfo();
    i.version = (uint)(Marshal.SizeOf(typeof(I2cInfo)) | (3 << 16));
    i.devAddress = (byte)(address7 << 1);
    i.regAddress = regBuf; i.regAddrSize = 1; i.data = dataBuf; i.size = 1;
    i.speed = 0xFFFF; i.speedKhz = 4;    // 100 kHz
    i.portId = (byte)port; i.isPortIdSet = 1;
    uint extra = 0;
    return i2cRead(gpu, ref i, ref extra) == 0 ? Marshal.ReadByte(dataBuf) : -1;
  }

  public const string Header = "gpc_set_mhz,gpc_eff_mhz,xbar_set_mhz,xbar_eff_mhz,voltage_mv,power_w,util_pct,nvml_mask,perf_decrease," +
    "temp0_c,temp1_c,temp2_c,temp3_c,temp4_c,temp5_c,temp6_c,temp7_c,temp8_c,vrm_3b,vrm_35,vrm_iout,vrm_vout_v,vrm_read_ms";

  static void Add(StringBuilder s, double v) {
    s.Append(double.IsNaN(v) ? "" : v.ToString("0.###", CultureInfo.InvariantCulture)).Append(',');
  }

  public static string Sample(bool vrm, int port, int address7) {
    StringBuilder s = new StringBuilder(220);
    Set = Eff = Volt = Power = Vout = double.NaN; UtilPct = F3B = F35 = Iout = -1; Mask = Decrease = -1;
    double xs = double.NaN, xe = double.NaN;
    byte[] c = Buf(1156, 2);
    if (clocksFn(gpu, c) == 0) {
      Set = BitConverter.ToUInt32(c, 4) / 1000.0; Eff = BitConverter.ToUInt32(c, 260) / 1000.0;
      xs = BitConverter.ToUInt32(c, 12) / 1000.0; xe = BitConverter.ToUInt32(c, 288) / 1000.0;
    }
    byte[] v = Buf(76, 1);
    if (voltFn(gpu, v) == 0) Volt = BitConverter.ToUInt32(v, 40) / 1000.0;
    uint x; if (nvmlDeviceGetPowerUsage(dev, out x) == 0) Power = x / 1000.0;
    Util u; if (nvmlDeviceGetUtilizationRates(dev, out u) == 0) UtilPct = (int)u.gpu;
    ulong m; if (nvmlDeviceGetCurrentClocksThrottleReasons(dev, out m) == 0) Mask = (long)m;
    uint d; if (decreaseFn != null && decreaseFn(gpu, out d) == 0) Decrease = d;
    byte[] t = Buf(168, 2);
    BitConverter.GetBytes(thermMask).CopyTo(t, 4);
    bool haveTemps = thermMask != 0 && thermFn(gpu, t) == 0;

    double readMs = double.NaN;
    if (vrm) {
      Stopwatch w = Stopwatch.StartNew();
      F3B = ReadRegister(port, address7, 0x3B);     // read once per sample: reading may clear it
      F35 = ReadRegister(port, address7, 0x35);
      Iout = ReadRegister(port, address7, 0x2C);
      int o = ReadRegister(port, address7, 0x2D); if (o >= 0) Vout = o / 100.0;
      readMs = w.Elapsed.TotalMilliseconds;
    }
    Add(s, Set); Add(s, Eff); Add(s, xs); Add(s, xe); Add(s, Volt); Add(s, Power);
    Add(s, UtilPct < 0 ? double.NaN : UtilPct);
    Add(s, Mask < 0 ? double.NaN : Mask); Add(s, Decrease < 0 ? double.NaN : Decrease);
    for (int i = 0; i < 9; i++)
      Add(s, haveTemps && (thermMask & (1 << i)) != 0 ? BitConverter.ToInt32(t, 40 + 4 * i) / 256.0 : double.NaN);
    Add(s, F3B < 0 ? double.NaN : F3B); Add(s, F35 < 0 ? double.NaN : F35); Add(s, Iout < 0 ? double.NaN : Iout);
    Add(s, Vout); Add(s, readMs);
    s.Length--;
    return s.ToString();
  }
}
'@
}

[Timeline]::Init()
$useVrm = -not $NoVrm
if ($useVrm) {
    $id = [Timeline]::ReadRegister($VrmPort, $VrmAddress, 0x28)
    $vendor = [Timeline]::ReadRegister($VrmPort, $VrmAddress, 0x27)
    if ($id -ne 0x2B -or $vendor -ne 0) { throw "No uP9512R ID on port $VrmPort (read 0x28=$id, 0x27=$vendor). Use -NoVrm to log without it." }
}

# powershell.exe -File passes "a,b" as one string, so split here.
$Resolutions = @($Resolutions | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($Manual) { $runs = @('manual') }
else {
    if (-not (Test-Path $FurMark)) { throw "FurMark not found: $FurMark" }
    if ($Resolutions | Where-Object { $_ -notmatch '^\d+x\d+$' }) { throw 'Resolutions must look like 1920x1080.' }
    if (Get-Process furmark -ErrorAction SilentlyContinue) { throw 'FurMark is already running. Close it first.' }
    if ([Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) { throw 'FurMark cannot render from this session (SSH or service). Run from the desktop, or use -Manual.' }
    $runs = @($Resolutions)
    if (-not $NoRepeat -and $runs.Count -gt 1) { $runs += $runs[0] }
}
$others = Get-Process HWiNFO64, HWiNFO32, GPU-Z, MSIAfterburner -ErrorAction SilentlyContinue
if ($useVrm -and $others) { Write-Warning "Close tools that may share the I2C bus: $(($others.ProcessName | Sort-Object -Unique) -join ', ')" }

$safePoint = $Point -replace '[^\w.-]', '_'
$session = Join-Path $OutDir ('{0:yyyyMMdd-HHmmss}_{1}' -f (Get-Date), $safePoint)
New-Item -ItemType Directory -Force $session | Out-Null
$inv = [Globalization.CultureInfo]::InvariantCulture
$reasonNames = 'Idle', 'AppClocks', 'SwPowerCap', 'HwSlowdown', 'SyncBoost', 'SwThermal', 'HwThermal', 'HwPowerBrake', 'DisplayClock', 'BoardLimit', 'Reliability'

function Get-Settings {
    $text = @("time: $(Get-Date -Format o)")
    if (Test-Path $MVolt) {
        try { $text += 'mVolt status: ' + ((& $MVolt --status | Out-String).Trim()) } catch { $text += "mVolt status failed: $_" }
    }
    else { $text += "mVolt not found at $MVolt" }
    try { $text += 'driver, power limit: ' + (& nvidia-smi --query-gpu=driver_version,power.limit --format=csv,noheader) } catch { $text += "nvidia-smi failed: $_" }
    if ($useVrm) {
        # 0x3B and 0x35 are left to the sample log, because reading them may clear them.
        $text += 'controller registers: ' + ((0x20, 0x21, 0x22, 0x23, 0x24, 0x2A, 0x33, 0x38, 0x39, 0x3C | ForEach-Object {
                    '0x{0:X2}=0x{1:X2}' -f $_, [Timeline]::ReadRegister($VrmPort, $VrmAddress, $_) }) -join ' ')
    }
    $text
}

function Get-Share($rows, $test) {
    if (-not $rows.Count) { return $null }
    [math]::Round(100 * @($rows | Where-Object $test).Count / $rows.Count, 1)
}
function Get-Median($values) {
    $v = @($values | Where-Object { -not [double]::IsNaN($_) } | Sort-Object)
    if (-not $v.Count) { return $null }
    [math]::Round($v[[int][math]::Floor($v.Count / 2)], 3)
}

$total = $PreSeconds + $LoadSeconds + $PostSeconds
$number = 0
foreach ($run in $runs) {
    $number++
    $base = Join-Path $session ('{0:D2}_{1}' -f $number, $run)
    Write-Host ''
    Write-Host "Run $number/$($runs.Count): $run  (no load $PreSeconds s, load $LoadSeconds s, no load $PostSeconds s)"
    Get-Settings | Set-Content "${base}_settings.txt"

    $log = New-Object IO.StreamWriter("$base.csv")
    $events = New-Object IO.StreamWriter("${base}_events.csv")
    $header = "t_ms,phase,load_process," + [Timeline]::Header + ',flags'
    $log.WriteLine($header); $events.WriteLine($header)
    $rows = New-Object System.Collections.Generic.List[object]
    $process = $null; $phase = ''; $lastState = ''; $shownAt = -1; $over = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($clock.Elapsed.TotalSeconds -lt $total) {
            $t = $clock.Elapsed.TotalSeconds
            $now = if ($t -lt $PreSeconds) { 'pre' } elseif ($t -lt $PreSeconds + $LoadSeconds) { 'load' } else { 'post' }
            if ($now -ne $phase) {
                $phase = $now
                if ($Manual) {
                    $say = @{ pre = 'Keep the GPU unloaded.'; load = '>>> START THE LOAD NOW <<<'; post = '>>> STOP THE LOAD NOW <<<' }[$phase]
                    Write-Host $say -ForegroundColor Yellow
                    try { [Console]::Beep(1000, 150) } catch {}
                }
                elseif ($phase -eq 'load') {
                    $width, $height = $run -split 'x'
                    # --max-time makes FurMark stop by itself if this script is killed.
                    $maxTime = if ($LetLoadFinish) { $LoadSeconds } else { $LoadSeconds + 5 }
                    $furArgs = '--demo', $Demo, '--width', $width, '--height', $height, '--max-time', $maxTime
                    $process = Start-Process $FurMark -ArgumentList $furArgs -WorkingDirectory (Split-Path $FurMark) -PassThru
                }
                elseif ($phase -eq 'post' -and -not $LetLoadFinish -and $process -and -not $process.HasExited) { Stop-Process -Id $process.Id -Force }
            }

            $t = $clock.Elapsed.TotalMilliseconds
            $sample = [Timeline]::Sample($useVrm, $VrmPort, $VrmAddress)
            # Safety stop: three samples in a row over a limit end the load and the session.
            $hot = 0.0; [void][double]::TryParse($sample.Split(',')[10], [Globalization.NumberStyles]::Float, $inv, [ref]$hot)   # temp1_c
            if (($MaxHotspotC -and $hot -gt $MaxHotspotC) -or ($MaxIout -and [Timeline]::Iout -gt $MaxIout)) { $over++ } else { $over = 0 }
            if ($over -ge 3) {
                if ($process -and -not $process.HasExited) { Stop-Process -Id $process.Id -Force }
                throw "SAFETY STOP: hotspot $hot C (limit $MaxHotspotC), IOUT $([Timeline]::Iout) (limit $MaxIout)."
            }
            $mask = [Timeline]::Mask; $decrease = [Timeline]::Decrease; $f3b = [Timeline]::F3B; $f35 = [Timeline]::F35
            $flags = @(
                for ($b = 0; $b -lt 63; $b++) {
                    if ($mask -gt 0 -and ($mask -band ([long]1 -shl $b))) { if ($b -lt $reasonNames.Count) { $reasonNames[$b] } else { "Bit$b" } }
                }
                if ($decrease -gt 0) { if ($decrease -band 1) { 'ThermalProtection' }; if ($decrease -band (-bnot [long]1)) { 'PerfDecrease0x{0:X}' -f $decrease } }
                if ($f3b -ge 0) {
                    if ($f3b -band 0x80) { 'VrmOTP' }; if ($f3b -band 0x40) { 'VrmTotalOCP' }; if ($f3b -band 0x20) { 'VrmChannelOCL' }
                    if ($f3b -band 0x10) { 'VrmOVP' }; if ($f3b -band 0x08) { 'VrmUVP' }
                }
                if ($f35 -gt 0) { 'VrmPhaseOCL0x{0:X2}' -f $f35 }
            ) -join '+'
            $running = if ($process) { [int](-not $process.HasExited) } else { '' }
            $line = '{0},{1},{2},{3},{4}' -f $t.ToString('0.0', $inv), $phase, $running, $sample, $flags
            $log.WriteLine($line)
            $state = "$mask/$decrease/$f3b/$f35"
            if ($state -ne $lastState) { $events.WriteLine($line); $lastState = $state }
            $rows.Add([pscustomobject]@{ T = $t / 1000; Phase = $phase; SetMhz = [Timeline]::Set; Eff = [Timeline]::Eff; Volt = [Timeline]::Volt
                    Vout = [Timeline]::Vout; Iout = [Timeline]::Iout; Power = [Timeline]::Power; Util = [Timeline]::UtilPct
                    Mask = $mask; Decrease = $decrease; F3B = $f3b; F35 = $f35 })

            if ([int][math]::Floor($t / 1000) -ne $shownAt) {
                $shownAt = [int][math]::Floor($t / 1000)
                Write-Host ('{0,3}s {1,-4} set {2,5:N0} eff {3,5:N0}  VOUT {4,4:N2}  IOUT {5,3}  {6}' -f $shownAt, $phase, [Timeline]::Set, [Timeline]::Eff, [Timeline]::Vout, [Timeline]::Iout, $flags)
            }
            if ($IntervalMs) { Start-Sleep -Milliseconds $IntervalMs }
        }
    }
    finally {
        if ($process -and -not $process.HasExited) { Stop-Process -Id $process.Id -Force }
        $log.Dispose(); $events.Dispose()
        '', '--- after the run ---' + (Get-Settings) | Add-Content "${base}_settings.txt"
    }

    # Summary per phase. "load" starts after the settle time.
    $summary = foreach ($name in 'pre', 'load', 'post') {
        $from = if ($name -eq 'load') { $PreSeconds + $SettleSeconds } else { 0 }
        $part = @($rows | Where-Object { $_.Phase -eq $name -and $_.T -ge $from })
        if (-not $part.Count) { continue }
        $vrmRows = @($part | Where-Object { $_.F3B -ge 0 })
        $phaseBits = 0; foreach ($r in $vrmRows) { if ($r.F35 -gt 0) { $phaseBits = $phaseBits -bor $r.F35 } }
        [pscustomobject][ordered]@{
            run = '{0:D2}_{1}' -f $number, $run; phase = $name; samples = $part.Count
            util_pct = Get-Median ($part | ForEach-Object { [double]$_.Util })
            set_mhz = Get-Median ($part.SetMhz); eff_mhz = Get-Median ($part.Eff)
            eff_over_set_pct = Get-Median ($part | Where-Object { $_.SetMhz -gt 0 } | ForEach-Object { 100 * $_.Eff / $_.SetMhz })
            gpu_mv = Get-Median ($part.Volt); vout_median = Get-Median ($part.Vout)
            vout_min = ($part.Vout | Where-Object { -not [double]::IsNaN($_) } | Measure-Object -Minimum).Minimum
            iout_median = Get-Median ($vrmRows | ForEach-Object { [double]$_.Iout }); power_w = Get-Median ($part.Power)
            hw_slowdown_pct = Get-Share $part { $_.Mask -band 0x8 }; hw_thermal_pct = Get-Share $part { $_.Mask -band 0x40 }
            thermal_protect_pct = Get-Share $part { $_.Decrease -gt 0 -and ($_.Decrease -band 1) }
            sw_power_cap_pct = Get-Share $part { $_.Mask -band 0x4 }; board_limit_pct = Get-Share $part { $_.Mask -band 0x200 }
            vrm_ocl_pct = Get-Share $vrmRows { $_.F3B -band 0x20 }; vrm_phase_bits = '0x{0:X2}' -f $phaseBits
            vrm_read_errors = if ($useVrm) { $part.Count - $vrmRows.Count } else { '' }
        }
    }
    $summary | Export-Csv (Join-Path $session 'summary.csv') -Append -NoTypeInformation
    $summary | Format-Table phase, samples, eff_over_set_pct, hw_thermal_pct, vrm_ocl_pct, vout_median, vout_min, iout_median -AutoSize | Out-Host
    $loadUtil = ($summary | Where-Object phase -eq 'load').util_pct
    if ($null -eq $loadUtil -or $loadUtil -lt 50) { Write-Warning "Run '$run' shows no real load in the load phase. Check it before using it." }
    $preUtil = ($summary | Where-Object phase -eq 'pre').util_pct
    if ($preUtil -ge 20) { Write-Warning "The GPU was already busy before the load in run '$run' ($preUtil% utilization)." }
}
Write-Host "Done: $session"
