// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
//
// RTX 3050 effective clock monitor and logger. Telemetry is read-only (NvAPI, NVML, uP9512R register reads).
// START LOG records the samples to logs\*.csv (Cli.cs builds the console tool, effclock.exe). Changing row 16 is done by
// Set-Row16.ps1 (next to the exe, or in ..\tools) in its own console, with its confirmation and verification.
// Build: Build.ps1 (C# 5, .NET Framework compiler shipped with Windows).
// Only for the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR): I2C port 2 / address 0x25, power channels 18 and 19, VBIOS 94.06.37.00.ed
// row 13 and row 16 offsets.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace EffClockMonitor
{
    sealed class Channel { public int Index; public uint Rail; public double W, A, V; }

    sealed class Sample
    {
        public double SetMhz, EffMhz, XbarSet, XbarEff, VideoSet, VideoEff, DriverV = double.NaN, BoardW = double.NaN;
        public ulong Mask; public uint Decrease; public bool MaskValid, DecreaseValid;
        public double[] Temps = new double[9];
        public List<Channel> Channels = new List<Channel>();
        public int Faults = -1, PhaseOcl = -1, Iout = -1; public double Vout = double.NaN;
        public double Ch18 { get { foreach (Channel c in Channels) if (c.Index == 18) return c.W; return double.NaN; } }
        public double Ch19A { get { foreach (Channel c in Channels) if (c.Index == 19) return c.A; return double.NaN; } }
    }

    // Rated values of two threshold rows in the running VBIOS, NaN if not read.
    sealed class Limits { public double Row13A = double.NaN, Row16W = double.NaN; }

    static class Gpu
    {
        [DllImport("nvapi64.dll", CallingConvention = CallingConvention.Cdecl)] static extern IntPtr nvapi_QueryInterface(uint id);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int InitFn();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int EnumFn([Out] IntPtr[] h, out int n);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int BufFn(IntPtr h, byte[] b);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int WordFn(IntPtr h, out uint v);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int PciFn(IntPtr h, out uint device, out uint subsystem, out uint revision, out uint extended);
        [StructLayout(LayoutKind.Sequential)] struct I2cInfo
        {
            public uint version; public uint displayMask; public byte isDdcPort; public byte devAddress;
            public IntPtr regAddress; public uint regAddrSize; public IntPtr data; public uint size;
            public uint speed; public int speedKhz; public byte portId; public uint isPortIdSet;
        }
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int I2cFn(IntPtr h, ref I2cInfo info, ref uint extra);
        [StructLayout(LayoutKind.Sequential)] struct Image { public uint version; public uint size; public IntPtr buffer; }
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int ImageFn(IntPtr h, ref Image i);
        [DllImport("nvml.dll")] static extern int nvmlInit_v2();
        [DllImport("nvml.dll")] static extern int nvmlShutdown();
        [DllImport("nvml.dll")] static extern int nvmlDeviceGetHandleByIndex_v2(uint i, out IntPtr d);
        [DllImport("nvml.dll")] static extern int nvmlDeviceGetCurrentClocksThrottleReasons(IntPtr d, out ulong r);
        [DllImport("nvml.dll")] static extern int nvmlDeviceGetPowerUsage(IntPtr d, out uint mw);
        [DllImport("nvml.dll")] static extern int nvmlSystemGetDriverVersion(StringBuilder text, uint length);
        [DllImport("nvml.dll")] static extern int nvmlDeviceGetVbiosVersion(IntPtr d, StringBuilder text, uint length);

        static IntPtr gpu, dev, regBuf, dataBuf;
        // 08G-P5-3553-KR: the voltage controller bus and address, power channels and VBIOS offsets are specific to this board.
        const uint DeviceId = 0x250710DE, SubsystemId = 0x35533842;
        public static bool Supported; public static string CardId = "", Driver = "", Vbios = "";
        static BufFn clocks, volts, therm, pmStatus; static WordFn decrease; static I2cFn i2c;
        static int thermMask; static uint pmMask; static readonly uint[] rails = new uint[32]; static bool vrm, open;

        static T Fn<T>(uint id) where T : class
        {
            IntPtr p = nvapi_QueryInterface(id);
            if (p == IntPtr.Zero) return null;
            return (T)(object)Marshal.GetDelegateForFunctionPointer(p, typeof(T));
        }
        static byte[] Buf(int size, uint tag) { byte[] b = new byte[size]; BitConverter.GetBytes(tag).CopyTo(b, 0); return b; }
        static uint U(byte[] b, int at) { return BitConverter.ToUInt32(b, at); }

        public static void Close()
        {
            if (!open) return;
            InitFn unload = Fn<InitFn>(0xD22BDD7E); if (unload != null) unload();
            nvmlShutdown(); open = false;
        }
        public static void Open()
        {
            Close();
            if (Fn<InitFn>(0x0150E828)() != 0) throw new Exception("NvAPI_Initialize failed");
            IntPtr[] all = new IntPtr[64]; int n;
            if (Fn<EnumFn>(0xE5AC921F)(all, out n) != 0 || n == 0) throw new Exception("No NVIDIA GPU found");
            gpu = all[0];
            uint device, subsystem, revision, extended;
            PciFn pci = Fn<PciFn>(0x2DDFB66E);
            if (pci == null || pci(gpu, out device, out subsystem, out revision, out extended) != 0) throw new Exception("could not read the PCI IDs");
            Supported = device == DeviceId && subsystem == SubsystemId;
            CardId = string.Format("PCI {0:X8} / subsystem {1:X8}", device, subsystem);
            clocks = Fn<BufFn>(0x1BD69F49); volts = Fn<BufFn>(0x465F9BCF); therm = Fn<BufFn>(0x65FE3AAD);
            pmStatus = Fn<BufFn>(0xF40238EF); decrease = Fn<WordFn>(0x7F7F4600); i2c = Fn<I2cFn>(0x4D7B0709);
            byte[] t = Buf(2736, 2736u | (2u << 16));
            thermMask = Fn<BufFn>(0x0BC8163D)(gpu, t) == 0 ? BitConverter.ToInt32(t, 4) : 0;
            byte[] p = Buf(3240, 0x00030CA8u);
            pmMask = Fn<BufFn>(0xC12EB19E)(gpu, p) == 0 ? U(p, 16) : 0;
            for (int c = 0; c < 32; c++) rails[c] = U(p, 40 + 60 * c + 16);
            if (nvmlInit_v2() != 0 || nvmlDeviceGetHandleByIndex_v2(0, out dev) != 0) throw new Exception("NVML init failed");
            if (regBuf == IntPtr.Zero) { regBuf = Marshal.AllocHGlobal(1); dataBuf = Marshal.AllocHGlobal(1); }
            open = true;
            StringBuilder text = new StringBuilder(96);
            Driver = nvmlSystemGetDriverVersion(text, 96) == 0 ? text.ToString() : "";
            Vbios = nvmlDeviceGetVbiosVersion(dev, text, 96) == 0 ? text.ToString() : "";
            vrm = Supported && i2c != null && Register(0x28) == 0x2B && Register(0x27) == 0;
        }
        // One register read; the only byte sent to the controller is the register address. 0x3B may clear when read.
        static int Register(int register)
        {
            Marshal.WriteByte(regBuf, (byte)register); Marshal.WriteByte(dataBuf, 0);
            I2cInfo i = new I2cInfo();
            i.version = (uint)(Marshal.SizeOf(typeof(I2cInfo)) | (3 << 16));
            i.devAddress = 0x25 << 1; i.regAddress = regBuf; i.regAddrSize = 1; i.data = dataBuf; i.size = 1;
            i.speed = 0xFFFF; i.speedKhz = 4; i.portId = 2; i.isPortIdSet = 1;
            uint extra = 0;
            return i2c(gpu, ref i, ref extra) == 0 ? Marshal.ReadByte(dataBuf) : -1;
        }
        public static Sample Read()
        {
            Sample s = new Sample();
            byte[] c = Buf(1156, 1156u | (2u << 16));
            if (clocks(gpu, c) != 0) throw new Exception("clock read failed");
            s.SetMhz = U(c, 4) / 1000.0; s.EffMhz = U(c, 260) / 1000.0;
            s.XbarSet = U(c, 12) / 1000.0; s.XbarEff = U(c, 288) / 1000.0;
            s.VideoSet = U(c, 4 + 8 * 21) / 1000.0; s.VideoEff = U(c, 260 + 28 * 21) / 1000.0;
            byte[] v = Buf(76, 76u | (1u << 16)); if (volts(gpu, v) == 0) s.DriverV = U(v, 40) / 1000000.0;
            s.MaskValid = nvmlDeviceGetCurrentClocksThrottleReasons(dev, out s.Mask) == 0;
            uint x; if (decrease != null && decrease(gpu, out x) == 0) { s.Decrease = x; s.DecreaseValid = true; }
            uint mw; if (nvmlDeviceGetPowerUsage(dev, out mw) == 0) s.BoardW = mw / 1000.0;
            for (int i = 0; i < 9; i++) s.Temps[i] = double.NaN;
            byte[] t = Buf(168, 168u | (2u << 16)); BitConverter.GetBytes(thermMask).CopyTo(t, 4);
            if (thermMask != 0 && therm(gpu, t) == 0)
                for (int i = 0; i < 9; i++) if ((thermMask & (1 << i)) != 0) s.Temps[i] = BitConverter.ToInt32(t, 40 + 4 * i) / 256.0;
            if (pmMask != 0)
            {
                byte[] p = Buf(1436, 0x0001059Cu); BitConverter.GetBytes(pmMask).CopyTo(p, 4);
                if (pmStatus(gpu, p) == 0)
                    for (int i = 0; i < 32; i++) if ((pmMask & (1u << i)) != 0)
                    {
                        int at = 28 + 44 * i;
                        s.Channels.Add(new Channel { Index = i, Rail = rails[i], W = U(p, at) / 1000.0, A = U(p, at + 12) / 1000.0, V = U(p, at + 16) / 1000000.0 });
                    }
            }
            if (vrm)
            {
                s.Faults = Register(0x3B); s.PhaseOcl = Register(0x35); s.Iout = Register(0x2C);
                int o = Register(0x2D); if (o >= 0) s.Vout = o / 100.0;
            }
            return s;
        }
        // One read of the running VBIOS image: row 13 (core current, channel 19) and row 16 (channel 18).
        // A value stays NaN if the image or the row does not look as expected.
        public static Limits ReadLimits()
        {
            Limits limits = new Limits();
            if (!Supported) return limits;
            ImageFn get = Fn<ImageFn>(0xFC13EE11);
            Image i = new Image(); i.version = 0x00020010; i.size = 0xFA000; i.buffer = Marshal.AllocHGlobal(0xFA000);
            try
            {
                if (get(gpu, ref i) != 0 || i.size != 565760) return limits;
                limits.Row13A = Row(i.buffer, 0x88070, 0x10, 19);
                limits.Row16W = Row(i.buffer, 0x88145, 0x05, 18);
                return limits;
            }
            finally { Marshal.FreeHGlobal(i.buffer); }
        }
        // A row starts with its class / unit byte and power channel; the rated value (mW or mA) follows 6 bytes in.
        static double Row(IntPtr image, int at, int head, int channel)
        {
            if (Marshal.ReadByte(image, at) != head || Marshal.ReadByte(image, at + 1) != channel) return double.NaN;
            return (uint)Marshal.ReadInt32(image, at + 6) / 1000.0;
        }
    }

    // CSV recorder, used by the poll thread and the UI thread. Each row is forced to disk so that it survives a hang.
    // An empty cell means the value was not read; it never means zero.
    static class Recorder
    {
        static readonly object gate = new object();
        static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
        static FileStream file; static StreamWriter writer; static List<int> channels; static Stopwatch clock; static int columns;
        static readonly List<string[]> pending = new List<string[]>();     // events that arrived before the header
        public static string FilePath = "", Error = ""; public static int Rows;
        public static volatile string Label = "";                           // names the current segment of a session
        public static bool Active { get { lock (gate) return writer != null; } }

        public static void Start(string folder)
        {
            StartFile(Path.Combine(folder, "effclock_" + DateTime.Now.ToString("yyyyMMdd-HHmmss-fff", Inv) + ".csv"));
        }
        // Never overwrites an existing file.
        public static void StartFile(string path)
        {
            lock (gate)
            {
                Stop();
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                FilePath = path;
                file = new FileStream(FilePath, FileMode.CreateNew, FileAccess.Write, FileShare.Read);
                writer = new StreamWriter(file, new UTF8Encoding(false));
                channels = null; pending.Clear(); Rows = 0; Error = ""; clock = Stopwatch.StartNew();
            }
        }
        public static void Stop()
        {
            lock (gate)
            {
                // A log that never got a sample still records what happened.
                if (writer != null && channels == null && pending.Count > 0) Header(new List<int>());
                Close();
            }
        }
        static void Close()
        {
            if (writer == null) return;
            try { writer.Dispose(); } catch (Exception e) { Error = e.Message; }
            writer = null; file = null;
        }
        static string Q(string text) { return "\"" + (text ?? "").Replace("\"", "\"\"").Replace('\r', ' ').Replace('\n', ' ') + "\""; }
        static string N(double v) { return double.IsNaN(v) ? "" : v.ToString("0.######", Inv); }
        static string Hx(int v) { return v < 0 ? "" : "0x" + v.ToString("X2"); }
        static string Now() { return DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss.fffzzz", Inv); }
        static void Put(IEnumerable<string> cells)
        {
            if (writer == null) return;
            try { writer.WriteLine(string.Join(",", cells)); writer.Flush(); file.Flush(true); }
            catch (Exception e) { Error = e.Message; Close(); }
        }
        // Written once, before the first data row, because the power channels differ between cards.
        static void Header(List<int> found)
        {
            channels = found;
            List<string> h = new List<string> { "time", "elapsed_s", "event", "label", "card", "driver", "vbios", "row16_w", "row13_a", "mvolt",
                "gpc_set_mhz", "gpc_eff_mhz", "eff_set_pct", "xbar_set_mhz", "xbar_eff_mhz", "video_set_mhz", "video_eff_mhz",
                "driver_v", "board_w_reported", "nvml_reasons", "nvapi_perf_decrease" };
            foreach (string name in Program.FlagNames)
                h.Add("flag_" + string.Join("_", name.Split(new[] { ' ', '/' }, StringSplitOptions.RemoveEmptyEntries)).ToLowerInvariant());
            for (int i = 0; i < 9; i++) h.Add(i == 0 ? "temp_gpu_c" : i == 1 ? "temp_hotspot_c" : "temp_ch" + i + "_c");
            h.AddRange(new[] { "vrm_reg_3b", "vrm_reg_35", "vrm_iout_raw", "vrm_vout_v" });
            foreach (int c in channels) h.AddRange(new[] { "ch" + c + "_w", "ch" + c + "_a", "ch" + c + "_v" });
            columns = h.Count; Put(h);
            foreach (string[] e in pending) PutEvent(e);
            pending.Clear();
        }
        public static void Write(Sample s, string[] context, Limits limits)
        {
            lock (gate)
            {
                if (writer == null) return;
                if (channels == null) { List<int> found = new List<int>(); foreach (Channel c in s.Channels) found.Add(c.Index); Header(found); }
                List<string> r = new List<string> { Now(), N(clock.Elapsed.TotalSeconds), "", Q(Label),
                    Q(context[0]), Q(context[1]), Q(context[2]), N(limits.Row16W), N(limits.Row13A), Q(context[3]),
                    N(s.SetMhz), N(s.EffMhz), s.SetMhz > 0 ? N(100 * s.EffMhz / s.SetMhz) : "", N(s.XbarSet), N(s.XbarEff), N(s.VideoSet), N(s.VideoEff),
                    N(s.DriverV), N(s.BoardW), s.MaskValid ? "0x" + s.Mask.ToString("X") : "", s.DecreaseValid ? "0x" + s.Decrease.ToString("X") : "" };
                bool[] f = Program.Flags(s);
                for (int i = 0; i < f.Length; i++) { bool known = i < 11 ? s.MaskValid : i == 11 ? s.DecreaseValid : s.Faults >= 0; r.Add(known ? (f[i] ? "1" : "0") : ""); }
                foreach (double t in s.Temps) r.Add(N(t));
                r.AddRange(new[] { Hx(s.Faults), Hx(s.PhaseOcl), s.Iout < 0 ? "" : s.Iout.ToString(Inv), N(s.Vout) });
                foreach (int index in channels)
                {
                    Channel c = s.Channels.Find(delegate(Channel x) { return x.Index == index; });
                    r.AddRange(c == null ? new[] { "", "", "" } : new[] { N(c.W), N(c.A), N(c.V) });
                }
                Put(r); Rows++;
            }
        }
        static void PutEvent(string[] e)
        {
            string[] r = new string[columns]; r[0] = e[0]; r[1] = e[1]; r[2] = Q(e[2]); r[3] = Q(e[3]); Put(r); Rows++;
        }
        // A row with only the time and a message: read failures and row 16 changes.
        public static void Event(string text)
        {
            lock (gate)
            {
                if (writer == null) return;
                string[] e = { Now(), N(clock.Elapsed.TotalSeconds), text, Label };
                if (channels == null) pending.Add(e); else PutEvent(e);
            }
        }
    }

    sealed class Series { public string Name; public Brush Color; public List<double> Values = new List<double>(); public bool Dashed; }

    sealed class Plot : FrameworkElement
    {
        public const int Points = 300;                       // 60 s at 5 samples per second
        public string Title = "", Unit = "";
        public double MinSpan = 1, Step = 1;
        public double Limit = double.NaN;
        public string LimitName = "";
        public double LimitFloor = 100;                      // a limit up to this value is always drawn to scale
        public bool ShowRatio;                               // hover box: second series as a share of the first
        internal double HoverX = double.NaN;                // mouse position over the plot, NaN when outside
        readonly List<DateTime> times = new List<DateTime>();
        public readonly List<Series> All = new List<Series>();
        static readonly Typeface Face = new Typeface("Consolas");
        static Brush B(string hex) { SolidColorBrush b = new SolidColorBrush((Color)ColorConverter.ConvertFromString(hex)); b.Freeze(); return b; }

        public Series Add(string name, string color) { Series s = new Series { Name = name, Color = B(color) }; All.Add(s); return s; }
        public void Push(params double[] values)
        {
            for (int i = 0; i < All.Count; i++) { All[i].Values.Add(values[i]); if (All[i].Values.Count > Points) All[i].Values.RemoveAt(0); }
            times.Add(DateTime.Now); if (times.Count > Points) times.RemoveAt(0);
            InvalidateVisual();
        }
        public void Reset() { foreach (Series s in All) s.Values.Clear(); times.Clear(); InvalidateVisual(); }
        protected override void OnMouseMove(System.Windows.Input.MouseEventArgs e) { base.OnMouseMove(e); HoverX = e.GetPosition(this).X; InvalidateVisual(); }
        protected override void OnMouseLeave(System.Windows.Input.MouseEventArgs e) { base.OnMouseLeave(e); HoverX = double.NaN; InvalidateVisual(); }
        // The sample nearest the mouse: a cursor line, a dot on each trace and a box with the time and values.
        void Hover(DrawingContext dc, Rect area, double lo, double hi)
        {
            if (double.IsNaN(HoverX) || times.Count == 0 || HoverX < area.Left || HoverX > area.Right) return;
            double spacing = area.Width / (Points - 1);
            int i = times.Count - 1 - (int)Math.Round((area.Right - HoverX) / spacing);
            if (i < 0 || i >= times.Count) return;
            double x = area.Right - (times.Count - 1 - i) * spacing;
            dc.DrawLine(new Pen(B("#8FA6B5"), 1), new Point(x, area.Top), new Point(x, area.Bottom));
            List<string> lines = new List<string> { times[i].ToString("HH:mm:ss.f", CultureInfo.InvariantCulture) };
            List<Brush> colors = new List<Brush> { B("#8FA6B5") };
            foreach (Series s in All)
            {
                double v = s.Values[i];
                lines.Add(string.Format(CultureInfo.InvariantCulture, "{0,-8}{1,8} {2}", s.Name, double.IsNaN(v) ? "-" : v.ToString(Step < 1 ? "0.000" : "0.0", CultureInfo.InvariantCulture), Unit));
                colors.Add(s.Color);
                if (!double.IsNaN(v)) dc.DrawEllipse(s.Color, null, new Point(x, area.Bottom - (v - lo) / (hi - lo) * area.Height), 3, 3);
            }
            if (ShowRatio && All.Count > 1 && All[0].Values[i] > 0 && !double.IsNaN(All[1].Values[i]))
            {
                lines.Add(string.Format(CultureInfo.InvariantCulture, "{0,-8}{1,8:0.0} %", All[1].Name + "/" + All[0].Name, 100 * All[1].Values[i] / All[0].Values[i]));
                colors.Add(B("#EAF4FA"));
            }
            double width = 0; List<FormattedText> text = new List<FormattedText>();
            for (int n = 0; n < lines.Count; n++)
            {
                FormattedText f = new FormattedText(lines[n], CultureInfo.InvariantCulture, FlowDirection.LeftToRight, Face, 13, colors[n]);
                text.Add(f); width = Math.Max(width, f.WidthIncludingTrailingWhitespace);
            }
            Rect box = new Rect(x + 10, area.Top + 4, width + 14, 16 * lines.Count + 8);
            if (box.Right > area.Right) box.X = x - 10 - box.Width;
            dc.DrawRectangle(B("#EE05080A"), new Pen(B("#39505C"), 1), box);
            for (int n = 0; n < text.Count; n++) dc.DrawText(text[n], new Point(box.X + 7, box.Y + 4 + 16 * n));
        }
        void Text(DrawingContext dc, string text, Brush brush, double x, double y, bool right)
        {
            FormattedText f = new FormattedText(text, CultureInfo.InvariantCulture, FlowDirection.LeftToRight, Face, 11, brush);
            dc.DrawText(f, new Point(right ? x - f.Width : x, y));
        }
        protected override void OnRender(DrawingContext dc)
        {
            double w = ActualWidth, h = ActualHeight; if (w < 120 || h < 50) return;
            Rect area = new Rect(46, 18, w - 52, h - 24);
            dc.DrawRectangle(B("#0A0E12"), new Pen(B("#233039"), 1), area);
            double lo = double.MaxValue, hi = double.MinValue;
            foreach (Series s in All) foreach (double v in s.Values) if (!double.IsNaN(v)) { lo = Math.Min(lo, v); hi = Math.Max(hi, v); }
            bool showLimit = !double.IsNaN(Limit) && Limit <= Math.Max(LimitFloor, 2 * hi);
            if (showLimit) { lo = Math.Min(lo, Limit); hi = Math.Max(hi, Limit); }
            if (lo > hi) { lo = 0; hi = MinSpan; }
            lo = Math.Floor(lo / Step) * Step; hi = Math.Ceiling(hi / Step) * Step;
            if (hi - lo < MinSpan) hi = lo + MinSpan;
            Pen grid = new Pen(B("#18222A"), 1);
            for (int i = 0; i <= 4; i++)
            {
                double y = area.Bottom - area.Height * i / 4;
                dc.DrawLine(grid, new Point(area.Left, y), new Point(area.Right, y));
                if (i % 2 == 0) Text(dc, (lo + (hi - lo) * i / 4).ToString(Step < 1 ? "0.00" : "0", CultureInfo.InvariantCulture), B("#5E7280"), area.Left - 4, y - 7, true);
            }
            for (int i = 1; i < 6; i++) { double gx = area.Left + area.Width * i / 6; dc.DrawLine(grid, new Point(gx, area.Top), new Point(gx, area.Bottom)); }
            Text(dc, Title + " [" + Unit + "]", B("#8FA6B5"), area.Left, 2, false);
            double x = area.Right;
            for (int i = All.Count - 1; i >= 0; i--)
            {
                Series s = All[i];
                string last = s.Values.Count == 0 || double.IsNaN(s.Values[s.Values.Count - 1]) ? "-" : s.Values[s.Values.Count - 1].ToString(Step < 1 ? "0.000" : "0.0", CultureInfo.InvariantCulture);
                string label = s.Name + " " + last;
                Text(dc, label, s.Color, x, 2, true); x -= label.Length * 6.1 + 16;
            }
            dc.PushClip(new RectangleGeometry(area));
            if (!double.IsNaN(Limit) && !showLimit) Text(dc, LimitName + " " + Limit.ToString("0.0", CultureInfo.InvariantCulture) + " (off scale)", B("#FF5A4E"), area.Left + 4, area.Top + 2, false);
            if (showLimit)
            {
                Pen p = new Pen(B("#FF5A4E"), 1.2) { DashStyle = DashStyles.Dash };
                double y = area.Bottom - (Limit - lo) / (hi - lo) * area.Height;
                dc.DrawLine(p, new Point(area.Left, y), new Point(area.Right, y));
                Text(dc, LimitName + " " + Limit.ToString("0.0", CultureInfo.InvariantCulture), B("#FF5A4E"), area.Left + 4, y - 13, false);
            }
            foreach (Series s in All)
            {
                StreamGeometry g = new StreamGeometry();
                using (StreamGeometryContext c = g.Open())
                {
                    bool down = false;
                    for (int i = 0; i < s.Values.Count; i++)
                    {
                        if (double.IsNaN(s.Values[i])) { down = false; continue; }
                        Point pt = new Point(area.Right - (s.Values.Count - 1 - i) * area.Width / (Points - 1), area.Bottom - (s.Values[i] - lo) / (hi - lo) * area.Height);
                        if (!down) { c.BeginFigure(pt, false, false); down = true; } else c.LineTo(pt, true, false);
                    }
                }
                dc.DrawGeometry(null, new Pen(s.Color, 1.3), g);
            }
            dc.Pop();
            Hover(dc, area, lo, hi);
        }
    }

    public static class Program
    {
        const string Xaml = @"
<Grid xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'
      Background='#05080A' TextElement.FontFamily='Consolas' TextElement.FontSize='12' TextElement.Foreground='#C9D8E2'>
  <Grid.Resources>
    <Style x:Key='Panel' TargetType='Border'><Setter Property='Background' Value='#0D1318'/><Setter Property='BorderBrush' Value='#233039'/><Setter Property='BorderThickness' Value='1'/><Setter Property='Padding' Value='9,6'/><Setter Property='Margin' Value='3'/></Style>
    <Style x:Key='Head' TargetType='TextBlock'><Setter Property='Foreground' Value='#3FD0C9'/><Setter Property='FontSize' Value='11'/><Setter Property='Margin' Value='0,0,0,4'/></Style>
    <Style x:Key='Key' TargetType='TextBlock'><Setter Property='Foreground' Value='#5E7280'/><Setter Property='FontSize' Value='10.5'/></Style>
    <Style x:Key='Big' TargetType='TextBlock'><Setter Property='FontSize' Value='22'/><Setter Property='Foreground' Value='#EAF4FA'/></Style>
    <Style TargetType='Button'><Setter Property='Background' Value='#14313A'/><Setter Property='Foreground' Value='#7FF0E8'/><Setter Property='BorderBrush' Value='#3FD0C9'/><Setter Property='Padding' Value='10,4'/></Style>
  </Grid.Resources>
  <Grid Margin='8'>
    <Grid.RowDefinitions><RowDefinition Height='Auto'/><RowDefinition Height='Auto'/><RowDefinition Height='*'/><RowDefinition Height='Auto'/></Grid.RowDefinitions>
    <DockPanel Margin='3,0,3,4'>
      <StackPanel DockPanel.Dock='Right' VerticalAlignment='Center'>
        <TextBlock x:Name='Badge' FontSize='15' FontWeight='Bold' HorizontalAlignment='Right' Text='INIT'/>
        <Button x:Name='Log' Content='START LOG' HorizontalAlignment='Right' Margin='0,4,0,2'/>
        <TextBlock x:Name='LogInfo' Style='{StaticResource Key}' HorizontalAlignment='Right' Text=' '/>
      </StackPanel>
      <StackPanel><TextBlock FontSize='17' FontWeight='Bold' Foreground='#EAF4FA' Text='RTX3050 // EFFCLOCK MONITOR'/><TextBlock x:Name='Id' Style='{StaticResource Key}' Text='checking card...'/><TextBlock Foreground='#FFC247' FontSize='11' Text='FOR THE EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) ONLY'/><TextBlock x:Name='Settings' Style='{StaticResource Key}'/></StackPanel>
    </DockPanel>
    <UniformGrid x:Name='Strip' Grid.Row='1' Rows='1'/>
    <Grid Grid.Row='2'>
      <Grid.ColumnDefinitions><ColumnDefinition Width='*'/><ColumnDefinition Width='430'/></Grid.ColumnDefinitions>
      <Border Style='{StaticResource Panel}'><UniformGrid x:Name='Plots' Columns='1'/></Border>
      <DockPanel Grid.Column='1'>
        <Border DockPanel.Dock='Bottom' Style='{StaticResource Panel}'><StackPanel>
          <TextBlock Style='{StaticResource Head}' Text='ROW 16  hardware threshold, channel 18'/>
          <StackPanel Orientation='Horizontal'><TextBlock x:Name='Row16' Style='{StaticResource Big}' Text='--.- W' Width='92'/>
            <TextBox x:Name='Target' Width='56' Text='45' Background='#05080A' Foreground='#EAF4FA' BorderBrush='#39505C' VerticalContentAlignment='Center' CaretBrush='#EAF4FA'/><TextBlock Text=' W  ' VerticalAlignment='Center'/>
            <Button x:Name='Apply' Content='APPLY' IsEnabled='False'/><Button x:Name='Stock' Content='STOCK 37.5' Margin='6,0,0,0' IsEnabled='False'/></StackPanel>
          <TextBlock Style='{StaticResource Key}' TextWrapping='Wrap' Margin='0,5,0,0' Text='Restarts the GPU. Raising may remove regulator protection. Reload mVolt+ settings afterwards.'/>
          <StackPanel Orientation='Horizontal' Margin='0,5,0,0'><TextBlock Style='{StaticResource Head}' Margin='0' VerticalAlignment='Center' Text='ROW 13  core current limit  '/>
            <TextBlock x:Name='Row13' FontSize='15' Foreground='#EAF4FA' VerticalAlignment='Center' Text='--- A' Width='62'/>
            <Button x:Name='Reread' Content='RE-READ LIMITS' Padding='8,1' IsEnabled='False' ToolTip='Reads the running VBIOS again, for example after changing the core current limit in mVolt+'/></StackPanel>
        </StackPanel></Border>
        <Border DockPanel.Dock='Top' Style='{StaticResource Panel}'><StackPanel><TextBlock Style='{StaticResource Head}' Text='LIMITER FLAGS          now   share of last 60 s'/><TextBlock x:Name='Flags'/></StackPanel></Border>
        <Border DockPanel.Dock='Top' Style='{StaticResource Panel}'><StackPanel><TextBlock Style='{StaticResource Head}' Text='VOLTAGE CONTROLLER'/><TextBlock x:Name='Vrm'/></StackPanel></Border>
        <Border Style='{StaticResource Panel}'><StackPanel><TextBlock Style='{StaticResource Head}' Text='POWER MONITOR  (as reported)'/><TextBlock x:Name='Power'/></StackPanel></Border>
      </DockPanel>
    </Grid>
    <TextBlock x:Name='Status' Grid.Row='3' Style='{StaticResource Key}' Margin='3,3,0,0'/>
  </Grid>
</Grid>";

        static FrameworkElement root;
        static T Find<T>(string name) where T : class { return root.FindName(name) as T; }
        static readonly Dictionary<string, TextBlock> readouts = new Dictionary<string, TextBlock>();
        static Plot clockPlot, powerPlot, currentPlot, voltPlot, tempPlot;
        static Plot[] Plots { get { return new[] { clockPlot, powerPlot, currentPlot, voltPlot, tempPlot }; } }
        static readonly Queue<bool[]> flagHistory = new Queue<bool[]>();
        static readonly DateTime[] lastSeen = new DateTime[32];
        static volatile bool paused, quit, rowRequested = true;
        static volatile Limits limits = new Limits(); static volatile string settings = ""; static int settingsBusy;
        internal static string LogFolder { get { return Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "logs"); } }
        static string[] Context() { return new[] { Gpu.CardId, Gpu.Driver, Gpu.Vbios, settings }; }
        static Process job;
        static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
        static Brush Hex(string h) { return (Brush)new BrushConverter().ConvertFromString(h); }
        static string F(double v, string format) { return double.IsNaN(v) ? "-" : v.ToString(format, Inv); }

        // source and name
        internal static readonly string[] FlagNames = { "nvml  IDLE", "nvml  APP_CLOCKS", "nvml  SW_POWER_CAP", "nvml  HW_SLOWDOWN", "nvml  SYNC_BOOST", "nvml  SW_THERMAL", "nvml  HW_THERMAL",
            "nvml  HW_POWER_BRAKE", "nvml  DISPLAY_CLOCK", "nvml  BOARD_LIMIT", "nvml  RELIABILITY", "nvapi THERMAL_PROTECT", "vrm   CHANNEL_OCL", "vrm   TOTAL_OCP", "vrm   OTP/OVP/UVP" };

        internal static bool[] Flags(Sample s)
        {
            bool[] f = new bool[FlagNames.Length];
            for (int i = 0; i < 11; i++) f[i] = (s.Mask & (1UL << i)) != 0;
            f[11] = (s.Decrease & 1) != 0;
            if (s.Faults >= 0) { f[12] = (s.Faults & 0x20) != 0; f[13] = (s.Faults & 0x40) != 0; f[14] = (s.Faults & 0x98) != 0; }
            return f;
        }

        static void BuildUi()
        {
            root = (FrameworkElement)XamlReader.Parse(Xaml);
            System.Windows.Controls.Primitives.UniformGrid strip = Find<System.Windows.Controls.Primitives.UniformGrid>("Strip");
            foreach (string name in new[] { "EFF/SET %", "GPC SET MHz", "GPC EFF MHz", "CH18 W", "CH19 A", "VOUT V", "HOTSPOT C", "BOARD W*" })
            {
                StackPanel p = new StackPanel();
                p.Children.Add(new TextBlock { Text = name, Style = (Style)((Grid)root).Resources["Key"] });
                TextBlock value = new TextBlock { Text = "-", Style = (Style)((Grid)root).Resources["Big"] };
                p.Children.Add(value); readouts[name] = value;
                strip.Children.Add(new Border { Child = p, Style = (Style)((Grid)root).Resources["Panel"] });
            }
            clockPlot = new Plot { Title = "GPC CLOCK", Unit = "MHz", MinSpan = 500, Step = 250, ShowRatio = true };
            clockPlot.Add("set", "#7C93A3"); clockPlot.Add("eff", "#7CFF6B");
            powerPlot = new Plot { Title = "POWER CHANNEL 18", Unit = "W", MinSpan = 20, Step = 5, LimitName = "row16" };
            powerPlot.Add("ch18", "#FFC247");
            currentPlot = new Plot { Title = "CORE CURRENT CHANNEL 19", Unit = "A", MinSpan = 50, Step = 25, LimitName = "row13", LimitFloor = 150 };
            currentPlot.Add("ch19", "#C79BFF");
            voltPlot = new Plot { Title = "CORE VOLTAGE", Unit = "V", MinSpan = 0.2, Step = 0.05 };
            voltPlot.Add("driver", "#7C93A3"); voltPlot.Add("vrm", "#3FD0C9");
            tempPlot = new Plot { Title = "TEMPERATURE", Unit = "C", MinSpan = 20, Step = 5 };
            tempPlot.Add("gpu", "#6BB8FF"); tempPlot.Add("hotspot", "#FF7AA2");
            foreach (Plot p in Plots) Find<System.Windows.Controls.Primitives.UniformGrid>("Plots").Children.Add(p);
            Find<TextBlock>("Status").Text = "* reported board power; about half of actual on this shunt-modded card.  Sampling 5 Hz: short events can be missed.";
        }

        static void Show(Sample s)
        {
            bool loaded = s.SetMhz >= 1000;
            double ratio = s.SetMhz > 0 ? 100 * s.EffMhz / s.SetMhz : double.NaN;
            bool[] f = Flags(s);
            readouts["EFF/SET %"].Text = loaded ? F(ratio, "0.0") : "idle";
            readouts["EFF/SET %"].Foreground = Hex(loaded && (ratio < 97 || f[6]) ? "#FFC247" : "#7CFF6B");
            readouts["GPC SET MHz"].Text = F(s.SetMhz, "0"); readouts["GPC EFF MHz"].Text = F(s.EffMhz, "0");
            readouts["CH18 W"].Text = F(s.Ch18, "0.0"); readouts["VOUT V"].Text = F(s.Vout, "0.00");
            readouts["CH19 A"].Text = F(s.Ch19A, "0.0");
            readouts["CH19 A"].Foreground = Hex(s.Ch19A >= 0.98 * limits.Row13A ? "#FFC247" : "#EAF4FA");   // within 2% of the limit
            readouts["HOTSPOT C"].Text = F(s.Temps[1], "0.0"); readouts["BOARD W*"].Text = F(s.BoardW, "0.0");
            clockPlot.Push(s.SetMhz, s.EffMhz); powerPlot.Push(s.Ch18); currentPlot.Push(s.Ch19A); voltPlot.Push(s.DriverV, s.Vout); tempPlot.Push(s.Temps[0], s.Temps[1]);

            flagHistory.Enqueue(f); while (flagHistory.Count > Plot.Points) flagHistory.Dequeue();
            TextBlock flags = Find<TextBlock>("Flags"); flags.Inlines.Clear();
            for (int i = 0; i < FlagNames.Length; i++)
            {
                if (f[i]) lastSeen[i] = DateTime.Now;
                bool held = (DateTime.Now - lastSeen[i]).TotalSeconds < 1.0;        // keep short events visible
                int count = 0; foreach (bool[] h in flagHistory) if (h[i]) count++;
                double share = 100.0 * count / flagHistory.Count;
                string color = held ? (i == 0 ? "#7CFF6B" : "#FFC247") : (count > 0 ? "#8FA6B5" : "#3C4B55");
                flags.Inlines.Add(new Run(string.Format(Inv, "{0,-22} {1}  {2,5:0.0}%{3}", FlagNames[i], held ? "[#]" : "[ ]", share, i < FlagNames.Length - 1 ? "\n" : "")) { Foreground = Hex(color) });
            }
            Find<TextBlock>("Vrm").Text = s.Faults < 0 ? "not readable" : string.Format(Inv,
                "0x3B {0,4}  active phases {1}\n0x35 {2,4}  per-phase current limit\n0x2C {3,4}  IOUT      0x2D VOUT {4} V",
                "0x" + s.Faults.ToString("X2"), (s.Faults & 7) + 1, "0x" + s.PhaseOcl.ToString("X2"), s.Iout, F(s.Vout, "0.00"));
            StringBuilder table = new StringBuilder(" ch rail        W        A        V");
            foreach (Channel c in s.Channels) table.AppendFormat(Inv, "\n{0}{1,2} {2,4} {3,8:0.00} {4,8:0.00} {5,8:0.000}", c.Index == 18 ? ">" : " ", c.Index, c.Rail, c.W, c.A, c.V);
            table.AppendFormat(Inv, "\nxbar {0:0}/{1:0}  video {2:0}/{3:0} MHz (set/eff)", s.XbarSet, s.XbarEff, s.VideoSet, s.VideoEff);
            Find<TextBlock>("Power").Text = table.ToString();
            TextBlock badge = Find<TextBlock>("Badge");
            if (f[3] || f[6]) { badge.Text = "HW SLOWDOWN"; badge.Foreground = Hex("#FF5A4E"); }
            else if (f[2]) { badge.Text = "SW POWER CAP"; badge.Foreground = Hex("#FFC247"); }
            else { badge.Text = loaded ? "NO LIMIT FLAGGED" : "IDLE"; badge.Foreground = Hex("#7CFF6B"); }
        }

        static void ShowCard()
        {
            Find<TextBlock>("Id").Text = Gpu.CardId + (Gpu.Supported ? "  VBIOS 94.06.37.00.ed  uP9512R @ i2c2:0x25" : "  UNSUPPORTED CARD: controller reads and row 16 control are off");
            Find<Button>("Apply").IsEnabled = Find<Button>("Stock").IsEnabled = Find<Button>("Reread").IsEnabled = Gpu.Supported && job == null;
        }

        static void ShowLimits(Limits read)
        {
            Find<TextBlock>("Row16").Text = double.IsNaN(read.Row16W) ? "unknown" : F(read.Row16W, "0.0") + " W";
            Find<TextBlock>("Row13").Text = double.IsNaN(read.Row13A) ? "unknown" : F(read.Row13A, "0.#") + " A";
            powerPlot.Limit = read.Row16W; currentPlot.Limit = read.Row13A;
            powerPlot.InvalidateVisual(); currentPlot.InvalidateVisual();
        }

        internal static string MVoltSettings()
        {
            try
            {
                string exe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads\\mVolt+.exe");
                ProcessStartInfo i = new ProcessStartInfo(exe, "--status") { UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true };
                using (Process p = Process.Start(i))
                {
                    string text = p.StandardOutput.ReadToEnd(); p.WaitForExit(5000);
                    Dictionary<string, object> j = (Dictionary<string, object>)new JavaScriptSerializer().DeserializeObject(text);
                    Dictionary<string, object> o = (Dictionary<string, object>)j["nvvdd_offsets_uv"];
                    Dictionary<string, object> power = (Dictionary<string, object>)j["power_limits"];
                    return string.Format(Inv, "mVolt+: core {0:+0;-0;0} MHz  VMIN {1} mV  REL {2} mV  ALT {3} mV  XOC {4}  power {5} W",
                        Convert.ToInt32(j["core_offset_mhz"]), Convert.ToDouble(o["vmin"]) / 1000, Convert.ToDouble(o["rel"]) / 1000, Convert.ToDouble(o["alt"]) / 1000,
                        (bool)j["xoc"] ? "on" : "off", Convert.ToDouble(power["enforced_mw"]) / 1000);
                }
            }
            catch (Exception) { return "mVolt+ settings unavailable"; }
        }

        static void Poll(Dispatcher ui)
        {
            bool open = false; DateTime nextSettings = DateTime.MinValue;
            while (!quit)
            {
                if (paused) { if (open) { try { Gpu.Close(); } catch (Exception) { } open = false; } Thread.Sleep(200); continue; }
                Stopwatch w = Stopwatch.StartNew();
                try
                {
                    if (!open) { Gpu.Open(); open = true; rowRequested = true; }
                    if (rowRequested)
                    {
                        rowRequested = false;
                        Limits read = Gpu.ReadLimits(); limits = read;
                        Recorder.Event(string.Format(Inv, "limits read: row 13 {0} A, row 16 {1} W", F(read.Row13A, "0.###"), F(read.Row16W, "0.###")));
                        ui.BeginInvoke(new Action(delegate { ShowCard(); ShowLimits(read); }));
                    }
                    Sample s = Gpu.Read();
                    Recorder.Write(s, Context(), limits);
                    ui.BeginInvoke(new Action(delegate { if (!paused) Show(s); }));
                    if (DateTime.Now >= nextSettings && Interlocked.CompareExchange(ref settingsBusy, 1, 0) == 0)
                    {
                        nextSettings = DateTime.Now.AddSeconds(10);
                        ThreadPool.QueueUserWorkItem(delegate
                        {
                            string text = MVoltSettings(); settings = text; Interlocked.Exchange(ref settingsBusy, 0);
                            ui.BeginInvoke(new Action(delegate { Find<TextBlock>("Settings").Text = text; }));
                        });
                    }
                }
                catch (Exception e)
                {
                    open = false; string message = e.Message;
                    Recorder.Event("GPU read failed: " + message);
                    ui.BeginInvoke(new Action(delegate { Find<TextBlock>("Badge").Text = "NO GPU DATA"; Find<TextBlock>("Status").Text = "GPU read failed: " + message + "  (retrying)"; }));
                    Thread.Sleep(2000);
                }
                Thread.Sleep((int)Math.Max(10, 200 - w.ElapsedMilliseconds));
            }
            try { Gpu.Close(); } catch (Exception) { }
        }

        static string FindScript()
        {
            string here = AppDomain.CurrentDomain.BaseDirectory;
            foreach (string folder in new[] { here, Path.Combine(here, "..\\tools") })
            {
                string p = Path.GetFullPath(Path.Combine(folder, "Set-Row16.ps1"));
                if (File.Exists(p)) return p;
            }
            return null;
        }

        static void ChangeRow16(string text)
        {
            double watts; string script = FindScript(); TextBlock status = Find<TextBlock>("Status");
            if (!double.TryParse(text, NumberStyles.Float, Inv, out watts) || !(watts >= 33 && watts <= 4294967)) { status.Text = "Enter a row 16 value of 33 W or more (use a dot for decimals)."; return; }
            if (script == null) { status.Text = "Set-Row16.ps1 not found next to the exe or in ..\\tools."; return; }
            string arguments = "/c powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"" + script + "\" -Watts " + watts.ToString(Inv) + " & pause";
            Recorder.Event("row 16 change started: " + watts.ToString(Inv) + " W requested");
            limits = new Limits(); paused = true;
            job = Process.Start(new ProcessStartInfo("cmd.exe", arguments) { UseShellExecute = false });
            Find<Button>("Apply").IsEnabled = Find<Button>("Stock").IsEnabled = Find<Button>("Reread").IsEnabled = false;
            Find<TextBlock>("Badge").Text = "CHANGING ROW 16"; Find<TextBlock>("Badge").Foreground = Hex("#FFC247");
            status.Text = "Answer in the console window; press a key there when it finishes. Telemetry is paused.";
        }

        static void ToggleLog()
        {
            if (Recorder.Active) Recorder.Stop();
            else
            {
                try { Recorder.Start(LogFolder); }
                catch (Exception e) { Recorder.Error = e.Message; }
            }
            ShowLog();
        }
        static void ShowLog()
        {
            bool active = Recorder.Active;
            Find<Button>("Log").Content = active ? "STOP LOG" : "START LOG";
            string name = Recorder.FilePath.Length == 0 ? "" : "logs\\" + Path.GetFileName(Recorder.FilePath);
            TextBlock info = Find<TextBlock>("LogInfo");
            info.Text = Recorder.Error.Length > 0 ? "log error: " + Recorder.Error
                : active ? "REC " + name + "  " + Recorder.Rows + " rows" : name.Length > 0 ? "saved " + name : " ";
            info.Foreground = Hex(Recorder.Error.Length > 0 || active ? "#FF5A4E" : "#5E7280");
        }

        static void Snapshot(string path)
        {
            const int width = 1280, height = 840;
            root.Measure(new Size(width, height)); root.Arrange(new Rect(0, 0, width, height)); root.UpdateLayout();
            Gpu.Open(); ShowCard(); limits = Gpu.ReadLimits(); ShowLimits(limits); Find<TextBlock>("Settings").Text = MVoltSettings();
            for (int i = 0; i < 40; i++) { Show(Gpu.Read()); Thread.Sleep(100); }
            Gpu.Close(); root.UpdateLayout();
            RenderTargetBitmap bitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32); bitmap.Render(root);
            PngBitmapEncoder png = new PngBitmapEncoder(); png.Frames.Add(BitmapFrame.Create(bitmap));
            using (FileStream f = File.Create(path)) png.Save(f);
        }

        [STAThread]
        public static int Main(string[] args)
        {
            try
            {
                BuildUi();
                if (args.Length == 2 && args[0] == "--snapshot") { Snapshot(args[1]); return 0; }
                Window window = new Window { Title = "RTX3050 // EFFCLOCK MONITOR", Content = root, Width = 1296, Height = 880, MinWidth = 1100, MinHeight = 720,
                    Background = Hex("#05080A"), WindowStartupLocation = WindowStartupLocation.CenterScreen };
                if (window.Height > SystemParameters.WorkArea.Height) window.WindowState = WindowState.Maximized;
                Find<Button>("Apply").Click += delegate { ChangeRow16(Find<TextBox>("Target").Text); };
                Find<Button>("Stock").Click += delegate { ChangeRow16("37.5"); };
                Find<Button>("Log").Click += delegate { ToggleLog(); };
                Find<Button>("Reread").Click += delegate { rowRequested = true; };
                DispatcherTimer watch = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
                watch.Tick += delegate
                {
                    ShowLog();
                    if (job == null || !job.HasExited) return;
                    job = null; Recorder.Event("row 16 job closed"); paused = false; rowRequested = true;
                    foreach (Plot p in Plots) p.Reset();
                    flagHistory.Clear();
                    Find<Button>("Apply").IsEnabled = Find<Button>("Stock").IsEnabled = Find<Button>("Reread").IsEnabled = true;
                    Find<TextBlock>("Status").Text = "Row 16 job finished. Reload your mVolt+ settings.";
                };
                Thread poller = new Thread(delegate() { Poll(window.Dispatcher); }) { IsBackground = true };
                window.Loaded += delegate { poller.Start(); watch.Start(); };
                window.Closed += delegate { quit = true; poller.Join(1500); Recorder.Stop(); };
                new Application().Run(window);
                return 0;
            }
            catch (Exception e)
            {
                try { File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "effclock-error.txt"), e.ToString()); } catch (Exception) { }
                if (args.Length == 0) MessageBox.Show(e.Message, "EffClock monitor");
                return 1;
            }
        }
    }
}
