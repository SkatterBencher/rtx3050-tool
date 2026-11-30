# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
# Builds dist\EffClockMonitor.exe (window) and dist\effclock.exe (console) with the C# compiler that ships with the .NET Framework.
param([ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version = '0.0.0')
$ErrorActionPreference = 'Stop'
$framework = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
$csc = Join-Path $framework 'csc.exe'
if (-not (Test-Path $csc)) { throw "C# compiler not found: $csc" }
$references = @("$framework\WPF\PresentationFramework.dll", "$framework\WPF\PresentationCore.dll", "$framework\WPF\WindowsBase.dll",
    "$framework\System.Xaml.dll", "$framework\System.Web.Extensions.dll") | ForEach-Object { "/reference:$_" }
$dist = Join-Path $PSScriptRoot '..\dist'
New-Item -ItemType Directory -Force $dist | Out-Null
$exe = Join-Path $dist 'EffClockMonitor.exe'
$info = Join-Path $dist 'AssemblyInfo.cs'
@"
[assembly: System.Reflection.AssemblyTitle("RTX 3050 EffClock Monitor")]
[assembly: System.Reflection.AssemblyProduct("rtx3050-tool")]
[assembly: System.Reflection.AssemblyCopyright("Copyright (C) 2026 Pieter (SkatterBencher). GPL-2.0-or-later.")]
[assembly: System.Reflection.AssemblyVersion("$Version.0")]
[assembly: System.Reflection.AssemblyFileVersion("$Version.0")]
"@ | Set-Content $info -Encoding UTF8
$common = @('/nologo', '/platform:x64', '/optimize+', '/warn:3', "/win32manifest:$PSScriptRoot\app.manifest") + $references
& $csc @common /target:winexe "/out:$exe" "$PSScriptRoot\EffClockMonitor.cs" $info
if ($LASTEXITCODE) { throw 'Build failed.' }
$cli = Join-Path $dist 'effclock.exe'
& $csc @common /target:exe /main:EffClockMonitor.Cli "/out:$cli" "$PSScriptRoot\EffClockMonitor.cs" "$PSScriptRoot\Cli.cs" $info
if ($LASTEXITCODE) { throw 'Console build failed.' }
Get-Item $exe, $cli | Select-Object Name, Length, LastWriteTime
