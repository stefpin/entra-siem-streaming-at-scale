# Switches the demo between load modes (config\load-modes.json, listed in $LoadModes of 00-variables.ps1):
#   off | light (24x7 default) | step-50 | real-peak | step-200 | real (24-hour test and demo) | undersized
# It redeploys main.bicep with the mode's generator settings, ADX node count and Event Hubs throughput units, so
# going back to light also brings ADX back to 2 nodes and the hub back to 2 units (auto-inflate never scales down
# by itself). The Demo Control Center (Operate > Load mode) does the same without a full redeployment.
param(
    [Parameter(Mandatory = $true)][string]$Mode,
    [string]$TemplatesFile = ''
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
$Mode = Resolve-LoadMode $Mode
$m = $LoadModes[$Mode]
$mbps = [math]::Round($m.DailyGb * 1e9 / 86400 / 1e6, 2)
$burst = if ($m.Burst) { "a catch-up burst every $($m.Burst.everyMin) min ($($m.Burst.pauseSec) s pause, then $($m.Burst.factor)x)" } else { 'no bursts' }
Write-Host (("Mode {0} ({1}): {2} GB/day ({3} MB/s average, shape {4}, {5}), {6} generator replica(s), ADX {7} nodes, " +
    "Event Hubs {8} TU (auto-inflate to {9})") -f $Mode, $m.Label, $m.DailyGb, $mbps, $m.Shape, $burst, $m.Replicas, $m.AdxNodes,
    $m.EhBaseTu, $m.EhMaxTu)
Write-Host "Note: $($m.Note)"
$start = Get-Date
& "$PSScriptRoot\10-deploy-core.ps1" -Mode $Mode -TemplatesFile $TemplatesFile
Write-Host ("Mode {0} active after {1:n0} minutes. Allow 5 minutes before reading the dashboard." -f $Mode, ((Get-Date) - $start).TotalMinutes)
