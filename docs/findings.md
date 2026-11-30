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
slowed. The author then raised the row to 45 W, which removes the effective clock throttle seen before. That is a bench
observation; no logs were captured for it.

## Not established

- The purpose of row 16. It may protect the voltage regulator.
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
