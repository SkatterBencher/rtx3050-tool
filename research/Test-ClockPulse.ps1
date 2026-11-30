# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  Measures the core clock from inside the GPU in microsecond windows, with an optional heavy compute load.
.DESCRIPTION
  A CUDA kernel (hand-written PTX, compiled by the driver through nvcuda.dll; no toolkit needed).
    - The first SM only keeps time: one thread records the SM cycle counter (%clock64) against the GPU timer
      (%globaltimer) once per window. Cycles / time = clock speed in that window. Its SM carries no load, which keeps
      the timing clean.
    - With -ThreadsPerSM above 32, the other SMs generate load. Per warp: FMA math with on-chip (shared) memory traffic
      and tensor-core math, or, for -MemWarps warps per SM, video memory streaming.
  -Tune tries several mixes briefly and uses the one that throttles, or else draws the most core current.

    two clusters (full speed and much lower)  -> pulsed throttling
    one cluster, shifted below the set clock  -> fine-grained throttling, OR pulses much shorter than the window

  Limits: events shorter than the window are averaged away; the GPU timer ticks about every 1 us; only the clock of the
  timer SM is seen; throttling that does not remove clock cycles would not show.
  It changes no GPU settings but it DOES load the GPU, with no temperature cutoff.
.EXAMPLE
  .\Test-ClockPulse.ps1 -ThreadsPerSM 32          # timer only
.EXAMPLE
  .\Test-ClockPulse.ps1 -Tune                     # heavy load
.EXAMPLE
  .\Test-ClockPulse.ps1 -ThreadsPerSM 32 -AllowFurMark   # timer only while FurMark runs (experimental: GPU time-sharing)
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 60)][int]$Seconds = 5,
    [ValidateRange(1, 1000)][double]$WindowUs = 10,
    [ValidateRange(32, 1536)][int]$ThreadsPerSM = 1024,    # 32 = timer only; more adds load
    [ValidateRange(0, 16)][int]$SharedOps = 4,             # shared memory store+load pairs per loop (per 64 FMAs)
    [ValidateRange(0, 32)][int]$TensorOps = 4,             # tensor-core multiply-adds per loop
    [ValidateRange(0, 31)][int]$MemWarps = 0,              # warps per SM that only stream video memory
    [switch]$Tune,                                         # try several mixes first
    [ValidateRange(11, 200)][int]$MaxIout = 40,            # stop a run after repeated IOUT readings above this
    [switch]$AllowFurMark,                                 # run while FurMark runs; drops interrupted windows
    [ValidateRange(0, 100)][int]$SaveLaunches = 1,         # launches (200 ms each) written to the raw CSV, after warm-up
    [int]$VrmPort = 2,
    [switch]$NoVrm,
    [string]$Label,
    [string]$OutDir
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Assert-Card.ps1')
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'logs\clockpulse' }
if (-not $Label) { $Label = 't{0}_w{1}us' -f $ThreadsPerSM, $WindowUs }
if (-not $AllowFurMark -and (Get-Process furmark -ErrorAction SilentlyContinue)) { throw 'FurMark is running. Close it, or use -AllowFurMark.' }

# A loaded .NET type cannot be replaced within a PowerShell session: bump the V number when the C# below changes.
if (-not ('ClockPulseV6' -as [type])) {
Add-Type @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class ClockPulseV6 {
  // ---- CUDA driver API
  [DllImport("nvcuda.dll")] static extern int cuInit(uint flags);
  [DllImport("nvcuda.dll")] static extern int cuDeviceGet(out int dev, int ordinal);
  [DllImport("nvcuda.dll")] static extern int cuDeviceGetAttribute(out int value, int attribute, int dev);
  [DllImport("nvcuda.dll")] static extern int cuCtxCreate_v2(out IntPtr ctx, uint flags, int dev);
  [DllImport("nvcuda.dll")] static extern int cuCtxDestroy_v2(IntPtr ctx);
  [DllImport("nvcuda.dll")] static extern int cuCtxSynchronize();
  [DllImport("nvcuda.dll")] static extern int cuModuleLoadDataEx(out IntPtr module, byte[] image, uint n, int[] options, IntPtr[] values);
  [DllImport("nvcuda.dll")] static extern int cuModuleGetFunction(out IntPtr f, IntPtr module, string name);
  [DllImport("nvcuda.dll")] static extern int cuFuncGetAttribute(out int value, int attribute, IntPtr f);
  [DllImport("nvcuda.dll")] static extern int cuMemAlloc_v2(out ulong ptr, UIntPtr bytes);
  [DllImport("nvcuda.dll")] static extern int cuMemsetD8_v2(ulong ptr, byte value, UIntPtr bytes);
  [DllImport("nvcuda.dll")] static extern int cuMemcpyDtoH_v2(IntPtr dst, ulong src, UIntPtr bytes);
  [DllImport("nvcuda.dll")] static extern int cuLaunchKernel(IntPtr f, uint gx, uint gy, uint gz, uint bx, uint by, uint bz, uint shared, IntPtr stream, IntPtr[] args, IntPtr[] extra);
  [DllImport("nvcuda.dll")] static extern int cuStreamQuery(IntPtr stream);

  // ---- telemetry (NvAPI, NVML), read-only
  [DllImport("nvapi64.dll", CallingConvention=CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn([Out] IntPtr[] h, out int n);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int BufFn(IntPtr h, byte[] b);
  [StructLayout(LayoutKind.Sequential)] struct I2cInfo {
    public uint version; public uint displayMask; public byte isDdcPort; public byte devAddress;
    public IntPtr regAddress; public uint regAddrSize; public IntPtr data; public uint size;
    public uint speed; public int speedKhz; public byte portId; public uint isPortIdSet;
  }
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int I2cReadFn(IntPtr h, ref I2cInfo info, ref uint extra);
  [DllImport("nvml.dll")] static extern int nvmlInit_v2();
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr d);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetCurrentClocksThrottleReasons(IntPtr d, out ulong r);
  [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerUsage(IntPtr d, out uint mw);

  static IntPtr gpu, dev, regBuf, dataBuf; static BufFn clocksFn, voltFn; static I2cReadFn i2cRead;

  static T Fn<T>(uint id) where T : class {
    IntPtr p = nvapi_QueryInterface(id);
    if (p == IntPtr.Zero) return null;
    return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
  }
  static int ReadRegister(int port, int register) {
    if (i2cRead == null) return -1;
    Marshal.WriteByte(regBuf, (byte)register); Marshal.WriteByte(dataBuf, 0);
    I2cInfo i = new I2cInfo();
    i.version = (uint)(Marshal.SizeOf(typeof(I2cInfo)) | (3 << 16));
    i.devAddress = 0x25 << 1; i.regAddress = regBuf; i.regAddrSize = 1; i.data = dataBuf; i.size = 1;
    i.speed = 0xFFFF; i.speedKhz = 4; i.portId = (byte)port; i.isPortIdSet = 1;
    uint extra = 0;
    return i2cRead(gpu, ref i, ref extra) == 0 ? Marshal.ReadByte(dataBuf) : -1;
  }

  static void Check(int status, string what) { if (status != 0) throw new Exception(what + " failed: CUDA error " + status); }

  static string Ptx(int sharedOps, int tensorOps, int memWarps) {
    StringBuilder k = new StringBuilder();
    k.Append(@".version 7.0
.target sm_80
.address_size 64
.visible .entry burn(.param .u64 p_out, .param .u64 p_meta, .param .u64 p_sink, .param .u64 p_dur, .param .u64 p_win, .param .u32 p_max,
  .param .u64 p_gbuf, .param .u64 p_gmask)
{
  .shared .align 16 .b8 smem[16384];
  .reg .pred %p<8>;
  .reg .b32 %r<24>;
  .reg .b64 %rd<32>;
  .reg .f32 %f<24>;
  ld.param.u64 %rd0, [p_out];
  ld.param.u64 %rd12, [p_meta];
  ld.param.u64 %rd13, [p_sink];
  ld.param.u64 %rd14, [p_dur];
  ld.param.u64 %rd15, [p_win];
  ld.param.u32 %r5, [p_max];
  ld.param.u64 %rd24, [p_gbuf];
  ld.param.u64 %rd25, [p_gmask];
  mov.u32 %r1, %tid.x;
  mov.u32 %r2, %ctaid.x;
  mov.u32 %r3, %ntid.x;
  mad.lo.u32 %r4, %r2, %r3, %r1;
  mov.u64 %rd3, %globaltimer;
  add.s64 %rd4, %rd3, %rd14;
  setp.ne.u32 %p0, %r2, 0;
  @%p0 bra LOADSETUP;
  setp.ge.u32 %p0, %r1, 32;
  @%p0 bra DONE;
  mov.u32 %r6, 0;
  mov.u64 %rd5, %rd3;
TIMER:
  mov.u64 %rd6, %globaltimer;
  setp.ne.u32 %p1, %r1, 0;
  @%p1 bra SKIP;
  sub.s64 %rd7, %rd6, %rd5;
  setp.lt.u64 %p2, %rd7, %rd15;
  @%p2 bra SKIP;
  setp.ge.u32 %p3, %r6, %r5;
  @%p3 bra SKIP;
  mov.u64 %rd8, %clock64;
  mov.u64 %rd9, %globaltimer;
  mul.wide.u32 %rd10, %r6, 16;
  add.s64 %rd11, %rd0, %rd10;
  st.global.u64 [%rd11], %rd9;
  st.global.u64 [%rd11+8], %rd8;
  add.u32 %r6, %r6, 1;
  mov.u64 %rd5, %rd6;
SKIP:
  setp.lt.u64 %p4, %rd6, %rd4;
  @%p4 bra TIMER;
  setp.ne.u32 %p5, %r1, 0;
  @%p5 bra DONE;
  st.global.u32 [%rd12], %r6;
  mov.u32 %r7, %smid;
  st.global.u32 [%rd12+4], %r7;
  bra DONE;
LOADSETUP:
  and.b32 %r8, %r4, 1023;
  cvt.rn.f32.u32 %f8, %r8;
  mul.f32 %f8, %f8, 0f38D1B717;
  add.f32 %f8, %f8, 0f3F800000;
");
    for (int c = 0; c < 8; c++) k.AppendFormat("  add.f32 %f{0}, %f8, 0f{1:X8};\n", c, BitConverter.ToUInt32(BitConverter.GetBytes(0.0137f * c), 0));
    // Tensor operands: small half-precision values with per-thread bit patterns; the addend stays zero.
    k.Append(@"  and.b32 %r9, %r1, 255;
  mul.lo.u32 %r9, %r9, 65537;
");
    for (int r = 12; r < 16; r++) k.AppendFormat("  xor.b32 %r{0}, %r9, {1};\n", r, 0x14001400 + (r - 12) * 0x00110011);
    k.Append(@"  xor.b32 %r16, %r9, 1006648320;
  xor.b32 %r17, %r9, 1006648320;
  mov.f32 %f18, 0f00000000;
  mov.f32 %f19, 0f00000000;
  mov.f32 %f20, 0f00000000;
  mov.f32 %f21, 0f00000000;
  mov.f32 %f13, 0f00000000;
  mul.wide.u32 %rd22, %r4, 128;
  mov.u64 %rd26, smem;
  shl.b32 %r10, %r1, 4;
");
    k.AppendFormat("  shr.u32 %r11, %r1, 5;\n  setp.lt.u32 %p7, %r11, {0};\n  @%p7 bra MEMLOOP;\n", memWarps);
    k.Append("LOOP:\n");
    for (int n = 0; n < 8; n++) {
      // x = x * -0.9999999 + 1.9999999 : bounded, and the bits keep changing.
      for (int c = 0; c < 8; c++) k.AppendFormat("  fma.rn.f32 %f{0}, %f{0}, 0fBF7FFFFE, 0f3FFFFFFF;\n", c);
      for (int m = n; m < tensorOps; m += 8) k.Append(
        "  mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%f14, %f15, %f16, %f17}, {%r12, %r13, %r14, %r15}, {%r16, %r17}, {%f18, %f19, %f20, %f21};\n" +
        "  add.f32 %f13, %f13, %f14;\n");
      for (int m = n; m < sharedOps; m += 8) k.AppendFormat(
        "  add.u32 %r9, %r10, {0};\n  and.b32 %r9, %r9, 16368;\n  cvt.u64.u32 %rd20, %r9;\n  add.s64 %rd20, %rd20, %rd26;\n" +
        "  st.shared.v4.f32 [%rd20], {{%f0, %f1, %f2, %f3}};\n  ld.shared.v4.f32 {{%f9, %f10, %f11, %f12}}, [%rd20];\n" +
        "  add.f32 %f13, %f13, %f9;\n", 1040 * (m + 1));
    }
    // Flip operand signs so the tensor units keep switching.
    if (tensorOps > 0) for (int r = 12; r < 16; r++) k.AppendFormat("  xor.b32 %r{0}, %r{0}, -2147450880;\n", r);
    k.Append(@"  add.u32 %r10, %r10, 4112;
  mov.u64 %rd6, %globaltimer;
  setp.lt.u64 %p6, %rd6, %rd4;
  @%p6 bra LOOP;
  bra FINISH;
MEMLOOP:
");
    // Stream video memory: read from the first 256 MB, write to the second.
    for (int m = 0; m < 8; m++) k.AppendFormat(
      "  add.s64 %rd21, %rd22, {0};\n  and.b64 %rd21, %rd21, %rd25;\n  add.s64 %rd21, %rd21, %rd24;\n" +
      "  ld.global.v4.f32 {{%f14, %f15, %f16, %f17}}, [%rd21];\n  add.s64 %rd23, %rd21, 268435456;\n" +
      "  st.global.v4.f32 [%rd23], {{%f14, %f15, %f16, %f17}};\n  add.f32 %f13, %f13, %f14;\n", 8388672L * m);
    k.Append(@"  add.s64 %rd22, %rd22, 4194432;
  mov.u64 %rd6, %globaltimer;
  setp.lt.u64 %p6, %rd6, %rd4;
  @%p6 bra MEMLOOP;
FINISH:
");
    for (int c = 1; c < 8; c++) k.AppendFormat("  add.f32 %f0, %f0, %f{0};\n", c);
    k.Append(@"  add.f32 %f0, %f0, %f13;
  mul.wide.u32 %rd16, %r4, 4;
  add.s64 %rd17, %rd13, %rd16;
  st.global.f32 [%rd17], %f0;
DONE:
  ret;
}
");
    return k.ToString();
  }

  public class Result {
    public int Sms, Launches, FullBuffers, Threads, MaxThreads; public long Dropped; public double TimerStepNs;
    public double SetMhz = double.NaN, EffMhz = double.NaN, HwThermalPct = double.NaN, SwCapPct = double.NaN;
    public double IoutMedian = double.NaN, IoutMean = double.NaN, IoutMax = double.NaN;
    public double VoutMedian = double.NaN, GpuMvMedian = double.NaN, PowerMedian = double.NaN;
    public double[] Mhz; public string Excerpt;
  }

  static double Median(List<double> v) { if (v.Count == 0) return double.NaN; List<double> s = new List<double>(v); s.Sort(); return s[s.Count / 2]; }
  static double Mean(List<double> v) { if (v.Count == 0) return double.NaN; double t = 0; foreach (double x in v) t += x; return t / v.Count; }
  static ulong Gcd(ulong a, ulong b) { while (b != 0) { ulong t = a % b; a = b; b = t; } return a; }

  // maxWindowFactor > 0 drops windows longer than that many nominal windows (the kernel was interrupted).
  public static Result Run(double seconds, double windowUs, int threads, int saveLaunches, bool vrm, int port, string rawPath,
                           int sharedOps, int tensorOps, int memWarps, int maxIout, double maxWindowFactor) {
    const int launchMs = 200;             // short launches stay well under the Windows driver timeout
    const int warmupLaunches = 3;
    Check(cuInit(0), "cuInit");
    int cudev; Check(cuDeviceGet(out cudev, 0), "cuDeviceGet");
    Result res = new Result();
    int sms; Check(cuDeviceGetAttribute(out sms, 16, cudev), "cuDeviceGetAttribute"); res.Sms = sms;

    if (Fn<InitFn>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
    IntPtr[] all = new IntPtr[64]; int n; Fn<EnumFn>(0xE5AC921F)(all, out n); gpu = all[0];
    clocksFn = Fn<BufFn>(0x1BD69F49); voltFn = Fn<BufFn>(0x465F9BCF); i2cRead = Fn<I2cReadFn>(0x4D7B0709);
    if (nvmlInit_v2() != 0 || nvmlDeviceGetHandleByIndex_v2(0, out dev) != 0) throw new Exception("NVML init failed");
    if (regBuf == IntPtr.Zero) { regBuf = Marshal.AllocHGlobal(1); dataBuf = Marshal.AllocHGlobal(1); }
    if (vrm && (ReadRegister(port, 0x28) != 0x2B || ReadRegister(port, 0x27) != 0)) vrm = false;

    IntPtr ctx; Check(cuCtxCreate_v2(out ctx, 0, cudev), "cuCtxCreate");
    IntPtr hostSamples = IntPtr.Zero, hostMeta = IntPtr.Zero; IntPtr[] args = null;
    try {
      byte[] log = new byte[8192]; GCHandle pinned = GCHandle.Alloc(log, GCHandleType.Pinned);
      IntPtr module;
      byte[] image = Encoding.ASCII.GetBytes(Ptx(sharedOps, tensorOps, memWarps) + "\0");
      int st = cuModuleLoadDataEx(out module, image, 2, new int[] { 5, 6 }, new IntPtr[] { pinned.AddrOfPinnedObject(), (IntPtr)log.Length });
      pinned.Free();
      if (st != 0) throw new Exception("Kernel compile failed (CUDA error " + st + "): " + Encoding.ASCII.GetString(log).TrimEnd('\0'));
      IntPtr kernel; Check(cuModuleGetFunction(out kernel, module, "burn"), "cuModuleGetFunction");

      // A kernel that uses more registers fits fewer threads per SM (otherwise launch error 701).
      int fits; Check(cuFuncGetAttribute(out fits, 0, kernel), "cuFuncGetAttribute"); res.MaxThreads = fits;
      if (threads > fits) threads = fits / 32 * 32;
      res.Threads = threads;
      ulong winNs = (ulong)(windowUs * 1000);
      uint max = (uint)(launchMs * 1000000UL / winNs + 16);
      long sampleBytes = (long)max * 16;
      const ulong half = 256UL << 20;       // video memory: read half + write half
      ulong outPtr, metaPtr, sinkPtr, gPtr;
      Check(cuMemAlloc_v2(out outPtr, (UIntPtr)(ulong)sampleBytes), "cuMemAlloc samples");
      Check(cuMemAlloc_v2(out metaPtr, (UIntPtr)8UL), "cuMemAlloc meta");
      Check(cuMemAlloc_v2(out sinkPtr, (UIntPtr)(ulong)(sms * threads * 4)), "cuMemAlloc sink");
      Check(cuMemAlloc_v2(out gPtr, (UIntPtr)(2 * half)), "cuMemAlloc load buffer");
      Check(cuMemsetD8_v2(gPtr, 0x3C, (UIntPtr)(2 * half)), "cuMemset");
      hostSamples = Marshal.AllocHGlobal((IntPtr)sampleBytes); hostMeta = Marshal.AllocHGlobal(8);
      long[] words = new long[(long)max * 2]; int[] meta = new int[2];

      ulong[] values = { outPtr, metaPtr, sinkPtr, (ulong)launchMs * 1000000UL, winNs, max, gPtr, half - 16 };
      args = new IntPtr[values.Length];
      for (int i = 0; i < values.Length; i++) { args[i] = Marshal.AllocHGlobal(8); Marshal.WriteInt64(args[i], (long)values[i]); }

      List<double> mhz = new List<double>(), sets = new List<double>(), effs = new List<double>();
      List<double> iouts = new List<double>(), vouts = new List<double>(), volts = new List<double>(), powers = new List<double>();
      int polls = 0, hw = 0, cap = 0, over = 0; ulong step = 0; StringBuilder excerpt = new StringBuilder();
      CultureInfo inv = CultureInfo.InvariantCulture;
      using (StreamWriter raw = new StreamWriter(rawPath)) {
        raw.WriteLine("launch,sm,t_ns,window_ns,mhz");
        Stopwatch total = Stopwatch.StartNew();
        for (int launch = 0; launch < warmupLaunches || total.Elapsed.TotalSeconds < seconds; launch++) {
          int started = cuLaunchKernel(kernel, (uint)sms, 1, 1, (uint)threads, 1, 1, 0, IntPtr.Zero, args, null);
          // 701 = out of resources. Seen once from a desktop session; step the thread count down and try again.
          while (started == 701 && threads > 160) {
            threads -= 128; res.Threads = threads;
            started = cuLaunchKernel(kernel, (uint)sms, 1, 1, (uint)threads, 1, 1, 0, IntPtr.Zero, args, null);
          }
          Check(started, "cuLaunchKernel with " + threads + " threads per SM");
          Stopwatch w = Stopwatch.StartNew(); bool measured = launch >= warmupLaunches;
          int q;
          while ((q = cuStreamQuery(IntPtr.Zero)) == 600) {      // 600 = still running
            // Poll only the middle of a launch, when the clock has settled.
            if (measured && w.ElapsedMilliseconds > 40 && w.ElapsedMilliseconds < launchMs - 20) {
              byte[] c = new byte[1156]; BitConverter.GetBytes((uint)(1156 | (2 << 16))).CopyTo(c, 0);
              if (clocksFn(gpu, c) == 0) { sets.Add(BitConverter.ToUInt32(c, 4) / 1000.0); effs.Add(BitConverter.ToUInt32(c, 260) / 1000.0); }
              ulong m; if (nvmlDeviceGetCurrentClocksThrottleReasons(dev, out m) == 0) { polls++; if ((m & 0x40) != 0) hw++; if ((m & 0x4) != 0) cap++; }
              if (vrm) {
                int io = ReadRegister(port, 0x2C); if (io >= 0) iouts.Add(io);
                int vo = ReadRegister(port, 0x2D); if (vo >= 0) vouts.Add(vo / 100.0);
              }
              byte[] v = new byte[76]; BitConverter.GetBytes((uint)(76 | (1 << 16))).CopyTo(v, 0);
              if (voltFn(gpu, v) == 0) volts.Add(BitConverter.ToUInt32(v, 40) / 1000.0);
              uint mw; if (nvmlDeviceGetPowerUsage(dev, out mw) == 0) powers.Add(mw / 1000.0);
            }
            // Current stop, checked in every launch including warm-up.
            if (vrm && w.ElapsedMilliseconds > 20) { int now = ReadRegister(port, 0x2C); if (now > maxIout) over++; }
            Thread.Sleep(15);
          }
          Check(q, "kernel");
          Check(cuCtxSynchronize(), "cuCtxSynchronize");
          if (over >= 3) throw new Exception("Stopped: IOUT repeatedly above " + maxIout + " (-MaxIout).");
          if (!measured) continue;
          Check(cuMemcpyDtoH_v2(hostSamples, outPtr, (UIntPtr)(ulong)sampleBytes), "copy samples");
          Check(cuMemcpyDtoH_v2(hostMeta, metaPtr, (UIntPtr)8UL), "copy meta");
          Marshal.Copy(hostSamples, words, 0, words.Length); Marshal.Copy(hostMeta, meta, 0, 2);
          bool save = res.Launches < saveLaunches;
          int count = meta[0], sm = meta[1];
          if (count >= max) res.FullBuffers++;
          if (count >= 2) {
            long first = words[0];
            for (int i = 1; i < count && i < max; i++) {
              long at = 2L * i;
              long t = words[at], c = words[at + 1], dt = t - words[at - 2], dc = c - words[at - 1];
              if (dt <= 0 || dc <= 0) continue;
              if (i < 2000) step = Gcd((ulong)dt, step);
              if (t - first < 20000000L) continue;              // first 20 ms of a launch: clock ramp
              if (maxWindowFactor > 0 && dt > maxWindowFactor * winNs) { res.Dropped++; continue; }
              double f = dc * 1000.0 / dt;
              mhz.Add(f);
              if (save) raw.WriteLine(string.Format(inv, "{0},{1},{2},{3},{4:0.0}", launch, sm, t, dt, f));
              if (res.Launches == 0 && excerpt.Length < 700 && t - first > 100000000L) excerpt.AppendFormat(inv, "{0:0} ", f);
            }
          }
          res.Launches++;
        }
      }
      res.TimerStepNs = step; res.Excerpt = excerpt.ToString(); res.Mhz = mhz.ToArray();
      res.SetMhz = Median(sets); res.EffMhz = Median(effs);
      res.IoutMedian = Median(iouts); res.IoutMean = Mean(iouts); foreach (double x in iouts) if (!(x <= res.IoutMax)) res.IoutMax = x;
      res.VoutMedian = Median(vouts); res.GpuMvMedian = Median(volts); res.PowerMedian = Median(powers);
      if (polls > 0) { res.HwThermalPct = 100.0 * hw / polls; res.SwCapPct = 100.0 * cap / polls; }
      return res;
    }
    finally {
      cuCtxDestroy_v2(ctx);                 // also frees the GPU memory
      if (hostSamples != IntPtr.Zero) Marshal.FreeHGlobal(hostSamples);
      if (hostMeta != IntPtr.Zero) Marshal.FreeHGlobal(hostMeta);
      if (args != null) foreach (IntPtr a in args) if (a != IntPtr.Zero) Marshal.FreeHGlobal(a);
    }
  }
}
'@
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$base = Join-Path $OutDir ('{0:yyyyMMdd-HHmmss}_{1}' -f (Get-Date), ($Label -replace '[^\w.-]', '_'))
$useVrm = -not $NoVrm
$windowFactor = if ($AllowFurMark) { 1.5 } else { 0 }
Write-Host "Running the kernel for about $Seconds s ($ThreadsPerSM threads per SM, $WindowUs us windows). Ctrl+C takes effect between launches."

if ($Tune) {
    Write-Host 'Trying load mixes (about 3 s each)...'
    # shared ops, tensor ops, memory warps
    $mixes = @(@(4, 0, 0), @(4, 4, 0), @(4, 8, 0), @(4, 16, 0), @(8, 8, 0), @(0, 32, 0), @(4, 8, 2), @(4, 8, 4), @(4, 0, 4), @(2, 16, 8))
    $results = @(foreach ($mix in $mixes) {
        try { $t = [ClockPulseV6]::Run(2.5, 10, $ThreadsPerSM, 0, $useVrm, $VrmPort, "$base.tune.tmp", $mix[0], $mix[1], $mix[2], $MaxIout, 0) }
        catch {
            if ("$_" -notmatch 'Stopped: IOUT') { throw }
            Write-Host ('  shared {0,2} tensor {1,2} mem {2,2}: ABOVE IOUT {3}, skipped' -f $mix[0], $mix[1], $mix[2], $MaxIout) -ForegroundColor Yellow
            Start-Sleep -Seconds 2
            continue
        }
        $row = [pscustomobject]@{ Threads = $t.Threads; SharedOps = $mix[0]; TensorOps = $mix[1]; MemWarps = $mix[2]; HwThermalPct = [math]::Round($t.HwThermalPct)
            EffOverSetPct = [math]::Round(100 * $t.EffMhz / $t.SetMhz, 1); IoutMean = [math]::Round($t.IoutMean, 1); IoutMax = $t.IoutMax; PowerW = [math]::Round($t.PowerMedian, 1); VOUT = $t.VoutMedian }
        Write-Host ("  threads $($row.Threads)" + '  shared {0,2} tensor {1,2} mem {2,2}: HW {3,3}%  eff/set {4,5}%  IOUT mean {5,5} max {6,3}  {7,6} W' -f $row.SharedOps, $row.TensorOps, $row.MemWarps, $row.HwThermalPct, $row.EffOverSetPct, $row.IoutMean, $row.IoutMax, $row.PowerW)
        $row
        Start-Sleep -Milliseconds 500
    })
    Remove-Item "$base.tune.tmp" -ErrorAction SilentlyContinue
    $results | Export-Csv "$base.tune.csv" -NoTypeInformation
    # A mix that throttles wins; otherwise the highest core current, then power.
    $best = $results | Sort-Object @{ Expression = { [math]::Round($_.HwThermalPct / 10) }; Descending = $true },
        @{ Expression = 'IoutMean'; Descending = $true }, @{ Expression = 'PowerW'; Descending = $true } | Select-Object -First 1
    if (-not $best) { throw "Every mix exceeded IOUT $MaxIout." }
    $SharedOps = $best.SharedOps; $TensorOps = $best.TensorOps; $MemWarps = $best.MemWarps
    Write-Host "Using shared $SharedOps, tensor $TensorOps, memory warps $MemWarps."
}

$r = [ClockPulseV6]::Run($Seconds, $WindowUs, $ThreadsPerSM, $SaveLaunches, $useVrm, $VrmPort, "$base.csv", $SharedOps, $TensorOps, $MemWarps, $MaxIout, $windowFactor)
if (-not $r.Mhz.Length) { throw 'No windows recorded.' }

$sorted = [double[]]$r.Mhz.Clone(); [Array]::Sort($sorted)
function Get-Percentile($p) { $sorted[[int][math]::Min($sorted.Length - 1, [math]::Floor($p / 100 * $sorted.Length))] }
$mean = ($sorted | Measure-Object -Average).Average

$report = New-Object System.Collections.Generic.List[string]
$report.Add("label $Label   SMs $($r.Sms)   threads/SM $($r.Threads) (kernel allows $($r.MaxThreads))   shared $SharedOps   tensor $TensorOps   memory warps $MemWarps   window $WindowUs us   launches $($r.Launches)   windows $($sorted.Length)")
$report.Add(('driver view: set {0:N0} MHz, effective {1:N0} MHz, HW thermal {2:N0}% of polls, SW power cap {3:N0}%' -f $r.SetMhz, $r.EffMhz, $r.HwThermalPct, $r.SwCapPct))
$report.Add(('controller: IOUT median {0}  mean {1:N1}  max {2};  VOUT {3:N2} V;  GPU {4:N0} mV;  reported power {5:N1} W' -f $r.IoutMedian, $r.IoutMean, $r.IoutMax, $r.VoutMedian, $r.GpuMvMedian, $r.PowerMedian))
$report.Add(('window lengths share a common divisor of {0} ns (an upper bound on the timer step)' -f $r.TimerStepNs))
if ($AllowFurMark) { $report.Add(('shared with another program: {0:N1}% of windows dropped as interrupted' -f (100.0 * $r.Dropped / ($r.Dropped + $sorted.Length)))) }
if ($WindowUs -lt 5) { $report.Add('NOTE: windows under 5 us are close to the timer step. Trust the spread only relative to a control run.') }
if ($r.FullBuffers) { $report.Add("WARNING: sample buffer filled $($r.FullBuffers) times.") }
$report.Add(('in-GPU clock, MHz: mean {0:N0}   p0.1 {1:N0}   p1 {2:N0}   p10 {3:N0}   p50 {4:N0}   p90 {5:N0}   p99 {6:N0}   p99.9 {7:N0}' -f $mean, (Get-Percentile 0.1), (Get-Percentile 1), (Get-Percentile 10), (Get-Percentile 50), (Get-Percentile 90), (Get-Percentile 99), (Get-Percentile 99.9)))
$report.Add('')
$report.Add('Distribution of windows by clock, as % of set clock (bins of 2.5%)')
if ($r.SetMhz -gt 0) {
    $bins = New-Object 'int[]' 45
    foreach ($f in $sorted) { $bins[[int][math]::Max(0, [math]::Min(44, [math]::Floor($f / $r.SetMhz * 40)))]++ }
    $peak = ($bins | Measure-Object -Maximum).Maximum
    for ($i = 0; $i -lt $bins.Length; $i++) {
        if (-not $bins[$i]) { continue }
        $share = 100.0 * $bins[$i] / $sorted.Length
        $report.Add(('{0,6:N1}%  {1,7:N3}%  {2}' -f ($i * 2.5), $share, ('#' * [math]::Ceiling(50.0 * $bins[$i] / $peak))))
    }
}
$report.Add('')
$report.Add('Consecutive windows, MHz (100 ms into the first measured launch):')
$report.Add($r.Excerpt)
$report | Out-Host
$report | Set-Content "$base.txt"
Write-Host "Saved $base.txt and $base.csv"
