// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
//
// effclock.exe: the console side of the monitor, for debugging sessions. It uses the same read-only telemetry and CSV
// recorder as the window (EffClockMonitor.cs) and never changes a GPU setting.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;

namespace EffClockMonitor
{
    public static class Cli
    {
        const string Usage = @"effclock: record and compare GPU effective clock telemetry (run from an administrator prompt)

  effclock info                                   show the card, limits, settings and one reading of everything
  effclock log [options]                          record until Ctrl+C or Q; any other key adds a mark
  effclock run [options] -- <program> [args]      record while a program (a load) runs
  effclock summary <log.csv> [more.csv ...]       compare saved logs, one column per label

Options for log and run:
  --seconds <n>      stop after n seconds (run: the program is then closed)
  --interval <ms>    time between samples, default 200, minimum 20
  --label <text>     name for the first segment; a mark starts the next one
  --out <file.csv>   output file (default: logs\effclock_<time>.csv next to effclock.exe)

Stop logging before changing row 16: an open driver connection can get in the way of the GPU restart.";

        static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
        static volatile bool stop;

        public static int Main(string[] args)
        {
            try
            {
                if (args.Length == 0) { Console.WriteLine(Usage); return 2; }
                switch (args[0])
                {
                    case "info": if (args.Length != 1) break; return Info();
                    case "summary": if (args.Length < 2) break; return Summary(new List<string>(args).GetRange(1, args.Length - 1));
                    case "log":
                    case "run": return Record(args);
                }
                Console.WriteLine(Usage); return 2;
            }
            catch (Exception e) { Console.Error.WriteLine("error: " + e.Message); return 1; }
        }

        static string N(double v, string format) { return double.IsNaN(v) ? "-" : v.ToString(format, Inv); }

        static int Info()
        {
            Gpu.Open();
            Limits limits = Gpu.ReadLimits(); Sample s = Gpu.Read();
            Console.WriteLine("card    " + Gpu.CardId + (Gpu.Supported ? "" : "  (unsupported: no controller reads, no row 13 / 16 values)"));
            Console.WriteLine("driver  " + Gpu.Driver + "    vbios " + Gpu.Vbios);
            Console.WriteLine("row 13  {0} A core current limit   (channel 19 now {1} A)", N(limits.Row13A, "0.#"), N(s.Ch19A, "0.0"));
            Console.WriteLine("row 16  {0} W threshold            (channel 18 now {1} W)", N(limits.Row16W, "0.0"), N(s.Ch18, "0.0"));
            Console.WriteLine(Program.MVoltSettings());
            Console.WriteLine("clocks  gpc {0} / {1}  xbar {2} / {3}  video {4} / {5} MHz (set / effective)",
                N(s.SetMhz, "0"), N(s.EffMhz, "0"), N(s.XbarSet, "0"), N(s.XbarEff, "0"), N(s.VideoSet, "0"), N(s.VideoEff, "0"));
            bool[] f = Program.Flags(s); List<string> active = new List<string>();
            for (int i = 0; i < f.Length; i++) if (f[i]) active.Add(Program.FlagNames[i].Replace("  ", " "));
            Console.WriteLine("flags   {0}   (nvml {1}, nvapi {2})", active.Count == 0 ? "none" : string.Join(", ", active),
                s.MaskValid ? "0x" + s.Mask.ToString("X") : "unread", s.DecreaseValid ? "0x" + s.Decrease.ToString("X") : "unread");
            Console.WriteLine("power   board {0} W as reported, core {1} V", N(s.BoardW, "0.0"), N(s.DriverV, "0.000"));
            Console.WriteLine("temps   gpu {0}  hotspot {1} C", N(s.Temps[0], "0.0"), N(s.Temps[1], "0.0"));
            Console.WriteLine(s.Faults < 0 ? "vrm     not readable" : string.Format(Inv, "vrm     0x3B 0x{0:X2}  0x35 0x{1:X2}  IOUT {2}  VOUT {3} V", s.Faults, s.PhaseOcl, s.Iout, N(s.Vout, "0.00")));
            Console.WriteLine(" ch rail        W        A        V");
            foreach (Channel c in s.Channels) Console.WriteLine(string.Format(Inv, "{0,3} {1,4} {2,8:0.00} {3,8:0.00} {4,8:0.000}", c.Index, c.Rail, c.W, c.A, c.V));
            Gpu.Close(); return 0;
        }

        static string Quote(string a)
        {
            if (a.Length > 0 && a.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return a;
            StringBuilder b = new StringBuilder("\""); int slashes = 0;
            foreach (char c in a)
            {
                if (c == '\\') { slashes++; continue; }
                b.Append('\\', c == '"' ? 2 * slashes + 1 : slashes).Append(c); slashes = 0;
            }
            return b.Append('\\', 2 * slashes).Append('"').ToString();
        }

        static int Record(string[] args)
        {
            bool run = args[0] == "run"; double seconds = 0; int interval = 200; string label = "", output = null;
            List<string> command = new List<string>();
            for (int i = 1; i < args.Length; i++)
            {
                if (run && args[i] == "--") { command.AddRange(new List<string>(args).GetRange(i + 1, args.Length - i - 1)); break; }
                string value = i + 1 < args.Length ? args[i + 1] : null;
                if (value == null) { Console.WriteLine(Usage); return 2; }
                if (args[i] == "--seconds" && double.TryParse(value, NumberStyles.Float, Inv, out seconds) && seconds > 0) i++;
                else if (args[i] == "--interval" && int.TryParse(value, NumberStyles.Integer, Inv, out interval) && interval >= 20) i++;
                else if (args[i] == "--label") { label = value; i++; }
                else if (args[i] == "--out") { output = Path.GetFullPath(value); i++; }
                else { Console.WriteLine(Usage); return 2; }
            }
            if (run && command.Count == 0) { Console.WriteLine(Usage); return 2; }

            // Open the GPU before starting a load, so that a failure does not leave one running unrecorded.
            Gpu.Open(); Limits limits = Gpu.ReadLimits(); string settings = Program.MVoltSettings();
            Recorder.Label = label;
            if (output == null) Recorder.Start(Program.LogFolder); else Recorder.StartFile(output);
            Console.WriteLine("recording to " + Recorder.FilePath);
            Console.WriteLine("row 13 {0} A   row 16 {1} W   {2}", N(limits.Row13A, "0.#"), N(limits.Row16W, "0.0"), settings);
            Console.CancelKeyPress += delegate(object sender, ConsoleCancelEventArgs e) { e.Cancel = true; stop = true; };
            bool keys = !run && !Console.IsInputRedirected;
            if (keys) Console.WriteLine("Q or Ctrl+C stops; any other key adds a mark.");

            Process child = null;
            if (run)
            {
                List<string> quoted = new List<string>();
                for (int i = 1; i < command.Count; i++) quoted.Add(Quote(command[i]));
                try { child = Process.Start(new ProcessStartInfo(command[0], string.Join(" ", quoted)) { UseShellExecute = false }); }
                catch (Exception e) { Recorder.Event("could not start " + command[0] + ": " + e.Message); Recorder.Stop(); throw; }
                Recorder.Event("started: " + command[0] + " " + string.Join(" ", quoted));
            }

            Stopwatch total = Stopwatch.StartNew(), refresh = Stopwatch.StartNew(), shown = Stopwatch.StartNew();
            bool open = true; int marks = 0, settingsBusy = 0;
            while (!stop && Recorder.Active && (seconds <= 0 || total.Elapsed.TotalSeconds < seconds) && (child == null || !child.HasExited))
            {
                Stopwatch w = Stopwatch.StartNew();
                while (keys && Console.KeyAvailable)
                {
                    if (Console.ReadKey(true).Key == ConsoleKey.Q) { stop = true; break; }
                    Recorder.Label = "mark" + (++marks); Recorder.Event("mark " + marks);
                    Console.WriteLine("\nmark " + marks);
                }
                // The mVolt+ status call is slow, so it runs beside the sampling.
                if (refresh.Elapsed.TotalSeconds >= 10 && Interlocked.CompareExchange(ref settingsBusy, 1, 0) == 0)
                {
                    refresh.Restart();
                    ThreadPool.QueueUserWorkItem(delegate { settings = Program.MVoltSettings(); Interlocked.Exchange(ref settingsBusy, 0); });
                }
                try
                {
                    if (!open) { Gpu.Open(); open = true; limits = Gpu.ReadLimits(); Recorder.Event("GPU readable again"); }
                    Sample s = Gpu.Read();
                    Recorder.Write(s, new[] { Gpu.CardId, Gpu.Driver, Gpu.Vbios, settings }, limits);
                    if (!run && !Console.IsOutputRedirected && shown.ElapsedMilliseconds >= 500)
                    {
                        shown.Restart(); bool[] f = Program.Flags(s);
                        Console.Write("\r{0,6:0}s  set {1,5} eff {2,5} MHz {3,6}%  ch18 {4,5} W  ch19 {8,5} A  {5,5} V  hot {6,5} C  {7,-14}", total.Elapsed.TotalSeconds,
                            N(s.SetMhz, "0"), N(s.EffMhz, "0"), s.SetMhz >= 1000 ? N(100 * s.EffMhz / s.SetMhz, "0.0") : "idle", N(s.Ch18, "0.0"),
                            N(s.DriverV, "0.000"), N(s.Temps[1], "0.0"), f[3] || f[6] ? "HW SLOWDOWN" : f[2] ? "SW POWER CAP" : "", N(s.Ch19A, "0.0"));
                    }
                }
                catch (Exception e)
                {
                    open = false; Recorder.Event("GPU read failed: " + e.Message);
                    Console.WriteLine("\nGPU read failed: " + e.Message + " (retrying)"); Thread.Sleep(2000);
                }
                Thread.Sleep((int)Math.Max(1, interval - w.ElapsedMilliseconds));
            }
            if (child != null)
            {
                // Ctrl+C reaches the program too; give it a moment before closing it.
                if (!child.WaitForExit(stop ? 3000 : 0))
                {
                    try { child.Kill(); child.WaitForExit(5000); Recorder.Event("program closed by effclock"); }
                    catch (Exception e) { Recorder.Event("could not close the program: " + e.Message); }
                }
                if (child.HasExited) { Recorder.Event("program exit code " + child.ExitCode); Console.WriteLine("program exit code " + child.ExitCode); }
            }
            Recorder.Stop(); try { Gpu.Close(); } catch (Exception) { }
            if (Recorder.Error.Length > 0) throw new IOException(Recorder.Error);
            Console.WriteLine("\nsaved " + Recorder.Rows + " rows to " + Recorder.FilePath + "\n");
            return Summary(new List<string> { Recorder.FilePath });
        }

        // Splits one CSV line as the recorder writes it: quoted cells, doubled quotes, no line breaks inside a cell.
        static List<string> Split(string line)
        {
            List<string> cells = new List<string>(); StringBuilder cell = new StringBuilder(); bool quoted = false;
            for (int i = 0; i < line.Length; i++)
            {
                char c = line[i];
                if (c == '"') { if (quoted && i + 1 < line.Length && line[i + 1] == '"') { cell.Append('"'); i++; } else quoted = !quoted; }
                else if (c == ',' && !quoted) { cells.Add(cell.ToString()); cell.Length = 0; }
                else cell.Append(c);
            }
            cells.Add(cell.ToString()); return cells;
        }

        sealed class Segment
        {
            public string Name; public int Samples, Events;
            public readonly Dictionary<string, List<double>> Loaded = new Dictionary<string, List<double>>();
        }

        // metric name, column, statistic
        static readonly string[][] Metrics = {
            new[] { "set MHz", "gpc_set_mhz", "mean" }, new[] { "effective MHz", "gpc_eff_mhz", "mean" },
            new[] { "eff/set %", "eff_set_pct", "mean" }, new[] { "eff/set % lowest", "eff_set_pct", "min" },
            new[] { "HW slowdown %", "flag_nvml_hw_slowdown", "share" }, new[] { "HW thermal %", "flag_nvml_hw_thermal", "share" },
            new[] { "thermal protect %", "flag_nvapi_thermal_protect", "share" }, new[] { "SW power cap %", "flag_nvml_sw_power_cap", "share" },
            new[] { "board limit %", "flag_nvml_board_limit", "share" }, new[] { "VRM channel OCL %", "flag_vrm_channel_ocl", "share" },
            new[] { "ch18 W median", "ch18_w", "median" }, new[] { "ch18 W max", "ch18_w", "max" }, new[] { "ch18 A max", "ch18_a", "max" },
            new[] { "row 16 W", "row16_w", "max" },
            new[] { "ch19 A median", "ch19_a", "median" }, new[] { "ch19 A max", "ch19_a", "max" }, new[] { "row 13 A", "row13_a", "max" },
            new[] { "core V (driver)", "driver_v", "mean" }, new[] { "VOUT V (vrm)", "vrm_vout_v", "mean" },
            new[] { "IOUT raw", "vrm_iout_raw", "mean" }, new[] { "board W reported", "board_w_reported", "mean" },
            new[] { "hotspot C max", "temp_hotspot_c", "max" } };

        static string Value(Segment g, string[] metric)
        {
            List<double> v;
            if (!g.Loaded.TryGetValue(metric[1], out v) || v.Count == 0) return "-";
            double sum = 0, low = double.MaxValue, high = double.MinValue;
            foreach (double x in v) { sum += x; low = Math.Min(low, x); high = Math.Max(high, x); }
            double result;
            switch (metric[2])
            {
                case "min": result = low; break;
                case "max": result = high; break;
                case "share": result = 100 * sum / v.Count; break;
                case "median": List<double> s = new List<double>(v); s.Sort(); result = (s[(s.Count - 1) / 2] + s[s.Count / 2]) / 2; break;
                default: result = sum / v.Count; break;
            }
            return result.ToString(metric[1].EndsWith("_v") ? "0.000" : metric[1].EndsWith("_mhz") ? "0" : "0.0", Inv);
        }

        // Statistics use only the samples under load (set clock 1000 MHz or more), so that idle time does not dilute them.
        static int Summary(List<string> files)
        {
            List<Segment> segments = new List<Segment>(); List<string> notes = new List<string>();
            for (int n = 0; n < files.Count; n++)
            {
                Dictionary<string, Segment> byLabel = new Dictionary<string, Segment>();
                using (StreamReader reader = new StreamReader(new FileStream(files[n], FileMode.Open, FileAccess.Read, FileShare.ReadWrite)))
                {
                    string first = reader.ReadLine(); if (first == null) { notes.Add(files[n] + ": empty"); continue; }
                    List<string> header = Split(first);
                    int labelAt = header.IndexOf("label"), eventAt = header.IndexOf("event"), setAt = header.IndexOf("gpc_set_mhz");
                    if (labelAt < 0 || eventAt < 0 || setAt < 0) throw new Exception(files[n] + " is not an effclock log");
                    string line;
                    while ((line = reader.ReadLine()) != null)
                    {
                        List<string> row = Split(line); if (row.Count != header.Count) continue;        // a cut-off last line
                        string label = row[labelAt]; Segment g;
                        if (!byLabel.TryGetValue(label, out g))
                        {
                            string name = label.Length > 0 ? label : "start";
                            if (files.Count > 1) name = (n + 1) + ":" + name;
                            g = new Segment { Name = name }; byLabel[label] = g; segments.Add(g);
                        }
                        if (row[eventAt].Length > 0) { g.Events++; notes.Add(g.Name + "  " + row[0] + "  " + row[eventAt]); continue; }
                        g.Samples++;
                        double set; if (!double.TryParse(row[setAt], NumberStyles.Float, Inv, out set) || set < 1000) continue;
                        foreach (string[] m in Metrics)
                        {
                            int at = header.IndexOf(m[1]); double x;
                            if (at < 0 || !double.TryParse(row[at], NumberStyles.Float, Inv, out x)) continue;
                            // A metric can appear twice (mean and min of one column): add each value once.
                            if (Array.Find(Metrics, delegate(string[] o) { return o[1] == m[1]; }) != m) continue;
                            List<double> v; if (!g.Loaded.TryGetValue(m[1], out v)) g.Loaded[m[1]] = v = new List<double>();
                            v.Add(x);
                        }
                    }
                }
            }
            if (files.Count > 1) for (int n = 0; n < files.Count; n++) Console.WriteLine((n + 1) + " = " + files[n]);
            if (segments.Count == 0) Console.WriteLine("no rows");
            // Four segments per block keep the table readable in a normal console.
            for (int first = 0; first < segments.Count; first += 4)
            {
                List<Segment> part = segments.GetRange(first, Math.Min(4, segments.Count - first));
                Action<string, Func<Segment, string>> line = delegate(string name, Func<Segment, string> cell)
                {
                    Console.Write("{0,-20}", name);
                    foreach (Segment g in part) { string t = cell(g); Console.Write("{0,15}", t.Length > 14 ? t.Substring(0, 14) : t); }
                    Console.WriteLine();
                };
                line("", delegate(Segment g) { return g.Name; });
                line("samples", delegate(Segment g) { return g.Samples.ToString(Inv); });
                line("under load", delegate(Segment g) { List<double> v; return g.Loaded.TryGetValue("gpc_set_mhz", out v) ? v.Count.ToString(Inv) : "0"; });
                foreach (string[] m in Metrics) { string[] metric = m; line(metric[0], delegate(Segment g) { return Value(g, metric); }); }
                Console.WriteLine();
            }
            if (notes.Count > 0) { Console.WriteLine("events:"); foreach (string t in notes) Console.WriteLine("  " + t); }
            return 0;
        }
    }
}
