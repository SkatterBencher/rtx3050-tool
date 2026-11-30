# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
<#
.SYNOPSIS
  The same loads at any row 16 value, for before / after comparisons: compute and FurMark.
.DESCRIPTION
  Loads: compute 4/0/0, 4/8/4, 4/0/4 (shared / tensor / memory warps) and FurMark 400x300, 800x600. For each it records
  power channel 18, HW thermal share and set / effective clock. Changes no settings: set row 16 with
  tools\Set-Row16.ps1 and apply the same voltage and clock settings before each run. Loads the GPU, with no temperature
  cutoff. Run from the desktop (FurMark), with other GPU programs closed.
.EXAMPLE
  .\Run-Row16Test.ps1 -Name stock_37w5
.EXAMPLE
  .\Run-Row16Test.ps1 -Name row16_34w
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Name,
    [ValidateRange(3, 60)][int]$SampleSeconds = 8,
    [int]$Rounds = 2,
    [int]$LeadSeconds = 6,
    [int]$PauseSeconds = 5,
    [string]$FurMark = 'C:\Program Files\Geeks3D\FurMark2_x64\furmark.exe',
    [string]$MVolt = "$env:USERPROFILE\Downloads\mVolt+.exe"
)
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'Assert-Card.ps1')
if (-not (Test-Path $FurMark)) { throw "FurMark not found: $FurMark" }
if ([Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) { throw 'Run this from the desktop: FurMark cannot render from SSH or a service.' }
$busy = Get-Process furmark, NvRemixBridge, HWiNFO64 -ErrorAction SilentlyContinue
if ($busy) { throw "Close first: $(($busy.ProcessName | Sort-Object -Unique) -join ', ')" }

$session = Join-Path $PSScriptRoot ('logs\row16\{0:yyyyMMdd-HHmmss}_{1}' -f (Get-Date), ($Name -replace '[^\w.-]', '_'))
New-Item -ItemType Directory -Force $session | Out-Null
& (Join-Path $PSScriptRoot '..\tools\Set-Row16.ps1') 6>&1 | Tee-Object (Join-Path $session 'image_state.txt') | Out-Host
if (Test-Path $MVolt) { (& $MVolt --status | Out-String).Trim() | Set-Content (Join-Path $session 'mvolt_status.json') }

# name, kind, then shared / tensor / memory warps, or FurMark size
$loads = @(
    @{ Name = 'compute_400'; Tensor = 0; Mem = 0 }
    @{ Name = 'compute_484'; Tensor = 8; Mem = 4; Shared = 8 }
    @{ Name = 'compute_404'; Tensor = 0; Mem = 4 }
    @{ Name = 'furmark_400x300'; Size = '400x300' }
    @{ Name = 'furmark_800x600'; Size = '800x600' }
)
$results = New-Object System.Collections.Generic.List[object]
foreach ($round in 1..$Rounds) {
    foreach ($load in $loads) {
        $label = "$($load.Name)_$round"
        Write-Host "=== $label ===" -ForegroundColor Cyan
        if ($load.Size) {
            $width, $height = $load.Size -split 'x'
            $loadArgs = '--demo', 'furmark-gl', '--width', $width, '--height', $height, '--max-time', ($LeadSeconds + $SampleSeconds + 5)
            $process = Start-Process $FurMark -ArgumentList $loadArgs -WorkingDirectory (Split-Path $FurMark) -PassThru
        }
        else {
            # Same mixes as the 30 Nov power comparison (all with 4 shared ops).
            $loadArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\Test-ClockPulse.ps1`" -SharedOps 4 -TensorOps $($load.Tensor) -MemWarps $($load.Mem) -Seconds $($LeadSeconds + $SampleSeconds + 3) -SaveLaunches 0 -Label $label -OutDir `"$session`""
            $process = Start-Process powershell -ArgumentList $loadArgs -PassThru -NoNewWindow -RedirectStandardOutput "$session\$label.kernel.log" -RedirectStandardError "$session\$label.kernel.err"
        }
        $early = $false
        try {
            Start-Sleep -Seconds $LeadSeconds
            & (Join-Path $PSScriptRoot 'Read-Power.ps1') -Seconds $SampleSeconds -Label $label -OutDir $session | Out-Null
            $early = $process.HasExited
        }
        finally { if (-not $process.WaitForExit(20000)) { Stop-Process -Id $process.Id -Force } }
        if ($early) { Write-Warning "The load ended before sampling did: discard '$label'." }
        $line = Get-Content (Join-Path $session "$label.txt")
        $row = Import-Csv (Join-Path $session "$label.csv") | Where-Object channel -eq 18
        if ($line -match 'HW thermal (\d+)%; set (\S+) MHz; effective (\S+) MHz') {
            $result = [pscustomobject]@{ load = $load.Name; round = $round; hw_thermal_pct = [int]$Matches[1]
                eff_over_set_pct = [math]::Round(100 * [double]$Matches[3] / [double]$Matches[2], 1)
                ch18_median_w = $row.W_median; ch18_max_w = $row.W_max; discard = $early }
            $results.Add($result)
            $result | Format-Table -AutoSize | Out-Host
        }
        else { Write-Warning "Could not read the result for '$label'." }
        Start-Sleep -Seconds $PauseSeconds
    }
}
$results | Export-Csv (Join-Path $session 'summary.csv') -NoTypeInformation
Write-Host "=== $Name ===" -ForegroundColor Cyan
$results | Format-Table -AutoSize | Out-Host
Write-Host "Results: $session"
