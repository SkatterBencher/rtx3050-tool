# rtx3050-tool

**For the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) only** (`10DE:2507`, subsystem `3842:3553`).

Monitor and move the effective clock limit found while revisiting
[SkatterBencher #62](https://skatterbencher.com/2023/10/22/skatterbencher-62-nvidia-geforce-rtx-3050-overclocked-to-2220-mhz/):
VBIOS power policy row 16, a hardware threshold that slows the core while the driver reports "HW thermal". Evidence and
open questions: [`docs/findings.md`](docs/findings.md).

**Result: setting row 16 to 45 W removes the effective clock throttle** on the author's card (stock is 37.5 W). The
lowered-value test is logged in the findings; the 45 W result is the author's bench observation.

> **Warning.** Everything here is specific to this card with VBIOS `94.06.37.00.ed`, an existing mVolt+ BIOS override, a
> shunt mod and a uP9512R controller. Byte offsets, registry records and I2C addresses are hard-coded. The tools read the
> voltage regulator over I2C, so the board matters even among RTX 3050 cards. Raising row 16 removes a hardware limit
> that may protect the regulator. You can damage hardware or end up with a GPU that does not start. No warranty.

## Layout

| Folder | Content |
|---|---|
| `app/` | Row16Monitor, a Windows telemetry window (C#) with row 16 control |
| `tools/` | `Set-Row16.ps1` sets the threshold, restarts the GPU and verifies it; `row16_revert.reg` is the offline recovery |
| `research/` | Measurement scripts used to find the cause |
| `docs/` | Findings |

## Use

Windows 64-bit; tested with NVIDIA driver 621.40. Download a release and unpack it, or build from source (needs only
the .NET Framework compiler that ships with Windows):

```powershell
powershell -ExecutionPolicy Bypass -File .\app\Build.ps1
.\dist\Row16Monitor.exe                                   # asks for administrator rights
powershell -ExecutionPolicy Bypass -File .\tools\Set-Row16.ps1             # show the running value
powershell -ExecutionPolicy Bypass -File .\tools\Set-Row16.ps1 -Watts 40   # administrator; restarts the GPU
```

In a release, `Row16Monitor.exe` and `Set-Row16.ps1` sit in the same folder; keep them together. The executable is not
code-signed: compare the download with `SHA256SUMS`.

Readings are read-only. Changing row 16 writes to the GPU's driver registry key on top of mVolt+'s override (nothing is
flashed); reload your mVolt+ settings afterwards. `-Watts 37.5` restores the original. If the GPU does not come back,
boot into Safe Mode and import `row16_revert.reg` (check that its driver key number matches your system).

## Research scripts

| Script | Purpose |
|---|---|
| `Log-Timeline.ps1` | Clocks, flags, temperatures and voltage controller registers on one timeline |
| `Test-ClockPulse.ps1` | CUDA kernel timing the core clock in microsecond windows, with an optional load (`-ThreadsPerSM 32` for timing only) |
| `Read-Power.ps1` | Per-channel driver power monitor |
| `Read-Vrm.ps1` | uP9512R register reads over the GPU's I2C bus |
| `Run-Row16Test.ps1` | The same loads at any row 16 value, for before / after comparisons (uses FurMark 2) |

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
