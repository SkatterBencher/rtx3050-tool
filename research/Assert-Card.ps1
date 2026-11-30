# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pieter (SkatterBencher) <pieter@skatterbencher.com>
# Stops unless this machine has the one card these scripts were written for: they read its voltage regulator over I2C.
if (-not (Get-PnpDevice -Class Display -PresentOnly | Where-Object InstanceId -like 'PCI\VEN_10DE&DEV_2507&SUBSYS_35533842*')) {
    throw 'Only for the EVGA GeForce RTX 3050 XC GAMING (08G-P5-3553-KR) (10DE:2507, subsystem 3842:3553).'
}
