# rtx3050-tool

**For the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) only** (`10DE:2507`, subsystem `3842:3553`).

Monitor, log and move the effective clock limit found while revisiting
[SkatterBencher #62](https://skatterbencher.com/2023/10/22/skatterbencher-62-nvidia-geforce-rtx-3050-overclocked-to-2220-mhz/):
VBIOS power policy row 16, a hardware threshold that slows the core while the driver reports "HW thermal". Evidence and
open questions: [`docs/findings.md`](docs/findings.md).

**Result: raising row 16 removes most of the effective clock throttle** on the author's card (stock is 37.5 W). In the
FurMark 1080p benchmark, the effective clock went from 74 % of the set clock at stock to 91 % at 45 W and 98 % at 50 W,
and the score rose 15 % and 18 %. **45 W is the highest value that was stable**: see the findings.

> **Warning.** Everything here is specific to this card with VBIOS `94.06.37.00.ed` and a uP9512R controller; the
> measurements were made with a shunt mod. Byte offsets, registry records and I2C addresses are hard-coded. The tools read the
> voltage regulator over I2C, so the board matters even among RTX 3050 cards. Raising row 16 removes a hardware limit
> that may protect the regulator. At 50 W the author's card failed 2 of 4 FurMark runs: the GPU dropped off the bus and
> once Windows reset itself. You can damage hardware or end up with a GPU that does not start. No warranty.

## Layout

| Folder | Content |
|---|---|
| `app/` | EffClockMonitor, a Windows telemetry window with logging and row 16 control, and `effclock`, its console tool (C#) |
| `tools/` | `Set-Row16.ps1` sets the threshold, restarts the GPU and verifies it; `row16_revert.reg` is the offline recovery |
| `research/` | Measurement scripts used to find the cause |
| `docs/` | Findings |

## Use

Windows 64-bit; tested with NVIDIA driver 621.40. Download a release and unpack it, or build from source (needs only
the .NET Framework compiler that ships with Windows):

```powershell
powershell -ExecutionPolicy Bypass -File .\app\Build.ps1
.\dist\EffClockMonitor.exe                                # asks for administrator rights
.\dist\effclock.exe info                                  # console tool, from an administrator prompt
powershell -ExecutionPolicy Bypass -File .\tools\Set-Row16.ps1             # show the running value
powershell -ExecutionPolicy Bypass -File .\tools\Set-Row16.ps1 -Watts 40   # administrator; restarts the GPU
```

In a release, the two executables and `Set-Row16.ps1` sit in the same folder; keep them together. The executables are
not code-signed: compare the download with `SHA256SUMS`.

Readings are read-only. Changing row 16 adds BIOS override records (`romOverrideNN`, the format mVolt+ uses) to the
GPU's driver registry key; nothing is flashed. It works on the stock VBIOS and on top of existing records, which it
keeps. `-Watts 37.5` restores the stock row value. If mVolt+ later changes or resets its BIOS override, set row 16 again.
Reload your mVolt+ settings after a change. If the GPU does not come back, boot into Safe Mode, import
`row16_revert.reg` and restart (check that its driver key number matches your system). It removes **every** override
record, including mVolt+'s.

There is **no upper cap** on the row 16 value; anything from 33 W that fits the VBIOS field is accepted. Values above
stock ask for a typed `YES`. Nothing stops you from setting a value the regulator cannot survive.

If the driver reports the GPU as lost, restart Windows first: the script writes nothing while it cannot read the running
VBIOS. The row 16 value stays set across the restart, so set it back before loading the GPU if you suspect it.

If SW power cap stays active after raising row 16 while the effective clock matches the set clock, compare channel 19
with row 13, the core current limit (NVVDD OCP in mVolt+). It is 135 A on the stock VBIOS, and resetting the BIOS
override in mVolt+ returns it to that value. `Set-Row16.ps1` does not change it.

## Monitor

`EffClockMonitor.exe` shows the last 60 seconds of:

- set and effective core clock, power channel 18 with the row 16 value as a dashed line, core current (channel 19)
  with the row 13 limit as a dashed line, core voltage and temperatures;
- every limiter flag, now and as a share of that minute;
- voltage controller registers and all power channels.

Both limits are read from the running VBIOS at start and after a row 16 change; press RE-READ LIMITS after changing
settings in mVolt+. Hover over a chart to read the time and values at that point; the clock chart also shows
effective / set. The APPLY and STOCK buttons run `Set-Row16.ps1` in a console window and pause the readings until you
close it. The mVolt+ settings line is read from `mVolt+.exe` in your `Downloads` folder, if it is there.

The flags are shown as the driver reports them. `nvml IDLE` can be set under full load: on this card the driver
reports it whenever no other limiter is active, so it does not mean the GPU is idle.

## Logging

**START LOG** in the window records the samples to `logs\effclock_<time>.csv` next to the executable until **STOP LOG**
or until the window closes. For debugging sessions, use the console tool from an administrator prompt:

```powershell
.\effclock.exe info                                  # card, row 16, settings and one reading of everything
.\effclock.exe log --label idle                      # record until Q or Ctrl+C; any other key adds a mark
.\effclock.exe log --seconds 60 --interval 50 --out run1.csv
.\effclock.exe run --label 800x600 -- "<path to a load program>" <its arguments>
.\effclock.exe summary run1.csv run2.csv             # compare logs, one column per file and label
```

(In a source build the tool is `.\dist\effclock.exe`.) `log` and `run` print a summary when they end. The summary uses
only samples with a set clock of 1000 MHz or more. `run` ends when the program exits; with `--seconds` it closes the
program after that time. Stop logging before changing row 16.

Each row holds the time, set and effective clocks, the raw limiter bitmasks and each flag, temperatures, voltage
controller registers, every power channel, the running row 13 and row 16 values, driver and VBIOS version, and the
mVolt+ settings. The `event` column records failed reads, marks, program start and exit, and row 16 changes made from
the window; `label` names the segment. An empty cell means the value was not read. Sampling is about 5 per second
by default, so short events can be missed. Each row is written to disk at once, to keep it if the system hangs.
On other cards logging works without the controller registers and the row 13 and row 16 values.

## Research scripts

| Script | Purpose |
|---|---|
| `Log-Timeline.ps1` | Clocks, flags, temperatures and voltage controller registers on one timeline |
| `Test-ClockPulse.ps1` | CUDA kernel timing the core clock in microsecond windows, with an optional load (`-ThreadsPerSM 32` for timing only) |
| `Read-Power.ps1` | Per-channel driver power monitor |
| `Read-Vrm.ps1` | uP9512R register reads over the GPU's I2C bus |
| `Run-Row16Test.ps1` | The same loads at any row 16 value, for before / after comparisons (uses FurMark 2) |
| `Run-FurMarkSweep.ps1` | FurMark 2 1080p benchmark score and effective clock at a series of row 16 values, with the same mVolt+ settings each time |

They write to `research/logs/`, which is not committed.

## Releases

Pushing a tag such as `v1.2.3` builds the executable on GitHub Actions and creates a **draft** release with a zip and
`SHA256SUMS`. Review it and publish it on GitHub. CI parses the scripts and builds the app; it cannot test against a GPU.

## Sources used

[mVolt+](https://github.com/b00nz/mVolt),
[NVIDIA VBIOS Vix Editor](https://github.com/Panchovix/nvidia-vbios-vix-editor) and
[Windows loader](https://github.com/Panchovix/nvidia-windows-vbios-vix-loader),
[LACT](https://github.com/ilya-zlobintsev/LACT) (NvAPI layouts),
[pynvraw](https://github.com/JustAMan/pynvraw) and [hwmon](https://github.com/mihir-s-05/hwmon) (power monitor layout).

## License

Copyright (C) 2026 Pieter (SkatterBencher), <pieter@skatterbencher.com>.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public
License as published by the Free Software Foundation, either version 2 of the License, or (at your option) any later
version (`GPL-2.0-or-later`). It is distributed without any warranty. See [`LICENSE`](LICENSE).
