# Findings: the effective clock limit of the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR)

Investigated 29 and 30 November 2026, driver 621.40 for the decisive tests.

## Result

On this card, **VBIOS power policy row 16** slows the core clock. It is a class 5 (hardware threshold class) entry of
37.5 W on power sense channel 18, on the core rail. The driver reports the slowdown as HW slowdown / HW thermal while
logged GPU temperatures stay low. Software OCP settings edit row 13 and do not affect it.

| Observation | Basis |
|---|---|
| The core clock drops to 2/3 of set (1505 of 2257 MHz) under a steady compute load | Timed inside the GPU in 10 us windows |
| Partial loads show an effective clock between full and 2/3, with HW thermal flagged for part of the time | Driver telemetry |
| No GPIO pin or hardware input route changes with the slowdown | Register sampling, compute loads |
| The voltage controller's current limit flag is not needed for the slowdown | uP9512R register reads |

## The test

Row 16 was lowered from 37.5 W to 34 W through an mVolt+ format BIOS override, with predictions written down first,
identical settings, a GPU restart before each phase and the running VBIOS verified. Means of two rounds:

| Load | Effective / set, 37.5 W | 34 W | HW thermal polls, 37.5 W to 34 W |
|---|---|---|---|
| Compute 4/0/0 | 100 % | 84.6 % | 0 % to 52 % |
| Compute 4/8/4 | 100 % | 100 % | 0 % to 0 % |
| Compute 4/0/4 | 69.8 % | 69.4 % | 89 % to 90 % |
| FurMark 400x300 | 99.6 % | 96.5 % | 3 % to 6 % |
| FurMark 800x600 | 83.9 % | 75.6 % | 31 % to 60 % |

4/0/0, 4/8/4 and FurMark 800x600 behaved as predicted. FurMark 400x300 was not judged, and 4/0/4 was already fully
slowed.

## Raising row 16: FurMark sweep

Logged on 2 December 2026 with `research/Run-FurMarkSweep.ps1`: the FurMark 2.10.2 1080p benchmark preset (60 s) at
each row 16 value, mVolt+ core +0 MHz, memory +1250 MHz, power 192 %, XOC on, NVVDD OCP 250 A, settings reapplied and
checked after each change, every run started at or below 40 °C. One run per value; medians over samples under load.

| Row 16 | Score | Effective / set | HW thermal share | Channel 18 median |
|---|---|---|---|---|
| 34 W | 4219 | 1442 / 2032 MHz (70.0 %) | 86.5 % | 33.0 W |
| 37.5 W (stock) | 4408 | 1534 / 2047 MHz (74.0 %) | 78.4 % | 33.9 W |
| 40 W | 4534 | 1578 / 2047 MHz (76.3 %) | 67.2 % | 35.3 W |
| 42.5 W | 4787 | 1722 / 2047 MHz (83.0 %) | 49.5 % | 37.2 W |
| 45 W | 5055 | 1895 / 2047 MHz (91.3 %) | 20.8 % | 38.6 W |
| 50 W | 5197 | 2036 / 2047 MHz (98.0 %) | 0.8 % | 40.5 W |

GPU temperature stayed at or below 56 °C (hotspot 73 °C) in every run. From stock to 50 W, the reported board power
rose from 100 W to 119 W and channel 19 from 120 A to 141 A.

**50 W was not stable.** It completed in 2 of 4 attempts. In the other two, the GPU dropped off the bus near the end of
the run: once it stayed lost until Windows was restarted, once Windows reset by itself about 35 s later. No regulator
fault flag was set beforehand. A profile with a +150 MHz core offset failed the same way at 50 W after 32 s, at about
2165 MHz effective and 149 A. Every run from 34 W to 45 W passed; 55 W was not tested.

## Not established

- The purpose of row 16. It may protect the voltage regulator; the 50 W failures fit that, but do not prove it.
- What channel 18 measures. Under compute loads it read about a quarter of channel 19; under FurMark the ratio varied.
- Its reaction time and release level. Readings sometimes exceeded the limit.
- The role of row 17 (32.5 W, same channel).
- Whether an in-between effective clock is a fast alternation between full clock and 2/3, or a step of its own.
- The baseline was not repeated after reverting the 34 W test.

## Method, to repeat on another card

Row numbers, limits, offsets and I2C addresses differ between cards. The scripts refuse other cards on purpose.

1. Log set against effective clock and every limiter flag (`effclock log` or `run`, or `research/Log-Timeline.ps1`,
   which also steps through FurMark resolutions). `effclock summary` compares the logs.
2. Find a steady load that throttles and a similar one that does not (`research/Test-ClockPulse.ps1`).
3. Read the power channels under both (`research/Read-Power.ps1`).
4. Match channels to VBIOS power rows with the
   [VBIOS Vix Editor](https://github.com/Panchovix/nvidia-vbios-vix-editor).
5. Predict, lower the suspected limit, verify the running VBIOS, test and revert (`research/Run-Row16Test.ps1`).
