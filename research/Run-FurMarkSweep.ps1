# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  FurMark 2 benchmark score and effective clock at a series of row 16 values, with the same mVolt+ settings each time.
.DESCRIPTION
  For each round and row 16 value: sets row 16 with Set-Row16.ps1 (GPU restart; typed YES is supplied), reapplies and
  verifies the mVolt+ settings, waits for the GPU to cool, then runs the FurMark 2 1080p benchmark preset under
  'effclock run'. Odd rounds go up through the values, even rounds go down, to spread out thermal drift.
  Writes per-run effclock logs, a transcript and results.csv (score, FPS, set / effective clock, limiter shares,
  channel 18 / 19, temperatures). At the end, row 16 and the settings go back to what they were at the start.
  Raises a hardware limit that may protect the core regulator. Run from an administrator prompt in the desktop session.
.EXAMPLE
  .\Run-FurMarkSweep.ps1 -SettingsFile oc.json
.EXAMPLE
  .\Run-FurMarkSweep.ps1 -Watts 37.5,45 -Rounds 1
#>
[CmdletBinding()]
param(
    [double[]]$Watts = @(34, 37.5, 40, 42.5, 45, 50, 55),
    [int]$Rounds = 2,
    [string]$SettingsFile,                 # saved 'mVolt+ --status' JSON; default: the settings applied now
    [string]$Preset = '--p1080',
    [int]$CoolC = 40,                      # start each run at or below this GPU temperature
    [int]$CoolMaxSeconds = 300,
    [int]$IntervalMs = 100,
    [string]$FurMark = 'C:\Program Files\Geeks3D\FurMark2_x64\furmark.exe',
    [string]$MVolt = "$env:USERPROFILE\Downloads\mVolt+.exe",
    [string]$OutDir
)
$ErrorActionPreference = 'Stop'
function Find-Tool($name, [string[]]$dirs) {
    foreach ($d in $dirs) { $p = Join-Path $d $name; if (Test-Path $p) { return (Resolve-Path $p).Path } }
    throw "$name not found in: $($dirs -join ', ')"
}
$setRow16 = Find-Tool 'Set-Row16.ps1' @($PSScriptRoot, "$PSScriptRoot\..\tools")
$effclock = Find-Tool 'effclock.exe' @($PSScriptRoot, "$PSScriptRoot\..\dist")
foreach ($f in $FurMark, $MVolt) { if (-not (Test-Path $f)) { throw "Not found: $f" } }
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')) { throw 'Run this from an administrator prompt.' }
if ([Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) { throw 'Run this in the desktop session: FurMark cannot render from SSH or a service.' }
$busy = Get-Process furmark, EffClockMonitor, HWiNFO64 -ErrorAction SilentlyContinue
if ($busy) { throw "Close first: $(($busy.ProcessName | Sort-Object -Unique) -join ', ')" }

if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot ('logs\furmark_sweep\{0:yyyyMMdd-HHmmss}' -f (Get-Date)) }
New-Item -ItemType Directory -Force $OutDir | Out-Null
Start-Transcript (Join-Path $OutDir 'transcript.txt') | Out-Null

function Get-MVoltStatus {
    $text = (& $MVolt --status | Out-String).Trim()
    if (-not $text.StartsWith('{')) { throw "mVolt --status returned no data: $text" }
    $text | ConvertFrom-Json
}
# The settings that must be identical in every run (same set as Run-Row16All).
function Get-Settings($s) {
    [ordered]@{
        core = $s.core_offset_mhz; memory = $s.memory_offset_mhz
        vmin_uv = $s.nvvdd_offsets_uv.vmin; rel_uv = $s.nvvdd_offsets_uv.rel; alt_uv = $s.nvvdd_offsets_uv.alt; ov_uv = $s.nvvdd_offsets_uv.ov
        xoc = [bool]$s.xoc; power_percent = $s.power_limit_percent; boost = $s.voltage_boost_percent
        xbar = $s.xbar_offset_mhz; sys = $s.sys_offset_mhz; video = $s.video_offset_mhz
        ocp = $s.power_channel_a.'NVVDD OCP'.current; boost_lock = [bool]$s.boost_lock
        clock_locked = [bool]$s.clock_range_mhz.locked; clock_min = $s.clock_range_mhz.min; clock_max = $s.clock_range_mhz.max
    }
}
function Get-MVoltArguments($w) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $mv = ($w.vmin_uv, $w.rel_uv, $w.alt_uv, $w.ov_uv | ForEach-Object { ([double]$_ / 1000).ToString('0.###', $inv) }) -join ','
    $a = @('--core', $w.core, '--mem', $w.memory, '--nvvdd-offsets', $mv, '--power', $w.power_percent, '--boost', $w.boost,
        '--xbar-offset', $w.xbar, '--sys-offset', $w.sys, '--video-offset', $w.video, '--nvvdd-ocp', $w.ocp,
        '--boost-lock', $(if ($w.boost_lock) { 'on' } else { 'off' }))
    if ($w.clock_locked) { $a += '--clock-range', "$($w.clock_min),$($w.clock_max)" }
    if ($w.xoc) { $a += '--xoc' }
    $a | ForEach-Object { "$_" }
}
function Restore-Settings($wanted) {
    $arguments = Get-MVoltArguments $wanted
    Write-Host "Applying settings: mVolt+ $($arguments -join ' ')"
    $output = (& $MVolt @arguments 2>&1 | Out-String).Trim()
    $code = $LASTEXITCODE
    if ($output) { Write-Host $output }
    if ($code) { throw "mVolt returned exit code $code while applying the settings." }
    Start-Sleep -Seconds 5
    $now = Get-Settings (Get-MVoltStatus)
    $wrong = foreach ($name in $now.Keys) {
        if ($name -in 'clock_min', 'clock_max' -and -not $wanted.clock_locked) { continue }
        if ("$($now[$name])" -ne "$($wanted.$name)") { "$name is $($now[$name]), wanted $($wanted.$name)" }
    }
    if ($wrong) { throw "Settings differ after applying: $($wrong -join '; ')" }
    Write-Host 'Settings confirmed.' -ForegroundColor Green
}
function Get-Row16Running {
    $text = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setRow16 *>&1 | Out-String)
    if ($text -match 'row 16 running\s*:\s*([\d.]+) W') { [double]$Matches[1] } else { throw "Could not read row 16:`n$text" }
}
function Set-Row16([double]$w) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    Write-Host "=== row 16 -> $w W ===" -ForegroundColor Cyan
    # Child process: NvAPI / NVML handles from before a GPU restart cannot be relied on. YES answers the raise prompt.
    'YES' | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setRow16 -Watts $w.ToString($inv) | Out-Host
    if ($LASTEXITCODE) { throw "Set-Row16 failed for $w W." }
    $now = Get-Row16Running
    if ([math]::Abs($now - $w) -gt 0.01) { throw "Row 16 is running at $now W, wanted $w W." }
}
function Get-GpuTemp { [int](& nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits | Select-Object -First 1) }
function Wait-Cool {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (($t = Get-GpuTemp) -gt $CoolC -and $sw.Elapsed.TotalSeconds -lt $CoolMaxSeconds) { Start-Sleep -Seconds 5 }
    Write-Host "GPU at $t C after $([int]$sw.Elapsed.TotalSeconds) s of cooling."
    $t
}
function Get-Median([double[]]$v) {
    if (-not $v.Count) { return $null }
    $s = $v | Sort-Object; $n = $s.Count
    if ($n % 2) { $s[($n - 1) / 2] } else { ($s[$n / 2 - 1] + $s[$n / 2]) / 2 }
}
function Get-Stats($csv) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $rows = @(Import-Csv $csv | Where-Object { $_.gpc_set_mhz -and [double]::Parse($_.gpc_set_mhz, $inv) -ge 1000 })
    function col($name) { @($rows | Where-Object { $_.$name -ne '' -and $_.$name -ne $null } | ForEach-Object { [double]::Parse($_.$name, $inv) }) }
    function share($name) { $v = col $name; if ($v.Count) { [math]::Round(100 * ($v | Measure-Object -Sum).Sum / $v.Count, 1) } }
    $set = col 'gpc_set_mhz'; $eff = col 'gpc_eff_mhz'
    [ordered]@{
        samples = $rows.Count
        gpc_set_mhz = [math]::Round((Get-Median $set), 0)
        gpc_eff_mhz = [math]::Round((Get-Median $eff), 0)
        gpc_eff_mean_mhz = [math]::Round(($eff | Measure-Object -Average).Average, 0)
        eff_set_pct = [math]::Round(($(col 'eff_set_pct') | Measure-Object -Average).Average, 1)
        hw_thermal_pct = share 'flag_nvml_hw_thermal'
        hw_slowdown_pct = share 'flag_nvml_hw_slowdown'
        sw_power_cap_pct = share 'flag_nvml_sw_power_cap'
        ch18_w_median = [math]::Round((Get-Median (col 'ch18_w')), 2)
        ch18_w_max = [math]::Round(($(col 'ch18_w') | Measure-Object -Maximum).Maximum, 2)
        ch19_a_median = [math]::Round((Get-Median (col 'ch19_a')), 1)
        board_w_median = [math]::Round((Get-Median (col 'board_w_reported')), 1)
        core_v_median = [math]::Round((Get-Median (col 'driver_v')), 3)
        temp_gpu_max_c = ($(col 'temp_gpu_c') | Measure-Object -Maximum).Maximum
        temp_hotspot_max_c = ($(col 'temp_hotspot_c') | Measure-Object -Maximum).Maximum
    }
}

$scoresFile = Join-Path (Split-Path $FurMark) '_scores.csv'
$startRow16 = Get-Row16Running
$startSettings = Get-Settings (Get-MVoltStatus)
$wanted = if ($SettingsFile) { Get-Settings (Get-Content $SettingsFile -Raw | ConvertFrom-Json) } else { $startSettings }
$wanted | ConvertTo-Json | Set-Content (Join-Path $OutDir 'settings.json')
& $MVolt --status | Set-Content (Join-Path $OutDir 'mvolt_status_start.json')
Write-Host "Start: row 16 $startRow16 W. Settings for every run: mVolt+ $((Get-MVoltArguments $wanted) -join ' ')"
Write-Host "Values: $($Watts -join ', ') W; $Rounds round(s); FurMark $Preset; output $OutDir"

$results = New-Object System.Collections.Generic.List[object]
$resultsCsv = Join-Path $OutDir 'results.csv'
try {
    foreach ($round in 1..$Rounds) {
        $order = if ($round % 2) { $Watts | Sort-Object } else { $Watts | Sort-Object -Descending }
        foreach ($w in $order) {
            Set-Row16 $w
            Restore-Settings $wanted
            $startTemp = Wait-Cool
            $label = 'row16_{0}W_r{1}' -f ($w.ToString([Globalization.CultureInfo]::InvariantCulture)), $round
            $log = Join-Path $OutDir "$label.csv"
            $scoresBefore = if (Test-Path $scoresFile) { @(Get-Content $scoresFile).Count } else { 0 }
            Write-Host "--- ${label}: FurMark $Preset ---" -ForegroundColor Cyan
            Push-Location (Split-Path $FurMark)
            try {
                & $effclock run --label $label --interval $IntervalMs --seconds 150 --out $log -- $FurMark --demo furmark-gl $Preset --no-score-box |
                    Tee-Object (Join-Path $OutDir "$label.summary.txt") | Out-Host
            }
            finally { Pop-Location }
            $new = @(Get-Content $scoresFile | Select-Object -Skip $scoresBefore)
            $score = $null; $fps = @($null, $null, $null)
            if ($new.Count) { $f = $new[-1] -split ','; $score = [int]$f[12]; $fps = $f[13..15] }
            else { Write-Warning "No FurMark score line for $label." }
            $r = [ordered]@{ round = $round; row16_w = $w; score = $score; fps_avg = $fps[0]; fps_min = $fps[1]; fps_max = $fps[2]; start_temp_c = $startTemp }
            (Get-Stats $log).GetEnumerator() | ForEach-Object { $r[$_.Key] = $_.Value }
            $results.Add([pscustomobject]$r)
            $results | Export-Csv $resultsCsv -NoTypeInformation
            [pscustomobject]$r | Format-List | Out-Host
            # A run without a score, or with lost GPU reads, means the card failed: stop rather than load it again.
            $lost = Select-String -Path $log -Pattern 'GPU read failed' -SimpleMatch -Quiet
            if (-not $score -or $lost) { throw "$label did not complete (score: $score; GPU reads lost: $lost). Sweep stopped." }
        }
    }
}
finally {
    Write-Host "=== restoring row 16 $startRow16 W and the start settings ===" -ForegroundColor Cyan
    try { Get-Process furmark -ErrorAction SilentlyContinue | Stop-Process -Force; Set-Row16 $startRow16; Restore-Settings $startSettings }
    catch { Write-Warning "Restore failed: $_" }
    $results | Format-Table round, row16_w, score, fps_avg, gpc_set_mhz, gpc_eff_mhz, eff_set_pct, hw_thermal_pct, ch18_w_median, temp_gpu_max_c -AutoSize | Out-Host
    Write-Host "Results: $resultsCsv"
    Stop-Transcript | Out-Null
}
