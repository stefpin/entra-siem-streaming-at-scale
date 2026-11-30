# Outage test: stops the ADX cluster (the consumer) for N minutes while the load keeps running, starts it
# again and measures how long the backlog takes to clear. Event Hubs keeps every event for 7 days.
# Run it during the 24-hour test, after the morning peak (for example 14:00 WIB).
param([int]$Minutes = 30)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\00-variables.ps1"
Set-DemoSubscription
$o = Get-CoreOutputs
$api = 'api-version=2023-08-15'
$log = Join-Path $EvidenceRoot ("outage-test-{0:yyyyMMdd-HHmm}.txt" -f (Get-Date))
New-Item -ItemType Directory -Force -Path $EvidenceRoot | Out-Null
function Note($text) { $line = "{0:yyyy-MM-dd HH:mm:ss} WIB  {1}" -f (Get-Date).ToUniversalTime().AddHours(7), $text; Write-Host $line; Add-Content -Path $log -Value $line }
function WaitState($want) {
    do { Start-Sleep -Seconds 30; $s = az resource show --ids $o.adxId --query properties.state -o tsv } while ($s -ne $want)
}

Note "Outage test starts: stopping ADX $($o.adxName) for $Minutes minutes (generator keeps sending)."
$t0 = (Get-Date).ToUniversalTime()
az rest --method post --url "https://management.azure.com$($o.adxId)/stop?$api" -o none
WaitState 'Stopped'
Note "ADX stopped."
$remaining = $Minutes * 60 - ((Get-Date).ToUniversalTime() - $t0).TotalSeconds
if ($remaining -gt 0) { Start-Sleep -Seconds ([int]$remaining) }
Note "Starting ADX again."
az rest --method post --url "https://management.azure.com$($o.adxId)/start?$api" -o none
WaitState 'Running'
$t1 = (Get-Date).ToUniversalTime()
Note "ADX running. Watching the backlog until data is current again (lag under 2 minutes)."
do {
    Start-Sleep -Seconds 60
    $lag = (Invoke-Kql 'SynthEvents | where EnqueuedTime > ago(3h) | summarize LagMin = round((now() - max(EnqueuedTime)) / 1m, 1)').LagMin
    if ($null -eq $lag) { $lag = 999 }
    Note "Newest synthetic event in ADX is $lag minutes old."
} while ($lag -gt 2)
$t2 = (Get-Date).ToUniversalTime()
Note ("Backlog cleared {0:n1} minutes after ADX was running again (outage window {1:yyyy-MM-dd HH:mm} - {2:HH:mm} UTC)." -f ($t2 - $t1).TotalMinutes, $t0, $t1)
Note "Prove zero loss with query E2 (Completeness) for a window that covers the outage, and E5 for the catch-up curve."
